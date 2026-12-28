// SPDX-License-Identifier: ISC
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";
import { UlnConfig } from "@fraxfinance/layerzero-v2-upgradeable/messagelib/contracts/uln/UlnBase.sol";
import {
    SetConfigParam,
    IMessageLibManager
} from "@fraxfinance/layerzero-v2-upgradeable/protocol/contracts/interfaces/IMessageLibManager.sol";

import { L0Config } from "scripts/L0Constants.sol";
import {
    LaneDVNs,
    IVmLaneDVNs,
    ILaneEndpoint,
    ILaneUln,
    ILaneOApp,
    ILaneRemoteHop,
    ILaneMultiSend
} from "scripts/ops/fix/FixDVNs/LaneDVNs.s.sol";
import { LaneReads } from "scripts/ops/fix/FixDVNs/LaneReads.sol";

contract LaneDVNsHarness is LaneDVNs {
    function exposedUnmet(UlnConfig memory _receive, UlnConfig memory _send, DvnPair[] memory _pairs)
        external
        pure
        returns (string memory)
    {
        return _unmet(_receive, _send, _pairs);
    }

    function exposedTightens(UlnConfig memory _new, UlnConfig memory _old) external pure returns (bool) {
        return _tightens(_new, _old);
    }

    function exposedDvnPairs(uint256 _sender, uint256 _receiver) external returns (DvnPair[] memory) {
        return _dvnPairs(_sender, _receiver);
    }

    function exposedDesired(uint256 _src, uint256 _dst, bool _send) external returns (UlnConfig memory) {
        L0Config memory src = _config(_src);
        return _desiredUln(src, _config(_dst), _send ? src.sendLib302 : src.receiveLib302);
    }

    function exposedConfig(uint256 _chainId) external view returns (L0Config memory) {
        return _config(_chainId);
    }

    function exposedChainPeers(uint256 _chainId) external view returns (address[] memory) {
        return _getChainPeers(_chainId);
    }

    function exposedBatchJson(uint256 _chainId, uint256 _createdAt, Call[] memory _calls)
        external
        pure
        returns (string memory)
    {
        return _batchJson(_chainId, _createdAt, _calls);
    }

    function exposedSameAsWritten(string memory _path, uint256 _chainId, Call[] memory _calls)
        external
        view
        returns (bool)
    {
        return _sameAsWritten(_path, _chainId, _calls);
    }

    function exposedPack(Call[] memory _calls) external pure returns (bytes memory) {
        return _pack(_calls);
    }

    function exposedCallParams(address _from, address _to, bytes memory _data, bytes memory _override)
        external
        pure
        returns (string memory)
    {
        return _callParams(_from, _to, _data, _override);
    }

    function exposedDecodeLogs(bytes memory _raw, uint256 _chainId) external pure returns (LogEntry[] memory) {
        return _decodeLogs(_raw, _chainId);
    }

    function exposedClassify(uint64 _sent, uint64 _committed, uint64[] memory _nilified, uint64[] memory _unverified)
        external
        pure
        returns (Nonces memory)
    {
        return _classify(_sent, _committed, _nilified, _unverified);
    }

    function exposedScanRange(uint64 _sent, uint64 _committed) external pure returns (uint64, uint64) {
        return _scanRange(_sent, _committed);
    }

    function exposedSplitAt(uint64[] memory _list, uint64 _at)
        external
        pure
        returns (uint64[] memory, uint64[] memory)
    {
        return _splitAt(_list, _at);
    }

    function exposedProgress(uint256 _dstChainId, Nonces memory _n) external pure returns (string memory) {
        return _progress(_dstChainId, _n);
    }

    function exposedWaiting(string memory _token, Nonces memory _n)
        external
        pure
        returns (string memory pending, string memory behind)
    {
        return _waiting(_token, _n);
    }

    /// @dev The warnings the receive step on `_src` adds for these pending and behind routes.
    function exposedReceiveWarnings(uint256 _src, uint256 _dst, string[] memory _pending, string[] memory _behind)
        external
        returns (string[] memory)
    {
        LaneEnd memory e = _laneEnd(Step.Receive, _src, _dst, 0, "somnia-canary");
        _resetEnd(0);
        for (uint256 i; i < _pending.length; ++i) {
            pendingRoutes.push(_pending[i]);
        }
        for (uint256 i; i < _behind.length; ++i) {
            behindRoutes.push(_behind[i]);
        }
        _addEndWarnings(e);
        return endWarnings;
    }

    /// @dev Fills everything planning one end collects, resets it, and returns what is left.
    function exposedResetEnd() external returns (uint256 left) {
        planned[1].push(_setNumDvnsCall(5));
        notes.push("n");
        endWarnings.push("w");
        blockedProblems.push("p");
        blockedTokens.push("t");
        pendingRoutes.push("r");
        behindRoutes.push("b");
        review = "x";
        _resetEnd(1);
        left = planned[1].length + notes.length + endWarnings.length + blockedProblems.length + blockedTokens.length;
        left += pendingRoutes.length + behindRoutes.length + bytes(review).length;
    }

    function exposedScanEnd(uint64 _from, uint64 _upTo) external pure returns (uint64) {
        return _scanEnd(_from, _upTo);
    }

    function exposedAppendNonces(uint64[] memory _a, uint64[] memory _b) external pure returns (uint64[] memory) {
        return _appendNonces(_a, _b);
    }

    function exposedCheckHopLane(uint256 _chainA, uint256 _chainB, uint32 _hopNumDvns) external pure {
        _checkHopLane(_chainA, _chainB, _hopNumDvns);
    }

    function exposedCheckFiltered(
        LogEntry memory _e,
        address _emitter,
        bytes32 _blockHash,
        bytes32 _topic,
        uint256 _chainId
    ) external pure {
        _checkFiltered(_e, _emitter, _blockHash, _topic, _chainId);
    }

    function exposedScan(
        uint256 _chainId,
        address _oapp,
        uint32 _srcEid,
        bytes32 _sender,
        uint64 _upTo,
        uint64 _emptyFrom
    ) external returns (uint64[] memory, uint64[] memory) {
        return _scan(_config(_chainId), _oapp, _srcEid, _sender, _upTo, _emptyFrom);
    }

    function exposedSendSide(uint256 _chainId, address _lib, address _oapp, uint32 _dstEid, bytes32 _receiver)
        external
        returns (SendSide memory)
    {
        return _sendSide(_config(_chainId), _lib, _oapp, _dstEid, _receiver);
    }

    /// @dev The batch one end's step writes when the routes in `_slots` each get a setConfig, from config/dvn,
    ///      L0Constants and L0Config alone, and the path it writes it to.
    function exposedBuiltBatch(
        bool _send,
        uint256 _src,
        uint256 _dst,
        uint256[] memory _slots,
        uint32 _hopNumDvns,
        uint256 _createdAt,
        string memory _outDir
    ) external returns (string memory json, string memory rel) {
        LaneEnd memory e = _laneEnd(_send ? Step.Send : Step.Receive, _src, _dst, _hopNumDvns, _outDir);
        Call[] memory calls = new Call[](_slots.length + (_hopNumDvns == 0 ? 0 : 1));
        for (uint256 i; i < _slots.length; ++i) {
            calls[i] = _setConfigCall(e, _routeOf(e, _slots[i]));
        }
        if (_hopNumDvns != 0) calls[_slots.length] = _setNumDvnsCall(_hopNumDvns);
        return (_batchJson(_src, _createdAt, calls), e.rel);
    }

    function exposedDecodePacket(bytes memory _data) external pure returns (Packet memory) {
        return _decodePacket(_data);
    }

    function exposedDecodeFees(bytes memory _data) external pure returns (address[] memory, uint256[] memory) {
        return _decodeFees(_data);
    }

    function exposedPairFees(TxLog[] memory _list) external pure returns (Packet[] memory) {
        return _pairFees(_list);
    }

    function exposedSortByLogIndex(TxLog[] memory _list) external pure returns (TxLog[] memory) {
        _sortByLogIndex(_list);
        return _list;
    }

    function exposedReceiptBlockHash(bytes memory _receipt, bytes32 _txHash) external pure returns (bytes32) {
        return _receiptBlockHash(_receipt, 1, _txHash);
    }

    function exposedFormatFee(uint256 _wei) external pure returns (string memory) {
        return _formatFee(_wei);
    }

    function exposedCheckOutDir(string memory _outDir) external pure {
        _checkOutDir(_outDir);
    }

    function exposedTokensFrom(string[] memory _names) external pure returns (uint256[] memory) {
        return _tokensFrom(_names);
    }

    function exposedErrorMessage(bytes memory _failure) external pure returns (string memory) {
        return _errorMessage(_failure);
    }

    function exposedReplace(string memory _s, string memory _part, string memory _with)
        external
        pure
        returns (string memory)
    {
        return _replace(_s, _part, _with);
    }

    function exposedUseRpc(uint256 _chainId, string memory _url) external {
        rpcUrl[_chainId] = _url;
    }

    function exposedCheckChain(uint256 _chainId) external {
        _checkChain(_chainId);
    }

    function exposedSentPackets(uint256 _chainId, bytes32 _txHash) external returns (Packet[] memory) {
        return _sentPackets(_config(_chainId), _txHash);
    }
}

