// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { FixBaseLegacyToEthereumEnforcedOptions } from
    "scripts/ops/fix/FixEthereumEnforcedOptions/FixBaseLegacyToEthereumEnforcedOptions.s.sol";

/// @dev The script under test, built on the test's fork instead of a fork of its own, with no file written.
///      It lives outside the .t.sol file because forge would run the script's public getters that start with
///      "test" (testnetConfigs and others) as tests.
contract FixBaseLegacyToEthereumEnforcedOptionsHarness is FixBaseLegacyToEthereumEnforcedOptions {
    function buildAsSafe() external returns (address[] memory targets, uint256[] memory values, bytes[] memory data) {
        delete serializedTxs;
        vm.startPrank(broadcastConfig.delegate);
        build();
        vm.stopPrank();

        targets = new address[](serializedTxs.length);
        values = new uint256[](serializedTxs.length);
        data = new bytes[](serializedTxs.length);
        for (uint256 i; i < serializedTxs.length; ++i) {
            (targets[i], values[i], data[i]) = (serializedTxs[i].to, serializedTxs[i].value, serializedTxs[i].data);
        }
    }

    function delegate() external view returns (address) {
        return broadcastConfig.delegate;
    }

    function legacyOftCount() external view returns (uint256) {
        return ethLockboxesLegacy.length;
    }
}
