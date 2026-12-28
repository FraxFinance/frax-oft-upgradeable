// SPDX-License-Identifier: ISC
pragma solidity ^0.8.22;

import { console } from "forge-std/console.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import {
    SetConfigParam,
    IMessageLibManager
} from "@fraxfinance/layerzero-v2-upgradeable/protocol/contracts/interfaces/IMessageLibManager.sol";
import { UlnConfig } from "@fraxfinance/layerzero-v2-upgradeable/messagelib/contracts/uln/UlnBase.sol";

import { BaseL0Script } from "scripts/BaseL0Script.sol";
import { L0Config, NUM_OFTS } from "scripts/L0Constants.sol";
import { SetDVNs } from "scripts/DeployFraxOFTProtocol/inherited/SetDVNs.s.sol";
import { LaneReads } from "scripts/ops/fix/FixDVNs/LaneReads.sol";

/// @dev `vm.rpc` against an explicit URL, and typed JSON parsing. The pinned forge-std declares neither.
interface IVmLaneDVNs {
    function rpc(string calldata url, string calldata method, string calldata params) external returns (bytes memory);

    function parseJsonTypeArray(string calldata json, string calldata key, string calldata typeDescription)
        external
        pure
        returns (bytes memory);
}

interface ILaneEndpoint {
    function delegates(address oapp) external view returns (address);

    function getSendLibrary(address sender, uint32 dstEid) external view returns (address);

    function getReceiveLibrary(address receiver, uint32 srcEid) external view returns (address lib, bool isDefault);

    function outboundNonce(address sender, uint32 dstEid, bytes32 receiver) external view returns (uint64);

    function inboundNonce(address receiver, uint32 srcEid, bytes32 sender) external view returns (uint64);

    function lazyInboundNonce(address receiver, uint32 srcEid, bytes32 sender) external view returns (uint64);

    function inboundPayloadHash(address receiver, uint32 srcEid, bytes32 sender, uint64 nonce)
        external
        view
        returns (bytes32);
}

interface ILaneUln {
    function getUlnConfig(address oapp, uint32 remoteEid) external view returns (UlnConfig memory);

    function getAppUlnConfig(address oapp, uint32 remoteEid) external view returns (UlnConfig memory);

    function hashLookup(bytes32 headerHash, bytes32 payloadHash, address dvn)
        external
        view
        returns (bool submitted, uint64 confirmations);
}

interface ILaneOApp {
    function peers(uint32 eid) external view returns (bytes32);
}

interface ILaneRemoteHop {
    function remoteHop(uint32 eid) external view returns (bytes32);

    function numDVNs() external view returns (uint32);

    function hasRole(bytes32 role, address account) external view returns (bool);

    function setNumDVNs(uint32 numDVNs) external;
}

interface ILaneMultiSend {
    function multiSend(bytes memory transactions) external payable;
}