/// @dev An endpoint's inboundPayloadHash getter, with hashes set by the test.
contract MockInboundHashes {
    mapping(bytes32 => bytes32) internal hashes;

    function set(address _receiver, uint32 _srcEid, bytes32 _sender, uint64 _nonce, bytes32 _hash) external {
        hashes[keccak256(abi.encode(_receiver, _srcEid, _sender, _nonce))] = _hash;
    }

    function inboundPayloadHash(address _receiver, uint32 _srcEid, bytes32 _sender, uint64 _nonce)
        external
        view
        returns (bytes32)
    {
        return hashes[keccak256(abi.encode(_receiver, _srcEid, _sender, _nonce))];
    }
}

/// @dev An endpoint's outboundNonce and a send library's two config getters, each answering one path only.
contract MockSendSide {
    address internal immutable oapp;
    uint32 internal immutable eid;
    bytes32 internal immutable receiver;

    constructor(address _oapp, uint32 _eid, bytes32 _receiver) {
        oapp = _oapp;
        eid = _eid;
        receiver = _receiver;
    }

    function outboundNonce(address _sender, uint32 _dstEid, bytes32 _receiver) external view returns (uint64) {
        return _sender == oapp && _dstEid == eid && _receiver == receiver ? 754 : 1;
    }

    function getUlnConfig(address _oapp, uint32 _eid) external view returns (UlnConfig memory c) {
        c.confirmations = _oapp == oapp && _eid == eid ? 5 : 1;
        c.requiredDVNCount = 5;
    }

    function getAppUlnConfig(address _oapp, uint32 _eid) external view returns (UlnConfig memory c) {
        c.confirmations = _oapp == oapp && _eid == eid ? 6 : 1;
        c.requiredDVNCount = 4;
    }
}

/// @dev Receipt-shaped tuples, fields in the alphabetical order `vm.rpc` returns them in.
struct ReceiptFields {
    bytes32 blockHash;
    bytes blockNumber;
    bytes32 contractAddress;
    bytes cumulativeGasUsed;
    address from;
    bytes32 transactionHash;
    bytes transactionIndex;
}

struct BlobReceiptFields {
    bytes blobGasPrice;
    bytes blobGasUsed;
    bytes32 blockHash;
    bytes blockNumber;
    address from;
    bytes32 transactionHash;
}

/// @dev eth_getLogs entries as `vm.rpc` returns them, each node's JSON fields in alphabetical order. The nine
///      standard ones (Somnia, Avalanche, Linea):
struct StandardLog {
    address addr;
    bytes32 blockHash;
    bytes blockNumber;
    bytes data;
    bytes logIndex;
    bool removed;
    bytes32[] topics;
    bytes32 transactionHash;
    bytes transactionIndex;
}

/// @dev With blockTimestamp (Fraxtal, Ethereum and most other chains).
struct TimestampLog {
    address addr;
    bytes32 blockHash;
    bytes blockNumber;
    bytes blockTimestamp;
    bytes data;
    bytes logIndex;
    bool removed;
    bytes32[] topics;
    bytes32 transactionHash;
    bytes transactionIndex;
}

/// @dev Base: blockTimestamp and blockTimestampMs.
struct BaseLog {
    address addr;
    bytes32 blockHash;
    bytes blockNumber;
    bytes blockTimestamp;
    bytes blockTimestampMs;
    bytes data;
    bytes logIndex;
    bool removed;
    bytes32[] topics;
    bytes32 transactionHash;
    bytes transactionIndex;
}

/// @dev zkSync: blockTimestamp, l1BatchNumber, logType (null, a zero word) and transactionLogIndex.
struct ZkSyncLog {
    address addr;
    bytes32 blockHash;
    bytes blockNumber;
    bytes blockTimestamp;
    bytes data;
    bytes l1BatchNumber;
    bytes logIndex;
    uint256 logType;
    bool removed;
    bytes32[] topics;
    bytes32 transactionHash;
    bytes transactionIndex;
    bytes transactionLogIndex;
}

/// @dev Layouts the script does not read: eight fields, and ten without blockTimestamp.
struct EightFields {
    address a;
    bytes32 b;
    bytes c;
    bytes d;
    bytes e;
    bytes32[] f;
    bytes32 g;
    bytes h;
}

struct TenOtherFields {
    address addr;
    bytes32 blockHash;
    bytes blockNumber;
    bytes data;
    bytes logIndex;
    bool removed;
    bytes32[] topics;
    bytes32 transactionHash;
    bytes transactionIndex;
    bytes transactionLogIndex;
}

