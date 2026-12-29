// SPDX-License-Identifier: ISC
pragma solidity ^0.8.22;

import { console } from "forge-std/console.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";

import { BaseL0Script } from "scripts/BaseL0Script.sol";
import { L0Config, Token } from "scripts/L0Constants.sol";
import { SerializedTx, SafeTxUtil } from "scripts/SafeBatchSerialize.sol";
import { IRateLimitedOFT } from "scripts/DeployFraxOFTProtocol/inherited/SetRateLimits.s.sol";
import { RateLimitTable } from "./RateLimitTable.sol";
import { CallBack } from "./CallBack.sol";

interface IRateLimitedOFTView {
    function owner() external view returns (address);
    function token() external view returns (address);
    function sharedDecimals() external view returns (uint8);
    function decimalConversionRate() external view returns (uint256);
    function rateLimitConfig(uint32 eid) external view returns (IRateLimitedOFT.RateLimitConfig memory);
    function rateLimitState(uint32 eid) external view returns (IRateLimitedOFT.RateLimitState memory);
}

interface IDecimals {
    function decimals() external view returns (uint8);
}

interface ISafe {
    function getThreshold() external view returns (uint256);
}

interface IMulticall3 {
    struct Call3 {
        address target;
        bool allowFailure;
        bytes callData;
    }

    struct Result {
        bool success;
        bytes returnData;
    }

    function aggregate3(Call3[] calldata calls) external payable returns (Result[] memory returnData);
}

/// @dev `vm.rpc` against an explicit URL. The pinned forge-std declares only the active-fork form.
interface IVmRpcUrl {
    function rpc(string calldata url, string calldata method, string calldata params) external returns (bytes memory);
}

