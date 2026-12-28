// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.22;

import { EnforcedOptionParam } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import { L0Config } from "scripts/L0Constants.sol";
import { FixFraxtalToEthereumEnforcedOptions } from
    "scripts/ops/fix/FixEthereumEnforcedOptions/FixFraxtalToEthereumEnforcedOptions.s.sol";

/// @dev The script under test, built on the test's fork instead of a fork of its own, with no file written.
///      It lives outside the .t.sol file because forge would run the script's public getters that start with
///      "test" (testnetConfigs and others) as tests.
contract FixFraxtalToEthereumEnforcedOptionsHarness is FixFraxtalToEthereumEnforcedOptions {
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

    /// @dev What the shared helper writes for one destination, given the defaults a mesh script passes in.
    ///      No OFTs are passed, so nothing is called.
    function helperParams(uint256 _eid, bytes memory _optionsTypeOne, bytes memory _optionsTypeTwo)
        external
        returns (EnforcedOptionParam[] memory params)
    {
        L0Config[] memory configs = new L0Config[](1);
        for (uint256 i; i < proxyConfigs.length; ++i) {
            if (proxyConfigs[i].eid == _eid) configs[0] = proxyConfigs[i];
        }
        require(configs[0].eid == _eid, "config not found");

        setEnforcedOptions({
            _connectedOfts: new address[](0),
            _configs: configs,
            _optionsTypeOne: _optionsTypeOne,
            _optionsTypeTwo: _optionsTypeTwo
        });
        params = enforcedOptionParams;
    }

    function delegate() external view returns (address) {
        return broadcastConfig.delegate;
    }
}
