// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";
import { Origin } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import { Token } from "scripts/L0Constants.sol";
import { SerializedTx } from "scripts/SafeBatchSerialize.sol";
import { IRateLimitedOFT } from "scripts/DeployFraxOFTProtocol/inherited/SetRateLimits.s.sol";
import { RateLimits } from "scripts/ops/RateLimits/RateLimits.s.sol";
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
contract RateLimitsHarness is RateLimits {
    bool internal outboundPhase;

    function setOutboundOnly(bool _outbound) external {
        outboundPhase = _outbound;
    }

    function _outboundOnly() internal view override returns (bool) {
        return outboundPhase;
    }

    function simulateFlat() external returns (address[] memory owners, address[] memory targets, bytes[] memory data) {
        OwnedTx[] memory txs = simulate();
        owners = new address[](txs.length);
        targets = new address[](txs.length);
        data = new bytes[](txs.length);
        for (uint256 i; i < txs.length; ++i) {
            (owners[i], targets[i], data[i]) = (txs[i].owner, txs[i].stx.to, txs[i].stx.data);
        }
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