/// @title Apply and check the OFT rate limits in `RateLimitTable.sol`
/// @notice One chain per run. The calls that bring the chain to the table are executed as the owner Safe
///         on the --rpc-url fork and the result is re-read. On chains a fork cannot run (the *Remote
///         entry points) state is read with eth_call and each call is checked with eth_call from the
///         owner instead. Safe Transaction Builder files go to `txs/`, one set per owner Safe, split into
///         parts a Ledger can sign. See README.md.
contract RateLimits is BaseL0Script {
    using Strings for uint256;

    uint256 internal constant FRAXTAL_CHAIN_ID = 252;
    uint32 internal constant FRAXTAL_EID = 30255;
    uint256 internal constant ZKSYNC_CHAIN_ID = 324;
    /// @dev Blast keeps one-way peers from the legacy mesh; it is not part of the active one.
    uint256 internal constant BLAST_CHAIN_ID = 81457;
    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;
    uint256 internal constant OFT_READS = 6;
    uint256 internal constant LANE_READS = 3;
    bytes4 internal constant ERROR_SELECTOR = bytes4(keccak256("Error(string)"));
    /// @dev What a failing cheatcode, such as `vm.rpc`, reverts with.
    bytes4 internal constant CHEATCODE_ERROR_SELECTOR = bytes4(keccak256("CheatcodeError(string)"));

    enum Mode {
        Apply,
        Disable
    }

    /// @notice One peered eid of one OFT.
    struct Lane {
        uint32 eid;
        uint256 chainid;
        bool registered;
        IRateLimitedOFT.RateLimitConfig stored;
        IRateLimitedOFT.RateLimitConfig want;
        IRateLimitedOFT.RateLimitState usage;
    }

    struct Oft {
        Token token;
        address oft;
        /// @dev `token()`: the OFT itself, or the token a lockbox holds
        address underlying;
        address owner;
        uint256 threshold;
        uint8 decimals;
        bool disabled;
        IRateLimitedOFT.RateLimitConfig defaultConfig;
        IRateLimitedOFT.RateLimitConfig wantDefault;
        Lane[] lanes;
    }

    struct OwnedTx {
        address owner;
        SerializedTx stx;
    }

    L0Config internal chainConfig;
    /// @dev RPC of a remote run, for reads and eth_call checks. Empty on a fork, which is read directly
    ///      and executes the batch.
    string internal remoteRpc;
    bool internal useMulticall;
    OwnedTx[] internal planned;

    // ── Entry points ──────────────────────────────────────────────────────────────────────────

    /// @notice Execute on the --rpc-url fork, as the owner Safes, the calls that bring the chain to the
    ///         table, re-read the result, and write the Safe batches.
    function run() public {
        _writeBatches(simulate(), _modeLabel(Mode.Apply));
    }

    /// @notice `run` without writing any file.
    function simulate() public returns (OwnedTx[] memory) {
        _useFork();
        return _prepare(Mode.Apply);
    }

    /// @notice `run` for a chain a fork cannot execute (Somnia, zkSync Era): each call is checked with
    ///         eth_call from its owner instead. Run without --rpc-url.
    function runRemote(uint256 _chainid) public {
        _useRemote(_chainid);
        _writeBatches(_prepare(Mode.Apply), _modeLabel(Mode.Apply));
    }

    /// @notice Emergency: batches that stop every limit of the --rpc-url chain from being enforced. The
    ///         configs and usage stay; `run` turns enforcement back on.
    function disable() public {
        _useFork();
        _writeBatches(_prepare(Mode.Disable), _modeLabel(Mode.Disable));
    }

    /// @notice `disable` for a chain a fork cannot execute. Run without --rpc-url.
    function disableRemote(uint256 _chainid) public {
        _useRemote(_chainid);
        _writeBatches(_prepare(Mode.Disable), _modeLabel(Mode.Disable));
    }

    /// @notice Print the limits, usage and registration of every lane of the --rpc-url chain, marking
    ///         each difference from the table with DRIFT. Returns the number of differences.
    function check() public returns (uint256 drift) {
        _useFork();
        return _check();
    }

    /// @notice `check` over eth_call, without --rpc-url.
    function checkRemote(uint256 _chainid) public returns (uint256 drift) {
        _useRemote(_chainid);
        return _check();
    }

    /// @notice `checkRemote` for every active EVM chain. A chain whose check reverts, for example because its
    ///         RPC does not answer or fails partway, is reported with the reason and skipped. Returns the
    ///         number of chains that differ or were skipped.
    function checkAll() public returns (uint256 failing) {
        string memory differ;
        string memory unread;
        // Each chain is checked in a call of its own, so that a revert anywhere in its check ends only that chain.
        CallBack callBack = new CallBack();
        for (uint256 i; i < proxyConfigs.length; ++i) {
            uint256 chainid = proxyConfigs[i].chainid;
            if (!_isActive(chainid)) continue;
            (bool ok, bytes memory ret) = callBack.callSender(abi.encodeWithSignature("checkRemote(uint256)", chainid));
            if (!ok) {
                console.log(string.concat("== chain ", chainid.toString(), ": not read: ", _reason(ret)));
                unread = string.concat(unread, " ", chainid.toString());
                ++failing;
            } else if (abi.decode(ret, (uint256)) != 0) {
                differ = string.concat(differ, " ", chainid.toString());
                ++failing;
            }
        }
        console.log("Solana keeps its own limits in its OFT program: check them with lz:oft:solana:rate-limits:squads --dry-run.");
        if (failing == 0) console.log("Every chain matches the table.");
        if (bytes(differ).length != 0) console.log(string.concat("DRIFT on chains:", differ));
        if (bytes(unread).length != 0) console.log(string.concat("Not read:", unread));
    }

    /// @notice Split a Safe batch into consecutive parts of at most `_maxBytes` of MultiSendCallOnly
    ///         calldata each, keeping the call order. 0 keeps one part.
    function splitBatch(SerializedTx[] memory _txs, uint256 _maxBytes)
        public
        pure
        returns (SerializedTx[][] memory parts)
    {
        uint256[] memory firsts = new uint256[](_txs.length);
        uint256 count;
        uint256 packed;
        for (uint256 i; i < _txs.length; ++i) {
            uint256 size = 85 + _txs[i].data.length;
            if (_maxBytes != 0) require(_padded(size) <= _maxBytes, "RateLimits: one call exceeds the batch size limit");
            if (i == 0 || (_maxBytes != 0 && _padded(packed + size) > _maxBytes)) {
                firsts[count++] = i;
                packed = 0;
            }
            packed += size;
        }
        parts = new SerializedTx[][](count);
        for (uint256 p; p < count; ++p) {
            uint256 end = p + 1 == count ? _txs.length : firsts[p + 1];
            parts[p] = new SerializedTx[](end - firsts[p]);
            for (uint256 i = firsts[p]; i < end; ++i) {
                parts[p][i - firsts[p]] = _txs[i];
            }
        }
    }

    /// @notice Bytes of MultiSendCallOnly `multiSend(bytes)` calldata for `_txs`: selector, offset and
    ///         length words, then per call 85 bytes plus its data, padded to 32 bytes.
    function multiSendBytes(SerializedTx[] memory _txs) public pure returns (uint256) {
        uint256 packed;
        for (uint256 i; i < _txs.length; ++i) {
            packed += 85 + _txs[i].data.length;
        }
        return _padded(packed);
    }

    // ── Chain selection and reads ─────────────────────────────────────────────────────────────

    function _useFork() internal {
        require(block.chainid != 31337, "RateLimits: pass --rpc-url, or use a *Remote entry point");
        require(block.chainid != ZKSYNC_CHAIN_ID, "RateLimits: a fork cannot run zkSync Era bytecode; use runRemote(324)");
        chainConfig = _activeConfig(block.chainid);
        remoteRpc = "";
        useMulticall = false;
    }

    function _useRemote(uint256 _chainid) internal {
        require(
            _tryUseRemote(_chainid),
            string.concat("RateLimits: RPC does not answer as chain ", _chainid.toString(), "; set RPC_URL_", _chainid.toString())
        );
    }

    /// @dev False if the RPC does not answer as that chain.
    function _tryUseRemote(uint256 _chainid) internal virtual returns (bool) {
        chainConfig = _activeConfig(_chainid);
        remoteRpc = _remoteUrl(_chainid);
        try IVmRpcUrl(address(vm)).rpc(remoteRpc, "eth_chainId", "[]") returns (bytes memory id) {
            if (id.length == 0 || id.length > 32 || uint256(bytes32(id)) >> (256 - 8 * id.length) != _chainid) return false;
        } catch {
            return false;
        }
        useMulticall = _hasCode(MULTICALL3);
        return true;
    }

    /// @dev RPC_URL_<chainid> overrides the RPC in L0Config.json.
    function _remoteUrl(uint256 _chainid) internal view virtual returns (string memory) {
        return vm.envOr(string.concat("RPC_URL_", _chainid.toString()), _activeConfig(_chainid).RPC);
    }

    function _isActive(uint256 _chainid) internal pure returns (bool) {
        return !isDeprecatedChain(_chainid) && _chainid != BLAST_CHAIN_ID;
    }

    function _activeConfig(uint256 _chainid) internal view returns (L0Config memory) {
        require(_isActive(_chainid), "RateLimits: chain is not in the active mesh");
        for (uint256 i; i < proxyConfigs.length; ++i) {
            if (proxyConfigs[i].chainid == _chainid) return proxyConfigs[i];
        }
        revert(string.concat("RateLimits: chain ", _chainid.toString(), " is not in L0Config.json"));
    }

    function _rpc(string memory _method, string memory _params) internal returns (bytes memory) {
        if (bytes(remoteRpc).length == 0) return vm.rpc(_method, _params);
        return IVmRpcUrl(address(vm)).rpc(remoteRpc, _method, _params);
    }

    function _hasCode(address _account) internal returns (bool) {
        return _rpc("eth_getCode", string.concat('["', vm.toString(_account), '","latest"]')).length != 0;
    }

    function _callParams(address _from, address _to, bytes memory _data) internal pure returns (string memory) {
        string memory from = _from == address(0) ? "" : string.concat('"from":"', vm.toString(_from), '",');
        return string.concat("[{", from, '"to":"', vm.toString(_to), '","data":"', vm.toString(_data), '"},"latest"]');
    }

    function _tryCall(address _to, bytes memory _data) internal returns (bool, bytes memory) {
        string memory params = _callParams(address(0), _to, _data);
        if (bytes(remoteRpc).length == 0) {
            try vm.rpc("eth_call", params) returns (bytes memory ret) {
                return (true, ret);
            } catch {
                return (false, "");
            }
        }
        try IVmRpcUrl(address(vm)).rpc(remoteRpc, "eth_call", params) returns (bytes memory ret) {
            return (true, ret);
        } catch {
            return (false, "");
        }
    }

    /// @dev A failed read is empty. On a fork, reads see the state the batch is simulated on; a call the
    ///      local EVM cannot run (a precompile token, opcodes newer than its spec) goes to the node. A
    ///      remote run batches its reads through Multicall3 where the chain has it.
    function _readAll(address[] memory _to, bytes[] memory _data) internal returns (bytes[] memory ret) {
        ret = new bytes[](_to.length);
        if (bytes(remoteRpc).length == 0) {
            for (uint256 i; i < _to.length; ++i) {
                (bool ok, bytes memory local) = _to[i].staticcall(_data[i]);
                if (ok && local.length != 0) ret[i] = local;
                else (, ret[i]) = _tryCall(_to[i], _data[i]);
            }
            return ret;
        }
        if (useMulticall && _to.length > 1) {
            IMulticall3.Call3[] memory calls = new IMulticall3.Call3[](_to.length);
            for (uint256 i; i < _to.length; ++i) {
                calls[i] = IMulticall3.Call3({ target: _to[i], allowFailure: true, callData: _data[i] });
            }
            (bool ok, bytes memory raw) = _tryCall(MULTICALL3, abi.encodeCall(IMulticall3.aggregate3, (calls)));
            if (ok) {
                IMulticall3.Result[] memory results = abi.decode(raw, (IMulticall3.Result[]));
                for (uint256 i; i < _to.length; ++i) {
                    if (results[i].success) ret[i] = results[i].returnData;
                }
                return ret;
            }
            useMulticall = false;
        }
        for (uint256 i; i < _to.length; ++i) {
            (, ret[i]) = _tryCall(_to[i], _data[i]);
        }
    }

    function _need(bytes memory _ret, Oft memory _o, string memory _what) internal pure returns (bytes memory) {
        if (_ret.length == 0) revert(string.concat("RateLimits: ", _oftName(_o), ": cannot read ", _what));
        return _ret;
    }

    /// @dev The message of a revert: the string of an Error(string) or a CheatcodeError(string), else the raw
    ///      data in hex.
    function _reason(bytes memory _raw) internal pure returns (string memory reason) {
        bytes4 selector = bytes4(_raw);
        if (_raw.length >= 68 && (selector == ERROR_SELECTOR || selector == CHEATCODE_ERROR_SELECTOR)) {
            bytes memory body = new bytes(_raw.length - 4);
            for (uint256 i; i < body.length; ++i) {
                body[i] = _raw[i + 4];
            }
            reason = abi.decode(body, (string));
        } else {
            reason = vm.toString(_raw);
        }
    }

    // ── State and desired configs ─────────────────────────────────────────────────────────────

    function _load() internal returns (Oft[] memory ofts) {
        address[] memory deployed = _getChainPeers(chainConfig.chainid);
        Token[] memory tokens = _selectedTokens();
        uint256 n;
        for (uint256 i; i < tokens.length; ++i) {
            if (deployed[uint256(tokens[i])] != address(0)) ++n;
        }
        ofts = new Oft[](n);
        n = 0;
        for (uint256 i; i < tokens.length; ++i) {
            if (deployed[uint256(tokens[i])] == address(0)) continue;
            ofts[n].token = tokens[i];
            ofts[n++].oft = deployed[uint256(tokens[i])];
        }
        _readOfts(ofts);
        _readOwnersAndTokens(ofts);
        _readLanes(ofts);
        for (uint256 i; i < ofts.length; ++i) {
            _setWants(ofts[i]);
        }
    }

    function _readOfts(Oft[] memory _ofts) internal {
        address[] memory to = new address[](_ofts.length * OFT_READS);
        bytes[] memory data = new bytes[](_ofts.length * OFT_READS);
        for (uint256 i; i < _ofts.length; ++i) {
            uint256 k = i * OFT_READS;
            for (uint256 j; j < OFT_READS; ++j) {
                to[k + j] = _ofts[i].oft;
            }
            data[k] = abi.encodeCall(IRateLimitedOFTView.owner, ());
            data[k + 1] = abi.encodeCall(IRateLimitedOFT.rateLimitGlobalConfig, ());
            data[k + 2] = abi.encodeCall(IRateLimitedOFT.defaultRateLimitConfig, ());
            data[k + 3] = abi.encodeCall(IRateLimitedOFTView.sharedDecimals, ());
            data[k + 4] = abi.encodeCall(IRateLimitedOFTView.decimalConversionRate, ());
            data[k + 5] = abi.encodeCall(IRateLimitedOFTView.token, ());
        }
        bytes[] memory ret = _readAll(to, data);
        for (uint256 i; i < _ofts.length; ++i) {
            Oft memory o = _ofts[i];
            uint256 k = i * OFT_READS;
            if (ret[k + 1].length == 0) {
                revert(
                    string.concat(
                        "RateLimits: ", _oftName(o), ": cannot read rateLimitGlobalConfig() (the OFT needs v1.2.0, or the RPC failed)"
                    )
                );
            }
            o.owner = abi.decode(_need(ret[k], o, "owner()"), (address));
            o.disabled = abi.decode(ret[k + 1], (IRateLimitedOFT.RateLimitGlobalConfig)).isGloballyDisabled;
            o.defaultConfig = abi.decode(_need(ret[k + 2], o, "defaultRateLimitConfig()"), (IRateLimitedOFT.RateLimitConfig));
            o.decimals = abi.decode(_need(ret[k + 3], o, "sharedDecimals()"), (uint8))
                + _log10(abi.decode(_need(ret[k + 4], o, "decimalConversionRate()"), (uint256)));
            o.underlying = abi.decode(_need(ret[k + 5], o, "token()"), (address));
        }
    }

    /// @dev Limits are in local decimals, which the OFT derives as shared decimals plus its conversion
    ///      rate; its token must agree. The owner must be a Safe for the batches to be usable.
    function _readOwnersAndTokens(Oft[] memory _ofts) internal {
        address[] memory to = new address[](_ofts.length * 2);
        bytes[] memory data = new bytes[](_ofts.length * 2);
        for (uint256 i; i < _ofts.length; ++i) {
            to[2 * i] = _ofts[i].underlying;
            data[2 * i] = abi.encodeCall(IDecimals.decimals, ());
            to[2 * i + 1] = _ofts[i].owner;
            data[2 * i + 1] = abi.encodeCall(ISafe.getThreshold, ());
        }
        bytes[] memory ret = _readAll(to, data);
        for (uint256 i; i < _ofts.length; ++i) {
            Oft memory o = _ofts[i];
            uint8 tokenDecimals = abi.decode(_need(ret[2 * i], o, "token().decimals()"), (uint8));
            if (tokenDecimals != o.decimals) revert(string.concat("RateLimits: ", _oftName(o), ": decimals disagree with its token"));
            o.threshold = abi.decode(_need(ret[2 * i + 1], o, "owner().getThreshold() (the owner must be a Safe)"), (uint256));
        }
    }

    function _readLanes(Oft[] memory _ofts) internal {
        (uint32[] memory eids, uint256[] memory chainids) = _candidateEids();
        uint256 m = eids.length;
        address[] memory to = new address[](_ofts.length * m);
        bytes[] memory data = new bytes[](_ofts.length * m);
        for (uint256 i; i < _ofts.length; ++i) {
            for (uint256 j; j < m; ++j) {
                to[i * m + j] = _ofts[i].oft;
                data[i * m + j] = abi.encodeCall(IRateLimitedOFT.peers, (eids[j]));
            }
        }
        bytes[] memory peers = _readAll(to, data);
        uint256 total;
        for (uint256 i; i < _ofts.length; ++i) {
            total += _setLanes(_ofts[i], eids, chainids, peers, i * m);
        }
        _readLaneStates(_ofts, total);
    }

    function _setLanes(
        Oft memory _o,
        uint32[] memory _eids,
        uint256[] memory _chainids,
        bytes[] memory _peers,
        uint256 _offset
    ) internal pure returns (uint256 count) {
        for (uint256 j; j < _eids.length; ++j) {
            if (_isPeered(_peers[_offset + j], _o)) ++count;
        }
        _o.lanes = new Lane[](count);
        uint256 w;
        for (uint256 j; j < _eids.length; ++j) {
            if (!_isPeered(_peers[_offset + j], _o)) continue;
            _o.lanes[w].eid = _eids[j];
            _o.lanes[w++].chainid = _chainids[j];
        }
    }

    function _isPeered(bytes memory _ret, Oft memory _o) internal pure returns (bool) {
        if (_ret.length != 32) revert(string.concat("RateLimits: ", _oftName(_o), ": cannot read peers()"));
        return abi.decode(_ret, (bytes32)) != bytes32(0);
    }

    function _readLaneStates(Oft[] memory _ofts, uint256 _total) internal {
        address[] memory to = new address[](_total * LANE_READS);
        bytes[] memory data = new bytes[](_total * LANE_READS);
        uint256 w;
        for (uint256 i; i < _ofts.length; ++i) {
            for (uint256 l; l < _ofts[i].lanes.length; ++l) {
                uint32 eid = _ofts[i].lanes[l].eid;
                (to[w], to[w + 1], to[w + 2]) = (_ofts[i].oft, _ofts[i].oft, _ofts[i].oft);
                data[w] = abi.encodeCall(IRateLimitedOFT.storedRateLimitConfig, (eid));
                data[w + 1] = abi.encodeCall(IRateLimitedOFT.storedRateLimitState, (eid));
                data[w + 2] = abi.encodeCall(IRateLimitedOFTView.rateLimitState, (eid));
                w += LANE_READS;
            }
        }
        bytes[] memory ret = _readAll(to, data);
        w = 0;
        for (uint256 i; i < _ofts.length; ++i) {
            for (uint256 l; l < _ofts[i].lanes.length; ++l) {
                Lane memory lane = _ofts[i].lanes[l];
                lane.stored = abi.decode(_need(ret[w], _ofts[i], "storedRateLimitConfig()"), (IRateLimitedOFT.RateLimitConfig));
                lane.registered = abi.decode(
                    _need(ret[w + 1], _ofts[i], "storedRateLimitState()"), (IRateLimitedOFT.RateLimitState)
                ).lastUpdated != 0;
                lane.usage = abi.decode(_need(ret[w + 2], _ofts[i], "rateLimitState()"), (IRateLimitedOFT.RateLimitState));
                w += LANE_READS;
            }
        }
    }

    /// @dev Every eid in L0Config.json other than this chain's. The contract cannot list its peers.
    function _candidateEids() internal view returns (uint32[] memory eids, uint256[] memory chainids) {
        uint256 max = proxyConfigs.length + legacyConfigs.length + nonEvmConfigs.length;
        eids = new uint32[](max);
        chainids = new uint256[](max);
        uint256 n = _addCandidates(proxyConfigs, eids, chainids, 0);
        n = _addCandidates(legacyConfigs, eids, chainids, n);
        n = _addCandidates(nonEvmConfigs, eids, chainids, n);
        assembly {
            mstore(eids, n)
            mstore(chainids, n)
        }
    }

    function _addCandidates(
        L0Config[] storage _configs,
        uint32[] memory _eids,
        uint256[] memory _chainids,
        uint256 _n
    ) internal view returns (uint256) {
        for (uint256 i; i < _configs.length; ++i) {
            if (_configs[i].chainid == chainConfig.chainid) continue;
            uint32 eid = uint32(_configs[i].eid);
            bool seen;
            for (uint256 j; j < _n; ++j) {
                if (_eids[j] == eid) seen = true;
            }
            if (seen) continue;
            _eids[_n] = eid;
            _chainids[_n++] = _configs[i].chainid;
        }
        return _n;
    }

    /// @dev A spoke's default is its lane. Fraxtal's default is the floor, plus a per-eid config for
    ///      each lane the table sets above it.
    function _setWants(Oft memory _o) internal view {
        bool hub = chainConfig.chainid == FRAXTAL_CHAIN_ID;
        uint256 floor =
            hub ? RateLimitTable.floorLimit(_o.token) : RateLimitTable.laneLimit(_o.token, chainConfig.chainid);
        _o.wantDefault = _limits(floor, _o.decimals, false);
        if (!hub) return;
        for (uint256 l; l < _o.lanes.length; ++l) {
            uint256 own = RateLimitTable.laneLimit(_o.token, _o.lanes[l].chainid);
            if (own != floor) _o.lanes[l].want = _limits(own, _o.decimals, true);
        }
    }

    function _limits(uint256 _whole, uint8 _decimals, bool _override)
        internal
        view
        returns (IRateLimitedOFT.RateLimitConfig memory config)
    {
        uint256 outbound = _whole * 10 ** _decimals;
        uint256 inbound = outbound * (10_000 + RateLimitTable.INBOUND_HEADROOM_BPS) / 10_000;
        require(inbound <= type(uint112).max, "RateLimits: limit does not fit in uint112");
        require(outbound >= RateLimitTable.WINDOW, "RateLimits: limit refills under one base unit per second");
        config.overrideDefaultConfig = _override;
        config.outboundEnabled = true;
        config.outboundWindow = RateLimitTable.WINDOW;
        config.outboundLimit = uint112(outbound);
        if (_outboundOnly()) return config;
        config.inboundEnabled = true;
        config.inboundWindow = RateLimitTable.WINDOW;
        config.inboundLimit = uint112(inbound);
    }

    /// @dev RATE_LIMITS_OUTBOUND_ONLY=true leaves every inbound direction off (see the README's rollout).
    function _outboundOnly() internal view virtual returns (bool) {
        return vm.envOr("RATE_LIMITS_OUTBOUND_ONLY", false);
    }

    /// @dev RATE_LIMITS_TOKENS=frxUSD,sfrxUSD limits a run to those tokens; unset means all active ones.
    function _selectedTokens() internal view returns (Token[] memory tokens) {
        string[] memory symbols = vm.envOr("RATE_LIMITS_TOKENS", ",", new string[](0));
        for (uint256 i; i < symbols.length; ++i) {
            bool known;
            for (uint256 j; j < activeTokens.length; ++j) {
                if (_sameString(symbols[i], _symbol(activeTokens[j]))) known = true;
            }
            require(known, string.concat("RateLimits: RATE_LIMITS_TOKENS has an unknown token: ", symbols[i]));
        }
        tokens = new Token[](activeTokens.length);
        uint256 n;
        for (uint256 j; j < activeTokens.length; ++j) {
            bool listed = symbols.length == 0;
            for (uint256 i; i < symbols.length; ++i) {
                if (_sameString(symbols[i], _symbol(activeTokens[j]))) listed = true;
            }
            if (listed) tokens[n++] = activeTokens[j];
        }
        assembly {
            mstore(tokens, n)
        }
    }

    // ── Plan, simulation and batches ──────────────────────────────────────────────────────────

    function _prepare(Mode _mode) internal returns (OwnedTx[] memory) {
        delete planned;
        _printHeader(_modeLabel(_mode));
        Oft[] memory ofts = _load();
        for (uint256 i; i < ofts.length; ++i) {
            _printPlan(ofts[i], _mode);
            _plan(ofts[i], _mode);
        }
        if (planned.length == 0) {
            console.log("Nothing to change.");
            return planned;
        }
        address[] memory owners = _owners();
        for (uint256 i; i < owners.length; ++i) {
            _simulate(owners[i], _txsOf(owners[i]));
        }
        if (bytes(remoteRpc).length == 0) {
            _verify(ofts, _mode);
            console.log("Executed on the fork as the owner Safe(s); the result matches.");
        } else {
            console.log("Each call passes eth_call from its owner Safe. Run checkRemote after execution.");
        }
        return planned;
    }

    /// @dev Per OFT: register lanes first, so no armed lane pays the first-write gas in lzReceive; then
    ///      per-eid configs, so a lane above the floor is never briefly held to it; then the default;
    ///      the global switch last. Any prefix of that order is safe, so a batch may be split anywhere.
    function _plan(Oft memory _o, Mode _mode) internal {
        if (_mode == Mode.Disable) {
            if (!_o.disabled) _push(_o, "setRateLimitGlobalConfig(disabled)", _globalSwitch(true));
            return;
        }
        uint32[] memory unregistered = new uint32[](_o.lanes.length);
        IRateLimitedOFT.SetRateLimitConfigParam[] memory params =
            new IRateLimitedOFT.SetRateLimitConfigParam[](_o.lanes.length);
        uint256 u;
        uint256 p;
        for (uint256 l; l < _o.lanes.length; ++l) {
            Lane memory lane = _o.lanes[l];
            if (!lane.registered) unregistered[u++] = lane.eid;
            if (!_equal(lane.stored, lane.want)) {
                params[p++] = IRateLimitedOFT.SetRateLimitConfigParam({ eid: lane.eid, config: lane.want });
            }
        }
        assembly {
            mstore(unregistered, u)
            mstore(params, p)
        }
        if (u != 0) _push(_o, "checkpointRateLimits", abi.encodeCall(IRateLimitedOFT.checkpointRateLimits, (unregistered)));
        if (p != 0) _push(_o, "setRateLimitConfigs", abi.encodeCall(IRateLimitedOFT.setRateLimitConfigs, (params)));
        if (!_equal(_o.defaultConfig, _o.wantDefault)) {
            _push(_o, "setDefaultRateLimitConfig", abi.encodeCall(IRateLimitedOFT.setDefaultRateLimitConfig, (_o.wantDefault)));
        }
        if (_o.disabled) _push(_o, "setRateLimitGlobalConfig(enabled)", _globalSwitch(false));
    }

    function _globalSwitch(bool _disabled) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IRateLimitedOFT.setRateLimitGlobalConfig, (IRateLimitedOFT.RateLimitGlobalConfig({ isGloballyDisabled: _disabled }))
        );
    }

    function _push(Oft memory _o, string memory _what, bytes memory _data) internal {
        planned.push(
            OwnedTx({
                owner: _o.owner,
                stx: SerializedTx({ name: string.concat(_symbol(_o.token), " ", _what), to: _o.oft, value: 0, data: _data })
            })
        );
    }

    function _owners() internal view returns (address[] memory owners) {
        owners = new address[](planned.length);
        uint256 n;
        for (uint256 i; i < planned.length; ++i) {
            bool seen;
            for (uint256 j; j < n; ++j) {
                if (owners[j] == planned[i].owner) seen = true;
            }
            if (!seen) owners[n++] = planned[i].owner;
        }
        assembly {
            mstore(owners, n)
        }
    }

    function _txsOf(address _owner) internal view returns (SerializedTx[] memory txs) {
        uint256 n;
        for (uint256 i; i < planned.length; ++i) {
            if (planned[i].owner == _owner) ++n;
        }
        txs = new SerializedTx[](n);
        n = 0;
        for (uint256 i; i < planned.length; ++i) {
            if (planned[i].owner == _owner) txs[n++] = planned[i].stx;
        }
    }

    function _simulate(address _owner, SerializedTx[] memory _txs) internal {
        if (bytes(remoteRpc).length != 0) {
            for (uint256 i; i < _txs.length; ++i) {
                try IVmRpcUrl(address(vm)).rpc(remoteRpc, "eth_call", _callParams(_owner, _txs[i].to, _txs[i].data)) { }
                catch (bytes memory reason) {
                    revert(string.concat("RateLimits: ", _txs[i].name, " fails from the owner: ", _reason(reason)));
                }
            }
            return;
        }
        // A zero-balance caller can make the fork's CALL fail without a reason.
        vm.deal(_owner, 1 ether);
        vm.startPrank(_owner);
        for (uint256 i; i < _txs.length; ++i) {
            (bool ok, bytes memory ret) = _txs[i].to.call(_txs[i].data);
            if (!ok) {
                console.log(string.concat("RateLimits: ", _txs[i].name, " reverts from the owner"));
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        vm.stopPrank();
    }

    function _verify(Oft[] memory _ofts, Mode _mode) internal view {
        for (uint256 i; i < _ofts.length; ++i) {
            Oft memory o = _ofts[i];
            IRateLimitedOFT oft = IRateLimitedOFT(o.oft);
            if (oft.rateLimitGlobalConfig().isGloballyDisabled != (_mode == Mode.Disable)) _mismatch(o, "global switch");
            if (_mode == Mode.Disable) continue;
            if (!_equal(oft.defaultRateLimitConfig(), o.wantDefault)) _mismatch(o, "default config");
            for (uint256 l; l < o.lanes.length; ++l) {
                Lane memory lane = o.lanes[l];
                IRateLimitedOFT.RateLimitConfig memory effective = lane.want.overrideDefaultConfig ? lane.want : o.wantDefault;
                if (!_equal(oft.storedRateLimitConfig(lane.eid), lane.want)) _mismatch(o, _laneName(lane));
                if (!_equal(IRateLimitedOFTView(o.oft).rateLimitConfig(lane.eid), effective)) _mismatch(o, _laneName(lane));
                if (oft.storedRateLimitState(lane.eid).lastUpdated == 0) _mismatch(o, string.concat(_laneName(lane), " registration"));
            }
        }
    }

    function _mismatch(Oft memory _o, string memory _what) internal pure {
        revert(string.concat("RateLimits: after the simulated batch, ", _oftName(_o), " ", _what, " differs from the table"));
    }

    function _writeBatches(OwnedTx[] memory _txs, string memory _label) internal {
        if (_txs.length == 0) return;
        string memory dir = string.concat(vm.projectRoot(), "/scripts/ops/RateLimits/txs");
        string memory stem = string.concat("RateLimits-", chainConfig.chainid.toString(), "-", _label, "-");
        vm.createDir(dir, true);
        _removeFiles(dir, stem);
        if (bytes(remoteRpc).length != 0) {
            // The batch file records block.chainid and the time; a remote run executes on a local chain.
            vm.chainId(chainConfig.chainid);
            vm.warp(vm.unixTime() / 1000);
        }
        // A Ledger fails to sign Safe batches of about 8 KB; this stays well under that.
        uint256 maxBytes = vm.envOr("RATE_LIMITS_MAX_BATCH_BYTES", uint256(4000));
        address[] memory owners = _owners();
        bool split;
        for (uint256 i; i < owners.length; ++i) {
            SerializedTx[][] memory parts = splitBatch(_txsOf(owners[i]), maxBytes);
            split = split || parts.length > 1;
            for (uint256 p; p < parts.length; ++p) {
                _writePart(dir, stem, owners[i], parts, p);
            }
        }
        if (split) console.log("Propose each Safe's parts at consecutive nonces, in part order.");
    }

    function _writePart(
        string memory _dir,
        string memory _stem,
        address _owner,
        SerializedTx[][] memory _parts,
        uint256 _p
    ) internal {
        string memory part = _parts.length == 1
            ? ""
            : string.concat(", part ", (_p + 1).toString(), " of ", _parts.length.toString());
        string memory path = string.concat(
            _dir,
            "/",
            _stem,
            vm.toString(_owner),
            _parts.length == 1 ? "" : string.concat("-part", (_p + 1).toString(), "of", _parts.length.toString()),
            ".json"
        );
        new SafeTxUtil().writeTxs(
            _parts[_p], path, string.concat("OFT rate limits, chain ", chainConfig.chainid.toString(), part)
        );
        console.log(
            string.concat(
                "Safe ",
                vm.toString(_owner),
                part,
                ": ",
                _parts[_p].length.toString(),
                " call(s), ",
                multiSendBytes(_parts[_p]).toString(),
                " bytes -> ",
                path
            )
        );
    }

    /// @dev A re-run must not leave parts of an older split next to the new files.
    function _removeFiles(string memory _dir, string memory _stem) internal {
        VmSafe.DirEntry[] memory entries = vm.readDir(_dir);
        bytes memory prefix = bytes(string.concat(_dir, "/", _stem));
        for (uint256 i; i < entries.length; ++i) {
            bytes memory path = bytes(entries[i].path);
            if (entries[i].isDir || path.length < prefix.length) continue;
            bool matches = true;
            for (uint256 b; b < prefix.length && matches; ++b) {
                matches = path[b] == prefix[b];
            }
            if (matches) vm.removeFile(entries[i].path);
        }
    }

    // ── Output ────────────────────────────────────────────────────────────────────────────────

    function _check() internal virtual returns (uint256 drift) {
        _printHeader(_outboundOnly() ? "check, outbound only" : "check");
        Oft[] memory ofts = _load();
        for (uint256 i; i < ofts.length; ++i) {
            drift += _checkOft(ofts[i]);
        }
        console.log(drift == 0 ? "Matches the table." : string.concat("DRIFT: ", drift.toString(), " difference(s) from the table."));
    }

    function _checkOft(Oft memory _o) internal view returns (uint256 drift) {
        _printOftHeader(_o);
        if (_o.disabled) {
            console.log("  DRIFT: globally disabled, no limit is enforced");
            ++drift;
        }
        if (_equal(_o.defaultConfig, _o.wantDefault)) {
            console.log(string.concat("  default: ", _describe(_o.defaultConfig, _o.decimals)));
        } else {
            console.log(
                string.concat(
                    "  DRIFT default: ", _describe(_o.defaultConfig, _o.decimals), ", want ", _describe(_o.wantDefault, _o.decimals)
                )
            );
            ++drift;
        }
        for (uint256 l; l < _o.lanes.length; ++l) {
            drift += _checkLane(_o, _o.lanes[l]);
        }
    }

    function _checkLane(Oft memory _o, Lane memory _lane) internal view returns (uint256 drift) {
        string memory line = string.concat(
            "  ",
            _laneName(_lane),
            ": ",
            _describeLane(_lane.stored, _o.decimals),
            ", used ",
            _fmt(_lane.usage.outboundUsage, _o.decimals),
            " out, ",
            _fmt(_lane.usage.inboundUsage, _o.decimals),
            " in"
        );
        if (!_equal(_lane.stored, _lane.want)) {
            line = string.concat(line, "; DRIFT, want ", _describeLane(_lane.want, _o.decimals));
            ++drift;
        }
        if (!_lane.registered) {
            line = string.concat(line, "; DRIFT, not registered");
            ++drift;
        }
        console.log(line);
    }

    function _printPlan(Oft memory _o, Mode _mode) internal view {
        _printOftHeader(_o);
        if (_mode == Mode.Disable) {
            console.log(_o.disabled ? "  already disabled" : "  global switch: enforced -> disabled");
            return;
        }
        string memory change = _equal(_o.defaultConfig, _o.wantDefault)
            ? " (unchanged)"
            : string.concat(" -> ", _describe(_o.wantDefault, _o.decimals));
        console.log(string.concat("  default: ", _describe(_o.defaultConfig, _o.decimals), change));
        string memory unregistered;
        for (uint256 l; l < _o.lanes.length; ++l) {
            Lane memory lane = _o.lanes[l];
            if (!lane.registered) unregistered = string.concat(unregistered, " ", uint256(lane.eid).toString());
            if (!_equal(lane.stored, lane.want)) {
                console.log(
                    string.concat(
                        "  ",
                        _laneName(lane),
                        ": ",
                        _describeLane(lane.stored, _o.decimals),
                        " -> ",
                        _describeLane(lane.want, _o.decimals)
                    )
                );
            }
            if (chainConfig.chainid != FRAXTAL_CHAIN_ID && lane.eid != FRAXTAL_EID) {
                console.log(string.concat("  note: also peered with ", _laneName(lane), "; the default covers it"));
            }
            _warnIfExhausted(_o, lane);
        }
        if (bytes(unregistered).length != 0) console.log(string.concat("  register eids:", unregistered));
        if (_o.disabled) console.log("  global switch: disabled -> enforced");
    }

    /// @dev A config change keeps the usage and caps it at the new limit, so a limit lowered below the
    ///      current usage leaves the lane empty until it refills.
    function _warnIfExhausted(Oft memory _o, Lane memory _lane) internal view {
        IRateLimitedOFT.RateLimitConfig memory next = _lane.want.overrideDefaultConfig ? _lane.want : _o.wantDefault;
        if (next.outboundEnabled && _lane.usage.outboundUsage > next.outboundLimit) {
            console.log(string.concat("  WARNING ", _laneName(_lane), ": outbound usage is above the new limit; the lane stays empty until it refills"));
        }
        if (next.inboundEnabled && _lane.usage.inboundUsage > next.inboundLimit) {
            console.log(string.concat("  WARNING ", _laneName(_lane), ": inbound usage is above the new limit; the lane stays empty until it refills"));
        }
    }

    function _printHeader(string memory _what) internal view {
        console.log(
            string.concat(
                "== chain ",
                chainConfig.chainid.toString(),
                " (eid ",
                chainConfig.eid.toString(),
                "): ",
                _what,
                bytes(remoteRpc).length == 0 ? ", on the fork" : ", over eth_call"
            )
        );
    }

    function _printOftHeader(Oft memory _o) internal view {
        console.log(
            string.concat(
                _oftName(_o),
                ", owner ",
                vm.toString(_o.owner),
                " (Safe, threshold ",
                _o.threshold.toString(),
                "), ",
                uint256(_o.decimals).toString(),
                " decimals"
            )
        );
    }

    function _modeLabel(Mode _mode) internal view returns (string memory) {
        if (_mode == Mode.Disable) return "disable";
        return _outboundOnly() ? "outbound" : "apply";
    }

    function _describe(IRateLimitedOFT.RateLimitConfig memory _c, uint8 _decimals) internal pure returns (string memory) {
        if (!_c.outboundEnabled && !_c.inboundEnabled) return _isEmpty(_c) ? "off" : "off, with leftover values";
        return string.concat(
            "out ",
            _direction(_c.outboundEnabled, _c.outboundLimit, _c.outboundWindow, _decimals),
            ", in ",
            _direction(_c.inboundEnabled, _c.inboundLimit, _c.inboundWindow, _decimals)
        );
    }

    function _describeLane(IRateLimitedOFT.RateLimitConfig memory _c, uint8 _decimals) internal pure returns (string memory) {
        if (_c.overrideDefaultConfig) return string.concat("own config ", _describe(_c, _decimals));
        return _isEmpty(_c) ? "default" : "default, with leftover values";
    }

    function _direction(bool _enabled, uint112 _limit, uint32 _window, uint8 _decimals) internal pure returns (string memory) {
        if (!_enabled) return "off";
        string memory window = _window % 1 hours == 0
            ? string.concat(uint256(_window / 1 hours).toString(), "h")
            : string.concat(uint256(_window).toString(), "s");
        return string.concat(_fmt(_limit, _decimals), " per ", window);
    }

    /// @dev Whole tokens, rounded down, with thousands separators.
    function _fmt(uint256 _amount, uint8 _decimals) internal pure returns (string memory) {
        bytes memory digits = bytes((_amount / 10 ** _decimals).toString());
        bytes memory out = new bytes(digits.length + (digits.length - 1) / 3);
        uint256 j = out.length;
        for (uint256 i = digits.length; i > 0; --i) {
            uint256 fromRight = digits.length - i;
            if (fromRight != 0 && fromRight % 3 == 0) out[--j] = ",";
            out[--j] = digits[i - 1];
        }
        return string(out);
    }

    function _laneName(Lane memory _lane) internal pure returns (string memory) {
        return string.concat("eid ", uint256(_lane.eid).toString(), " (chain ", _lane.chainid.toString(), ")");
    }

    function _oftName(Oft memory _o) internal pure returns (string memory) {
        return string.concat(_symbol(_o.token), " ", vm.toString(_o.oft));
    }

    function _symbol(Token _token) internal pure returns (string memory symbol) {
        (, symbol) = _tokenMeta(_token);
    }

    function _equal(IRateLimitedOFT.RateLimitConfig memory _a, IRateLimitedOFT.RateLimitConfig memory _b)
        internal
        pure
        returns (bool)
    {
        return keccak256(abi.encode(_a)) == keccak256(abi.encode(_b));
    }

    function _isEmpty(IRateLimitedOFT.RateLimitConfig memory _c) internal pure returns (bool) {
        IRateLimitedOFT.RateLimitConfig memory empty;
        return _equal(_c, empty);
    }

    function _sameString(string memory _a, string memory _b) internal pure returns (bool) {
        return keccak256(bytes(_a)) == keccak256(bytes(_b));
    }

    function _log10(uint256 _x) internal pure returns (uint8 n) {
        while (_x > 1 && _x % 10 == 0) {
            _x /= 10;
            ++n;
        }
        require(_x == 1, "RateLimits: decimal conversion rate is not a power of ten");
    }

    function _padded(uint256 _packed) internal pure returns (uint256) {
        return 68 + ((_packed + 31) / 32) * 32;
    }
}
