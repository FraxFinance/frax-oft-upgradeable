// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";
import { Origin } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import { Token } from "scripts/L0Constants.sol";
import { SerializedTx } from "scripts/SafeBatchSerialize.sol";
import { IRateLimitedOFT } from "scripts/DeployFraxOFTProtocol/inherited/SetRateLimits.s.sol";
import { RateLimits, IRateLimitedOFTView } from "scripts/ops/RateLimits/RateLimits.s.sol";
import { RateLimitTable } from "scripts/ops/RateLimits/RateLimitTable.sol";
import { RateLimiterModule } from "contracts/modules/RateLimiterModule.sol";

interface IArmedOFT {
    function endpoint() external view returns (address);
    function peers(uint32 eid) external view returns (bytes32);
    function defaultRateLimitConfig() external view returns (IRateLimitedOFT.RateLimitConfig memory);
    function rateLimitConfig(uint32 eid) external view returns (IRateLimitedOFT.RateLimitConfig memory);
    function storedRateLimitState(uint32 eid) external view returns (IRateLimitedOFT.RateLimitState memory);
    function inboundRateLimitAvailable(uint32 eid) external view returns (uint256);
    function lzReceive(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address executor,
        bytes calldata extraData
    ) external payable;
}

interface IVmState {
    function snapshotState() external returns (uint256);
    function revertToState(uint256 snapshotId) external returns (bool);
}