/// @title Change the required DVN stack of one lane in two Safe steps
/// @notice A packet is verified by the DVNs its source's send config names, while the destination's receive config
///         decides which DVNs must have verified it. Making a new DVN required on both ends at once would strand every
///         packet already in flight, and every packet sent from the end that has not executed yet. So the change goes
///         out in two steps, each on both ends of the lane:
///         - `sendStep`: setConfig(oapp, SendUln302, ...), so every packet sent from then on pays the new stack;
///         - `receiveStep`: setConfig(oapp, ReceiveUln302, ...), so the new stack becomes required.
///         Execute the receive step only after the send step has executed on both chains, a packet sent after it in
///         each direction shows the new DVN verifying (`packet`), and every packet sent before it has been committed on
///         its destination (`status`). To back out, run the steps the other way round: receive first, then send. One
///         change either adds DVNs or removes them: to replace a DVN, add the new one (send, then receive), then remove
///         the old one (receive, then send).
///
///         The desired stack and confirmations come from config/dvn and config/confirmations through SetDVNs
///         (craftDvnStack, getConfirmations): one address per DVN set on both ends, sorted ascending, and the optional
///         DVN count pinned to NIL. The OFTs come from L0Constants and the chains from L0Config.json.
///
///         Each route is checked against live state, and if either end has a route to review nothing is written:
///         - no OFT in the token slot on this chain: skipped;
///         - peer 0: skipped, the route is retired (a sealed FPI lane, for example);
///         - peer is not the expected peer: NEEDS REVIEW;
///         - the library the OFT uses for the eid is not the one this step configures: NEEDS REVIEW;
///         - the other end's OFT does not use the 302 library whose config the ordering checks read: NEEDS REVIEW;
///         - the endpoint delegate is not the Safe that executes the batch: NEEDS REVIEW;
///         - config/confirmations has the receive end asking for more confirmations than the send end sends with:
///           NEEDS REVIEW;
///         - the app ULN config is already the desired one: nothing is emitted for it.
///         A step also warns when executing it now would leave packets waiting for a DVN, or for confirmations, that
///         their source does not provide: the receive step while the other end does not yet send what it will require,
///         or, when it makes the receive config stricter, while the other end has packets for it that are not
///         committed yet (a nonce the OApp nilified counts, however long ago); the send step while the other end
///         still requires what it stops sending (backing out). The receive step reads the other end's packets sent in
///         the same eth_call as the send config it checks, so once that config is the new one, the count includes
///         every packet sent before it. Where it looks for packets not committed, it also warns when the other end's
///         RPC answers fewer packets sent than are committed: that RPC is behind, so the run cannot tell. A dry run
///         also says whether its calls match the batch already written.
///
///         `receiveStep` with a hop DVN count also sets RemoteHopV2.numDVNs on the spoke end of a lane to Fraxtal.
///         quoteHop() multiplies the local DVN quote by it, and every spoke carries the DVN count of its lane to
///         Fraxtal there.
///
///         Every emitted call is eth_call'd from the Safe that executes it, then the whole batch is simulated the way
///         the Safe runs it: MultiSendCallOnly's code at the Safe's address, called with the batch. A route's payload
///         hashes, and its packets sent together with its send config, are read the same way, with LaneReads' code at
///         an empty address. The script reads the chains over
///         JSON-RPC (eth_chainId, eth_call, eth_getCode, and for `packet` eth_getTransactionReceipt and eth_getLogs)
///         instead of forking them, so chains forge cannot fork (Somnia) work the same way; run it without --rpc-url.
///         RPC_URL_<chainid> overrides a chain's L0Config RPC, and LANE_DVN_TOKENS (for example FRXUSD,SFRXUSD) limits
///         a run to some of the L0Constants token slots. See README.md.
contract LaneDVNs is SetDVNs, BaseL0Script {
    using Strings for uint256;

    enum Step {
        Send,
        Receive
    }

    struct Call {
        string name;
        address to;
        bytes data;
    }

    /// @dev A DVN config/dvn sets on both ends of a lane: its key, and its address on the sending and on the
    ///      receiving chain of the direction looked at.
    struct DvnPair {
        string key;
        address onSender;
        address onReceiver;
    }

    /// @dev One end of the lane in a step: `src` executes the batch, `dst` is the other end.
    struct LaneEnd {
        Step step;
        L0Config src;
        L0Config dst;
        /// @dev the library this step configures on src
        address lib;
        /// @dev the library on dst whose config the ordering checks read
        address peerLib;
        UlnConfig desired;
        /// @dev for the half of the route the ordering checks read: dst -> src in the receive step, src -> dst otherwise
        DvnPair[] pairs;
        address[] ofts;
        address[] remoteOfts;
        uint32 hopNumDvns;
        /// @dev the batch file, and its path from the repository root
        string name;
        string rel;
    }

    /// @dev One route's packets in one direction (see `_readHashes` and `_classify`). `nilified`: sent nonces whose
    ///      payload hash the receiving OApp nilified (every nilified one while `behind`); `nilifiedAhead`: nilified
    ///      before they were sent; `unverified`: past the inbound nonce, sent and not verified yet.
    struct Nonces {
        uint64 sent;
        uint64 committed;
        bool behind;
        uint64[] nilified;
        uint64[] nilifiedAhead;
        uint64[] unverified;
    }

    /// @dev One outbound path, read in one eth_call (LaneReads.sendSide): the packets sent, the send config in force
    ///      (merged with the default) and the OApp's own send config.
    struct SendSide {
        uint64 sent;
        UlnConfig inForce;
        UlnConfig app;
    }

    /// @dev One token's OFT on the chain looked at, and its peer on the other one.
    struct Route {
        string token;
        address oft;
        address remote;
    }

    /// @dev The fields of a written Safe batch transaction that the comparison reads.
    struct WrittenTx {
        string data;
        string operation;
        string to;
        string value;
    }

    /// @dev The fields of an eth_getLogs entry this script reads.
    struct LogEntry {
        address addr;
        bytes32 blockHash;
        bytes data;
        bytes logIndex;
        bytes32[] topics;
        bytes32 transactionHash;
    }

    /// @dev A PacketSent or DVNFeePaid log of one transaction.
    struct TxLog {
        address emitter;
        bytes data;
        uint256 logIndex;
        bool feePaid;
    }

    struct Packet {
        uint64 nonce;
        uint32 srcEid;
        bytes32 sender;
        uint32 dstEid;
        address receiver;
        bytes32 guid;
        bytes32 headerHash;
        bytes32 payloadHash;
        address sendLib;
        /// @dev whether its send library emitted DVNFeePaid for it; then paidDvns and paidFees hold what it paid
        bool paidKnown;
        address[] paidDvns;
        uint256[] paidFees;
    }

    /// @dev One packet and what the destination holds for it.
    struct PacketView {
        Packet p;
        L0Config src;
        L0Config dst;
        DvnPair[] pairs;
        /// @dev the destination's receive confirmations for the source
        uint64 need;
        UlnConfig current;
        string state;
        bool committed;
        /// @dev per pair: verified with at least `need` confirmations
        bool[] verified;
    }

    uint256 internal constant FRAXTAL_CHAIN_ID = 252;
    uint32 internal constant FRAXTAL_EID = 30255;
    uint32 internal constant CONFIG_TYPE_ULN = 2;
    /// @dev Same address on every spoke (CREATE2).
    address internal constant REMOTE_HOP_V2 = 0x0000006D38568b00B457580b734e0076C62de659;
    address internal constant FRAXTAL_HOP_V2 = 0x00000000e18aFc20Afe54d4B2C8688bB60c06B36;
    /// @dev MultiSendCallOnly v1.3.0, canonical deployment. The Safe tooling batches Fraxtal transactions through the
    ///      eip155 deployment 0xA1dabEF33b3B82c7814B6D82A79e50F4AC44102B, which runs the same code; Somnia only has
    ///      this one. The address changes the safeTxHash, not what the batch does.
    address internal constant MULTISEND_CALL_ONLY = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
    bytes32 internal constant DEFAULT_ADMIN_ROLE = 0x00;
    /// @dev What the endpoint stores for a nonce the OApp nilified.
    bytes32 internal constant NILIFIED = bytes32(type(uint256).max);
    /// @dev Where the eth_call that runs LaneReads puts its code, and how many nonces one scan call reads.
    address internal constant LANE_READS = address(uint160(uint256(keccak256("LaneDVNs.LaneReads"))));
    uint64 internal constant NONCE_SCAN_CHUNK = 500;
    bytes32 internal constant PACKET_SENT = keccak256("PacketSent(bytes,bytes,address)");
    bytes32 internal constant DVN_FEE_PAID = keccak256("DVNFeePaid(address[],address[],uint256[])");
    /// @dev The error a failing cheatcode reverts with.
    bytes4 internal constant CHEATCODE_ERROR = 0xeeaa9e6f;
    string internal constant GENERATED_DIR = "scripts/ops/fix/FixDVNs/generated";
    /// @dev Transport and node errors are retried, backing off up to a minute; a revert is an answer.
    uint256 internal constant RPC_ATTEMPTS = 8;

    mapping(uint256 => string) internal rpcUrl;

    /// @dev Per end of the lane: the calls of its batch.
    Call[][2] internal planned;
    // Collected while planning one end.
    string[] internal notes;
    string[] internal endWarnings;
    string[] internal blockedProblems;
    string[] internal blockedTokens;
    string[] internal pendingRoutes;
    string[] internal behindRoutes;
    string internal review;
    // Collected over a whole step.
    string[] internal reviews;
    string[] internal warnings;
    string[] internal existing;
    string[] internal stale;

    // ── Entry points ──────────────────────────────────────────────────────────────────────────

    /// @notice The send step on both ends of the lane: dry run, or with `_write` the batches in
    ///         generated/<_outDir>/evm/1-SetSendConfig-<chain>-to-<chain>.json.
    function sendStep(uint256 _chainA, uint256 _chainB, string memory _outDir, bool _write) public {
        _step(Step.Send, _chainA, _chainB, _outDir, 0, _write);
    }

    /// @notice The receive step on both ends of the lane, as `sendStep`, into 2-SetReceiveConfig-*.json. A nonzero
    ///         `_hopNumDvns` also sets RemoteHopV2.numDVNs on the spoke end of a lane to Fraxtal; it must be the
    ///         lane's DVN count.
    function receiveStep(uint256 _chainA, uint256 _chainB, string memory _outDir, uint32 _hopNumDvns, bool _write)
        public
    {
        _checkHopLane(_chainA, _chainB, _hopNumDvns);
        _step(Step.Receive, _chainA, _chainB, _outDir, _hopNumDvns, _write);
    }

    function _checkHopLane(uint256 _chainA, uint256 _chainB, uint32 _hopNumDvns) internal pure {
        require(
            _hopNumDvns == 0 || _chainA == FRAXTAL_CHAIN_ID || _chainB == FRAXTAL_CHAIN_ID,
            "LaneDVNs: a hop DVN count is only for a lane to Fraxtal (RemoteHopV2.numDVNs is a spoke's DVN count toward Fraxtal); pass 0"
        );
    }

    /// @notice Per direction: the source's send config and the destination's receive config (the two that govern
    ///         it) against the desired ones, and how many packets the destination has not committed yet.
    function status(uint256 _chainA, uint256 _chainB) public {
        _useLane(_chainA, _chainB);
        uint256[] memory tokens = _tokens();
        _statusDirection(_config(_chainA), _config(_chainB), tokens);
        _statusDirection(_config(_chainB), _config(_chainA), tokens);
        _gap();
        console.log(
            "Adding a DVN: the receive step on a chain waits until the other chain's send step has executed (its send"
        );
        console.log(
            "reads NEW on every route into the chain) and everything sent before it has committed: 'committed on' has"
        );
        console.log(
            "reached the 'sent' number of a reading right after that send step executed, with send NEW on the same line"
        );
        console.log(
            "(the two come from one read), and no nonce up to it is listed as nilified, ahead of sending or not; or a"
        );
        console.log(
            "reading with send NEW shows 'not committed 0'. Removing a DVN: the receive step goes first, without waiting"
        );
        console.log("for the send step.");
    }

    /// @notice What the source paid for each packet a send transaction on `_srcChainId` sent toward `_dstChainId`,
    ///         and which DVNs have verified it there. ReceiveUln302 deletes the entries of the receive config's DVNs
    ///         when it commits a packet, so after a commit only a DVN outside the receive config (the one the receive
    ///         step adds, before that step) keeps its entry.
    function packet(uint256 _srcChainId, uint256 _dstChainId, bytes32 _txHash) public {
        _useLane(_srcChainId, _dstChainId);
        PacketView memory v;
        v.src = _config(_srcChainId);
        v.dst = _config(_dstChainId);
        Packet[] memory packets = _sentPackets(v.src, _txHash);
        v.pairs = _dvnPairs(_srcChainId, _dstChainId);
        v.need = getConfirmations(v.dst, v.src, v.dst.receiveLib302);
        uint256 found;
        for (uint256 i; i < packets.length; ++i) {
            if (packets[i].dstEid != v.dst.eid) continue;
            ++found;
            v.p = packets[i];
            _reportPacket(v);
        }
        if (found == 0) {
            revert(string.concat("LaneDVNs: no PacketSent toward eid ", v.dst.eid.toString(), " in ", vm.toString(_txHash)));
        }
    }

    // ── Steps ─────────────────────────────────────────────────────────────────────────────────

    function _step(Step _s, uint256 _chainA, uint256 _chainB, string memory _outDir, uint32 _hopNumDvns, bool _write)
        internal
    {
        _useLane(_chainA, _chainB);
        _checkOutDir(_outDir);
        uint256[] memory tokens = _tokens();
        delete reviews;
        delete warnings;
        delete existing;
        delete stale;
        LaneEnd memory a = _laneEnd(_s, _chainA, _chainB, _hopNumDvns, _outDir);
        LaneEnd memory b = _laneEnd(_s, _chainB, _chainA, _hopNumDvns, _outDir);
        bool readyA = _runEnd(a, 0, tokens, _write);
        bool readyB = _runEnd(b, 1, tokens, _write);
        _finish(_write, readyA, readyB, a, b);
    }

    function _laneEnd(Step _s, uint256 _srcId, uint256 _dstId, uint32 _hopNumDvns, string memory _outDir)
        internal
        returns (LaneEnd memory e)
    {
        e.step = _s;
        e.src = _config(_srcId);
        e.dst = _config(_dstId);
        e.lib = _s == Step.Send ? e.src.sendLib302 : e.src.receiveLib302;
        e.peerLib = _s == Step.Send ? e.dst.receiveLib302 : e.dst.sendLib302;
        e.desired = _desiredUln(e.src, e.dst, e.lib);
        e.pairs = _s == Step.Send ? _dvnPairs(_srcId, _dstId) : _dvnPairs(_dstId, _srcId);
        e.ofts = _getChainPeers(_srcId);
        e.remoteOfts = _getChainPeers(_dstId);
        e.hopNumDvns = _hopNumDvns;
        e.name = string.concat(_s == Step.Send ? "1-SetSendConfig-" : "2-SetReceiveConfig-", _srcId.toString());
        e.name = string.concat(e.name, "-to-", _dstId.toString(), ".json");
        e.rel = string.concat(GENERATED_DIR, "/", _outDir, "/evm/", e.name);
    }

    /// @dev Plans, prints and simulates one end. True when its batch is ready to write.
    function _runEnd(LaneEnd memory _e, uint256 _slot, uint256[] memory _slots, bool _write) internal returns (bool) {
        _gap();
        console.log(_endHeader(_e));
        string memory path = string.concat(vm.projectRoot(), "/", _e.rel);
        bool written = vm.isFile(path);
        if (written) existing.push(_e.rel);
        string memory route = string.concat(_e.src.chainid.toString(), " -> ", _e.dst.chainid.toString(), ": ");
        if (!_planEnd(_e, _slot, _slots)) {
            string memory reason = review;
            reviews.push(string.concat(route, reason));
            console.log(string.concat("  NEEDS REVIEW: ", reason));
            return false;
        }
        _printNotes(route);
        Call[] memory calls = planned[_slot];
        if (calls.length == 0) {
            console.log("  nothing to change");
            if (written) stale.push(_e.rel);
            return false;
        }
        if (!_simulated(_e.src, calls, route)) return false;
        console.log(string.concat("  ", calls.length.toString(), " calls, each and the whole batch simulated from the Safe"));
        if (written) _compareWritten(path, _e, calls, _write, route);
        return true;
    }

    function _endHeader(LaneEnd memory _e) internal pure returns (string memory line) {
        line = string.concat(_e.name, "  (chain ", _e.src.chainid.toString(), ", Safe ", vm.toString(_e.src.delegate));
        line = string.concat(line, ", ", _e.step == Step.Send ? "sendLib302 " : "receiveLib302 ", vm.toString(_e.lib), ")");
    }

    function _printNotes(string memory _route) internal {
        for (uint256 i; i < notes.length; ++i) {
            console.log(notes[i]);
        }
        for (uint256 i; i < endWarnings.length; ++i) {
            string memory warning = endWarnings[i];
            console.log(string.concat("  WARNING: ", warning));
            warnings.push(string.concat(_route, warning));
        }
    }

    function _simulated(L0Config memory _src, Call[] memory _calls, string memory _route) internal returns (bool) {
        string[] memory failures = _simulate(_src, _calls);
        if (failures.length == 0) return true;
        console.log("  SIMULATION FAILED:");
        for (uint256 i; i < failures.length; ++i) {
            reviews.push(string.concat(_route, failures[i]));
            console.log(string.concat("    ", failures[i]));
        }
        return false;
    }

    function _compareWritten(
        string memory _path,
        LaneEnd memory _e,
        Call[] memory _calls,
        bool _write,
        string memory _route
    ) internal {
        if (_sameAsWritten(_path, _e.src.chainid, _calls)) {
            console.log(string.concat("  same calls as ", _e.rel));
        } else if (_write) {
            console.log(string.concat("  replaces ", _e.rel, ", whose calls differ"));
        } else {
            console.log(string.concat("  DIFFERS from ", _e.rel));
            warnings.push(
                string.concat(
                    _route,
                    _e.rel,
                    " differs from this run's calls (other arguments, or live state moved): do not propose it until that is understood"
                )
            );
        }
    }

    /// @dev Both ends of a step go out together: one end needing review writes neither.
    function _finish(bool _write, bool _readyA, bool _readyB, LaneEnd memory _a, LaneEnd memory _b) internal {
        if (reviews.length != 0) {
            _gap();
            console.log("NEEDS REVIEW, nothing was written:");
            for (uint256 i; i < reviews.length; ++i) {
                string memory reason = reviews[i];
                console.log(string.concat("  ", reason));
            }
            for (uint256 i; i < existing.length; ++i) {
                string memory rel = existing[i];
                console.log(string.concat("  ", rel, " is from an earlier run and was not updated"));
            }
            revert("LaneDVNs: NEEDS REVIEW, nothing was written");
        }
        if (_write) {
            if (_readyA) _writeBatch(_a, 0);
            if (_readyB) _writeBatch(_b, 1);
        } else if (_readyA || _readyB) {
            _gap();
            console.log("dry run: pass true as the last argument to write the batches");
        }
        for (uint256 i; i < stale.length; ++i) {
            string memory rel = stale[i];
            console.log(
                string.concat(
                    "WARNING: nothing is left to change on its chain, so ",
                    rel,
                    " (from an earlier run) is already in effect or out of date: do not propose it"
                )
            );
        }
        if (warnings.length == 0) return;
        _gap();
        console.log("Warnings:");
        for (uint256 i; i < warnings.length; ++i) {
            string memory warning = warnings[i];
            console.log(string.concat("  ", warning));
        }
    }

    function _writeBatch(LaneEnd memory _e, uint256 _slot) internal {
        string memory path = string.concat(vm.projectRoot(), "/", _e.rel);
        vm.createDir(_dirOf(path), true);
        vm.writeFile(path, _batchJson(_e.src.chainid, vm.unixTime(), planned[_slot]));
        console.log(string.concat("wrote ", _e.rel));
    }

    /// @dev The calls one end of the lane needs for this step, after checking every route. False, with `review` set,
    ///      when a route needs review.
    function _planEnd(LaneEnd memory _e, uint256 _slot, uint256[] memory _slots) internal returns (bool) {
        _resetEnd(_slot);
        bool ok = _e.step == Step.Send ? _confirmationsOk(_e.src, _e.dst) : _confirmationsOk(_e.dst, _e.src);
        if (!ok) return false;
        for (uint256 i; i < _slots.length; ++i) {
            if (!_planRoute(_e, _slot, _slots[i])) return false;
        }
        if (_e.hopNumDvns != 0 && _e.src.chainid != FRAXTAL_CHAIN_ID && !_planHop(_e, _slot)) return false;
        _addEndWarnings(_e);
        return true;
    }

    /// @dev Clears what planning the previous end collected.
    function _resetEnd(uint256 _slot) internal {
        delete planned[_slot];
        delete notes;
        delete endWarnings;
        delete blockedProblems;
        delete blockedTokens;
        delete pendingRoutes;
        delete behindRoutes;
        review = "";
    }

    /// @dev DVNs verify with the sender's send confirmations, and the receiver needs at least its own number. A
    ///      receive config asking for more than the sender sends with would never verify a packet.
    function _confirmationsOk(L0Config memory _sender, L0Config memory _receiver) internal returns (bool) {
        uint64 sends = getConfirmations(_sender, _receiver, _sender.sendLib302);
        uint64 needs = getConfirmations(_receiver, _sender, _receiver.receiveLib302);
        if (needs <= sends) return true;
        string memory reason =
            string.concat(_receiver.chainid.toString(), " needs ", uint256(needs).toString(), " confirmations from ");
        return _needsReview(
            string.concat(reason, _sender.chainid.toString(), ", which sends with ", uint256(sends).toString())
        );
    }

    function _planRoute(LaneEnd memory _e, uint256 _slot, uint256 _token) internal returns (bool) {
        Route memory r = _routeOf(_e, _token);
        if (r.oft == address(0)) {
            notes.push(string.concat("  ", _pad(r.token, 8), " no OFT on ", _e.src.chainid.toString(), ", skipped"));
            return true;
        }
        bytes32 peer = _peer(_e.src.chainid, r.oft, uint32(_e.dst.eid));
        if (peer == bytes32(0)) {
            notes.push(string.concat(_routeLabel(r), "peer 0 toward ", _e.dst.eid.toString(), ", route retired, skipped"));
            return true;
        }
        if (peer != _peerOf(r.remote)) return _needsReview(_peerMismatch(_e, r, peer));
        if (!_wiringOk(_e, r)) return false;
        if (_e.step == Step.Send) {
            _orderingCheck(_e, r, _ulnConfig(_e.dst.chainid, _e.peerLib, r.remote, uint32(_e.src.eid)));
            _configChange(_e, _slot, r);
            return true;
        }
        uint64 committed = _inboundNonce(_e.src, r.oft, uint32(_e.dst.eid), _peerOf(r.remote));
        SendSide memory theirs = _sendSide(_e.dst, _e.peerLib, r.remote, uint32(_e.src.eid), _peerOf(r.oft));
        _orderingCheck(_e, r, theirs.inForce);
        if (_configChange(_e, _slot, r)) _pendingCheck(_e, r, theirs.sent, committed);
        return true;
    }

    function _routeOf(LaneEnd memory _e, uint256 _token) internal pure returns (Route memory) {
        return Route({ token: _tokenName(_token), oft: _e.ofts[_token], remote: _e.remoteOfts[_token] });
    }

    function _routeLabel(Route memory _r) internal pure returns (string memory) {
        return string.concat("  ", _pad(_r.token, 8), " ", vm.toString(_r.oft), ": ");
    }

    function _peerMismatch(LaneEnd memory _e, Route memory _r, bytes32 _peerFound)
        internal
        pure
        returns (string memory m)
    {
        m = string.concat(_r.token, " ", vm.toString(_r.oft), ": peer ", vm.toString(_peerFound));
        m = string.concat(m, " toward ", _e.dst.eid.toString(), ", expected ", vm.toString(_peerOf(_r.remote)));
    }

    /// @dev The endpoint delegate is the Safe, the OFT uses the library this step configures, and the other end's OFT
    ///      uses the 302 library whose config the ordering checks read.
    function _wiringOk(LaneEnd memory _e, Route memory _r) internal returns (bool) {
        address delegate =
            _readAddress(_e.src.chainid, _e.src.endpoint, abi.encodeCall(ILaneEndpoint.delegates, (_r.oft)));
        if (delegate != _e.src.delegate) {
            string memory m = string.concat(_r.token, " ", vm.toString(_r.oft), ": endpoint delegate ", vm.toString(delegate));
            return _needsReview(string.concat(m, ", expected the Safe ", vm.toString(_e.src.delegate)));
        }
        address inUse = _e.step == Step.Send
            ? _sendLibrary(_e.src, _r.oft, uint32(_e.dst.eid))
            : _receiveLibrary(_e.src, _r.oft, uint32(_e.dst.eid));
        if (inUse != _e.lib) return _needsReview(_libraryMismatch(_e, _r, inUse));
        address peerLib = _e.step == Step.Send
            ? _receiveLibrary(_e.dst, _r.remote, uint32(_e.src.eid))
            : _sendLibrary(_e.dst, _r.remote, uint32(_e.src.eid));
        if (peerLib != _e.peerLib) return _needsReview(_peerLibraryMismatch(_e, _r, peerLib));
        return true;
    }

    function _libraryMismatch(LaneEnd memory _e, Route memory _r, address _inUse)
        internal
        pure
        returns (string memory m)
    {
        m = string.concat(_r.token, " ", vm.toString(_r.oft), ": ", _e.step == Step.Send ? "send" : "receive");
        m = string.concat(m, " library toward ", _e.dst.eid.toString(), " is ", vm.toString(_inUse));
        m = string.concat(m, ", not ", vm.toString(_e.lib));
    }

    function _peerLibraryMismatch(LaneEnd memory _e, Route memory _r, address _peerLib)
        internal
        pure
        returns (string memory m)
    {
        m = string.concat(_r.token, " ", vm.toString(_r.remote), " on ", _e.dst.chainid.toString());
        m = string.concat(m, ": ", _e.step == Step.Send ? "receive" : "send", " library toward ", _e.src.eid.toString());
        m = string.concat(m, " is ", vm.toString(_peerLib), ", not ", vm.toString(_e.peerLib));
    }

    /// @dev `_theirs`: the other end's config in force (getUlnConfig, merged with the default) for the other half of
    ///      this route, its receive config when this step sets a send config and its send config otherwise. In the
    ///      receive step it comes from the same read as the packets the other end has sent, so when it already sends
    ///      what this step will require, that count includes every packet it sent before its send step.
    function _orderingCheck(LaneEnd memory _e, Route memory _r, UlnConfig memory _theirs) internal {
        string memory problems =
            _e.step == Step.Send ? _unmet(_theirs, _e.desired, _e.pairs) : _unmet(_e.desired, _theirs, _e.pairs);
        if (bytes(problems).length == 0) return;
        for (uint256 i; i < blockedProblems.length; ++i) {
            if (_eq(blockedProblems[i], problems)) {
                blockedTokens[i] = string.concat(blockedTokens[i], ", ", _r.token);
                return;
            }
        }
        blockedProblems.push(problems);
        blockedTokens.push(_r.token);
    }

    /// @dev Plans the route's setConfig unless its config is already the desired one, and says whether it did.
    ///      getAppUlnConfig returns the app's own config, not merged with the default.
    function _configChange(LaneEnd memory _e, uint256 _slot, Route memory _r) internal returns (bool) {
        UlnConfig memory current = _appUlnConfig(_e.src.chainid, _e.lib, _r.oft, uint32(_e.dst.eid));
        if (_sameUln(current, _e.desired)) {
            notes.push(string.concat(_routeLabel(_r), "already ", _showUln(_e.desired), ", nothing to do"));
            return false;
        }
        planned[_slot].push(_setConfigCall(_e, _r));
        notes.push(string.concat(_routeLabel(_r), _showUln(current)));
        notes.push(string.concat("  ", _pad("", 8), " ", _pad("", 42), "  -> ", _showUln(_e.desired)));
        return true;
    }

    function _setConfigCall(LaneEnd memory _e, Route memory _r) internal pure returns (Call memory) {
        bytes memory config = abi.encode(_e.desired);
        require(_sameUln(abi.decode(config, (UlnConfig)), _e.desired), "LaneDVNs: ULN config encoding does not round-trip");
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam({ eid: uint32(_e.dst.eid), configType: CONFIG_TYPE_ULN, config: config });
        bytes memory data = abi.encodeCall(IMessageLibManager.setConfig, (_r.oft, _e.lib, params));
        return Call({ name: string.concat("setConfig ", _r.token), to: _e.src.endpoint, data: data });
    }

    /// @dev A packet commits under the receive config in force when it commits, so one the other end sent before its
    ///      send step, still uncommitted, would wait forever under a stricter config. `_sent`: the other end's packets
    ///      sent on this route, read with its send config (see `_orderingCheck`) after `_committed`, this end's inbound
    ///      nonce.
    function _pendingCheck(LaneEnd memory _e, Route memory _r, uint64 _sent, uint64 _committed) internal {
        UlnConfig memory inForce = _ulnConfig(_e.src.chainid, _e.lib, _r.oft, uint32(_e.dst.eid));
        if (!_tightens(_e.desired, inForce)) return;
        Nonces memory n = _readHashes(_e.src, _r.oft, uint32(_e.dst.eid), _peerOf(_r.remote), _sent, _committed);
        (string memory pending, string memory behind) = _waiting(_r.token, n);
        if (bytes(pending).length != 0) pendingRoutes.push(pending);
        if (bytes(behind).length != 0) behindRoutes.push(behind);
    }

    /// @dev For one route: the packets not committed yet, nilified ones included, and whether the source RPC is behind.
    ///      Each is empty when there is nothing to say.
    function _waiting(string memory _token, Nonces memory _n)
        internal
        pure
        returns (string memory pending, string memory behind)
    {
        if (_n.behind) {
            behind = string.concat(_token, " sent ", uint256(_n.sent).toString(), ", committed ");
            behind = string.concat(behind, uint256(_n.committed).toString());
        }
        uint256 count = _notCommitted(_n);
        if (count == 0) return (pending, behind);
        pending = string.concat(_token, " ", count.toString(), " from nonce ", _firstNotCommitted(_n).toString());
        if (_n.nilified.length != 0) pending = string.concat(pending, ", nilified ", _nonceList(_n.nilified));
    }

    /// @dev The packets sent that are not committed: the nilified ones, and those past the inbound nonce not verified
    ///      yet. One committed past a nonce not verified yet is committed.
    function _notCommitted(Nonces memory _n) internal pure returns (uint256) {
        return _n.nilified.length + _n.unverified.length;
    }

    /// @dev The lowest of them, when there is one.
    function _firstNotCommitted(Nonces memory _n) internal pure returns (uint256) {
        if (_n.unverified.length == 0) return _n.nilified[0];
        if (_n.nilified.length == 0 || _n.unverified[0] < _n.nilified[0]) return _n.unverified[0];
        return _n.nilified[0];
    }

    /// @dev Up to eight nonces, then how many more.
    function _nonceList(uint64[] memory _list) internal pure returns (string memory text) {
        uint256 shown = _list.length < 8 ? _list.length : 8;
        for (uint256 i; i < shown; ++i) {
            text = string.concat(text, i == 0 ? "" : " ", uint256(_list[i]).toString());
        }
        if (_list.length > shown) text = string.concat(text, " and ", (_list.length - shown).toString(), " more");
    }

    function _planHop(LaneEnd memory _e, uint256 _slot) internal returns (bool) {
        if (_e.hopNumDvns != _e.desired.requiredDVNCount) {
            string memory m = string.concat("hop DVN count ", uint256(_e.hopNumDvns).toString(), " differs from the lane's ");
            return _needsReview(string.concat(m, uint256(_e.desired.requiredDVNCount).toString(), " required DVNs"));
        }
        string memory hop = vm.toString(REMOTE_HOP_V2);
        if (_code(_e.src.chainid, REMOTE_HOP_V2).length == 0) {
            return _needsReview(string.concat("no RemoteHopV2 at ", hop, " on ", _e.src.chainid.toString()));
        }
        bytes32 remote = abi.decode(
            _read(_e.src.chainid, REMOTE_HOP_V2, abi.encodeCall(ILaneRemoteHop.remoteHop, (FRAXTAL_EID))), (bytes32)
        );
        if (remote != _peerOf(FRAXTAL_HOP_V2)) {
            string memory m = string.concat("RemoteHopV2 on ", _e.src.chainid.toString(), " points to ", vm.toString(remote));
            return _needsReview(string.concat(m, " for Fraxtal, not ", vm.toString(FRAXTAL_HOP_V2)));
        }
        if (!_hopAdmin(_e.src)) {
            return _needsReview(string.concat(vm.toString(_e.src.delegate), " lacks DEFAULT_ADMIN_ROLE on RemoteHopV2 ", hop));
        }
        uint256 current =
            abi.decode(_read(_e.src.chainid, REMOTE_HOP_V2, abi.encodeCall(ILaneRemoteHop.numDVNs, ())), (uint256));
        string memory wanted = uint256(_e.hopNumDvns).toString();
        if (current == _e.hopNumDvns) {
            notes.push(string.concat("  RemoteHopV2 ", hop, ": numDVNs already ", wanted));
            return true;
        }
        planned[_slot].push(_setNumDvnsCall(_e.hopNumDvns));
        notes.push(string.concat("  RemoteHopV2 ", hop, ": numDVNs ", current.toString(), " -> ", wanted));
        return true;
    }

    function _setNumDvnsCall(uint32 _numDvns) internal pure returns (Call memory) {
        return Call({ name: "setNumDVNs", to: REMOTE_HOP_V2, data: abi.encodeCall(ILaneRemoteHop.setNumDVNs, (_numDvns)) });
    }

    function _hopAdmin(L0Config memory _src) internal returns (bool) {
        bytes memory raw =
            _read(_src.chainid, REMOTE_HOP_V2, abi.encodeCall(ILaneRemoteHop.hasRole, (DEFAULT_ADMIN_ROLE, _src.delegate)));
        return abi.decode(raw, (uint256)) == 1;
    }

    function _addEndWarnings(LaneEnd memory _e) internal {
        for (uint256 i; i < blockedProblems.length; ++i) {
            endWarnings.push(_e.step == Step.Send ? _sendBlocked(_e, i) : _receiveBlocked(_e, i));
        }
        if (pendingRoutes.length != 0) endWarnings.push(_pendingWarning(_e));
        if (behindRoutes.length != 0) endWarnings.push(_behindWarning(_e));
    }

    function _sendBlocked(LaneEnd memory _e, uint256 _i) internal view returns (string memory m) {
        string memory src = _e.src.chainid.toString();
        string memory dst = _e.dst.chainid.toString();
        string memory problems = blockedProblems[_i];
        string memory tokens = blockedTokens[_i];
        m = string.concat(dst, " requires ", problems, " for packets from ", src);
        m = string.concat(m, " that this send config does not provide (", tokens, "): execute ", dst, "'s receive step first");
    }

    function _receiveBlocked(LaneEnd memory _e, uint256 _i) internal view returns (string memory m) {
        string memory dst = _e.dst.chainid.toString();
        string memory problems = blockedProblems[_i];
        string memory tokens = blockedTokens[_i];
        m = string.concat("packets from ", dst, " do not get ", problems, " yet (", tokens, "): ");
        m = string.concat(m, "execute this batch only after ", dst, "'s send step has executed and everything ", dst);
        m = string.concat(m, " sent before it has committed (`status`); run this step again then, as a dry run");
    }

    function _pendingWarning(LaneEnd memory _e) internal view returns (string memory m) {
        string memory src = _e.src.chainid.toString();
        string memory dst = _e.dst.chainid.toString();
        m = string.concat(dst, " has packets for ", src, " that are not committed yet (", _join(pendingRoutes, ", "), "): ");
        m = string.concat(
            m,
            "any sent before ",
            dst,
            "'s send step executed would not commit under this batch's config, so execute it only once every packet sent before that send step is committed (`status`)"
        );
    }

    function _behindWarning(LaneEnd memory _e) internal view returns (string memory m) {
        string memory src = _e.src.chainid.toString();
        string memory dst = _e.dst.chainid.toString();
        m = string.concat("the RPC for ", dst, " is behind: it answers fewer packets sent than ", src);
        m = string.concat(m, " has committed (", _join(behindRoutes, ", "), "), so this run cannot tell whether the packets ");
        m = string.concat(m, dst, " sent before its send step executed are all committed; run this step again, with RPC_URL_");
        m = string.concat(m, dst, " set to another node if this stays (it also stays while the OFT on ", src);
        m = string.concat(m, " has skipped a nonce ", dst, " has not sent yet)");
    }

    function _needsReview(string memory _reason) internal returns (bool) {
        review = _reason;
        return false;
    }

    // ── Desired config, as SetDVNs builds it ──────────────────────────────────────────────────

    function _desiredUln(L0Config memory _src, L0Config memory _dst, address _lib)
        internal
        returns (UlnConfig memory desired)
    {
        address[] memory stack = craftDvnStack(_src.chainid, _dst.chainid);
        desired.confirmations = getConfirmations(_src, _dst, _lib);
        desired.requiredDVNCount = uint8(stack.length);
        desired.optionalDVNCount = NIL_DVN_COUNT;
        desired.optionalDVNThreshold = 0;
        desired.requiredDVNs = stack;
        desired.optionalDVNs = new address[](0);
    }

    /// @dev Every DVN config/dvn sets on both ends of the lane, in DvnStack order.
    function _dvnPairs(uint256 _sender, uint256 _receiver) internal returns (DvnPair[] memory pairs) {
        craftDvnStack(_sender, _receiver); // the same both-ends check as SetDVNs
        DvnStack memory sending = getDvnStack(_sender, _receiver);
        DvnStack memory receiving = getDvnStack(_receiver, _sender);
        pairs = new DvnPair[](7);
        uint256 n;
        for (uint256 i; i < 7; ++i) {
            if (_dvnAt(sending, i) == address(0)) continue;
            pairs[n++] = DvnPair({ key: _dvnKey(i), onSender: _dvnAt(sending, i), onReceiver: _dvnAt(receiving, i) });
        }
        assembly {
            mstore(pairs, n)
        }
    }

    function _dvnAt(DvnStack memory _s, uint256 _i) internal pure returns (address) {
        if (_i == 0) return _s.bcwGroup;
        if (_i == 1) return _s.canary;
        if (_i == 2) return _s.frax;
        if (_i == 3) return _s.horizen;
        if (_i == 4) return _s.lz;
        if (_i == 5) return _s.nethermind;
        return _s.stargate;
    }

    function _dvnKey(uint256 _i) internal pure returns (string memory) {
        if (_i == 0) return "bcwGroup";
        if (_i == 1) return "canary";
        if (_i == 2) return "frax";
        if (_i == 3) return "horizen";
        if (_i == 4) return "lz";
        if (_i == 5) return "nethermind";
        return "stargate";
    }

    /// @dev What `_receive` needs that a packet sent under `_send` does not get: such a packet could never commit.
    ///      `_pairs` are for that sender and receiver; a DVN config/dvn does not know shows as its address.
    function _unmet(UlnConfig memory _receive, UlnConfig memory _send, DvnPair[] memory _pairs)
        internal
        pure
        returns (string memory problems)
    {
        string[] memory paid = _paidLabels(_send, _pairs);
        for (uint256 i; i < _receive.requiredDVNs.length; ++i) {
            string memory needed = _label(_receive.requiredDVNs[i], _pairs, false);
            if (!_contains(paid, needed)) problems = _append(problems, needed);
        }
        problems = _append(problems, _optionalShortfall(_receive, paid, _pairs));
        if (_send.confirmations < _receive.confirmations) {
            string memory c = string.concat(uint256(_receive.confirmations).toString(), " confirmations (sent with ");
            problems = _append(problems, string.concat(c, uint256(_send.confirmations).toString(), ")"));
        }
    }

    function _paidLabels(UlnConfig memory _send, DvnPair[] memory _pairs) internal pure returns (string[] memory paid) {
        uint256 required = _send.requiredDVNs.length;
        paid = new string[](required + _send.optionalDVNs.length);
        for (uint256 i; i < required; ++i) {
            paid[i] = _label(_send.requiredDVNs[i], _pairs, true);
        }
        for (uint256 i; i < _send.optionalDVNs.length; ++i) {
            paid[required + i] = _label(_send.optionalDVNs[i], _pairs, true);
        }
    }

    function _optionalShortfall(UlnConfig memory _receive, string[] memory _paid, DvnPair[] memory _pairs)
        internal
        pure
        returns (string memory)
    {
        string[] memory optional = new string[](_receive.optionalDVNs.length);
        uint256 optionalPaid;
        for (uint256 i; i < optional.length; ++i) {
            optional[i] = _label(_receive.optionalDVNs[i], _pairs, false);
            if (_contains(_paid, optional[i])) ++optionalPaid;
        }
        if (_receive.optionalDVNThreshold <= optionalPaid) return "";
        return string.concat(
            uint256(_receive.optionalDVNThreshold).toString(), " of the optional ", _join(optional, ", ")
        );
    }

    /// @dev The key of the last pair with this address.
    function _label(address _dvn, DvnPair[] memory _pairs, bool _onSender) internal pure returns (string memory) {
        for (uint256 i = _pairs.length; i > 0; --i) {
            if ((_onSender ? _pairs[i - 1].onSender : _pairs[i - 1].onReceiver) == _dvn) return _pairs[i - 1].key;
        }
        return vm.toString(_dvn);
    }

    /// @dev Whether receive config `_new` can refuse a packet that receive config `_old`, on the same chain, accepts.
    function _tightens(UlnConfig memory _new, UlnConfig memory _old) internal pure returns (bool) {
        for (uint256 i; i < _new.requiredDVNs.length; ++i) {
            if (!_has(_old.requiredDVNs, _new.requiredDVNs[i])) return true;
        }
        if (_new.confirmations > _old.confirmations) return true;
        if (_new.optionalDVNThreshold == 0) return false;
        bool sameOptional = true;
        for (uint256 i; i < _new.optionalDVNs.length; ++i) {
            if (!_has(_old.optionalDVNs, _new.optionalDVNs[i])) sameOptional = false;
        }
        for (uint256 i; i < _old.optionalDVNs.length; ++i) {
            if (!_has(_new.optionalDVNs, _old.optionalDVNs[i])) sameOptional = false;
        }
        return !(sameOptional && _new.optionalDVNThreshold <= _old.optionalDVNThreshold);
    }

    function _sameUln(UlnConfig memory _a, UlnConfig memory _b) internal pure returns (bool) {
        return keccak256(abi.encode(_a)) == keccak256(abi.encode(_b));
    }

    function _showUln(UlnConfig memory _u) internal pure returns (string memory shown) {
        shown = string.concat("confs=", uint256(_u.confirmations).toString(), " required=", uint256(_u.requiredDVNCount).toString());
        shown = string.concat(shown, " optional=", uint256(_u.optionalDVNCount).toString(), "/");
        shown = string.concat(shown, uint256(_u.optionalDVNThreshold).toString(), " [", _addresses(_u.requiredDVNs), "]");
        if (_u.optionalDVNs.length != 0) shown = string.concat(shown, " opt[", _addresses(_u.optionalDVNs), "]");
    }

    // ── Simulation and batch files ────────────────────────────────────────────────────────────

    /// @dev Each call from the Safe, then the batch as the Safe executes it: a delegatecall into MultiSendCallOnly,
    ///      run here as MultiSendCallOnly's code at the Safe's address.
    function _simulate(L0Config memory _src, Call[] memory _calls) internal returns (string[] memory failures) {
        failures = new string[](_calls.length + 1);
        uint256 n;
        for (uint256 i; i < _calls.length; ++i) {
            (bool reverted, string memory err) =
                _tryCall(_src.chainid, _callParams(_src.delegate, _calls[i].to, _calls[i].data, ""));
            if (!reverted) continue;
            failures[n++] = string.concat(_calls[i].name, " from ", vm.toString(_src.delegate), " reverted: ", err);
        }
        if (n == 0) {
            string memory batchFailure = _batchFailure(_src, _calls);
            if (bytes(batchFailure).length != 0) failures[n++] = batchFailure;
        }
        assembly {
            mstore(failures, n)
        }
    }

    function _batchFailure(L0Config memory _src, Call[] memory _calls) internal returns (string memory) {
        bytes memory code = _code(_src.chainid, MULTISEND_CALL_ONLY);
        if (code.length == 0) {
            return string.concat(
                "no MultiSendCallOnly at ", vm.toString(MULTISEND_CALL_ONLY), " on ", _src.chainid.toString()
            );
        }
        // MultiSendCallOnly refuses a delegatecall entry, while a Safe without a fallback handler accepts any call, so a
        // node that ignored the code override would let this pass and run no batch at all.
        bytes memory refused =
            abi.encodeCall(ILaneMultiSend.multiSend, (abi.encodePacked(uint8(1), address(0), uint256(0), uint256(0))));
        (bool reverted, string memory err) =
            _tryCall(_src.chainid, _callParams(_src.delegate, _src.delegate, refused, code));
        if (!reverted) {
            return string.concat(
                "the RPC for ", _src.chainid.toString(), " ignored the code override, so the batch could not be simulated"
            );
        }
        bytes memory batch = abi.encodeCall(ILaneMultiSend.multiSend, (_pack(_calls)));
        (reverted, err) = _tryCall(_src.chainid, _callParams(_src.delegate, _src.delegate, batch, code));
        if (!reverted) return "";
        return string.concat("multiSend via delegatecall from ", vm.toString(_src.delegate), " failed: ", err);
    }

    /// @dev MultiSend's encoding: per call the operation (0, a call), target, value, data length and data.
    function _pack(Call[] memory _calls) internal pure returns (bytes memory packed) {
        for (uint256 i; i < _calls.length; ++i) {
            packed = abi.encodePacked(
                packed, uint8(0), _calls[i].to, uint256(0), uint256(_calls[i].data.length), _calls[i].data
            );
        }
    }

    /// @dev The Safe Transaction Builder document, laid out as the batches in generated/ are.
    function _batchJson(uint256 _chainId, uint256 _createdAt, Call[] memory _calls)
        internal
        pure
        returns (string memory doc)
    {
        doc = string.concat('{\n  "chainId": ', _chainId.toString(), ',\n  "createdAt": ', _createdAt.toString());
        doc = string.concat(
            doc, ',\n  "meta": {\n    "description": "",\n    "name": "Transactions Batch"\n  },\n  "transactions": [\n'
        );
        for (uint256 i; i < _calls.length; ++i) {
            doc = string.concat(doc, '    {\n      "data": "', vm.toString(_calls[i].data), '",\n      "operation": "0",\n');
            doc = string.concat(doc, '      "to": "', vm.toString(_calls[i].to), '",\n      "value": "0"\n    }');
            doc = string.concat(doc, i + 1 == _calls.length ? "\n" : ",\n");
        }
        doc = string.concat(doc, '  ],\n  "version": "1.0"\n}\n');
    }

    /// @dev Whether the batch file at `_path` holds exactly these calls for this chain: its chain id, and each
    ///      transaction's to, data, value and operation. Other fields (createdAt, meta, version) are not compared;
    ///      a compared field that is missing or holds anything else reads as a difference.
    function _sameAsWritten(string memory _path, uint256 _chainId, Call[] memory _calls) internal view returns (bool) {
        string memory doc = vm.readFile(_path);
        try vm.parseJsonUint(doc, ".chainId") returns (uint256 chainId) {
            if (chainId != _chainId) return false;
        } catch {
            return false;
        }
        WrittenTx[] memory written;
        try IVmLaneDVNs(address(vm)).parseJsonTypeArray(
            doc, ".transactions", "WrittenTx(string data,string operation,string to,string value)"
        ) returns (bytes memory encoded) {
            written = abi.decode(encoded, (WrittenTx[]));
        } catch {
            return false;
        }
        if (written.length != _calls.length) return false;
        for (uint256 i; i < _calls.length; ++i) {
            if (!_sameTx(written[i], _calls[i])) return false;
        }
        return true;
    }

    function _sameTx(WrittenTx memory _w, Call memory _c) internal pure returns (bool) {
        return _eq(_lower(_w.to), _lower(vm.toString(_c.to))) && _eq(_lower(_w.data), vm.toString(_c.data))
            && _eq(_w.value, "0") && _eq(_w.operation, "0");
    }

    // ── Status ────────────────────────────────────────────────────────────────────────────────

    function _statusDirection(L0Config memory _src, L0Config memory _dst, uint256[] memory _slots) internal {
        _gap();
        console.log(string.concat(_src.chainid.toString(), " -> ", _dst.chainid.toString()));
        for (uint256 i; i < _slots.length; ++i) {
            console.log(_statusLine(_src, _dst, _slots[i]));
        }
    }

    function _statusLine(L0Config memory _src, L0Config memory _dst, uint256 _token) internal returns (string memory) {
        Route memory r = Route({
            token: _tokenName(_token),
            oft: _getChainPeers(_src.chainid)[_token],
            remote: _getChainPeers(_dst.chainid)[_token]
        });
        string memory line = string.concat("  ", _pad(r.token, 8));
        if (r.oft == address(0)) return string.concat(line, " no OFT on ", _src.chainid.toString());
        bytes32 peer = _peer(_src.chainid, r.oft, uint32(_dst.eid));
        if (peer == bytes32(0)) return string.concat(line, " retired (peer 0)");
        if (peer != _peerOf(r.remote)) {
            line = string.concat(line, " peer ", vm.toString(peer), ", expected ", vm.toString(_peerOf(r.remote)));
            return string.concat(line, ": not read");
        }
        uint64 committed = _inboundNonce(_dst, r.remote, uint32(_src.eid), _peerOf(r.oft));
        SendSide memory sending = _sendSide(_src, _src.sendLib302, r.oft, uint32(_dst.eid), _peerOf(r.remote));
        line = string.concat(line, "  ", _configState(_src, _dst, _src.sendLib302, sending.app));
        UlnConfig memory receiving = _appUlnConfig(_dst.chainid, _dst.receiveLib302, r.remote, uint32(_src.eid));
        line = string.concat(line, "  ", _configState(_dst, _src, _dst.receiveLib302, receiving));
        Nonces memory n = _readHashes(_dst, r.remote, uint32(_src.eid), _peerOf(r.oft), sending.sent, committed);
        return string.concat(line, "  ", _progress(_dst.chainid, n));
    }

    /// @dev `_chain`'s own config `_current` in `_lib` for the path to or from `_other`, against the desired one. The
    ///      send config comes from the same read as the packets sent next to it.
    function _configState(L0Config memory _chain, L0Config memory _other, address _lib, UlnConfig memory _current)
        internal
        returns (string memory state)
    {
        bool send = _lib == _chain.sendLib302;
        bool desired = _sameUln(_current, _desiredUln(_chain, _other, _lib));
        state = string.concat(_chain.chainid.toString(), send ? " send: " : " receive: ", desired ? "NEW" : "old");
        state = string.concat(state, " (", uint256(_current.requiredDVNCount).toString(), " DVNs, ");
        state = string.concat(state, uint256(_current.confirmations).toString(), " confs)");
    }

    function _progress(uint256 _dstChainId, Nonces memory _n) internal pure returns (string memory read) {
        read = string.concat("sent ", uint256(_n.sent).toString(), ", committed on ", _dstChainId.toString(), " ");
        read = string.concat(read, uint256(_n.committed).toString());
        if (_n.behind) {
            read = string.concat(read, ", the source RPC is behind: read again");
        } else {
            uint256 count = _notCommitted(_n);
            read = string.concat(read, ", not committed ", count.toString());
            if (count != 0) read = string.concat(read, " (first nonce ", _firstNotCommitted(_n).toString(), ")");
        }
        if (_n.nilified.length != 0) read = string.concat(read, ", nilified ", _nonceList(_n.nilified));
        if (_n.nilifiedAhead.length != 0) {
            read = string.concat(read, ", nilified ahead of sending ", _nonceList(_n.nilifiedAhead));
        }
    }

    // ── Packet ────────────────────────────────────────────────────────────────────────────────

    /// @dev Every PacketSent of the transaction, with what its source paid.
    function _sentPackets(L0Config memory _src, bytes32 _txHash) internal returns (Packet[] memory) {
        return _pairFees(_txLogs(_src, _receiptBlock(_src.chainid, _txHash), _txHash));
    }

    /// @dev The packets of the PacketSent logs, each with the DVNFeePaid its send library emitted for it: the
    ///      endpoint's send() has the library emit it first, so a PacketSent takes the latest one from its library not
    ///      yet taken. `_list` is in log order.
    function _pairFees(TxLog[] memory _list) internal pure returns (Packet[] memory packets) {
        packets = new Packet[](_list.length);
        address[] memory feeLibs = new address[](_list.length);
        bytes[] memory feeData = new bytes[](_list.length);
        uint256 n;
        for (uint256 i; i < _list.length; ++i) {
            if (_list[i].feePaid) {
                feeData[_slotOf(feeLibs, _list[i].emitter)] = _list[i].data;
                continue;
            }
            packets[n] = _decodePacket(_list[i].data);
            uint256 lib = _slotOf(feeLibs, packets[n].sendLib);
            if (feeData[lib].length != 0) {
                _attachFees(packets[n], feeData[lib]);
                feeData[lib] = "";
            }
            ++n;
        }
        assembly {
            mstore(packets, n)
        }
    }

    function _attachFees(Packet memory _p, bytes memory _feePaid) internal pure {
        _p.paidKnown = true;
        (_p.paidDvns, _p.paidFees) = _decodeFees(_feePaid);
    }

    function _receiptBlock(uint256 _chainId, bytes32 _txHash) internal returns (bytes32) {
        bytes memory receipt = _rpcOk(_chainId, "eth_getTransactionReceipt", string.concat('["', vm.toString(_txHash), '"]'));
        if (receipt.length <= 32) revert(_noReceipt(_chainId, _txHash));
        return _receiptBlockHash(receipt, _chainId, _txHash);
    }

    /// @dev `vm.rpc` returns the receipt object as a tuple of its fields in alphabetical order, one head word each: a
    ///      32-byte value such as blockHash or transactionHash in place, a hex quantity as the offset of its bytes. The
    ///      first offset is the size of the head. Only blob receipts have fields before blockHash (blobGasPrice,
    ///      blobGasUsed), and those are quantities, so blockHash is the first word that is not an offset.
    function _receiptBlockHash(bytes memory _receipt, uint256 _chainId, bytes32 _txHash)
        internal
        pure
        returns (bytes32 blockHash)
    {
        string memory unreadable =
            string.concat("LaneDVNs: cannot read the receipt of ", vm.toString(_txHash), " on ", _chainId.toString());
        require(_receipt.length >= 96 && _word(_receipt, 0) == 32, unreadable);
        uint256 head;
        bool hasTx;
        bool found;
        for (uint256 at = 32; head == 0 || at < 32 + head; at += 32) {
            require(at + 32 <= _receipt.length, unreadable);
            uint256 value = _word(_receipt, at);
            bool offset = value % 32 == 0 && value >= 64 && value < _receipt.length;
            if (offset && head == 0) head = value;
            if (!offset && !found) {
                blockHash = bytes32(value);
                found = true;
            }
            if (bytes32(value) == _txHash) hasTx = true;
        }
        require(hasTx && uint256(blockHash) > _receipt.length && blockHash != _txHash, unreadable);
    }

    function _noReceipt(uint256 _chainId, bytes32 _txHash) internal pure returns (string memory m) {
        m = string.concat("LaneDVNs: no receipt for ", vm.toString(_txHash), " on ", _chainId.toString());
        m = string.concat(m, " (some nodes prune old receipts: try another one with RPC_URL_", _chainId.toString(), ")");
    }

    /// @dev The transaction's PacketSent logs from the endpoint and DVNFeePaid logs from the send libraries they
    ///      name, in log order.
    function _txLogs(L0Config memory _src, bytes32 _blockHash, bytes32 _txHash) internal returns (TxLog[] memory all) {
        TxLog[] memory sent = _logs(_src.chainid, _blockHash, _src.endpoint, PACKET_SENT, _txHash);
        all = sent;
        address[] memory libs = new address[](sent.length);
        uint256 n;
        for (uint256 i; i < sent.length; ++i) {
            address lib = _sendLibOf(sent[i].data);
            if (_indexOf(libs, n, lib) != n) continue;
            libs[n++] = lib;
            all = _concat(all, _logs(_src.chainid, _blockHash, lib, DVN_FEE_PAID, _txHash));
        }
        _sortByLogIndex(all);
    }

    function _logs(uint256 _chainId, bytes32 _blockHash, address _emitter, bytes32 _topic, bytes32 _txHash)
        internal
        returns (TxLog[] memory logs)
    {
        LogEntry[] memory entries =
            _decodeLogs(_rpcOk(_chainId, "eth_getLogs", _logFilter(_blockHash, _emitter, _topic)), _chainId);
        logs = new TxLog[](entries.length);
        uint256 n;
        for (uint256 i; i < entries.length; ++i) {
            LogEntry memory e = entries[i];
            _checkFiltered(e, _emitter, _blockHash, _topic, _chainId);
            if (e.transactionHash != _txHash) continue;
            logs[n++] = _txLog(entries[i], _topic == DVN_FEE_PAID);
        }
        assembly {
            mstore(logs, n)
        }
    }

    /// @dev A log the filter would not return means the node ignored it, or the layout was misread.
    function _checkFiltered(LogEntry memory _e, address _emitter, bytes32 _blockHash, bytes32 _topic, uint256 _chainId)
        internal
        pure
    {
        require(
            _e.addr == _emitter && _e.blockHash == _blockHash && _e.topics[0] == _topic,
            _logLayoutError(_chainId, " outside its filter, or")
        );
    }

    function _logFilter(bytes32 _blockHash, address _emitter, bytes32 _topic) internal pure returns (string memory f) {
        f = string.concat('[{"blockHash":"', vm.toString(_blockHash), '","address":"', vm.toString(_emitter));
        f = string.concat(f, '","topics":["', vm.toString(_topic), '"]}]');
    }

    function _txLog(LogEntry memory _entry, bool _feePaid) internal pure returns (TxLog memory) {
        return TxLog({ emitter: _entry.addr, data: _entry.data, logIndex: _quantity(_entry.logIndex), feePaid: _feePaid });
    }

    /// @dev `vm.rpc` returns the eth_getLogs array as tuples of each entry's JSON fields in alphabetical order, one
    ///      head word per field whatever type a value gets. The third, blockNumber, is the first of variable size, so
    ///      its offset is the entry's field count.
    function _decodeLogs(bytes memory _raw, uint256 _chainId) internal pure returns (LogEntry[] memory entries) {
        require(_raw.length >= 64 && _word(_raw, 0) == 32, _logLayoutError(_chainId, ""));
        uint256 count = _word(_raw, 32);
        require(count <= (_raw.length - 64) / 32, _logLayoutError(_chainId, ""));
        entries = new LogEntry[](count);
        for (uint256 i; i < count; ++i) {
            uint256 rel = _word(_raw, 64 + 32 * i);
            require(rel < _raw.length && 64 + rel + 96 <= _raw.length, _logLayoutError(_chainId, ""));
            entries[i] = _logEntry(_raw, 64 + rel, _chainId);
        }
    }

    function _logEntry(bytes memory _raw, uint256 _at, uint256 _chainId) internal pure returns (LogEntry memory e) {
        uint256 fields = _word(_raw, _at + 64) / 32;
        uint256[4] memory at = _logLayout(fields, _chainId);
        uint256 addr = _word(_raw, _at);
        require(addr >> 160 == 0, _logLayoutError(_chainId, ""));
        e.addr = address(uint160(addr));
        e.blockHash = bytes32(_word(_raw, _at + 32));
        e.data = _tailBytes(_raw, _at, fields, at[0], _chainId);
        e.logIndex = _tailBytes(_raw, _at, fields, at[1], _chainId);
        require(e.logIndex.length <= 32, _logLayoutError(_chainId, ""));
        e.topics = _tailWords(_raw, _at, fields, at[2], _chainId);
        e.transactionHash = bytes32(_word(_raw, _at + 32 * at[3]));
    }

    /// @dev The head places of data, logIndex, topics and transactionHash, by field count: the nine standard keys
    ///      (address, blockHash, blockNumber, data, logIndex, removed, topics, transactionHash, transactionIndex), with
    ///      blockTimestamp, with blockTimestamp and blockTimestampMs (Base), or with blockTimestamp, l1BatchNumber,
    ///      logType and transactionLogIndex (zkSync).
    function _logLayout(uint256 _fields, uint256 _chainId) internal pure returns (uint256[4] memory) {
        if (_fields == 9) return [uint256(3), 4, 6, 7];
        if (_fields == 10) return [uint256(4), 5, 7, 8];
        if (_fields == 11) return [uint256(5), 6, 8, 9];
        if (_fields == 13) return [uint256(4), 6, 9, 10];
        revert(_logLayoutError(_chainId, string.concat(" with ", _fields.toString(), " fields")));
    }

    function _logLayoutError(uint256 _chainId, string memory _fields) internal pure returns (string memory m) {
        string memory id = _chainId.toString();
        m = string.concat("LaneDVNs: eth_getLogs on ", id, " returns logs", _fields, " in a layout this script does not read");
        m = string.concat(m, "; set RPC_URL_", id, " to another node");
    }

    /// @dev The bytes a head word of the entry at `_at` points to.
    function _tailBytes(bytes memory _raw, uint256 _at, uint256 _fields, uint256 _index, uint256 _chainId)
        internal
        pure
        returns (bytes memory)
    {
        uint256 start = _tailStart(_raw, _at, _fields, _index, _chainId);
        uint256 len = _word(_raw, start);
        require(len <= _raw.length && start + 32 + len <= _raw.length, _logLayoutError(_chainId, ""));
        return _slice(_raw, start + 32, len);
    }

    /// @dev The topics a head word of the entry at `_at` points to: one to four words.
    function _tailWords(bytes memory _raw, uint256 _at, uint256 _fields, uint256 _index, uint256 _chainId)
        internal
        pure
        returns (bytes32[] memory words)
    {
        uint256 start = _tailStart(_raw, _at, _fields, _index, _chainId);
        uint256 n = _word(_raw, start);
        require(n >= 1 && n <= 4 && start + 32 + 32 * n <= _raw.length, _logLayoutError(_chainId, ""));
        words = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            words[i] = bytes32(_word(_raw, start + 32 + 32 * i));
        }
    }

    function _tailStart(bytes memory _raw, uint256 _at, uint256 _fields, uint256 _index, uint256 _chainId)
        internal
        pure
        returns (uint256)
    {
        uint256 offset = _word(_raw, _at + 32 * _index);
        require(
            offset % 32 == 0 && offset >= 32 * _fields && offset < _raw.length && _at + offset + 32 <= _raw.length,
            _logLayoutError(_chainId, "")
        );
        return _at + offset;
    }

    function _sendLibOf(bytes memory _packetSent) internal pure returns (address lib) {
        (,, lib) = abi.decode(_packetSent, (bytes, bytes, address));
    }

    /// @dev PacketSent(encodedPayload, options, sendLibrary). The payload is the 81-byte header (version, nonce,
    ///      srcEid, sender, dstEid, receiver), then the guid and the message; the payload hash is over guid and message.
    function _decodePacket(bytes memory _data) internal pure returns (Packet memory p) {
        (bytes memory payload,, address sendLib) = abi.decode(_data, (bytes, bytes, address));
        require(payload.length >= 113, "LaneDVNs: PacketSent payload is too short");
        p.sendLib = sendLib;
        p.nonce = uint64(_uintAt(payload, 1, 8));
        p.srcEid = uint32(_uintAt(payload, 9, 4));
        p.sender = bytes32(_uintAt(payload, 13, 32));
        p.dstEid = uint32(_uintAt(payload, 45, 4));
        p.receiver = address(uint160(_uintAt(payload, 49, 32)));
        p.guid = bytes32(_uintAt(payload, 81, 32));
        p.headerHash = keccak256(_slice(payload, 0, 81));
        p.payloadHash = keccak256(_slice(payload, 81, payload.length - 81));
    }

    /// @dev DVNFeePaid(requiredDVNs, optionalDVNs, fees): one fee per DVN, required ones first. A DVN listed twice
    ///      keeps its first place and its last fee.
    function _decodeFees(bytes memory _data) internal pure returns (address[] memory dvns, uint256[] memory fees) {
        (address[] memory required, address[] memory optional, uint256[] memory amounts) =
            abi.decode(_data, (address[], address[], uint256[]));
        uint256 n = required.length + optional.length;
        if (amounts.length < n) n = amounts.length;
        dvns = new address[](n);
        fees = new uint256[](n);
        uint256 k;
        for (uint256 i; i < n; ++i) {
            address dvn = i < required.length ? required[i] : optional[i - required.length];
            uint256 at = _indexOf(dvns, k, dvn);
            if (at == k) dvns[k++] = dvn;
            fees[at] = amounts[i];
        }
        assembly {
            mstore(dvns, k)
            mstore(fees, k)
        }
    }

    function _reportPacket(PacketView memory _v) internal {
        _printPacketHead(_v.p);
        (_v.state, _v.committed) = _endpointState(_v.dst, uint32(_v.src.eid), _v.p);
        string memory onDst = _v.dst.chainid.toString();
        address receiveLib = _receiveLibrary(_v.dst, _v.p.receiver, uint32(_v.src.eid));
        if (receiveLib != _v.dst.receiveLib302) {
            console.log(
                string.concat(
                    "  receive library on ", onDst, " is ", vm.toString(receiveLib), ", not ReceiveUln302: DVN entries not read"
                )
            );
            console.log(string.concat("  endpoint on ", onDst, ": ", _v.state));
            return;
        }
        _v.current = _ulnConfig(_v.dst.chainid, receiveLib, _v.p.receiver, uint32(_v.src.eid));
        console.log(string.concat("  receive config on ", onDst, ": ", _showUln(_v.current)));
        if (!_v.p.paidKnown) {
            console.log(string.concat("  no DVNFeePaid from the send library ", vm.toString(_v.p.sendLib), " for this packet"));
        }
        bool cleared = _reportDvns(_v);
        _reportUnknownPaid(_v);
        if (cleared) console.log("  (a commit deletes the entries of the receive config's DVNs: the commit is their proof)");
        console.log(string.concat("  endpoint on ", onDst, ": ", _v.state));
        console.log(_gate(_v));
    }

    function _printPacketHead(Packet memory _p) internal view {
        string memory line = string.concat("packet nonce ", uint256(_p.nonce).toString(), ", ", uint256(_p.srcEid).toString());
        console.log(string.concat(line, " -> ", uint256(_p.dstEid).toString(), ", guid ", vm.toString(_p.guid)));
        address sender = address(uint160(uint256(_p.sender)));
        console.log(string.concat("  sender ", vm.toString(sender), ", receiver ", vm.toString(_p.receiver)));
    }

    function _endpointState(L0Config memory _dst, uint32 _srcEid, Packet memory _p)
        internal
        returns (string memory state, bool committed)
    {
        bytes32 stored = abi.decode(
            _read(
                _dst.chainid,
                _dst.endpoint,
                abi.encodeCall(ILaneEndpoint.inboundPayloadHash, (_p.receiver, _srcEid, _p.sender, _p.nonce))
            ),
            (bytes32)
        );
        if (stored == NILIFIED) return ("nilified by the OApp (can be verified again)", false);
        uint64 lazy = abi.decode(
            _read(
                _dst.chainid, _dst.endpoint, abi.encodeCall(ILaneEndpoint.lazyInboundNonce, (_p.receiver, _srcEid, _p.sender))
            ),
            (uint64)
        );
        if (lazy >= _p.nonce && stored == bytes32(0)) {
            return ("delivered (lzReceive executed), or skipped or burnt by the OApp", true);
        }
        if (stored == _p.payloadHash) return ("committed, waiting for lzReceive", true);
        return ("not committed yet", false);
    }

    /// @dev One line per DVN of the lane, by its address on the destination. True when a missing entry is put down
    ///      to the commit.
    function _reportDvns(PacketView memory _v) internal returns (bool cleared) {
        _v.verified = new bool[](_v.pairs.length);
        uint256[] memory order = _byReceiver(_v.pairs);
        for (uint256 k; k < order.length; ++k) {
            DvnPair memory pair = _v.pairs[order[k]];
            (string memory text, bool clearedHere) = _dvnState(_v, order[k]);
            if (clearedHere) cleared = true;
            string memory line = string.concat("  ", _pad(pair.key, 10), " ", vm.toString(pair.onReceiver), "  ", text);
            console.log(string.concat(line, _paidText(_v.p, pair.onSender)));
        }
    }

    function _dvnState(PacketView memory _v, uint256 _i) internal returns (string memory text, bool cleared) {
        DvnPair memory pair = _v.pairs[_i];
        bytes memory lookup = _read(
            _v.dst.chainid,
            _v.dst.receiveLib302,
            abi.encodeCall(ILaneUln.hashLookup, (_v.p.headerHash, _v.p.payloadHash, pair.onReceiver))
        );
        (bool submitted, uint64 confirmations) = abi.decode(lookup, (bool, uint64));
        if (submitted) {
            _v.verified[_i] = confirmations >= _v.need;
            text = string.concat("verified, ", uint256(confirmations).toString(), " confirmations");
            if (confirmations < _v.need) {
                text = string.concat(text, ", fewer than the ", uint256(_v.need).toString(), " needed");
            }
            return (text, false);
        }
        // A DVN the source did not pay was not asked to verify; its missing entry was never there.
        bool asked = !_v.p.paidKnown || _has(_v.p.paidDvns, pair.onSender);
        if (_v.committed && asked && _inConfig(_v.current, pair.onReceiver)) {
            return ("no entry, cleared at commit if it was in the receive config then", true);
        }
        if (_v.committed) return ("no verification recorded", false);
        return ("not verified yet", false);
    }

    /// @dev The DVNs the source paid that config/dvn does not list for the lane.
    function _reportUnknownPaid(PacketView memory _v) internal view {
        for (uint256 j; j < _v.p.paidDvns.length; ++j) {
            bool known;
            for (uint256 i; i < _v.pairs.length; ++i) {
                if (_v.pairs[i].onSender == _v.p.paidDvns[j]) known = true;
            }
            if (known) continue;
            string memory line = string.concat("  ", _pad("?", 10), " ", vm.toString(_v.p.paidDvns[j]));
            console.log(string.concat(line, "  source paid ", _formatFee(_v.p.paidFees[j]), "; not in config/dvn"));
        }
    }

    function _paidText(Packet memory _p, address _dvn) internal pure returns (string memory) {
        if (!_p.paidKnown) return "";
        for (uint256 i; i < _p.paidDvns.length; ++i) {
            if (_p.paidDvns[i] == _dvn) return string.concat("; source paid ", _formatFee(_p.paidFees[i]));
        }
        return "; not paid by the source";
    }

    function _gate(PacketView memory _v) internal pure returns (string memory) {
        string memory added;
        string memory waiting;
        bool unpaid;
        for (uint256 i; i < _v.pairs.length; ++i) {
            if (_inConfig(_v.current, _v.pairs[i].onReceiver)) continue;
            added = _append(added, _v.pairs[i].key);
            if (!_v.p.paidKnown || !_has(_v.p.paidDvns, _v.pairs[i].onSender)) unpaid = true;
            if (!_v.verified[i]) waiting = _append(waiting, _v.pairs[i].key);
        }
        string memory src = _v.src.chainid.toString();
        string memory dst = _v.dst.chainid.toString();
        string memory need = uint256(_v.need).toString();
        if (bytes(added).length == 0) {
            return string.concat("  gate: the receive config on ", dst, " already requires the whole stack");
        }
        if (unpaid) {
            return string.concat("  gate: not a test packet, the source did not pay ", added, " (sent before ", src, "'s send step?)");
        }
        if (bytes(waiting).length == 0) {
            string memory ok = string.concat("  gate: OK for ", src, " -> ", dst, ": ", added);
            return string.concat(ok, " verified it with at least ", need, " confirmations");
        }
        return string.concat("  gate: WAITING, ", waiting, " has not verified it with ", need, " confirmations yet");
    }

    function _inConfig(UlnConfig memory _u, address _dvn) internal pure returns (bool) {
        return _has(_u.requiredDVNs, _dvn) || _has(_u.optionalDVNs, _dvn);
    }

    /// @dev Pair indexes, ascending by the DVN's address on the receiving chain.
    function _byReceiver(DvnPair[] memory _pairs) internal pure returns (uint256[] memory order) {
        order = new uint256[](_pairs.length);
        for (uint256 i; i < order.length; ++i) {
            uint256 j = i;
            while (j > 0 && uint160(_pairs[order[j - 1]].onReceiver) > uint160(_pairs[i].onReceiver)) {
                order[j] = order[j - 1];
                --j;
            }
            order[j] = i;
        }
    }

    /// @dev Wei in whole tokens, six decimals.
    function _formatFee(uint256 _wei) internal pure returns (string memory) {
        uint256 micro = (_wei + 5e11) / 1e12;
        string memory fraction = (micro % 1e6).toString();
        for (uint256 i = bytes(fraction).length; i < 6; ++i) {
            fraction = string.concat("0", fraction);
        }
        return string.concat((micro / 1e6).toString(), ".", fraction);
    }

    // ── Chains, tokens and reads ──────────────────────────────────────────────────────────────

    function _useLane(uint256 _chainA, uint256 _chainB) internal {
        require(_chainA != _chainB, "LaneDVNs: a lane takes two different chain ids");
        _useChain(_chainA);
        _useChain(_chainB);
    }

    /// @dev RPC_URL_<chainid> overrides the RPC in L0Config.json.
    function _useChain(uint256 _chainId) internal {
        rpcUrl[_chainId] = vm.envOr(string.concat("RPC_URL_", _chainId.toString()), _config(_chainId).RPC);
        _checkChain(_chainId);
    }

    /// @dev The chain's RPC must answer as that chain.
    function _checkChain(uint256 _chainId) internal {
        string memory id = _chainId.toString();
        (bool reverted, bytes memory answer,) = _rpc(_chainId, "eth_chainId", "[]");
        require(
            !reverted && answer.length <= 32 && _quantity(answer) == _chainId,
            string.concat("LaneDVNs: the RPC for ", id, " answers as another chain; set RPC_URL_", id)
        );
    }

    function _config(uint256 _chainId) internal view returns (L0Config memory) {
        for (uint256 i; i < proxyConfigs.length; ++i) {
            if (proxyConfigs[i].chainid == _chainId) return proxyConfigs[i];
        }
        revert(string.concat("LaneDVNs: ", _chainId.toString(), " is not an EVM chain of L0Config"));
    }

    function _checkOutDir(string memory _outDir) internal pure {
        bytes memory b = bytes(_outDir);
        bool ok = b.length != 0 && b[0] != ".";
        for (uint256 i; ok && i < b.length; ++i) {
            bytes1 c = b[i];
            ok = (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "-" || c == "_"
                || c == ".";
        }
        require(ok, "LaneDVNs: the output folder is one folder name under scripts/ops/fix/FixDVNs/generated/");
    }

    /// @dev L0Constants token slots: the ones LANE_DVN_TOKENS names, or all of them when it names none.
    function _tokens() internal view returns (uint256[] memory) {
        return _tokensFrom(vm.envOr("LANE_DVN_TOKENS", ",", new string[](0)));
    }

    function _tokensFrom(string[] memory _names) internal pure returns (uint256[] memory slots) {
        slots = new uint256[](_names.length);
        uint256 n;
        for (uint256 i; i < _names.length; ++i) {
            string memory name = _upper(_trim(_names[i]));
            if (bytes(name).length == 0) continue;
            uint256 slot = _tokenSlot(name);
            for (uint256 j; j < n; ++j) {
                require(slots[j] != slot, string.concat("LaneDVNs: LANE_DVN_TOKENS names ", name, " twice"));
            }
            slots[n++] = slot;
        }
        if (n == 0) {
            slots = new uint256[](NUM_OFTS);
            for (uint256 i; i < NUM_OFTS; ++i) {
                slots[i] = i;
            }
            return slots;
        }
        assembly {
            mstore(slots, n)
        }
    }

    function _tokenSlot(string memory _name) internal pure returns (uint256) {
        for (uint256 t; t < NUM_OFTS; ++t) {
            if (_eq(_name, _tokenName(t))) return t;
        }
        revert(
            string.concat(
                "LaneDVNs: LANE_DVN_TOKENS names ", _name, "; the slots are WFRAX, SFRXUSD, SFRXETH, FRXUSD, FRXETH, FPI"
            )
        );
    }

    /// @dev `enum Token` order in L0Constants.
    function _tokenName(uint256 _slot) internal pure returns (string memory) {
        if (_slot == 0) return "WFRAX";
        if (_slot == 1) return "SFRXUSD";
        if (_slot == 2) return "SFRXETH";
        if (_slot == 3) return "FRXUSD";
        if (_slot == 4) return "FRXETH";
        return "FPI";
    }

    function _peerOf(address _oapp) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(_oapp)));
    }

    function _peer(uint256 _chainId, address _oft, uint32 _eid) internal returns (bytes32) {
        bytes memory raw = _read(_chainId, _oft, abi.encodeCall(ILaneOApp.peers, (_eid)));
        require(
            raw.length == 32,
            string.concat("LaneDVNs: cannot read peers() of ", vm.toString(_oft), " on ", _chainId.toString())
        );
        return abi.decode(raw, (bytes32));
    }

    function _sendLibrary(L0Config memory _c, address _oapp, uint32 _eid) internal returns (address) {
        return _readAddress(_c.chainid, _c.endpoint, abi.encodeCall(ILaneEndpoint.getSendLibrary, (_oapp, _eid)));
    }

    function _receiveLibrary(L0Config memory _c, address _oapp, uint32 _eid) internal returns (address lib) {
        (lib,) = abi.decode(
            _read(_c.chainid, _c.endpoint, abi.encodeCall(ILaneEndpoint.getReceiveLibrary, (_oapp, _eid))),
            (address, bool)
        );
    }

    function _ulnConfig(uint256 _chainId, address _lib, address _oapp, uint32 _eid)
        internal
        returns (UlnConfig memory)
    {
        return abi.decode(_read(_chainId, _lib, abi.encodeCall(ILaneUln.getUlnConfig, (_oapp, _eid))), (UlnConfig));
    }

    function _appUlnConfig(uint256 _chainId, address _lib, address _oapp, uint32 _eid)
        internal
        returns (UlnConfig memory)
    {
        return abi.decode(_read(_chainId, _lib, abi.encodeCall(ILaneUln.getAppUlnConfig, (_oapp, _eid))), (UlnConfig));
    }

    /// @dev The receiver endpoint's inbound nonce of one path (committed): up to it, every nonce has a payload hash
    ///      stored or is done. Read before the sender's packets sent, so a packet sent and committed between the two
    ///      reads cannot make sent smaller than committed.
    function _inboundNonce(L0Config memory _receiver, address _oapp, uint32 _srcEid, bytes32 _sender)
        internal
        returns (uint64)
    {
        bytes memory inbound = abi.encodeCall(ILaneEndpoint.inboundNonce, (_oapp, _srcEid, _sender));
        return abi.decode(_read(_receiver.chainid, _receiver.endpoint, inbound), (uint64));
    }

    /// @dev One outbound path's packets sent and send config, from one state (LaneReads.sendSide).
    function _sendSide(L0Config memory _sender, address _lib, address _oapp, uint32 _dstEid, bytes32 _receiver)
        internal
        returns (SendSide memory side)
    {
        bytes memory data = abi.encodeCall(LaneReads.sendSide, (_sender.endpoint, _lib, _oapp, _dstEid, _receiver));
        (side.sent, side.inForce, side.app) =
            abi.decode(_readsCall(_sender.chainid, data), (uint64, UlnConfig, UlnConfig));
    }

    /// @dev The payload hashes `_scanRange` names for one inbound path, sorted by `_classify`.
    function _readHashes(
        L0Config memory _receiver,
        address _oapp,
        uint32 _srcEid,
        bytes32 _sender,
        uint64 _sent,
        uint64 _committed
    ) internal returns (Nonces memory) {
        (uint64 upTo, uint64 emptyFrom) = _scanRange(_sent, _committed);
        (uint64[] memory nilified, uint64[] memory unverified) =
            _scan(_receiver, _oapp, _srcEid, _sender, upTo, emptyFrom);
        return _classify(_sent, _committed, nilified, unverified);
    }

    /// @dev The nonces a route's scan reads: from 1 to the larger of sent and committed, and the ones with no payload
    ///      hash from the first past the inbound nonce on.
    function _scanRange(uint64 _sent, uint64 _committed) internal pure returns (uint64 upTo, uint64 emptyFrom) {
        upTo = _sent > _committed ? _sent : _committed;
        emptyFrom = _committed + 1;
    }

    /// @dev What one route's reads found. A nilified nonce counts as stored for EndpointV2.inboundNonce, and lzReceive
    ///      of a later nonce moves lazyInboundNonce past it, but it commits only once it is verified again, under the
    ///      receive config in force then: every nilified nonce sent is not committed, however old. Past the inbound
    ///      nonce, a nonce sent with no payload hash is not verified yet, and one with a hash is committed. When the
    ///      inbound nonce is past the packets sent, the source RPC is behind, unless the OApp nilified each nonce
    ///      between before it was sent (one it skipped before it was sent reads as behind too). While it is behind,
    ///      the packets sent are not known, so every nilified nonce counts.
    function _classify(uint64 _sent, uint64 _committed, uint64[] memory _nilified, uint64[] memory _unverified)
        internal
        pure
        returns (Nonces memory n)
    {
        n.sent = _sent;
        n.committed = _committed;
        n.unverified = _unverified;
        (n.nilified, n.nilifiedAhead) = _splitAt(_nilified, _sent);
        n.behind = _committed > _sent && n.nilifiedAhead.length < _committed - _sent;
        if (n.behind) {
            n.nilified = _nilified;
            n.nilifiedAhead = new uint64[](0);
        }
    }

    /// @dev An ascending list of nonces cut after `_at`: those up to it, and those past it.
    function _splitAt(uint64[] memory _list, uint64 _at)
        internal
        pure
        returns (uint64[] memory upTo, uint64[] memory past)
    {
        uint256 cut;
        while (cut < _list.length && _list[cut] <= _at) {
            ++cut;
        }
        upTo = new uint64[](cut);
        past = new uint64[](_list.length - cut);
        for (uint256 i; i < _list.length; ++i) {
            if (i < cut) upTo[i] = _list[i];
            else past[i - cut] = _list[i];
        }
    }

    /// @dev The nonces from 1 to `_upTo` of one inbound path whose payload hash the OApp nilified, and those from
    ///      `_emptyFrom` on with no payload hash. One eth_call reads NONCE_SCAN_CHUNK nonces through LaneReads.
    function _scan(
        L0Config memory _receiver,
        address _oapp,
        uint32 _srcEid,
        bytes32 _sender,
        uint64 _upTo,
        uint64 _emptyFrom
    ) internal returns (uint64[] memory nilified, uint64[] memory unverified) {
        for (uint64 from = 1; from <= _upTo; from += NONCE_SCAN_CHUNK) {
            bytes memory data = abi.encodeCall(
                LaneReads.scan, (_receiver.endpoint, _oapp, _srcEid, _sender, from, _scanEnd(from, _upTo), _emptyFrom)
            );
            (uint64[] memory n, uint64[] memory u) = abi.decode(_readsCall(_receiver.chainid, data), (uint64[], uint64[]));
            nilified = _appendNonces(nilified, n);
            unverified = _appendNonces(unverified, u);
        }
    }

    /// @dev One eth_call of LaneReads, its code set at LANE_READS.
    function _readsCall(uint256 _chainId, bytes memory _data) internal returns (bytes memory result) {
        bytes memory code = type(LaneReads).runtimeCode;
        bool reverted;
        string memory err;
        (reverted, result, err) = _rpc(_chainId, "eth_call", _callParams(address(0), LANE_READS, _data, code));
        string memory id = _chainId.toString();
        if (reverted) revert(string.concat("LaneDVNs: an eth_call through LaneReads on ", id, " reverted: ", err));
        require(
            result.length != 0,
            string.concat("LaneDVNs: the RPC for ", id, " ignored the code override, so LaneReads cannot read the lane")
        );
    }

    /// @dev The last nonce one scan call reads, starting at `_from`.
    function _scanEnd(uint64 _from, uint64 _upTo) internal pure returns (uint64) {
        return _upTo - _from < NONCE_SCAN_CHUNK ? _upTo : _from + NONCE_SCAN_CHUNK - 1;
    }

    function _appendNonces(uint64[] memory _a, uint64[] memory _b) internal pure returns (uint64[] memory out) {
        if (_b.length == 0) return _a;
        out = new uint64[](_a.length + _b.length);
        for (uint256 i; i < _a.length; ++i) {
            out[i] = _a[i];
        }
        for (uint256 i; i < _b.length; ++i) {
            out[_a.length + i] = _b[i];
        }
    }

    function _readAddress(uint256 _chainId, address _to, bytes memory _data) internal returns (address) {
        return abi.decode(_read(_chainId, _to, _data), (address));
    }

    /// @dev eth_call; a revert stops the run, since a read that reverts means the chain is not what this expects.
    function _read(uint256 _chainId, address _to, bytes memory _data) internal returns (bytes memory result) {
        bool reverted;
        string memory err;
        (reverted, result, err) = _rpc(_chainId, "eth_call", _callParams(address(0), _to, _data, ""));
        if (!reverted) return result;
        string memory m = string.concat("LaneDVNs: eth_call to ", vm.toString(_to), " on ", _chainId.toString());
        revert(string.concat(m, " reverted: ", err));
    }

    function _code(uint256 _chainId, address _account) internal returns (bytes memory) {
        return _rpcOk(_chainId, "eth_getCode", string.concat('["', vm.toString(_account), '","latest"]'));
    }

    function _tryCall(uint256 _chainId, string memory _params) internal returns (bool reverted, string memory err) {
        (reverted,, err) = _rpc(_chainId, "eth_call", _params);
    }

    /// @dev eth_call parameters; with `_override`, that code replaces the code at `_to` for the call.
    function _callParams(address _from, address _to, bytes memory _data, bytes memory _override)
        internal
        pure
        returns (string memory params)
    {
        params = string.concat('[{"to":"', vm.toString(_to), '","data":"', vm.toString(_data), '"');
        if (_from != address(0)) params = string.concat(params, ',"from":"', vm.toString(_from), '"');
        params = string.concat(params, '},"latest"');
        if (_override.length != 0) {
            params = string.concat(params, ',{"', vm.toString(_to), '":{"code":"', vm.toString(_override), '"}}');
        }
        params = string.concat(params, "]");
    }

    /// @dev A request that must not revert.
    function _rpcOk(uint256 _chainId, string memory _method, string memory _params) internal returns (bytes memory) {
        (bool reverted, bytes memory result, string memory err) = _rpc(_chainId, _method, _params);
        if (reverted) revert(string.concat("LaneDVNs: ", _method, " on ", _chainId.toString(), " failed: ", err));
        return result;
    }

    /// @dev One JSON-RPC request. `reverted` is the node's answer that the call reverted; any other error is retried
    ///      and, if it persists, stops the run, so a failing node never reads as a setting.
    function _rpc(uint256 _chainId, string memory _method, string memory _params)
        internal
        returns (bool reverted, bytes memory result, string memory err)
    {
        string memory url = rpcUrl[_chainId];
        require(bytes(url).length != 0, "LaneDVNs: no RPC for the chain");
        for (uint256 attempt = 1;; ++attempt) {
            try IVmLaneDVNs(address(vm)).rpc(url, _method, _params) returns (bytes memory answer) {
                return (false, answer, "");
            } catch (bytes memory failure) {
                err = _replace(_errorMessage(failure), url, "<rpc url>");
                if (_has(_lower(err), "revert")) return (true, "", err);
                if (attempt == RPC_ATTEMPTS) revert(_rpcFailed(_chainId, _method, err));
                vm.sleep(attempt < 7 ? 1000 << (attempt - 1) : 60_000);
            }
        }
    }

    function _rpcFailed(uint256 _chainId, string memory _method, string memory _err)
        internal
        pure
        returns (string memory m)
    {
        m = string.concat("LaneDVNs: ", _method, " on ", _chainId.toString(), " failed ", RPC_ATTEMPTS.toString());
        m = string.concat(m, " times: ", _err);
    }

    function _errorMessage(bytes memory _failure) internal pure returns (string memory) {
        if (_failure.length >= 4) {
            bytes4 selector = bytes4(_failure);
            if (selector == CHEATCODE_ERROR || selector == bytes4(0x08c379a0)) {
                return abi.decode(_slice(_failure, 4, _failure.length - 4), (string));
            }
        }
        return vm.toString(_failure);
    }

    // ── Helpers ───────────────────────────────────────────────────────────────────────────────

    /// @dev A blank line in the output: forge does not print an empty log line.
    function _gap() internal view {
        console.log(" ");
    }

    function _word(bytes memory _b, uint256 _at) internal pure returns (uint256 value) {
        require(_at + 32 <= _b.length, "LaneDVNs: read past the end of the data");
        assembly {
            value := mload(add(add(_b, 32), _at))
        }
    }

    function _uintAt(bytes memory _b, uint256 _at, uint256 _len) internal pure returns (uint256 value) {
        require(_len <= 32 && _at + _len <= _b.length, "LaneDVNs: read past the end of the data");
        for (uint256 i; i < _len; ++i) {
            value = (value << 8) | uint8(_b[_at + i]);
        }
    }

    /// @dev A JSON-RPC hex quantity, as `vm.rpc` returns it: big-endian bytes.
    function _quantity(bytes memory _b) internal pure returns (uint256) {
        return _uintAt(_b, 0, _b.length);
    }

    function _slice(bytes memory _b, uint256 _at, uint256 _len) internal pure returns (bytes memory out) {
        require(_at + _len <= _b.length, "LaneDVNs: read past the end of the data");
        out = new bytes(_len);
        for (uint256 i; i < _len; ++i) {
            out[i] = _b[_at + i];
        }
    }

    function _concat(TxLog[] memory _a, TxLog[] memory _b) internal pure returns (TxLog[] memory out) {
        out = new TxLog[](_a.length + _b.length);
        for (uint256 i; i < _a.length; ++i) {
            out[i] = _a[i];
        }
        for (uint256 i; i < _b.length; ++i) {
            out[_a.length + i] = _b[i];
        }
    }

    function _sortByLogIndex(TxLog[] memory _list) internal pure {
        for (uint256 i = 1; i < _list.length; ++i) {
            TxLog memory log_ = _list[i];
            uint256 j = i;
            while (j > 0 && _list[j - 1].logIndex > log_.logIndex) {
                _list[j] = _list[j - 1];
                --j;
            }
            _list[j] = log_;
        }
    }

    /// @dev The index of `_a` among the first `_n` entries, or `_n`.
    function _indexOf(address[] memory _list, uint256 _n, address _a) internal pure returns (uint256) {
        for (uint256 i; i < _n; ++i) {
            if (_list[i] == _a) return i;
        }
        return _n;
    }

    /// @dev The slot of `_a` in `_list`, taking the first free one (address 0) for an address not seen yet.
    function _slotOf(address[] memory _list, address _a) internal pure returns (uint256) {
        for (uint256 i; i < _list.length; ++i) {
            if (_list[i] == _a) return i;
            if (_list[i] == address(0)) {
                _list[i] = _a;
                return i;
            }
        }
        revert("LaneDVNs: more send libraries than logs");
    }

    function _has(address[] memory _list, address _a) internal pure returns (bool) {
        return _indexOf(_list, _list.length, _a) != _list.length;
    }

    function _contains(string[] memory _list, string memory _s) internal pure returns (bool) {
        for (uint256 i; i < _list.length; ++i) {
            if (_eq(_list[i], _s)) return true;
        }
        return false;
    }

    function _has(string memory _s, string memory _part) internal pure returns (bool) {
        return _find(bytes(_s), bytes(_part), 0) != type(uint256).max;
    }

    /// @dev The position of `_part` in `_s` from `_from` on, or type(uint256).max.
    function _find(bytes memory _s, bytes memory _part, uint256 _from) internal pure returns (uint256) {
        if (_part.length == 0 || _s.length < _part.length) return type(uint256).max;
        for (uint256 i = _from; i + _part.length <= _s.length; ++i) {
            bool same = true;
            for (uint256 j; same && j < _part.length; ++j) {
                same = _s[i + j] == _part[j];
            }
            if (same) return i;
        }
        return type(uint256).max;
    }

    function _replace(string memory _s, string memory _part, string memory _with)
        internal
        pure
        returns (string memory out)
    {
        bytes memory s = bytes(_s);
        bytes memory part = bytes(_part);
        uint256 from;
        for (uint256 at = _find(s, part, 0); at != type(uint256).max; at = _find(s, part, from)) {
            out = string.concat(out, string(_slice(s, from, at - from)), _with);
            from = at + part.length;
        }
        out = string.concat(out, string(_slice(s, from, s.length - from)));
    }

    function _eq(string memory _a, string memory _b) internal pure returns (bool) {
        return keccak256(bytes(_a)) == keccak256(bytes(_b));
    }

    function _lower(string memory _s) internal pure returns (string memory) {
        bytes memory b = bytes(_s);
        bytes memory out = new bytes(b.length);
        for (uint256 i; i < b.length; ++i) {
            out[i] = b[i] >= "A" && b[i] <= "Z" ? bytes1(uint8(b[i]) + 32) : b[i];
        }
        return string(out);
    }

    function _upper(string memory _s) internal pure returns (string memory) {
        bytes memory b = bytes(_s);
        bytes memory out = new bytes(b.length);
        for (uint256 i; i < b.length; ++i) {
            out[i] = b[i] >= "a" && b[i] <= "z" ? bytes1(uint8(b[i]) - 32) : b[i];
        }
        return string(out);
    }

    function _trim(string memory _s) internal pure returns (string memory) {
        bytes memory b = bytes(_s);
        uint256 start;
        uint256 end = b.length;
        while (start < end && b[start] == " ") ++start;
        while (end > start && b[end - 1] == " ") --end;
        return string(_slice(b, start, end - start));
    }

    function _pad(string memory _s, uint256 _width) internal pure returns (string memory padded) {
        padded = _s;
        for (uint256 i = bytes(_s).length; i < _width; ++i) {
            padded = string.concat(padded, " ");
        }
    }

    /// @dev `_list` with `_item` added after a comma; an empty item adds nothing.
    function _append(string memory _list, string memory _item) internal pure returns (string memory) {
        if (bytes(_item).length == 0) return _list;
        return bytes(_list).length == 0 ? _item : string.concat(_list, ", ", _item);
    }

    function _join(string[] memory _items, string memory _separator) internal pure returns (string memory joined) {
        for (uint256 i; i < _items.length; ++i) {
            joined = i == 0 ? _items[i] : string.concat(joined, _separator, _items[i]);
        }
    }

    function _addresses(address[] memory _list) internal pure returns (string memory joined) {
        for (uint256 i; i < _list.length; ++i) {
            joined = i == 0 ? vm.toString(_list[i]) : string.concat(joined, ", ", vm.toString(_list[i]));
        }
    }

    function _dirOf(string memory _path) internal pure returns (string memory) {
        bytes memory b = bytes(_path);
        uint256 end = b.length;
        while (end > 0 && b[end - 1] != "/") --end;
        return string(_slice(b, 0, end == 0 ? 0 : end - 1));
    }
}
