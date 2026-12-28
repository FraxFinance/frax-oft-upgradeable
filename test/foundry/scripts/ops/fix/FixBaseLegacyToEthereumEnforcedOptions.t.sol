// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";
import { SendParam, MessagingFee } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { OptionsBuilder } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/libs/OptionsBuilder.sol";
import { EnforcedOptionParam } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/interfaces/IOAppOptionsType3.sol";

import { FixBaseLegacyToEthereumEnforcedOptionsHarness } from "./FixBaseLegacyToEthereumEnforcedOptionsHarness.sol";

interface ILegacyOftView {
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

interface IEndpointDelegate {
    function delegates(address _oapp) external view returns (address);
}

/// @notice Forks Base (public RPC; BASE_RPC_URL overrides it) and checks the Safe batch that raises the legacy
///         Base OFTs' enforced gas for Ethereum.
contract FixBaseLegacyToEthereumEnforcedOptionsTest is Test {
    using OptionsBuilder for bytes;

    address constant BASE_SAFE = 0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53;
    address constant ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    uint32 constant ETHEREUM_EID = 30101;
    uint256 constant TARGETS = 5;

    string constant BATCH_PATH =
        "/scripts/ops/fix/FixEthereumEnforcedOptions/txs/FixBaseLegacyToEthereumEnforcedOptions.json";

    FixBaseLegacyToEthereumEnforcedOptionsHarness script;
    address[TARGETS] ofts;
    address fpi;
    bytes[TARGETS] typeOne;
    bytes[TARGETS] typeTwo;

    /// @dev Deploying the script and loading its JSON config run before the fork, with the chain id set to Base's
    ///      so the config picks the legacy Base entry and its Safe.
    function setUp() public {
        vm.chainId(8453);
        script = new FixBaseLegacyToEthereumEnforcedOptionsHarness();
        script.setUp();
        vm.makePersistent(address(script));
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com")));

        // Same order as ethLockboxesLegacy, which the script walks.
        ofts = [
            script.ethFraxLockboxLegacy(), // FXS
            script.ethSFraxLockboxLegacy(),
            script.ethSFrxEthLockboxLegacy(),
            script.ethFrxUsdLockboxLegacy(), // FRAX v1
            script.ethFrxEthLockboxLegacy()
        ];
        fpi = script.ethFpiLockboxLegacy();

        typeOne[0] = OptionsBuilder.newOptions().addExecutorLzReceiveOption(700_000, 0);
        typeTwo[0] = OptionsBuilder.newOptions().addExecutorLzReceiveOption(850_000, 0);
        for (uint256 i = 1; i < TARGETS; ++i) {
            typeOne[i] = OptionsBuilder.newOptions().addExecutorLzReceiveOption(350_000, 0);
            typeTwo[i] = OptionsBuilder.newOptions().addExecutorLzReceiveOption(450_000, 0);
        }
    }

    function test_OptionBytes() public {
        assertEq(typeOne[0], hex"000301001101000000000000000000000000000aae60");
        assertEq(typeTwo[0], hex"000301001101000000000000000000000000000cf850");
        assertEq(typeOne[1], hex"00030100110100000000000000000000000000055730");
        assertEq(typeTwo[1], hex"0003010011010000000000000000000000000006ddd0");
    }

    function test_BatchSetsEthereumOptionsAndLeavesOtherLanes() public {
        uint32[5] memory others = [uint32(30255), 30243, 30151, 30110, 30184];
        bytes[2][5][TARGETS] memory before;
        for (uint256 o; o < TARGETS; ++o) {
            for (uint256 e; e < others.length; ++e) {
                before[o][e][0] = ILegacyOftView(ofts[o]).enforcedOptions(others[e], 1);
                before[o][e][1] = ILegacyOftView(ofts[o]).enforcedOptions(others[e], 2);
            }
        }
        bytes memory fpiOne = ILegacyOftView(fpi).enforcedOptions(ETHEREUM_EID, 1);
        bytes memory fpiTwo = ILegacyOftView(fpi).enforcedOptions(ETHEREUM_EID, 2);

        _executeBatchFromDisk();

        for (uint256 o; o < TARGETS; ++o) {
            assertEq(ILegacyOftView(ofts[o]).enforcedOptions(ETHEREUM_EID, 1), typeOne[o], "type 1");
            assertEq(ILegacyOftView(ofts[o]).enforcedOptions(ETHEREUM_EID, 2), typeTwo[o], "type 2");
            for (uint256 e; e < others.length; ++e) {
                assertEq(ILegacyOftView(ofts[o]).enforcedOptions(others[e], 1), before[o][e][0], "other lane type 1");
                assertEq(ILegacyOftView(ofts[o]).enforcedOptions(others[e], 2), before[o][e][1], "other lane type 2");
            }
        }
        assertEq(ILegacyOftView(fpi).enforcedOptions(ETHEREUM_EID, 1), fpiOne, "FPI type 1");
        assertEq(ILegacyOftView(fpi).enforcedOptions(ETHEREUM_EID, 2), fpiTwo, "FPI type 2");
    }

    function test_SafeOwnsEveryTargetAndEachHasAnEthereumPeer() public {
        assertEq(script.delegate(), BASE_SAFE, "L0Config delegate");
        assertEq(script.legacyOftCount(), TARGETS + 1, "ethLockboxesLegacy length");
        for (uint256 o; o < TARGETS; ++o) {
            assertEq(ILegacyOftView(ofts[o]).owner(), BASE_SAFE, "owner");
            assertEq(IEndpointDelegate(ENDPOINT).delegates(ofts[o]), BASE_SAFE, "endpoint delegate");
            // The Ethereum legacy lockboxes sit at the same addresses as the Base OFTs.
            assertEq(ILegacyOftView(ofts[o]).peers(ETHEREUM_EID), bytes32(uint256(uint160(ofts[o]))), "Ethereum peer");
        }
        assertEq(ILegacyOftView(fpi).peers(ETHEREUM_EID), bytes32(0), "FPI has no Ethereum peer");
    }

    function test_CombinedOptionsAfterBatch() public {
        _executeBatchFromDisk();

        bytes memory compose = OptionsBuilder.newOptions().addExecutorLzComposeOption(0, 500_000, 0);
        for (uint256 o; o < TARGETS; ++o) {
            bytes memory expectedCompose = bytes.concat(typeTwo[o], _composeOnly(500_000));
            assertEq(ILegacyOftView(ofts[o]).combineOptions(ETHEREUM_EID, 2, compose), expectedCompose, "compose");
            assertEq(ILegacyOftView(ofts[o]).combineOptions(ETHEREUM_EID, 1, ""), typeOne[o], "plain");
        }
    }

    function test_QuoteSendWorksAndFeeRises() public {
        uint256[TARGETS] memory plainBefore;
        uint256[TARGETS] memory composeBefore;
        bool[TARGETS] memory alreadyLive;
        for (uint256 o; o < TARGETS; ++o) {
            // When the batch is already live on chain the options do not move, so the fee stays the same.
            alreadyLive[o] = keccak256(ILegacyOftView(ofts[o]).enforcedOptions(ETHEREUM_EID, 1)) == keccak256(typeOne[o]);
            plainBefore[o] = ILegacyOftView(ofts[o]).quoteSend(_sendParam(""), false).nativeFee;
            composeBefore[o] = ILegacyOftView(ofts[o]).quoteSend(_sendParam(hex"01"), false).nativeFee;
        }

        _executeBatchFromDisk();

        for (uint256 o; o < TARGETS; ++o) {
            uint256 plainAfter = ILegacyOftView(ofts[o]).quoteSend(_sendParam(""), false).nativeFee;
            uint256 composeAfter = ILegacyOftView(ofts[o]).quoteSend(_sendParam(hex"01"), false).nativeFee;
            emit log_named_address("oft", ofts[o]);
            emit log_named_uint("  plain fee before", plainBefore[o]);
            emit log_named_uint("  plain fee after", plainAfter);
            emit log_named_uint("  compose fee before", composeBefore[o]);
            emit log_named_uint("  compose fee after", composeAfter);

            if (alreadyLive[o]) {
                assertEq(plainAfter, plainBefore[o]);
                assertEq(composeAfter, composeBefore[o]);
            } else {
                assertGt(plainAfter, plainBefore[o], "plain fee");
                assertGt(composeAfter, composeBefore[o], "compose fee");
            }
        }
    }

    function test_BatchOnDiskMatchesScript() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), BATCH_PATH));
        assertEq(vm.parseJsonUint(json, ".chainId"), 8453, "chainId");

        (address[] memory targets, uint256[] memory values, bytes[] memory data) = script.buildAsSafe();
        assertEq(targets.length, TARGETS, "script tx count");
        assertEq(_txCount(json), targets.length, "file tx count");

        for (uint256 i; i < targets.length; ++i) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            assertEq(targets[i], ofts[i], "script target");
            assertEq(vm.parseJsonAddress(json, string.concat(key, ".to")), targets[i], "file target");
            assertEq(vm.parseUint(vm.parseJsonString(json, string.concat(key, ".value"))), values[i], "file value");
            assertEq(values[i], 0, "value");
            assertEq(vm.parseJsonBytes(json, string.concat(key, ".data")), data[i], "file data");
            assertEq(data[i], abi.encodeWithSelector(bytes4(0xb98bd070), _ethereumParams(i)), "data");
            assertEq(vm.parseJsonString(json, string.concat(key, ".operation")), "0", "operation");
        }
    }

    function _executeBatchFromDisk() internal {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), BATCH_PATH));
        uint256 n = _txCount(json);
        assertEq(n, TARGETS, "tx count");
        for (uint256 i; i < n; ++i) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            address to = vm.parseJsonAddress(json, string.concat(key, ".to"));
            uint256 value = vm.parseUint(vm.parseJsonString(json, string.concat(key, ".value")));
            bytes memory data = vm.parseJsonBytes(json, string.concat(key, ".data"));
            vm.prank(BASE_SAFE);
            (bool ok,) = to.call{ value: value }(data);
            assertTrue(ok, "batch tx reverted");
        }
    }

    function _txCount(string memory _json) internal view returns (uint256 n) {
        while (vm.keyExists(_json, string.concat(".transactions[", vm.toString(n), "]"))) ++n;
    }

    function _ethereumParams(uint256 _i) internal view returns (EnforcedOptionParam[] memory params) {
        params = new EnforcedOptionParam[](2);
        params[0] = EnforcedOptionParam({ eid: ETHEREUM_EID, msgType: 1, options: typeOne[_i] });
        params[1] = EnforcedOptionParam({ eid: ETHEREUM_EID, msgType: 2, options: typeTwo[_i] });
    }

    /// @dev The compose option without the 0x0003 type prefix, as combineOptions appends it.
    function _composeOnly(uint128 _gas) internal pure returns (bytes memory) {
        bytes memory full = OptionsBuilder.newOptions().addExecutorLzComposeOption(0, _gas, 0);
        bytes memory tail = new bytes(full.length - 2);
        for (uint256 i; i < tail.length; ++i) tail[i] = full[i + 2];
        return tail;
    }

    function _sendParam(bytes memory _composeMsg) internal pure returns (SendParam memory) {
        return SendParam({
            dstEid: ETHEREUM_EID,
            to: bytes32(uint256(uint160(address(0xBEEF)))),
            amountLD: 1e18,
            minAmountLD: 0,
            extraOptions: _composeMsg.length == 0
                ? bytes("")
                : OptionsBuilder.newOptions().addExecutorLzComposeOption(0, 500_000, 0),
            composeMsg: _composeMsg,
            oftCmd: ""
        });
    }
}