/// @dev The script under test, with flat return values and the rollout phase set by the test, not the env.
///      A test can also replace a chain's RPC, or make one stop answering partway through a run.
contract RateLimitsHarness is RateLimits {
    /// @dev Nothing listens on port 1, so every request to it fails at once.
    string internal constant DEAD_RPC = "http://127.0.0.1:1";

    bool internal outboundPhase;
    mapping(uint256 => string) internal rpcs;
    bool internal unlistedRpcsDead;
    uint256 internal droppedChain;

    /// @notice The chains whose check ran to the end.
    mapping(uint256 => bool) public checkedInFull;
    /// @notice What that check returned.
    mapping(uint256 => uint256) public driftOf;

    function setOutboundOnly(bool _outbound) external {
        outboundPhase = _outbound;
    }

    /// @dev Read `_chainid` over `_url` in place of RPC_URL_<chainid> or the RPC in L0Config.json.
    function setRpc(uint256 _chainid, string memory _url) external {
        rpcs[_chainid] = _url;
    }

    /// @dev Every chain without an RPC from `setRpc` gets one that does not answer.
    function setUnlistedRpcsDead() external {
        unlistedRpcsDead = true;
    }

    /// @dev The RPC of `_chainid` answers the first requests of a run, which check its chain id and look for
    ///      Multicall3, then stops answering.
    function dropRpcAfterChainId(uint256 _chainid) external {
        droppedChain = _chainid;
    }

    function _outboundOnly() internal view override returns (bool) {
        return outboundPhase;
    }

    function _remoteUrl(uint256 _chainid) internal view override returns (string memory) {
        if (bytes(rpcs[_chainid]).length != 0) return rpcs[_chainid];
        if (unlistedRpcsDead) return DEAD_RPC;
        return super._remoteUrl(_chainid);
    }

    function _tryUseRemote(uint256 _chainid) internal override returns (bool answers) {
        answers = super._tryUseRemote(_chainid);
        if (answers && _chainid == droppedChain) remoteRpc = DEAD_RPC;
    }

    function _check() internal override returns (uint256 drift) {
        drift = super._check();
        checkedInFull[chainConfig.chainid] = true;
        driftOf[chainConfig.chainid] = drift;
    }

    function simulateFlat() external returns (address[] memory owners, address[] memory targets, bytes[] memory data) {
        return _flat(simulate());
    }

    /// @dev `disable` without writing files.
    function disableFlat() external returns (address[] memory owners, address[] memory targets, bytes[] memory data) {
        _useFork();
        return _flat(_prepare(Mode.Disable));
    }

    /// @dev `runRemote`, or `disableRemote` if `_disable`, without writing files. Without `_multicall` the
    ///      reads go one eth_call at a time, as on a chain without Multicall3.
    function planRemote(uint256 _chainid, bool _disable, bool _multicall)
        external
        returns (address[] memory owners, address[] memory targets, bytes[] memory data)
    {
        _useRemote(_chainid);
        if (!_multicall) useMulticall = false;
        return _flat(_prepare(_disable ? Mode.Disable : Mode.Apply));
    }

    /// @dev Everything the script reads from the --rpc-url fork, except usage, which decays with time.
    function stateFork() external returns (bytes memory) {
        _useFork();
        return _stateOf(_load());
    }

    /// @dev `stateFork` over eth_call. `multicall` says whether the reads still went through Multicall3 at the
    ///      end, since a failed Multicall3 read turns it off for the rest of the run.
    function stateRemote(uint256 _chainid, bool _multicall) external returns (bytes memory state, bool multicall) {
        _useRemote(_chainid);
        if (!_multicall) useMulticall = false;
        state = _stateOf(_load());
        multicall = useMulticall;
    }

    /// @dev True if the chain's RPC answers as that chain.
    function answers(uint256 _chainid) external returns (bool) {
        return _tryUseRemote(_chainid);
    }

    /// @dev The check a remote run makes of each of its calls, for one call from `_from`.
    function checkCallRemote(uint256 _chainid, address _from, string memory _name, address _to, bytes memory _data)
        external
    {
        _useRemote(_chainid);
        SerializedTx[] memory txs = new SerializedTx[](1);
        txs[0] = SerializedTx({ name: _name, to: _to, value: 0, data: _data });
        _simulate(_from, txs);
    }

    function ownerRemote(uint256 _chainid, address _oft) external returns (address) {
        _useRemote(_chainid);
        (bool ok, bytes memory ret) = _tryCall(_oft, abi.encodeCall(IRateLimitedOFTView.owner, ()));
        require(ok && ret.length == 32, "cannot read owner()");
        return abi.decode(ret, (address));
    }

    /// @dev In the order of L0Config.json, which `checkAll` follows.
    function activeChains() external view returns (uint256[] memory chainids) {
        chainids = new uint256[](proxyConfigs.length);
        uint256 n;
        for (uint256 i; i < proxyConfigs.length; ++i) {
            if (_isActive(proxyConfigs[i].chainid)) chainids[n++] = proxyConfigs[i].chainid;
        }
        assembly {
            mstore(chainids, n)
        }
    }

    function reasonOf(bytes memory _raw) external pure returns (string memory) {
        return _reason(_raw);
    }

    function _flat(OwnedTx[] memory _txs)
        internal
        pure
        returns (address[] memory owners, address[] memory targets, bytes[] memory data)
    {
        owners = new address[](_txs.length);
        targets = new address[](_txs.length);
        data = new bytes[](_txs.length);
        for (uint256 i; i < _txs.length; ++i) {
            (owners[i], targets[i], data[i]) = (_txs[i].owner, _txs[i].stx.to, _txs[i].stx.data);
        }
    }

    function _stateOf(Oft[] memory _ofts) internal pure returns (bytes memory) {
        for (uint256 i; i < _ofts.length; ++i) {
            for (uint256 l; l < _ofts[i].lanes.length; ++l) {
                delete _ofts[i].lanes[l].usage;
            }
        }
        return abi.encode(_ofts);
    }

    function candidates() external view returns (uint32[] memory eids, uint256[] memory chainids) {
        return _candidateEids();
    }

    function lockbox(Token _token) external view returns (address) {
        return fraxtalLockboxes[uint256(_token)];
    }

    function proxyOft(Token _token) external view returns (address) {
        return expectedProxyOfts[uint256(_token)];
    }

    function active() external view returns (Token[] memory) {
        return activeTokens;
    }

    /// @dev Calls with these data lengths, split; returns each part's size and the calls' targets in order.
    function split(uint256[] memory _dataLengths, uint256 _maxBytes)
        external
        pure
        returns (uint256[] memory partBytes, address[] memory order)
    {
        SerializedTx[] memory txs = new SerializedTx[](_dataLengths.length);
        for (uint256 i; i < txs.length; ++i) {
            txs[i] = SerializedTx({ name: "", to: address(uint160(i + 1)), value: 0, data: new bytes(_dataLengths[i]) });
        }
        SerializedTx[][] memory parts = splitBatch(txs, _maxBytes);
        partBytes = new uint256[](parts.length);
        order = new address[](txs.length);
        uint256 n;
        for (uint256 p; p < parts.length; ++p) {
            partBytes[p] = multiSendBytes(parts[p]);
            for (uint256 i; i < parts[p].length; ++i) {
                order[n++] = parts[p][i].to;
            }
        }
    }
}