contract LaneDVNsTest is Test {
    LaneDVNsHarness internal lane;

    string internal constant BATCHES = "scripts/ops/fix/FixDVNs/generated/somnia-canary/evm/";
    string internal constant SEND_252 = "1-SetSendConfig-252-to-5031.json";
    string internal constant SEND_5031 = "1-SetSendConfig-5031-to-252.json";
    string internal constant RECEIVE_252 = "2-SetReceiveConfig-252-to-5031.json";
    string internal constant RECEIVE_5031 = "2-SetReceiveConfig-5031-to-252.json";
    address internal constant CANARY_252 = 0x6398E91001Cc1682bBA103E6B2489Fa5675a5a64;
    address internal constant CANARY_5031 = 0xc9ca319f6Da263910fd9B037eC3d817A814ef3d8;
    address internal constant REMOTE_HOP_V2 = 0x0000006D38568b00B457580b734e0076C62de659;
    address internal constant MULTISEND_EIP155 = 0xA1dabEF33b3B82c7814B6D82A79e50F4AC44102B;
    address internal constant MULTISEND_CANONICAL = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;

    // The Fraxtal send batch at Safe nonce 706 hashes to these through each MultiSendCallOnly deployment.
    uint256 internal constant SEND_252_SAFE_NONCE = 706;
    bytes32 internal constant SEND_252_HASH_EIP155 = 0x1e5fe67e8b100bb89dc82c7e3eb9bbd49fe3987a4c3a596d3747292abcae3787;
    bytes32 internal constant SEND_252_HASH_CANONICAL = 0x87b40c05a8d744c6f092325d30cfb0bc5d0e238e6460d4c628ed974935e13212;

    // Sends of one token each way under the four-DVN stack.
    bytes32 internal constant SENT_FROM_252 = 0x04767016a51103a8d768777d3ec21e0356ab7c98860364e625954f1bdb5a109d;
    bytes32 internal constant SENT_FROM_5031 = 0xbc9ba0b91015384c211e9b7905d439c127d022f3ffb064010850bf0cb9eb07a1;

    bytes32 internal constant BLOCK = keccak256("block");
    string internal constant LAYOUT_ERROR_1 =
        "LaneDVNs: eth_getLogs on 1 returns logs in a layout this script does not read; set RPC_URL_1 to another node";

    function setUp() public {
        lane = new LaneDVNsHarness();
        lane.setUp();
    }

    // ── Ordering checks ──────────────────────────────────────────────────────────────────────

    function test_unmet_fraxtalSendsSomniaReceives() public {
        LaneDVNs.DvnPair[] memory p = lane.exposedDvnPairs(252, 5031);
        string[] memory none = new string[](0);
        UlnConfig memory sendOld = _uln(p, true, _oldStack(), 5, none, 0);
        UlnConfig memory sendNew = _uln(p, true, _newStack(), 5, none, 0);
        UlnConfig memory receiveOld = _uln(p, false, _oldStack(), 5, none, 0);
        UlnConfig memory receiveNew = _uln(p, false, _newStack(), 5, none, 0);

        assertEq(lane.exposedUnmet(receiveNew, sendOld, p), "canary", "receive step before the other end's send step");
        assertEq(lane.exposedUnmet(receiveNew, sendNew, p), "", "receive step after the other end's send step");
        assertEq(lane.exposedUnmet(receiveOld, sendNew, p), "", "send step while the other end requires the old stack");
        assertEq(
            lane.exposedUnmet(_uln(p, false, _oldStack(), 200, none, 0), sendOld, p),
            "200 confirmations (sent with 5)",
            "more confirmations than sent with"
        );
        assertEq(
            lane.exposedUnmet(_uln(p, false, _oldStack(), 5, _keys("canary"), 1), sendOld, p),
            "1 of the optional canary",
            "optional threshold not paid"
        );
        assertEq(
            lane.exposedUnmet(_uln(p, false, _oldStack(), 5, _keys("canary"), 1), _uln(p, true, _oldStack(), 5, _keys("canary"), 0), p),
            "",
            "optional threshold paid as optional"
        );
        assertEq(
            lane.exposedUnmet(_uln(p, false, _newStack(), 200, none, 0), sendOld, p),
            "canary, 200 confirmations (sent with 5)",
            "several problems"
        );

        UlnConfig memory unknown = _uln(p, false, _oldStack(), 5, none, 0);
        address[] memory required = new address[](5);
        for (uint256 i; i < 4; ++i) {
            required[i] = unknown.requiredDVNs[i];
        }
        required[4] = address(0xdEaD);
        unknown.requiredDVNs = required;
        assertEq(
            lane.exposedUnmet(unknown, sendNew, p), "0x000000000000000000000000000000000000dEaD", "a DVN config/dvn does not know"
        );
    }

    function test_unmet_somniaSendsFraxtalReceives() public {
        LaneDVNs.DvnPair[] memory p = lane.exposedDvnPairs(5031, 252);
        string[] memory none = new string[](0);
        assertEq(
            lane.exposedUnmet(_uln(p, false, _newStack(), 5, none, 0), _uln(p, true, _oldStack(), 200, none, 0), p),
            "canary"
        );
        assertEq(
            lane.exposedUnmet(_uln(p, false, _newStack(), 5, none, 0), _uln(p, true, _newStack(), 200, none, 0), p), ""
        );
    }

    function test_tightens() public {
        LaneDVNs.DvnPair[] memory p = lane.exposedDvnPairs(252, 5031);
        string[] memory none = new string[](0);
        string[] memory both = new string[](2);
        both[0] = "canary";
        both[1] = "extra";
        string[] memory swapped = new string[](4);
        swapped[0] = "frax";
        swapped[1] = "horizen";
        swapped[2] = "lz";
        swapped[3] = "canary";
        UlnConfig memory old = _uln(p, false, _oldStack(), 5, none, 0);

        assertTrue(lane.exposedTightens(_uln(p, false, _newStack(), 5, none, 0), old), "a DVN added");
        assertFalse(lane.exposedTightens(old, _uln(p, false, _newStack(), 5, none, 0)), "a DVN removed");
        assertFalse(lane.exposedTightens(old, old), "unchanged");
        assertTrue(lane.exposedTightens(_uln(p, false, _oldStack(), 6, none, 0), old), "more confirmations");
        assertFalse(lane.exposedTightens(_uln(p, false, _oldStack(), 4, none, 0), old), "fewer confirmations");
        assertTrue(lane.exposedTightens(_uln(p, false, swapped, 5, none, 0), old), "a DVN swapped");
        assertTrue(lane.exposedTightens(_uln(p, false, _oldStack(), 5, _keys("canary"), 1), old), "optional threshold added");
        assertTrue(
            lane.exposedTightens(_uln(p, false, _oldStack(), 5, both, 2), _uln(p, false, _oldStack(), 5, both, 1)),
            "optional threshold raised"
        );
        assertFalse(
            lane.exposedTightens(_uln(p, false, _oldStack(), 5, both, 1), _uln(p, false, _oldStack(), 5, both, 2)),
            "optional threshold lowered"
        );
        assertTrue(
            lane.exposedTightens(
                _uln(p, false, _oldStack(), 5, _keys("canary"), 1), _uln(p, false, _oldStack(), 5, _keys("extra"), 1)
            ),
            "optional set changed"
        );
        assertTrue(
            lane.exposedTightens(_uln(p, false, _newStack(), 5, none, 0), _uln(p, false, _oldStack(), 5, _keys("canary"), 1)),
            "optional DVN made required"
        );
    }

    // ── Desired config and the committed batches ────────────────────────────────────────────

    function test_desiredStacksIncludeCanary() public {
        UlnConfig memory fraxtal = lane.exposedDesired(252, 5031, true);
        UlnConfig memory somnia = lane.exposedDesired(5031, 252, true);
        assertEq(fraxtal.requiredDVNCount, 5);
        assertEq(somnia.requiredDVNCount, 5);
        assertEq(fraxtal.optionalDVNCount, type(uint8).max);
        assertTrue(_has(fraxtal.requiredDVNs, CANARY_252), "Fraxtal stack has Canary");
        assertTrue(_has(somnia.requiredDVNs, CANARY_5031), "Somnia stack has Canary");
        for (uint256 i = 1; i < 5; ++i) {
            assertLt(uint160(fraxtal.requiredDVNs[i - 1]), uint160(fraxtal.requiredDVNs[i]), "sorted ascending");
            assertLt(uint160(somnia.requiredDVNs[i - 1]), uint160(somnia.requiredDVNs[i]), "sorted ascending");
        }
    }

    function test_committedBatchesSetTheDesiredConfigs() public {
        _checkSetConfigs(SEND_252, 252, 5031, true);
        _checkSetConfigs(SEND_5031, 5031, 252, true);
        _checkSetConfigs(RECEIVE_252, 252, 5031, false);
        _checkSetConfigs(RECEIVE_5031, 5031, 252, false);
        LaneDVNs.Call[] memory calls = _calls(RECEIVE_5031);
        assertEq(calls.length, 6, "the spoke's receive step also sets the hop");
        assertEq(calls[5].to, REMOTE_HOP_V2);
        assertEq(calls[5].data, abi.encodeCall(ILaneRemoteHop.setNumDVNs, (5)));
        assertEq(_calls(SEND_252).length, 5);
        assertEq(_calls(SEND_5031).length, 5);
        assertEq(_calls(RECEIVE_252).length, 5);
    }

    /// @dev Every route but FPI's (retired on this lane) gets a setConfig, and the Somnia receive step sets the hop:
    ///      built from config/dvn, L0Constants and L0Config, the four batches are the committed files byte for byte.
    function test_builtBatchesAreTheCommittedFiles() public {
        uint256[] memory slots = new uint256[](5);
        for (uint256 i; i < slots.length; ++i) {
            slots[i] = i;
        }
        _checkBuilt(SEND_252, true, 252, 5031, slots, 0);
        _checkBuilt(SEND_5031, true, 5031, 252, slots, 0);
        _checkBuilt(RECEIVE_252, false, 252, 5031, slots, 0);
        _checkBuilt(RECEIVE_5031, false, 5031, 252, slots, 5);
    }

    function test_hopCountNeedsALaneToFraxtal() public {
        lane.exposedCheckHopLane(252, 5031, 5);
        lane.exposedCheckHopLane(5031, 252, 5);
        lane.exposedCheckHopLane(5031, 8453, 0);
        lane.exposedCheckHopLane(252, 5031, 0);
        string memory refused =
            "LaneDVNs: a hop DVN count is only for a lane to Fraxtal (RemoteHopV2.numDVNs is a spoke's DVN count toward Fraxtal); pass 0";
        vm.expectRevert(bytes(refused));
        lane.exposedCheckHopLane(5031, 8453, 5);
        vm.expectRevert(bytes(refused));
        lane.exposedCheckHopLane(8453, 5031, 1);
        // receiveStep refuses it before reading any chain.
        vm.expectRevert(bytes(refused));
        lane.receiveStep(5031, 8453, "somnia-canary", 5, false);
        vm.expectRevert(bytes(refused));
        lane.receiveStep(8453, 5031, "somnia-canary", 5, true);
    }

    // ── Batch files ──────────────────────────────────────────────────────────────────────────

    function test_batchJsonReproducesTheCommittedFiles() public {
        string[4] memory files = [SEND_252, SEND_5031, RECEIVE_252, RECEIVE_5031];
        for (uint256 i; i < files.length; ++i) {
            string memory doc = vm.readFile(_path(files[i]));
            uint256 chainId = vm.parseJsonUint(doc, ".chainId");
            uint256 createdAt = vm.parseJsonUint(doc, ".createdAt");
            assertEq(lane.exposedBatchJson(chainId, createdAt, _calls(files[i])), doc, files[i]);
        }
    }

    function test_sameAsWritten() public {
        string memory path = _path(SEND_252);
        LaneDVNs.Call[] memory calls = _calls(SEND_252);
        assertTrue(lane.exposedSameAsWritten(path, 252, calls), "its own calls");
        assertFalse(lane.exposedSameAsWritten(path, 5031, calls), "another chain");

        LaneDVNs.Call[] memory changed = _calls(SEND_252);
        bytes memory data = changed[2].data;
        data[data.length - 1] = data[data.length - 1] ^ bytes1(0x01);
        assertFalse(lane.exposedSameAsWritten(path, 252, changed), "one byte of one call");

        LaneDVNs.Call[] memory fewer = _calls(SEND_252);
        assembly {
            mstore(fewer, 4)
        }
        assertFalse(lane.exposedSameAsWritten(path, 252, fewer), "one call fewer");

        LaneDVNs.Call[] memory moved = _calls(SEND_252);
        moved[0].to = address(0xE);
        assertFalse(lane.exposedSameAsWritten(path, 252, moved), "another target");

        string memory dir = string.concat(vm.projectRoot(), "/cache/LaneDVNs.t");
        string memory scratch = string.concat(dir, "/no-value.json");
        vm.createDir(dir, true);
        vm.writeFile(scratch, lane.exposedReplace(vm.readFile(path), ',\n      "value": "0"', ""));
        assertFalse(lane.exposedSameAsWritten(scratch, 252, calls), "a field missing");
        vm.removeFile(scratch);
    }

    /// @dev The packed batch is what the Safe signs: its hash matches the one computed for the proposal.
    function test_packedBatchIsWhatTheSafeSigns() public {
        bytes memory data = abi.encodeCall(ILaneMultiSend.multiSend, (lane.exposedPack(_calls(SEND_252))));
        assertEq(data.length, 4196);
        address safe = lane.exposedConfig(252).delegate;
        assertEq(_safeTxHash(252, safe, MULTISEND_EIP155, data, SEND_252_SAFE_NONCE), SEND_252_HASH_EIP155);
        assertEq(_safeTxHash(252, safe, MULTISEND_CANONICAL, data, SEND_252_SAFE_NONCE), SEND_252_HASH_CANONICAL);
    }

    function test_callParams() public {
        assertEq(
            lane.exposedCallParams(address(0), address(0xA), hex"0102", ""),
            '[{"to":"0x000000000000000000000000000000000000000A","data":"0x0102"},"latest"]'
        );
        assertEq(
            lane.exposedCallParams(address(0xF), address(0xA), hex"0102", hex"60"),
            '[{"to":"0x000000000000000000000000000000000000000A","data":"0x0102","from":"0x000000000000000000000000000000000000000F"},"latest",{"0x000000000000000000000000000000000000000A":{"code":"0x60"}}]'
        );
    }

    function test_checkOutDir() public {
        lane.exposedCheckOutDir("somnia-canary");
        lane.exposedCheckOutDir("lane_1.rollback");
        string[7] memory refused = ["", ".", "..", ".hidden", "a/b", "../x", "a b"];
        for (uint256 i; i < refused.length; ++i) {
            vm.expectRevert(bytes("LaneDVNs: the output folder is one folder name under scripts/ops/fix/FixDVNs/generated/"));
            lane.exposedCheckOutDir(refused[i]);
        }
    }

    function test_tokensFrom() public {
        string[] memory names = new string[](0);
        assertEq(lane.exposedTokensFrom(names).length, 6, "none named: all slots");

        names = new string[](3);
        names[0] = " frxusd";
        names[1] = "";
        names[2] = "SFRXUSD ";
        uint256[] memory slots = lane.exposedTokensFrom(names);
        assertEq(slots.length, 2);
        assertEq(slots[0], 3);
        assertEq(slots[1], 1);

        names = new string[](1);
        names[0] = "FRAX";
        vm.expectRevert(
            bytes("LaneDVNs: LANE_DVN_TOKENS names FRAX; the slots are WFRAX, SFRXUSD, SFRXETH, FRXUSD, FRXETH, FPI")
        );
        lane.exposedTokensFrom(names);

        names = new string[](2);
        names[0] = "fpi";
        names[1] = "FPI";
        vm.expectRevert(bytes("LaneDVNs: LANE_DVN_TOKENS names FPI twice"));
        lane.exposedTokensFrom(names);
    }

    // ── Logs and packets ─────────────────────────────────────────────────────────────────────

    function test_decodeLogs_standardFields() public {
        bytes32[] memory topics = _topics(1);
        StandardLog[] memory logs = new StandardLog[](2);
        logs[0] = StandardLog(address(0xA), BLOCK, hex"02a2c198", hex"c0ffee", hex"18", false, topics, bytes32(uint256(7)), hex"03");
        logs[1] = StandardLog(address(0xB), BLOCK, hex"02a2c198", hex"beef", hex"", false, _topics(4), bytes32(uint256(8)), hex"00");
        LaneDVNs.LogEntry[] memory got = lane.exposedDecodeLogs(abi.encode(logs), 5031);
        assertEq(got.length, 2);
        _assertEntry(got[0], address(0xA), hex"c0ffee", hex"18", topics, bytes32(uint256(7)));
        _assertEntry(got[1], address(0xB), hex"beef", hex"", _topics(4), bytes32(uint256(8)));

        assertEq(lane.exposedDecodeLogs(abi.encode(new StandardLog[](0)), 5031).length, 0, "no logs");
    }

    function test_decodeLogs_withBlockTimestamp() public {
        TimestampLog[] memory logs = new TimestampLog[](1);
        logs[0] = TimestampLog(
            address(0xC), BLOCK, hex"02a2c198", hex"6762a2b1", hex"0102", hex"0a", false, _topics(2), bytes32(uint256(9)), hex"01"
        );
        LaneDVNs.LogEntry[] memory got = lane.exposedDecodeLogs(abi.encode(logs), 252);
        assertEq(got.length, 1);
        _assertEntry(got[0], address(0xC), hex"0102", hex"0a", _topics(2), bytes32(uint256(9)));
    }

    function test_decodeLogs_base() public {
        BaseLog[] memory logs = new BaseLog[](1);
        logs[0] = BaseLog(
            address(0xD),
            BLOCK,
            hex"048a21ec",
            hex"6b31c096",
            hex"01a2ba584d10",
            hex"0203",
            hex"11",
            false,
            _topics(1),
            bytes32(uint256(10)),
            hex"07"
        );
        LaneDVNs.LogEntry[] memory got = lane.exposedDecodeLogs(abi.encode(logs), 8453);
        assertEq(got.length, 1);
        _assertEntry(got[0], address(0xD), hex"0203", hex"11", _topics(1), bytes32(uint256(10)));
    }

    function test_decodeLogs_zkSync() public {
        ZkSyncLog[] memory logs = new ZkSyncLog[](1);
        logs[0] = ZkSyncLog(
            address(0xE),
            BLOCK,
            hex"0462573c",
            hex"6b316e6a",
            hex"0405",
            hex"07f88b",
            hex"08",
            0,
            false,
            _topics(3),
            bytes32(uint256(11)),
            hex"00",
            hex"02"
        );
        LaneDVNs.LogEntry[] memory got = lane.exposedDecodeLogs(abi.encode(logs), 324);
        assertEq(got.length, 1);
        _assertEntry(got[0], address(0xE), hex"0405", hex"08", _topics(3), bytes32(uint256(11)));
    }

    function test_decodeLogs_otherLayoutsRevert() public {
        vm.expectRevert(
            bytes(
                "LaneDVNs: eth_getLogs on 1 returns logs with 8 fields in a layout this script does not read; set RPC_URL_1 to another node"
            )
        );
        lane.exposedDecodeLogs(abi.encode(new EightFields[](1)), 1);

        // Twelve: zkSync's fields without logType.
        bytes memory twelve = abi.encode(new ZkSyncLog[](1));
        assertEq(_word(twelve, 96 + 64), 13 * 32);
        _setWord(twelve, 96 + 64, 12 * 32);
        vm.expectRevert(
            bytes(
                "LaneDVNs: eth_getLogs on 1 returns logs with 12 fields in a layout this script does not read; set RPC_URL_1 to another node"
            )
        );
        lane.exposedDecodeLogs(twelve, 1);

        // Ten fields, but not the ten of blockTimestamp: `removed` sits where logIndex's offset would.
        TenOtherFields[] memory ten = new TenOtherFields[](1);
        ten[0].topics = _topics(1);
        vm.expectRevert(bytes(LAYOUT_ERROR_1));
        lane.exposedDecodeLogs(abi.encode(ten), 1);
    }

    function test_decodeLogs_malformedRevert() public {
        StandardLog[] memory logs = new StandardLog[](1);
        logs[0].topics = new bytes32[](0);
        vm.expectRevert(bytes(LAYOUT_ERROR_1));
        lane.exposedDecodeLogs(abi.encode(logs), 1);

        logs[0].topics = _topics(5);
        vm.expectRevert(bytes(LAYOUT_ERROR_1));
        lane.exposedDecodeLogs(abi.encode(logs), 1);

        logs[0].topics = _topics(1);
        bytes memory raw = abi.encode(logs);
        raw[96] = 0x01;
        vm.expectRevert(bytes(LAYOUT_ERROR_1));
        lane.exposedDecodeLogs(raw, 1);

        raw = abi.encode(logs);
        _setWord(raw, 32, 1000);
        vm.expectRevert(bytes(LAYOUT_ERROR_1));
        lane.exposedDecodeLogs(raw, 1);
    }

    function test_receiptBlockHash() public {
        bytes32 txHash = keccak256("tx");
        bytes32 blockHash = keccak256("block");
        bytes memory plain = abi.encode(
            ReceiptFields(blockHash, hex"02a2c198", bytes32(0), hex"0186a0", address(0x45), txHash, hex"01")
        );
        assertEq(lane.exposedReceiptBlockHash(plain, txHash), blockHash, "blockHash first");
        bytes memory blob =
            abi.encode(BlobReceiptFields(hex"01", hex"020000", blockHash, hex"02a2c198", address(0x45), txHash));
        assertEq(lane.exposedReceiptBlockHash(blob, txHash), blockHash, "blob fields first");

        bytes32 other = keccak256("other");
        vm.expectRevert(bytes(string.concat("LaneDVNs: cannot read the receipt of ", vm.toString(other), " on 1")));
        lane.exposedReceiptBlockHash(plain, other);
    }

    function test_decodePacket() public {
        bytes32 sender = bytes32(uint256(uint160(address(0xA11CE))));
        bytes memory header = abi.encodePacked(
            uint8(1), uint64(7), uint32(30255), sender, uint32(30380), bytes32(uint256(uint160(address(0xB0B))))
        );
        assertEq(header.length, 81);
        bytes32 guid = keccak256("guid");
        bytes memory message = hex"0102030405";
        LaneDVNs.Packet memory p = lane.exposedDecodePacket(
            abi.encode(abi.encodePacked(header, guid, message), hex"0003", address(0x5E1D))
        );
        assertEq(p.nonce, 7);
        assertEq(p.srcEid, 30255);
        assertEq(p.sender, sender);
        assertEq(p.dstEid, 30380);
        assertEq(p.receiver, address(0xB0B));
        assertEq(p.guid, guid);
        assertEq(p.headerHash, keccak256(header));
        assertEq(p.payloadHash, keccak256(abi.encodePacked(guid, message)));
        assertEq(p.sendLib, address(0x5E1D));
        assertFalse(p.paidKnown);
    }

    function test_decodeFees() public {
        address[] memory required = new address[](2);
        required[0] = address(0xA);
        required[1] = address(0xB);
        address[] memory optional = new address[](1);
        optional[0] = address(0xC);
        uint256[] memory fees = new uint256[](3);
        fees[0] = 1;
        fees[1] = 2;
        fees[2] = 3;
        (address[] memory dvns, uint256[] memory paid) = lane.exposedDecodeFees(abi.encode(required, optional, fees));
        assertEq(dvns.length, 3);
        assertEq(dvns[2], address(0xC));
        assertEq(paid[2], 3);

        optional[0] = address(0xA);
        (dvns, paid) = lane.exposedDecodeFees(abi.encode(required, optional, fees));
        assertEq(dvns.length, 2, "listed twice: one entry");
        assertEq(dvns[0], address(0xA));
        assertEq(paid[0], 3, "listed twice: the last fee");

        uint256[] memory short = new uint256[](1);
        short[0] = 9;
        (dvns, paid) = lane.exposedDecodeFees(abi.encode(required, new address[](0), short));
        assertEq(dvns.length, 1, "no more DVNs than fees");
        assertEq(paid[0], 9);
    }

    /// @dev Per send library, a PacketSent takes the latest DVNFeePaid not taken yet.
    function test_pairFeesTakesTheLatestFeeOfThePacketsLibrary() public {
        address libA = address(0xA);
        address libB = address(0xB);
        LaneDVNs.TxLog[] memory logs = new LaneDVNs.TxLog[](8);
        logs[0] = _feeLog(libA, address(0xA1), 1, 0);
        logs[1] = _sentLog(libA, 1, 1);
        logs[2] = _sentLog(libA, 2, 2);
        logs[3] = _feeLog(libB, address(0xB1), 2, 3);
        logs[4] = _feeLog(libA, address(0xA2), 3, 4);
        logs[5] = _feeLog(libA, address(0xA3), 4, 5);
        logs[6] = _sentLog(libB, 3, 6);
        logs[7] = _sentLog(libA, 4, 7);
        LaneDVNs.Packet[] memory packets = lane.exposedPairFees(logs);
        assertEq(packets.length, 4);
        _assertPaid(packets[0], 1, address(0xA1), 1);
        assertEq(packets[1].nonce, 2);
        assertFalse(packets[1].paidKnown, "its fee was taken by the packet before");
        _assertPaid(packets[2], 3, address(0xB1), 2);
        _assertPaid(packets[3], 4, address(0xA3), 4);
    }

    function test_sortByLogIndex() public {
        LaneDVNs.TxLog[] memory logs = new LaneDVNs.TxLog[](3);
        logs[0].logIndex = 5;
        logs[1].logIndex = 1;
        logs[2].logIndex = 3;
        logs = lane.exposedSortByLogIndex(logs);
        assertEq(logs[0].logIndex, 1);
        assertEq(logs[1].logIndex, 3);
        assertEq(logs[2].logIndex, 5);
    }

    // ── Small helpers and fixed values ───────────────────────────────────────────────────────

    /// @dev What a route's reads mean: sent, inbound nonce, nilified nonces, nonces with no payload hash.
    function test_classify() public {
        uint64[] memory none = new uint64[](0);
        LaneDVNs.Nonces memory n = _nonces(10, 10, none, none);
        assertFalse(n.behind);
        assertEq(n.nilified.length + n.nilifiedAhead.length + n.unverified.length, 0);

        n = _nonces(10, 4, _nonceArray(7, 0, 0), _nonceArray(5, 0, 0));
        assertFalse(n.behind, "sent past the inbound nonce");
        assertEq(n.nilified.length, 1, "a nilified nonce past the inbound nonce is sent");
        assertEq(n.nilified[0], 7);
        assertEq(n.unverified.length, 1);

        n = _nonces(10, 11, _nonceArray(11, 0, 0), none);
        assertFalse(n.behind, "past the packets sent, only a nonce nilified before it was sent");
        assertEq(n.nilified.length, 0);
        assertEq(n.nilifiedAhead.length, 1);
        assertEq(n.nilifiedAhead[0], 11);

        n = _nonces(10, 12, _nonceArray(4, 11, 12), none);
        assertFalse(n.behind);
        assertEq(n.nilified.length, 1);
        assertEq(n.nilified[0], 4);
        assertEq(n.nilifiedAhead.length, 2);

        n = _nonces(10, 12, _nonceArray(4, 12, 0), none);
        assertTrue(n.behind, "a nonce past the packets sent that is not nilified");
        assertEq(n.nilified.length, 2, "while behind, every nilified nonce counts");
        assertEq(n.nilifiedAhead.length, 0);

        n = _nonces(9, 10, _nonceArray(4, 0, 0), none);
        assertTrue(n.behind);
        assertEq(n.nilified.length, 1);
    }

    function test_scanRange() public {
        (uint64 upTo, uint64 emptyFrom) = lane.exposedScanRange(10, 10);
        assertEq(upTo, 10);
        assertEq(emptyFrom, 11);
        (upTo, emptyFrom) = lane.exposedScanRange(12, 10);
        assertEq(upTo, 12, "up to the packets sent");
        assertEq(emptyFrom, 11, "no payload hash past the inbound nonce: not verified yet");
        (upTo, emptyFrom) = lane.exposedScanRange(9, 10);
        assertEq(upTo, 10, "up to the inbound nonce");
        assertEq(emptyFrom, 11);
        (upTo, emptyFrom) = lane.exposedScanRange(0, 0);
        assertEq(upTo, 0, "nothing sent: nothing to read");
    }

    function test_splitAt() public {
        (uint64[] memory upTo, uint64[] memory past) = lane.exposedSplitAt(_nonceArray(3, 7, 11), 7);
        assertEq(upTo.length, 2, "the nonce equal to the cut is up to it");
        assertEq(upTo[1], 7);
        assertEq(past.length, 1);
        assertEq(past[0], 11);
        (upTo, past) = lane.exposedSplitAt(_nonceArray(8, 0, 0), 7);
        assertEq(upTo.length, 0);
        assertEq(past.length, 1);
        (upTo, past) = lane.exposedSplitAt(new uint64[](0), 7);
        assertEq(upTo.length + past.length, 0);
    }

    function test_progress() public {
        uint64[] memory none = new uint64[](0);
        assertEq(_progress(10, 10, none, none), "sent 10, committed on 5031 10, not committed 0");
        assertEq(
            _progress(12, 10, none, _nonceArray(11, 12, 0)),
            "sent 12, committed on 5031 10, not committed 2 (first nonce 11)"
        );
        assertEq(
            _progress(12, 10, none, _nonceArray(11, 0, 0)),
            "sent 12, committed on 5031 10, not committed 1 (first nonce 11)",
            "a packet committed past a nonce not verified yet is committed"
        );
        assertEq(
            _progress(9, 10, none, none),
            "sent 9, committed on 5031 10, the source RPC is behind: read again",
            "a source RPC behind is no go"
        );
        assertEq(
            _progress(10, 10, _nonceArray(4, 0, 0), none),
            "sent 10, committed on 5031 10, not committed 1 (first nonce 4), nilified 4",
            "a nilified nonce below the inbound nonce is not committed"
        );
        assertEq(
            _progress(12, 10, _nonceArray(4, 9, 0), _nonceArray(11, 12, 0)),
            "sent 12, committed on 5031 10, not committed 4 (first nonce 4), nilified 4 9"
        );
        assertEq(
            _progress(12, 10, _nonceArray(12, 0, 0), _nonceArray(11, 0, 0)),
            "sent 12, committed on 5031 10, not committed 2 (first nonce 11), nilified 12",
            "the first nonce is the lowest of either list"
        );
        assertEq(
            _progress(9, 10, _nonceArray(4, 0, 0), none),
            "sent 9, committed on 5031 10, the source RPC is behind: read again, nilified 4"
        );
        assertEq(
            _progress(10, 11, _nonceArray(11, 0, 0), none),
            "sent 10, committed on 5031 11, not committed 0, nilified ahead of sending 11"
        );
        uint64[] memory many = new uint64[](10);
        for (uint256 i; i < many.length; ++i) {
            many[i] = uint64(i + 1);
        }
        assertEq(
            _progress(10, 10, many, none),
            "sent 10, committed on 5031 10, not committed 10 (first nonce 1), nilified 1 2 3 4 5 6 7 8 and 2 more"
        );
    }

    function test_waiting() public {
        uint64[] memory none = new uint64[](0);
        (string memory pending, string memory behind) = lane.exposedWaiting("FRXUSD", _nonces(10, 10, none, none));
        assertEq(pending, "");
        assertEq(behind, "");
        (pending, behind) = lane.exposedWaiting("FRXUSD", _nonces(12, 10, none, _nonceArray(11, 12, 0)));
        assertEq(pending, "FRXUSD 2 from nonce 11");
        assertEq(behind, "");
        (pending, behind) = lane.exposedWaiting("FRXUSD", _nonces(10, 10, _nonceArray(4, 0, 0), none));
        assertEq(pending, "FRXUSD 1 from nonce 4, nilified 4", "a nilified nonce is pending");
        (pending, behind) = lane.exposedWaiting("FRXUSD", _nonces(9, 10, none, none));
        assertEq(pending, "", "behind: nothing known to be pending");
        assertEq(behind, "FRXUSD sent 9, committed 10");
        (pending, behind) = lane.exposedWaiting("FRXUSD", _nonces(9, 10, _nonceArray(4, 0, 0), none));
        assertEq(pending, "FRXUSD 1 from nonce 4, nilified 4", "behind, and a nilified nonce");
        assertEq(behind, "FRXUSD sent 9, committed 10");
        (pending, behind) = lane.exposedWaiting("FRXUSD", _nonces(10, 11, _nonceArray(11, 0, 0), none));
        assertEq(pending, "", "a nonce nilified before it was sent is no packet waiting");
        assertEq(behind, "");
    }

    /// @dev The receive step on one end warns about the other end's packets and names the other end's RPC.
    function test_receiveWarnings() public {
        string[] memory pending = new string[](2);
        pending[0] = "FRXUSD 1 from nonce 4, nilified 4";
        pending[1] = "WFRAX 2 from nonce 7";
        string[] memory none = new string[](0);
        string[] memory got = lane.exposedReceiveWarnings(252, 5031, pending, none);
        assertEq(got.length, 1);
        assertEq(
            got[0],
            "5031 has packets for 252 that are not committed yet (FRXUSD 1 from nonce 4, nilified 4, WFRAX 2 from nonce 7): any sent before 5031's send step executed would not commit under this batch's config, so execute it only once every packet sent before that send step is committed (`status`)"
        );

        string[] memory behind = new string[](1);
        behind[0] = "FRXUSD sent 9, committed 10";
        got = lane.exposedReceiveWarnings(5031, 252, none, behind);
        assertEq(got.length, 1, "the pending routes of the previous call are gone");
        assertEq(
            got[0],
            "the RPC for 252 is behind: it answers fewer packets sent than 5031 has committed (FRXUSD sent 9, committed 10), so this run cannot tell whether the packets 252 sent before its send step executed are all committed; run this step again, with RPC_URL_252 set to another node if this stays (it also stays while the OFT on 5031 has skipped a nonce 252 has not sent yet)"
        );
    }

    function test_resetEnd() public {
        assertEq(lane.exposedResetEnd(), 0, "planning one end starts from nothing");
    }

    function test_nonceScan() public {
        MockInboundHashes hashes = new MockInboundHashes();
        LaneReads scanner = new LaneReads();
        address oapp = address(0xA);
        bytes32 peer = bytes32(uint256(0xB));
        bytes32 nil = bytes32(type(uint256).max);
        hashes.set(oapp, 30380, peer, 3, nil);
        hashes.set(oapp, 30380, peer, 4, keccak256("verified"));
        hashes.set(oapp, 30380, peer, 7, nil);
        hashes.set(oapp, 30380, peer, 9, keccak256("verified"));
        hashes.set(oapp, 30255, peer, 5, nil);
        hashes.set(address(0xC), 30380, peer, 6, nil);
        hashes.set(oapp, 30380, bytes32(uint256(0xD)), 2, nil);
        (uint64[] memory nilified, uint64[] memory unverified) = scanner.scan(address(hashes), oapp, 30380, peer, 1, 10, 11);
        assertEq(nilified.length, 2, "only this path's nilified nonces");
        assertEq(nilified[0], 3);
        assertEq(nilified[1], 7);
        assertEq(unverified.length, 0, "nonces with no hash below the one asked for are not listed");
        (nilified, unverified) = scanner.scan(address(hashes), oapp, 30380, peer, 1, 10, 5);
        assertEq(nilified.length, 2);
        assertEq(unverified.length, 4, "from 5 on, the nonces with no hash on this path");
        assertEq(unverified[0], 5);
        assertEq(unverified[1], 6);
        assertEq(unverified[2], 8);
        assertEq(unverified[3], 10);
        (nilified, unverified) = scanner.scan(address(hashes), oapp, 30380, peer, 4, 7, 1);
        assertEq(nilified.length, 1, "both ends of the range are read");
        assertEq(nilified[0], 7);
        assertEq(unverified.length, 2);
        assertEq(unverified[0], 5);
        assertEq(unverified[1], 6);
        (nilified, unverified) = scanner.scan(address(hashes), oapp, 30380, peer, 3, 3, 1);
        assertEq(nilified.length, 1, "a range of one");
        assertEq(nilified[0], 3);
        assertEq(unverified.length, 0);
        (nilified, unverified) = scanner.scan(address(hashes), oapp, 30380, peer, 8, 7, 1);
        assertEq(nilified.length + unverified.length, 0, "an empty range");
    }

    /// @dev One path's packets sent, send config in force and own send config, read in one call.
    function test_sendSide() public {
        address oapp = address(0xA);
        bytes32 peer = bytes32(uint256(0xB));
        MockSendSide side = new MockSendSide(oapp, 30380, peer);
        (uint64 sent, UlnConfig memory inForce, UlnConfig memory app) =
            new LaneReads().sendSide(address(side), address(side), oapp, 30380, peer);
        assertEq(sent, 754, "the outbound nonce of this path");
        assertEq(inForce.confirmations, 5, "getUlnConfig of this path");
        assertEq(inForce.requiredDVNCount, 5);
        assertEq(app.confirmations, 6, "getAppUlnConfig of this path");
        assertEq(app.requiredDVNCount, 4);
    }

    /// @dev Scan calls of 500 nonces cover 1 to the last nonce scanned with no gap or overlap.
    function test_scanChunks() public {
        assertEq(lane.exposedScanEnd(1, 1), 1);
        assertEq(lane.exposedScanEnd(1, 499), 499);
        assertEq(lane.exposedScanEnd(1, 500), 500);
        assertEq(lane.exposedScanEnd(1, 501), 500);
        assertEq(lane.exposedScanEnd(501, 501), 501);
        assertEq(lane.exposedScanEnd(1, 1200), 500);
        assertEq(lane.exposedScanEnd(501, 1200), 1000);
        assertEq(lane.exposedScanEnd(1001, 1200), 1200);
        uint64[] memory got = lane.exposedAppendNonces(_nonceArray(3, 7, 0), _nonceArray(501, 0, 0));
        assertEq(got.length, 3);
        assertEq(got[0], 3);
        assertEq(got[1], 7);
        assertEq(got[2], 501);
        assertEq(lane.exposedAppendNonces(new uint64[](0), new uint64[](0)).length, 0);
    }

    function test_checkFiltered() public {
        LaneDVNs.LogEntry memory e;
        e.addr = address(0xE);
        e.blockHash = BLOCK;
        e.topics = _topics(1);
        bytes32 topic = e.topics[0];
        lane.exposedCheckFiltered(e, address(0xE), BLOCK, topic, 252);
        string memory outside =
            "LaneDVNs: eth_getLogs on 252 returns logs outside its filter, or in a layout this script does not read; set RPC_URL_252 to another node";
        vm.expectRevert(bytes(outside));
        lane.exposedCheckFiltered(e, address(0xF), BLOCK, topic, 252);
        vm.expectRevert(bytes(outside));
        lane.exposedCheckFiltered(e, address(0xE), keccak256("another block"), topic, 252);
        vm.expectRevert(bytes(outside));
        lane.exposedCheckFiltered(e, address(0xE), BLOCK, keccak256("another topic"), 252);
    }

    function test_formatFee() public {
        assertEq(lane.exposedFormatFee(0), "0.000000");
        assertEq(lane.exposedFormatFee(1e12), "0.000001");
        assertEq(lane.exposedFormatFee(1234567890123456789), "1.234568");
        assertEq(lane.exposedFormatFee(12e18 + 3e14), "12.000300");
    }

    function test_errorMessage() public {
        assertEq(lane.exposedErrorMessage(abi.encodeWithSelector(bytes4(0xeeaa9e6f), "vm.rpc: failed")), "vm.rpc: failed");
        assertEq(lane.exposedErrorMessage(abi.encodeWithSignature("Error(string)", "reverted")), "reverted");
        assertEq(lane.exposedErrorMessage(hex"c4c52593"), "0xc4c52593");
        assertEq(lane.exposedReplace("a <u> b <u>", "<u>", "x"), "a x b x");
    }

    function test_selectorsAndTopics() public {
        assertEq(ILaneEndpoint.delegates.selector, bytes4(0x587cde1e));
        assertEq(ILaneEndpoint.outboundNonce.selector, bytes4(0x9c6d7340));
        assertEq(ILaneEndpoint.inboundNonce.selector, bytes4(0xa0dd43fc));
        assertEq(ILaneEndpoint.inboundPayloadHash.selector, bytes4(0xc9fc7bcd));
        assertEq(ILaneEndpoint.lazyInboundNonce.selector, bytes4(0x5b17bb70));
        assertEq(ILaneEndpoint.getSendLibrary.selector, bytes4(keccak256("getSendLibrary(address,uint32)")));
        assertEq(ILaneEndpoint.getReceiveLibrary.selector, bytes4(keccak256("getReceiveLibrary(address,uint32)")));
        assertEq(ILaneUln.getUlnConfig.selector, bytes4(0x43ea4fa9));
        assertEq(ILaneUln.getAppUlnConfig.selector, bytes4(keccak256("getAppUlnConfig(address,uint32)")));
        assertEq(ILaneUln.hashLookup.selector, bytes4(0x3c782a52));
        assertEq(ILaneOApp.peers.selector, bytes4(keccak256("peers(uint32)")));
        assertEq(ILaneRemoteHop.numDVNs.selector, bytes4(0xb218b198));
        assertEq(ILaneRemoteHop.hasRole.selector, bytes4(0x91d14854));
        assertEq(ILaneRemoteHop.remoteHop.selector, bytes4(0x21ad0b45));
        assertEq(ILaneRemoteHop.setNumDVNs.selector, bytes4(0xb0378750));
        assertEq(IMessageLibManager.setConfig.selector, bytes4(0x6dbd9f90));
        assertEq(
            keccak256("PacketSent(bytes,bytes,address)"),
            bytes32(0x1ab700d4ced0c005b164c0f789fd09fcbb0156d4c2041b8a3bfbcd961cd1567f)
        );
        assertEq(
            keccak256("DVNFeePaid(address[],address[],uint256[])"),
            bytes32(0x07ea52d82345d6e838192107d8fd7123d9c2ec8e916cd0aad13fd2b60db24644)
        );
    }

    // ── Live: the two chains as they are ─────────────────────────────────────────────────────

    function test_live_packetSentFromFraxtal() public {
        lane.exposedUseRpc(252, vm.envOr("RPC_URL_252", string("https://rpc.frax.com")));
        LaneDVNs.Packet[] memory packets = lane.exposedSentPackets(252, SENT_FROM_252);
        assertEq(packets.length, 1);
        _assertOldStackPaid(packets[0], 252, 5031);
    }

    /// @dev Somnia's L0Config RPC prunes old receipts.
    function test_live_packetSentFromSomnia() public {
        lane.exposedUseRpc(5031, vm.envOr("RPC_URL_5031", string("https://api.infra.mainnet.somnia.network")));
        LaneDVNs.Packet[] memory packets = lane.exposedSentPackets(5031, SENT_FROM_5031);
        assertEq(packets.length, 1);
        _assertOldStackPaid(packets[0], 5031, 252);
    }

    function test_live_noReceipt() public {
        lane.exposedUseRpc(252, vm.envOr("RPC_URL_252", string("https://rpc.frax.com")));
        bytes32 missing = keccak256("no such transaction");
        vm.expectRevert(
            bytes(
                string.concat(
                    "LaneDVNs: no receipt for ",
                    vm.toString(missing),
                    " on 252 (some nodes prune old receipts: try another one with RPC_URL_252)"
                )
            )
        );
        lane.exposedSentPackets(252, missing);
    }

    /// @dev LaneReads runs through the RPC's code override, here over three calls' worth of nonces. The frxUSD route
    ///      from Somnia has sent far fewer than 901 packets, so the nonces from 901 on have no hash.
    function test_live_nonceScanOnFraxtal() public {
        lane.exposedUseRpc(252, vm.envOr("RPC_URL_252", string("https://rpc.frax.com")));
        address lockbox = lane.exposedChainPeers(252)[3];
        bytes32 somniaOft = bytes32(uint256(uint160(lane.exposedChainPeers(5031)[3])));
        (uint64[] memory nilified, uint64[] memory unverified) =
            lane.exposedScan(252, lockbox, 30380, somniaOft, 1200, 901);
        assertEq(nilified.length, 0, "no frxUSD nonce nilified");
        assertEq(unverified.length, 300, "901 to 1200, from the second and third scan calls");
        assertEq(unverified[0], 901);
        assertEq(unverified[99], 1000);
        assertEq(unverified[100], 1001);
        assertEq(unverified[299], 1200);
    }

    /// @dev The Fraxtal frxUSD lockbox's packets sent to Somnia and its send config, in one eth_call. The packet in
    ///      SENT_FROM_252 has nonce 754.
    function test_live_sendSideOnFraxtal() public {
        lane.exposedUseRpc(252, vm.envOr("RPC_URL_252", string("https://rpc.frax.com")));
        address lockbox = lane.exposedChainPeers(252)[3];
        bytes32 somniaOft = bytes32(uint256(uint160(lane.exposedChainPeers(5031)[3])));
        address sendLib = lane.exposedConfig(252).sendLib302;
        LaneDVNs.SendSide memory side = lane.exposedSendSide(252, sendLib, lockbox, 30380, somniaOft);
        assertGe(side.sent, 754, "at least the packet in SENT_FROM_252");
        assertEq(side.app.confirmations, 5, "the lockbox's own send config toward Somnia");
        assertEq(side.inForce.confirmations, 5);
        assertTrue(side.app.requiredDVNCount == 4 || side.app.requiredDVNCount == 5, "the old or the new stack");
        assertEq(side.inForce.requiredDVNCount, side.app.requiredDVNCount, "the lockbox sets its own DVNs");
    }

    function test_live_rpcOfAnotherChain() public {
        lane.exposedUseRpc(252, vm.envOr("RPC_URL_5031", string("https://api.infra.mainnet.somnia.network")));
        vm.expectRevert(bytes("LaneDVNs: the RPC for 252 answers as another chain; set RPC_URL_252"));
        lane.exposedCheckChain(252);
    }

    // ── Test helpers ─────────────────────────────────────────────────────────────────────────

    function _oldStack() internal pure returns (string[] memory keys) {
        keys = new string[](4);
        keys[0] = "frax";
        keys[1] = "horizen";
        keys[2] = "lz";
        keys[3] = "nethermind";
    }

    function _newStack() internal pure returns (string[] memory keys) {
        keys = new string[](5);
        keys[0] = "frax";
        keys[1] = "horizen";
        keys[2] = "lz";
        keys[3] = "nethermind";
        keys[4] = "canary";
    }

    function _keys(string memory _key) internal pure returns (string[] memory keys) {
        keys = new string[](1);
        keys[0] = _key;
    }

    /// @dev A DVN's address on the sending or the receiving chain; "extra" is a DVN not on the lane.
    function _dvnOf(LaneDVNs.DvnPair[] memory _pairs, string memory _key, bool _onSender) internal pure returns (address) {
        if (keccak256(bytes(_key)) == keccak256("extra")) return address(0xbEEF);
        for (uint256 i; i < _pairs.length; ++i) {
            if (keccak256(bytes(_pairs[i].key)) == keccak256(bytes(_key))) {
                return _onSender ? _pairs[i].onSender : _pairs[i].onReceiver;
            }
        }
        revert(string.concat("no DVN ", _key, " on the lane"));
    }

    function _uln(
        LaneDVNs.DvnPair[] memory _pairs,
        bool _onSender,
        string[] memory _required,
        uint64 _confirmations,
        string[] memory _optional,
        uint8 _threshold
    ) internal pure returns (UlnConfig memory u) {
        u.confirmations = _confirmations;
        u.requiredDVNCount = uint8(_required.length);
        u.optionalDVNCount = uint8(_optional.length);
        u.optionalDVNThreshold = _threshold;
        u.requiredDVNs = new address[](_required.length);
        for (uint256 i; i < _required.length; ++i) {
            u.requiredDVNs[i] = _dvnOf(_pairs, _required[i], _onSender);
        }
        u.optionalDVNs = new address[](_optional.length);
        for (uint256 i; i < _optional.length; ++i) {
            u.optionalDVNs[i] = _dvnOf(_pairs, _optional[i], _onSender);
        }
    }

    function _path(string memory _file) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/", BATCHES, _file);
    }

    function _calls(string memory _file) internal view returns (LaneDVNs.Call[] memory calls) {
        bytes memory encoded = IVmLaneDVNs(address(vm)).parseJsonTypeArray(
            vm.readFile(_path(_file)), ".transactions", "WrittenTx(string data,string operation,string to,string value)"
        );
        LaneDVNs.WrittenTx[] memory txs = abi.decode(encoded, (LaneDVNs.WrittenTx[]));
        calls = new LaneDVNs.Call[](txs.length);
        for (uint256 i; i < txs.length; ++i) {
            calls[i] = LaneDVNs.Call({ name: "", to: vm.parseAddress(txs[i].to), data: vm.parseBytes(txs[i].data) });
        }
    }

    /// @dev Each setConfig of a committed batch sets the desired ULN config, in token-slot order.
    function _checkSetConfigs(string memory _file, uint256 _chain, uint256 _other, bool _send) internal {
        LaneDVNs.Call[] memory calls = _calls(_file);
        L0Config memory src = lane.exposedConfig(_chain);
        UlnConfig memory want = lane.exposedDesired(_chain, _other, _send);
        address[] memory ofts = lane.exposedChainPeers(_chain);
        for (uint256 i; i < 5; ++i) {
            assertEq(calls[i].to, src.endpoint, _file);
            assertEq(bytes4(calls[i].data), IMessageLibManager.setConfig.selector, _file);
            (address oapp, address lib, SetConfigParam[] memory params) =
                abi.decode(_withoutSelector(calls[i].data), (address, address, SetConfigParam[]));
            assertEq(oapp, ofts[i], _file);
            assertEq(lib, _send ? src.sendLib302 : src.receiveLib302, _file);
            assertEq(params.length, 1, _file);
            assertEq(params[0].eid, lane.exposedConfig(_other).eid, _file);
            assertEq(params[0].configType, 2, _file);
            assertEq(params[0].config, abi.encode(want), _file);
        }
    }

    function _checkBuilt(
        string memory _file,
        bool _send,
        uint256 _src,
        uint256 _dst,
        uint256[] memory _slots,
        uint32 _hopNumDvns
    ) internal {
        string memory doc = vm.readFile(_path(_file));
        uint256 createdAt = vm.parseJsonUint(doc, ".createdAt");
        (string memory json, string memory rel) =
            lane.exposedBuiltBatch(_send, _src, _dst, _slots, _hopNumDvns, createdAt, "somnia-canary");
        assertEq(rel, string.concat(BATCHES, _file), "the file a step writes");
        assertEq(json, doc, _file);
    }

    function _nonces(uint64 _sent, uint64 _committed, uint64[] memory _nilified, uint64[] memory _unverified)
        internal
        view
        returns (LaneDVNs.Nonces memory)
    {
        return lane.exposedClassify(_sent, _committed, _nilified, _unverified);
    }

    /// @dev The status line of a route into Somnia with these reads.
    function _progress(uint64 _sent, uint64 _committed, uint64[] memory _nilified, uint64[] memory _unverified)
        internal
        view
        returns (string memory)
    {
        return lane.exposedProgress(5031, _nonces(_sent, _committed, _nilified, _unverified));
    }

    /// @dev The nonzero ones of up to three nonces, in order.
    function _nonceArray(uint64 _a, uint64 _b, uint64 _c) internal pure returns (uint64[] memory list) {
        uint64[3] memory all = [_a, _b, _c];
        uint256 n;
        for (uint256 i; i < 3; ++i) {
            if (all[i] != 0) ++n;
        }
        list = new uint64[](n);
        n = 0;
        for (uint256 i; i < 3; ++i) {
            if (all[i] != 0) list[n++] = all[i];
        }
    }

    /// @dev `_n` topics, the first PacketSent's.
    function _topics(uint256 _n) internal pure returns (bytes32[] memory topics) {
        topics = new bytes32[](_n);
        for (uint256 i; i < _n; ++i) {
            topics[i] = i == 0 ? keccak256("PacketSent(bytes,bytes,address)") : keccak256(abi.encode(i));
        }
    }

    function _assertEntry(
        LaneDVNs.LogEntry memory _e,
        address _addr,
        bytes memory _data,
        bytes memory _logIndex,
        bytes32[] memory _topicList,
        bytes32 _txHash
    ) internal {
        assertEq(_e.addr, _addr, "address");
        assertEq(_e.blockHash, BLOCK, "blockHash");
        assertEq(_e.data, _data, "data");
        assertEq(_e.logIndex, _logIndex, "logIndex");
        assertEq(_e.topics.length, _topicList.length, "topics");
        for (uint256 i; i < _topicList.length; ++i) {
            assertEq(_e.topics[i], _topicList[i], "topic");
        }
        assertEq(_e.transactionHash, _txHash, "transactionHash");
    }

    function _word(bytes memory _b, uint256 _at) internal pure returns (uint256 value) {
        require(_at + 32 <= _b.length, "past the end");
        assembly {
            value := mload(add(add(_b, 32), _at))
        }
    }

    function _setWord(bytes memory _b, uint256 _at, uint256 _value) internal pure {
        require(_at + 32 <= _b.length, "past the end");
        assembly {
            mstore(add(add(_b, 32), _at), _value)
        }
    }

    function _assertOldStackPaid(LaneDVNs.Packet memory _p, uint256 _src, uint256 _dst) internal {
        L0Config memory src = lane.exposedConfig(_src);
        assertEq(_p.srcEid, src.eid);
        assertEq(_p.dstEid, lane.exposedConfig(_dst).eid);
        assertEq(_p.sendLib, src.sendLib302);
        address[] memory ofts = lane.exposedChainPeers(_src);
        address[] memory peers = lane.exposedChainPeers(_dst);
        address sender = address(uint160(uint256(_p.sender)));
        uint256 slot;
        while (slot < ofts.length && ofts[slot] != sender) ++slot;
        assertLt(slot, ofts.length, "sent by an OFT of the source");
        assertEq(_p.receiver, peers[slot], "to its peer");
        assertTrue(_p.paidKnown, "DVNFeePaid found");
        assertEq(_p.paidDvns.length, 4, "paid the four DVNs of the stack before the send step");
        LaneDVNs.DvnPair[] memory pairs = lane.exposedDvnPairs(_src, _dst);
        for (uint256 i; i < pairs.length; ++i) {
            bool canary = keccak256(bytes(pairs[i].key)) == keccak256("canary");
            assertEq(_has(_p.paidDvns, pairs[i].onSender), !canary, pairs[i].key);
        }
        for (uint256 i; i < _p.paidFees.length; ++i) {
            assertGt(_p.paidFees[i], 0);
        }
    }

    function _assertPaid(LaneDVNs.Packet memory _p, uint64 _nonce, address _dvn, uint256 _fee) internal {
        assertEq(_p.nonce, _nonce);
        assertTrue(_p.paidKnown);
        assertEq(_p.paidDvns.length, 1);
        assertEq(_p.paidDvns[0], _dvn);
        assertEq(_p.paidFees[0], _fee);
    }

    function _feeLog(address _lib, address _dvn, uint256 _fee, uint256 _logIndex)
        internal
        pure
        returns (LaneDVNs.TxLog memory)
    {
        address[] memory required = new address[](1);
        required[0] = _dvn;
        uint256[] memory fees = new uint256[](1);
        fees[0] = _fee;
        return LaneDVNs.TxLog({
            emitter: _lib,
            data: abi.encode(required, new address[](0), fees),
            logIndex: _logIndex,
            feePaid: true
        });
    }

    function _sentLog(address _lib, uint64 _nonce, uint256 _logIndex) internal pure returns (LaneDVNs.TxLog memory) {
        bytes memory payload =
            abi.encodePacked(uint8(1), _nonce, uint32(30255), bytes32(0), uint32(30380), bytes32(0), bytes32(0));
        return LaneDVNs.TxLog({
            emitter: address(0xE),
            data: abi.encode(payload, bytes(""), _lib),
            logIndex: _logIndex,
            feePaid: false
        });
    }

    /// @dev Safe v1.3.0 hash of a delegatecall transaction without refund.
    function _safeTxHash(uint256 _chainId, address _safe, address _to, bytes memory _data, uint256 _nonce)
        internal
        pure
        returns (bytes32)
    {
        bytes32 domain = keccak256(
            abi.encode(keccak256("EIP712Domain(uint256 chainId,address verifyingContract)"), _chainId, _safe)
        );
        bytes32 safeTx = keccak256(
            abi.encode(
                keccak256(
                    "SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)"
                ),
                _to,
                uint256(0),
                keccak256(_data),
                uint8(1),
                uint256(0),
                uint256(0),
                uint256(0),
                address(0),
                address(0),
                _nonce
            )
        );
        return keccak256(abi.encodePacked(bytes1(0x19), bytes1(0x01), domain, safeTx));
    }

    function _withoutSelector(bytes memory _data) internal pure returns (bytes memory args) {
        args = new bytes(_data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = _data[i + 4];
        }
    }

    function _has(address[] memory _list, address _a) internal pure returns (bool) {
        for (uint256 i; i < _list.length; ++i) {
            if (_list[i] == _a) return true;
        }
        return false;
    }
}
