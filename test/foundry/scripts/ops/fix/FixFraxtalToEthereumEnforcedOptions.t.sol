// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";
import { SendParam, MessagingFee } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { OptionsBuilder } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/libs/OptionsBuilder.sol";
import { EnforcedOptionParam } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/interfaces/IOAppOptionsType3.sol";

import { FixFraxtalToEthereumEnforcedOptionsHarness } from "./FixFraxtalToEthereumEnforcedOptionsHarness.sol";

interface ILockboxView {
    function owner() external view returns (address);
    function peers(uint32 _eid) external view returns (bytes32);
    function enforcedOptions(uint32 _eid, uint16 _msgType) external view returns (bytes memory);
    function combineOptions(uint32 _eid, uint16 _msgType, bytes calldata _extraOptions)
        external
        view
        returns (bytes memory);
    function quoteSend(SendParam calldata _sendParam, bool _payInLzToken)
        external
        view
        returns (MessagingFee memory);
}

/// @notice Forks Fraxtal (public archive RPC; FRAXTAL_RPC_URL overrides it) and checks the Safe batch that raises
///         the Fraxtal lockboxes' enforced gas for Ethereum.
contract FixFraxtalToEthereumEnforcedOptionsTest is Test {
    using OptionsBuilder for bytes;

    address constant FRAXTAL_SAFE = 0x5f25218ed9474b721d6a38c115107428E832fA2E;
    address constant FPI_LOCKBOX = 0x75c38D46001b0F8108c4136216bd2694982C20FC;
    uint32 constant ETHEREUM_EID = 30101;

    string constant BATCH_PATH =
        "/scripts/ops/fix/FixEthereumEnforcedOptions/txs/FixFraxtalToEthereumEnforcedOptions.json";

    FixFraxtalToEthereumEnforcedOptionsHarness script;
    address[5] lockboxes;
    bytes typeOne;
    bytes typeTwo;

    /// @dev Deploying the script and loading its JSON config need more gas than Fraxtal's block gas limit, so
    ///      both run before the fork, with the chain id set to Fraxtal's so the config picks the Fraxtal Safe.
    function setUp() public {
        vm.chainId(252);
        script = new FixFraxtalToEthereumEnforcedOptionsHarness();
        script.setUp();
        vm.makePersistent(address(script));
        vm.createSelectFork(vm.envOr("FRAXTAL_RPC_URL", string("https://rpc.frax.com")));

        lockboxes = [
            script.fraxtalFrxUsdLockbox(),
            script.fraxtalSFrxUsdLockbox(),
            script.fraxtalFrxEthLockbox(),
            script.fraxtalSFrxEthLockbox(),
            script.fraxtalFraxLockbox()
        ];
        typeOne = OptionsBuilder.newOptions().addExecutorLzReceiveOption(350_000, 0);
        typeTwo = OptionsBuilder.newOptions().addExecutorLzReceiveOption(450_000, 0);
    }

    function test_OptionBytes() public {
        assertEq(typeOne, hex"00030100110100000000000000000000000000055730");
        assertEq(typeTwo, hex"0003010011010000000000000000000000000006ddd0");
    }

    function test_BatchSetsEthereumOptionsAndLeavesOtherLanes() public {
        uint32[4] memory others = [uint32(30110), 30380, 30410, 30184];
        bytes[2][4][5] memory before;
        for (uint256 l; l < 5; ++l) {
            for (uint256 e; e < others.length; ++e) {
                before[l][e][0] = ILockboxView(lockboxes[l]).enforcedOptions(others[e], 1);
                before[l][e][1] = ILockboxView(lockboxes[l]).enforcedOptions(others[e], 2);
            }
        }
        bytes memory fpiOne = ILockboxView(FPI_LOCKBOX).enforcedOptions(ETHEREUM_EID, 1);
        bytes memory fpiTwo = ILockboxView(FPI_LOCKBOX).enforcedOptions(ETHEREUM_EID, 2);

        _executeBatchFromDisk();

        for (uint256 l; l < 5; ++l) {
            assertEq(ILockboxView(lockboxes[l]).enforcedOptions(ETHEREUM_EID, 1), typeOne, "type 1");
            assertEq(ILockboxView(lockboxes[l]).enforcedOptions(ETHEREUM_EID, 2), typeTwo, "type 2");
            for (uint256 e; e < others.length; ++e) {
                assertEq(ILockboxView(lockboxes[l]).enforcedOptions(others[e], 1), before[l][e][0], "other lane type 1");
                assertEq(ILockboxView(lockboxes[l]).enforcedOptions(others[e], 2), before[l][e][1], "other lane type 2");
            }
        }
        assertEq(ILockboxView(FPI_LOCKBOX).enforcedOptions(ETHEREUM_EID, 1), fpiOne, "FPI type 1");
        assertEq(ILockboxView(FPI_LOCKBOX).enforcedOptions(ETHEREUM_EID, 2), fpiTwo, "FPI type 2");
    }

    function test_SafeOwnsEveryLockboxAndEachHasAnEthereumPeer() public {
        assertEq(script.delegate(), FRAXTAL_SAFE, "L0Config delegate");
        for (uint256 l; l < 5; ++l) {
            assertEq(ILockboxView(lockboxes[l]).owner(), FRAXTAL_SAFE, "owner");
            assertTrue(ILockboxView(lockboxes[l]).peers(ETHEREUM_EID) != bytes32(0), "Ethereum peer");
        }
    }

    function test_CombinedOptionsAfterBatch() public {
        _executeBatchFromDisk();

        bytes memory compose = OptionsBuilder.newOptions().addExecutorLzComposeOption(0, 800_000, 0);
        bytes memory expectedCompose = OptionsBuilder.newOptions().addExecutorLzReceiveOption(450_000, 0)
            .addExecutorLzComposeOption(0, 800_000, 0);
        for (uint256 l; l < 5; ++l) {
            assertEq(ILockboxView(lockboxes[l]).combineOptions(ETHEREUM_EID, 2, compose), expectedCompose, "compose");
            assertEq(ILockboxView(lockboxes[l]).combineOptions(ETHEREUM_EID, 1, ""), typeOne, "plain");
        }
    }

    function test_QuoteSendFeeRises() public {
        ILockboxView frxUsd = ILockboxView(lockboxes[0]);
        // When the batch is already live on chain the options do not move, so the fee stays the same.
        bool alreadyLive = keccak256(frxUsd.enforcedOptions(ETHEREUM_EID, 1)) == keccak256(typeOne);

        uint256 plainBefore = frxUsd.quoteSend(_sendParam(""), false).nativeFee;
        uint256 composeBefore = frxUsd.quoteSend(_sendParam(hex"01"), false).nativeFee;

        _executeBatchFromDisk();

        uint256 plainAfter = frxUsd.quoteSend(_sendParam(""), false).nativeFee;
        uint256 composeAfter = frxUsd.quoteSend(_sendParam(hex"01"), false).nativeFee;
        emit log_named_uint("plain fee before", plainBefore);
        emit log_named_uint("plain fee after", plainAfter);
        emit log_named_uint("compose fee before", composeBefore);
        emit log_named_uint("compose fee after", composeAfter);

        if (alreadyLive) {
            assertEq(plainAfter, plainBefore);
            assertEq(composeAfter, composeBefore);
        } else {
            assertGt(plainAfter, plainBefore, "plain fee");
            assertGt(composeAfter, composeBefore, "compose fee");
        }
    }

    function test_BatchOnDiskMatchesScript() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), BATCH_PATH));
        assertEq(vm.parseJsonUint(json, ".chainId"), 252, "chainId");

        (address[] memory targets, uint256[] memory values, bytes[] memory data) = script.buildAsSafe();
        assertEq(targets.length, 5, "script tx count");
        assertEq(_txCount(json), targets.length, "file tx count");

        bytes memory expected = abi.encodeWithSelector(bytes4(0xb98bd070), _ethereumParams());
        for (uint256 i; i < targets.length; ++i) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            assertEq(targets[i], lockboxes[i], "script target");
            assertEq(vm.parseJsonAddress(json, string.concat(key, ".to")), targets[i], "file target");
            assertEq(vm.parseUint(vm.parseJsonString(json, string.concat(key, ".value"))), values[i], "file value");
            assertEq(values[i], 0, "value");
            assertEq(vm.parseJsonBytes(json, string.concat(key, ".data")), data[i], "file data");
            assertEq(data[i], expected, "data");
            assertEq(vm.parseJsonString(json, string.concat(key, ".operation")), "0", "operation");
        }
    }

    /// @dev Mesh scripts pass the 200k/250k defaults; the shared helper must still write 350k/450k for Ethereum
    ///      and keep the defaults for other lanes.
    function test_SharedHelperKeepsEthereumGas() public {
        bytes memory defaultOne = OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0);
        bytes memory defaultTwo = OptionsBuilder.newOptions().addExecutorLzReceiveOption(250_000, 0);

        EnforcedOptionParam[] memory eth = script.helperParams(ETHEREUM_EID, defaultOne, defaultTwo);
        assertEq(eth.length, 2);
        assertEq(eth[0].eid, ETHEREUM_EID);
        assertEq(eth[0].msgType, 1);
        assertEq(eth[0].options, typeOne);
        assertEq(eth[1].msgType, 2);
        assertEq(eth[1].options, typeTwo);

        EnforcedOptionParam[] memory arb = script.helperParams(30110, defaultOne, defaultTwo);
        assertEq(arb[0].options, defaultOne);
        assertEq(arb[1].options, defaultTwo);
    }

    function _executeBatchFromDisk() internal {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), BATCH_PATH));
        uint256 n = _txCount(json);
        assertEq(n, 5, "tx count");
        for (uint256 i; i < n; ++i) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            address to = vm.parseJsonAddress(json, string.concat(key, ".to"));
            uint256 value = vm.parseUint(vm.parseJsonString(json, string.concat(key, ".value")));
            bytes memory data = vm.parseJsonBytes(json, string.concat(key, ".data"));
            vm.prank(FRAXTAL_SAFE);
            (bool ok,) = to.call{ value: value }(data);
            assertTrue(ok, "batch tx reverted");
        }
    }

    function _txCount(string memory _json) internal view returns (uint256 n) {
        while (vm.keyExists(_json, string.concat(".transactions[", vm.toString(n), "]"))) ++n;
    }

    function _ethereumParams() internal view returns (EnforcedOptionParam[] memory params) {
        params = new EnforcedOptionParam[](2);
        params[0] = EnforcedOptionParam({ eid: ETHEREUM_EID, msgType: 1, options: typeOne });
        params[1] = EnforcedOptionParam({ eid: ETHEREUM_EID, msgType: 2, options: typeTwo });
    }

    function _sendParam(bytes memory _composeMsg) internal pure returns (SendParam memory) {
        return SendParam({
            dstEid: ETHEREUM_EID,
            to: bytes32(uint256(uint160(address(0xBEEF)))),
            amountLD: 1e18,
            minAmountLD: 0,
            extraOptions: _composeMsg.length == 0
                ? bytes("")
                : OptionsBuilder.newOptions().addExecutorLzComposeOption(0, 800_000, 0),
            composeMsg: _composeMsg,
            oftCmd: ""
        });
    }
}