/// @notice The table, without a network.
contract RateLimitTableTest is Test {
    function test_EveryLaneIsAtLeastTheFloor() public {
        uint256[8] memory chainids = [uint256(1), 988, 5031, 42220, 146, 1329, 42161, 111111111];
        for (uint256 t; t < 5; ++t) {
            uint256 floor = RateLimitTable.floorLimit(Token(t));
            assertGt(floor, 0);
            for (uint256 c; c < chainids.length; ++c) {
                assertGe(RateLimitTable.laneLimit(Token(t), chainids[c]), floor);
            }
        }
    }

    function test_RetiredTokenHasNoLimit() public {
        vm.expectRevert(bytes("RateLimitTable: token has no limit"));
        this.floorOf(Token.FPI);
    }

    function floorOf(Token _token) external pure returns (uint256) {
        return RateLimitTable.floorLimit(_token);
    }

    /// @dev The smallest limit in the smallest decimals (Tempo frxUSD, 6) still refills at least one base
    ///      unit per second, and the largest inbound limit fits the contract's uint112.
    function test_LimitsAreValidInEveryDecimals() public {
        for (uint256 t; t < 5; ++t) {
            assertGe(RateLimitTable.floorLimit(Token(t)) * 1e6, RateLimitTable.WINDOW);
            uint256 inbound =
                RateLimitTable.laneLimit(Token(t), 1) * 1e18 * (10_000 + RateLimitTable.INBOUND_HEADROOM_BPS) / 10_000;
            assertLe(inbound, type(uint112).max);
        }
    }
}

/// @notice Splitting a Safe batch for Ledger signers, without a network.
contract RateLimitsSplitTest is Test {
    RateLimitsHarness internal script;

    function setUp() public {
        script = new RateLimitsHarness();
    }

    function test_SplitKeepsOrderAndFillsEachPart() public {
        uint256[] memory lengths = new uint256[](12);
        for (uint256 i; i < lengths.length; ++i) {
            lengths[i] = 100 + 97 * i;
        }
        (uint256[] memory partBytes, address[] memory order) = script.split(lengths, 2000);
        assertGt(partBytes.length, 1);
        for (uint256 i; i < order.length; ++i) {
            assertEq(order[i], address(uint160(i + 1)));
        }
        uint256 first;
        for (uint256 p; p < partBytes.length; ++p) {
            assertLe(partBytes[p], 2000);
            // a part holds every following call that still fits
            uint256 packed;
            uint256 end = first;
            while (end < lengths.length && 68 + ((packed + 85 + lengths[end] + 31) / 32) * 32 <= 2000) {
                packed += 85 + lengths[end++];
            }
            assertEq(partBytes[p], 68 + ((packed + 31) / 32) * 32, "part size");
            first = end;
        }
        assertEq(first, lengths.length);

        (partBytes,) = script.split(lengths, 0);
        assertEq(partBytes.length, 1);
    }

    function test_SplitRejectsACallOverTheLimit() public {
        uint256[] memory lengths = new uint256[](1);
        lengths[0] = 2000;
        vm.expectRevert(bytes("RateLimits: one call exceeds the batch size limit"));
        script.split(lengths, 2000);
    }
}

