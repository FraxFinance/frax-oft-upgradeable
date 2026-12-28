// SPDX-License-Identifier: ISC
pragma solidity ^0.8.19;

import "./FixDVNsInherited.s.sol";

// Reset the DVNs of a chain based on it's config (`config/`)
contract FixDVNs is FixDVNsInherited {
    using stdJson for string;
    using Strings for uint256;

    function filename() public view override returns (string memory) {
        return filenameForStep("2d_FixDVNsMovementAptos");
    }

    function run() public override {
        for (uint256 i = 0; i < expectedProxyOfts.length; i++) {
            proxyOfts.push(expectedProxyOfts[i]);
        }

        for (uint256 i = 0; i < proxyConfigs.length; i++) {
            if (proxyConfigs[i].chainid != FRAXTAL_CHAIN_ID) continue;
            if (!matchesSource(proxyConfigs[i])) continue;
            // skip zk-chains
            if (proxyConfigs[i].chainid == 324 || proxyConfigs[i].chainid == 2741) {
                continue;
            }

            fixDVNs(proxyConfigs[i]);
        }
    }

    function fixDVNs(L0Config memory _config) public simulateAndWriteTxs(_config) {
        for (uint256 i = 0; i < nonEvmConfigs.length; i++) {
            if (nonEvmConfigs[i].chainid != 22222222 && nonEvmConfigs[i].chainid != 33333333) continue; // only consider aptos, movement
            if (!matchesNonEvmDestination(_config, nonEvmConfigs[i])) continue;

            address[] memory ofts = connectedOftsWithPeer(nonEvmConfigs[i]);
            if (ofts.length == 0) continue;

            L0Config[] memory tempConfigs = new L0Config[](1);
            tempConfigs[0] = nonEvmConfigs[i];
            setDVNs({_connectedConfig: _config, _connectedOfts: ofts, _configs: tempConfigs});
        }
    }
}