/// @notice Runs the script on forks and checks what its simulated batch leaves behind. Needs network
///         access; FRAXTAL_RPC_URL and ARBITRUM_RPC_URL override the public RPCs.
contract RateLimitsForkTest is Test {
    address internal constant FRAXTAL_FRXETH = 0x9aBFE1F8a999B0011ecD6116649AEe8D575F5604;
    uint32 internal constant FRAXTAL_EID = 30255;
    uint32 internal constant ARBITRUM_EID = 30110;
    address internal constant RECIPIENT = address(0xF00D);

    RateLimitsHarness internal script;

    /// @dev Loading the JSON config needs more gas than Fraxtal's block gas limit, so it runs before the fork.
    function setUp() public {
        script = new RateLimitsHarness();
        script.setUp();
        vm.makePersistent(address(script));
        vm.createSelectFork(vm.envOr("FRAXTAL_RPC_URL", string("https://rpc.frax.com")));
    }

    function test_Fraxtal_ArmsEveryLaneAsTheTable() public {
        (address[] memory owners,,) = script.simulateFlat();
        assertGt(owners.length, 0);
        _assertFraxtalAsTable(true);
    }

    function test_Fraxtal_RerunPlansNothing() public {
        script.simulateFlat();
        (address[] memory owners,,) = script.simulateFlat();
        assertEq(owners.length, 0);
        assertEq(script.check(), 0);
    }

    /// @dev The first Fraxtal step of the rollout arms outbound only; the last one adds inbound.
    function test_Fraxtal_OutboundFirstThenInbound() public {
        script.setOutboundOnly(true);
        script.simulateFlat();
        _assertFraxtalAsTable(false);

        script.setOutboundOnly(false);
        (,, bytes[] memory data) = script.simulateFlat();
        _assertFraxtalAsTable(true);
        for (uint256 i; i < data.length; ++i) {
            assertTrue(bytes4(data[i]) != IRateLimitedOFT.checkpointRateLimits.selector, "lanes registered in step one");
        }
    }

    /// @dev frxETH is an escrow lockbox on Fraxtal, so the lane is the only check on a delivery.
    function test_Fraxtal_LaneRefusesOverItsLimitAndRefills() public {
        script.simulateFlat();
        IArmedOFT lockbox = IArmedOFT(FRAXTAL_FRXETH);
        uint256 limit = lockbox.rateLimitConfig(ARBITRUM_EID).inboundLimit;
        uint256 before = lockbox.inboundRateLimitAvailable(ARBITRUM_EID);

        _deliver(lockbox, ARBITRUM_EID, 10e18);
        uint256 left = lockbox.inboundRateLimitAvailable(ARBITRUM_EID);
        assertEq(left, before - 10e18);

        uint256 over = (left / 1e12 + 1) * 1e12;
        (address endpoint, Origin memory origin, bytes memory message) = _inboundMessage(lockbox, ARBITRUM_EID, over);
        vm.expectRevert(
            abi.encodeWithSelector(RateLimiterModule.RateLimitExceeded.selector, ARBITRUM_EID, false, over, left)
        );
        vm.prank(endpoint);
        lockbox.lzReceive(origin, bytes32("guid"), message, address(0), "");

        vm.warp(block.timestamp + 5 minutes);
        uint256 refilled = limit * 5 minutes / RateLimitTable.WINDOW;
        uint256 expected = left + refilled > limit ? limit : left + refilled;
        assertApproxEqAbs(lockbox.inboundRateLimitAvailable(ARBITRUM_EID), expected, 1e12);
    }

    /// @dev Without registration the first armed delivery on a lane pays the limiter's one-time write
    ///      inside lzReceive, against the lane's enforced gas.
    function test_Fraxtal_RegistrationKeepsTheFirstDeliveryCheap() public {
        uint256 snapshot = IVmState(address(vm)).snapshotState();
        (address[] memory owners, address[] memory targets, bytes[] memory data) = script.simulateFlat();
        uint256 registered = _deliver(IArmedOFT(FRAXTAL_FRXETH), ARBITRUM_EID, 1e18);

        IVmState(address(vm)).revertToState(snapshot);
        for (uint256 i; i < data.length; ++i) {
            if (targets[i] != FRAXTAL_FRXETH || bytes4(data[i]) != IRateLimitedOFT.setDefaultRateLimitConfig.selector) {
                continue;
            }
            vm.prank(owners[i]);
            (bool ok,) = targets[i].call(data[i]);
            assertTrue(ok, "default alone");
        }
        uint256 unregistered = _deliver(IArmedOFT(FRAXTAL_FRXETH), ARBITRUM_EID, 1e18);

        console.log("first delivery gas, registered lane:", registered);
        console.log("first delivery gas, lane armed but never written:", unregistered);
        assertGt(unregistered, registered + 40_000);
    }

    function test_Spoke_DefaultIsItsLane() public {
        vm.createSelectFork(vm.envOr("ARBITRUM_RPC_URL", string("https://arb1.arbitrum.io/rpc")));
        script.simulateFlat();
        Token[] memory tokens = script.active();
        for (uint256 t; t < tokens.length; ++t) {
            IArmedOFT oft = IArmedOFT(script.proxyOft(tokens[t]));
            uint256 lane = RateLimitTable.laneLimit(tokens[t], 42161) * 1e18;
            _assertLane(oft.defaultRateLimitConfig(), lane, true);
            _assertLane(oft.rateLimitConfig(FRAXTAL_EID), lane, true);
            assertGt(oft.storedRateLimitState(FRAXTAL_EID).lastUpdated, 0, "hub lane registered");
        }
    }

    function _assertFraxtalAsTable(bool _withInbound) internal {
        (uint32[] memory eids, uint256[] memory chainids) = script.candidates();
        Token[] memory tokens = script.active();
        for (uint256 t; t < tokens.length; ++t) {
            IArmedOFT oft = IArmedOFT(script.lockbox(tokens[t]));
            _assertLane(oft.defaultRateLimitConfig(), RateLimitTable.floorLimit(tokens[t]) * 1e18, _withInbound);
            for (uint256 e; e < eids.length; ++e) {
                if (oft.peers(eids[e]) == bytes32(0)) continue;
                _assertLane(
                    oft.rateLimitConfig(eids[e]), RateLimitTable.laneLimit(tokens[t], chainids[e]) * 1e18, _withInbound
                );
                assertGt(oft.storedRateLimitState(eids[e]).lastUpdated, 0, "lane registered");
            }
        }
    }

    function _assertLane(IRateLimitedOFT.RateLimitConfig memory _c, uint256 _outbound, bool _withInbound) internal {
        assertTrue(_c.outboundEnabled, "outbound enabled");
        assertEq(_c.outboundWindow, RateLimitTable.WINDOW, "outbound window");
        assertEq(_c.outboundLimit, _outbound, "outbound limit");
        assertEq(_c.inboundEnabled, _withInbound, "inbound enabled");
        if (!_withInbound) return;
        assertEq(_c.inboundWindow, RateLimitTable.WINDOW, "inbound window");
        assertEq(_c.inboundLimit, _outbound * (10_000 + RateLimitTable.INBOUND_HEADROOM_BPS) / 10_000, "inbound limit");
    }

    function _inboundMessage(IArmedOFT _oft, uint32 _srcEid, uint256 _amountLD)
        internal
        view
        returns (address endpoint, Origin memory origin, bytes memory message)
    {
        endpoint = _oft.endpoint();
        origin = Origin({ srcEid: _srcEid, sender: _oft.peers(_srcEid), nonce: 1 });
        message = abi.encodePacked(bytes32(uint256(uint160(RECIPIENT))), uint64(_amountLD / 1e12));
    }

    function _deliver(IArmedOFT _oft, uint32 _srcEid, uint256 _amountLD) internal returns (uint256 gasUsed) {
        (address endpoint, Origin memory origin, bytes memory message) = _inboundMessage(_oft, _srcEid, _amountLD);
        vm.prank(endpoint);
        gasUsed = gasleft();
        _oft.lzReceive(origin, bytes32("guid"), message, address(0), "");
        gasUsed -= gasleft();
    }
}

/// @notice The *Remote entry points and `checkAll`, which read over eth_call and check each call with eth_call
///         from its owner. On the chains of the fork tests they must read and plan as the fork runs do. Needs
///         network access; FRAXTAL_RPC_URL and ARBITRUM_RPC_URL override the public RPCs, as in the fork
///         tests, and RPC_URL_5031 and RPC_URL_324 those of Somnia and zkSync Era.
contract RateLimitsRemoteTest is Test {
    uint256 internal constant FRAXTAL = 252;
    uint256 internal constant ARBITRUM = 42161;
    uint256 internal constant SOMNIA = 5031;
    uint256 internal constant ZKSYNC = 324;
    string internal constant PROBE = "WFRAX probe";

    RateLimitsHarness internal script;
    string internal fraxtalRpc;
    string internal arbitrumRpc;

    /// @dev Loading the JSON config needs more gas than Fraxtal's block gas limit, so it runs before any fork.
    function setUp() public {
        fraxtalRpc = vm.envOr("FRAXTAL_RPC_URL", string("https://rpc.frax.com"));
        arbitrumRpc = vm.envOr("ARBITRUM_RPC_URL", string("https://arb1.arbitrum.io/rpc"));
        script = new RateLimitsHarness();
        script.setUp();
        vm.makePersistent(address(script));
        script.setRpc(FRAXTAL, fraxtalRpc);
        script.setRpc(ARBITRUM, arbitrumRpc);
    }

    /// @dev The hub: a lane per spoke, and per-eid configs for the lanes above the floor.
    function test_Remote_Fraxtal_ReadsAndPlansAsTheFork() public {
        (bytes memory state,) = script.stateRemote(FRAXTAL, true);
        (address[] memory owners, address[] memory targets, bytes[] memory data) = script.planRemote(FRAXTAL, false, true);
        vm.createSelectFork(fraxtalRpc);
        assertEq(state, script.stateFork(), "state");
        _assertPlan(owners, targets, data, script.simulateFlat);
    }

    function test_Remote_Spoke_ReadsAndPlansAsTheFork() public {
        (bytes memory state,) = script.stateRemote(ARBITRUM, true);
        (address[] memory owners, address[] memory targets, bytes[] memory data) = script.planRemote(ARBITRUM, false, true);
        vm.createSelectFork(arbitrumRpc);
        assertEq(state, script.stateFork(), "state");
        _assertPlan(owners, targets, data, script.simulateFlat);
    }

    function test_Remote_Spoke_DisablesAsTheFork() public {
        (address[] memory owners, address[] memory targets, bytes[] memory data) = script.planRemote(ARBITRUM, true, true);
        vm.createSelectFork(arbitrumRpc);
        _assertPlan(owners, targets, data, script.disableFlat);
    }

    /// @dev Somnia has no Multicall3, so its reads go one eth_call at a time.
    function test_Remote_ReadsTheSameWithoutMulticall() public {
        (bytes memory batched, bool multicall) = script.stateRemote(ARBITRUM, true);
        assertTrue(multicall, "the reads went through Multicall3");
        (bytes memory single,) = script.stateRemote(ARBITRUM, false);
        assertEq(batched, single);
    }

    /// @dev The chains `runRemote` and `disableRemote` are for. Planning reverts unless every read succeeds
    ///      and every call passes eth_call from its owner.
    function test_Remote_Somnia_PlansApplyAndDisable() public {
        _planApplyAndDisable(SOMNIA);
    }

    function test_Remote_ZkSync_PlansApplyAndDisable() public {
        _planApplyAndDisable(ZKSYNC);
    }

    function test_Remote_RefusesACallItsOwnerCannotMake() public {
        address oft = script.proxyOft(Token.WFRAX);
        bytes memory data = _globalSwitch(false);
        script.checkCallRemote(ARBITRUM, script.ownerRemote(ARBITRUM, oft), PROBE, oft, data);
        try script.checkCallRemote(ARBITRUM, address(0xdEaD), PROBE, oft, data) {
            assertTrue(false, "a call from a non-owner passed");
        } catch Error(string memory reason) {
            assertTrue(_startsWith(reason, "RateLimits: WFRAX probe fails from the owner: vm.rpc: "), reason);
            assertTrue(_contains(reason, "revert"), reason);
        }
    }

    /// @dev Here the request fails because the RPC stops answering.
    function test_Remote_NamesTheCallWhenTheRpcFails() public {
        script.dropRpcAfterChainId(ARBITRUM);
        address oft = script.proxyOft(Token.WFRAX);
        try script.checkCallRemote(ARBITRUM, address(0xdEaD), PROBE, oft, _globalSwitch(false)) {
            assertTrue(false, "a call over a dead RPC passed");
        } catch Error(string memory reason) {
            assertTrue(_startsWith(reason, "RateLimits: WFRAX probe fails from the owner: vm.rpc: "), reason);
        }
    }

    function test_Remote_RefusesAnRpcOfAnotherChain() public {
        assertTrue(script.answers(FRAXTAL), "Fraxtal's RPC answers");
        script.setRpc(ARBITRUM, fraxtalRpc);
        vm.expectRevert(bytes("RateLimits: RPC does not answer as chain 42161; set RPC_URL_42161"));
        script.checkRemote(ARBITRUM);
    }

    /// @dev Fraxtal's RPC answers eth_chainId and then stops answering. Arbitrum, checked after Fraxtal, must
    ///      still be read in full. The RPCs of the other chains do not answer at all.
    function test_CheckAll_SkipsAChainWhoseRpcFailsPartway() public {
        uint256[] memory chains = script.activeChains();
        assertLt(_indexOf(chains, FRAXTAL), _indexOf(chains, ARBITRUM), "Fraxtal is checked before Arbitrum");
        script.setUnlistedRpcsDead();
        script.dropRpcAfterChainId(FRAXTAL);
        // Fraxtal's RPC must answer and then fail. If it were down, the chain id check would skip Fraxtal and
        // nothing would fail partway.
        try script.checkRemote(FRAXTAL) {
            assertTrue(false, "Fraxtal was read in full");
        } catch Error(string memory reason) {
            assertTrue(_contains(reason, "cannot read rateLimitGlobalConfig()"), reason);
        }

        uint256 failing = script.checkAll();

        assertTrue(!script.checkedInFull(FRAXTAL), "Fraxtal");
        assertTrue(script.checkedInFull(ARBITRUM), "Arbitrum");
        // Every chain but Arbitrum is skipped; Arbitrum counts if it differs from the table.
        assertEq(failing, chains.length - 1 + (script.driftOf(ARBITRUM) == 0 ? 0 : 1));
    }

    function _planApplyAndDisable(uint256 _chainid) internal {
        (, address[] memory applied,) = script.planRemote(_chainid, false, true);
        (, address[] memory disabled, bytes[] memory data) = script.planRemote(_chainid, true, true);
        for (uint256 i; i < data.length; ++i) {
            assertEq(data[i], _globalSwitch(true));
        }
        // Each OFT's global switch is in one of the two plans, so some call was checked from its owner.
        assertGt(applied.length + disabled.length, 0, "calls checked from the owner");
    }

    function _assertPlan(
        address[] memory _owners,
        address[] memory _targets,
        bytes[] memory _data,
        function() external returns (address[] memory, address[] memory, bytes[] memory) _forkPlan
    ) internal {
        (address[] memory owners, address[] memory targets, bytes[] memory data) = _forkPlan();
        assertEq(_owners.length, owners.length, "calls");
        for (uint256 i; i < owners.length; ++i) {
            assertEq(_owners[i], owners[i], "owner");
            assertEq(_targets[i], targets[i], "target");
            assertEq(_data[i], data[i], "data");
        }
    }

    function _globalSwitch(bool _disabled) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IRateLimitedOFT.setRateLimitGlobalConfig, (IRateLimitedOFT.RateLimitGlobalConfig({ isGloballyDisabled: _disabled }))
        );
    }

    function _indexOf(uint256[] memory _values, uint256 _value) internal pure returns (uint256) {
        for (uint256 i; i < _values.length; ++i) {
            if (_values[i] == _value) return i;
        }
        revert("not found");
    }

    function _startsWith(string memory _s, string memory _prefix) internal pure returns (bool) {
        bytes memory s = bytes(_s);
        bytes memory prefix = bytes(_prefix);
        if (s.length < prefix.length) return false;
        for (uint256 i; i < prefix.length; ++i) {
            if (s[i] != prefix[i]) return false;
        }
        return true;
    }

    function _contains(string memory _s, string memory _part) internal pure returns (bool) {
        bytes memory s = bytes(_s);
        bytes memory part = bytes(_part);
        for (uint256 i; i + part.length <= s.length; ++i) {
            bool same = true;
            for (uint256 j; j < part.length && same; ++j) {
                same = s[i + j] == part[j];
            }
            if (same) return true;
        }
        return false;
    }
}

/// @notice Revert reasons as `checkAll` and the remote runs print them, without a network.
contract RateLimitsReasonTest is Test {
    function test_ReasonDecodesErrorStringsAndCheatcodeErrors() public {
        RateLimitsHarness script = new RateLimitsHarness();
        assertEq(script.reasonOf(abi.encodeWithSignature("Error(string)", "RateLimits: no")), "RateLimits: no");
        string memory rpcError = 'vm.rpc: "eth_call": server returned an error response: error code 3: execution reverted';
        assertEq(script.reasonOf(abi.encodeWithSignature("CheatcodeError(string)", rpcError)), rpcError);
        // Anything else, such as a panic, comes out as hex.
        bytes memory panic = abi.encodeWithSignature("Panic(uint256)", 0x11);
        assertEq(script.reasonOf(panic), vm.toString(panic));
        assertEq(script.reasonOf(""), "0x");
    }
}
