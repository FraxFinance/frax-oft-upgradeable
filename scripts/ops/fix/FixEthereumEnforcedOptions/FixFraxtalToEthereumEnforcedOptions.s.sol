// SPDX-License-Identifier: ISC
pragma solidity ^0.8.19;

import "scripts/DeployFraxOFTProtocol/DeployFraxOFTProtocol.s.sol";

interface IOwnerAndPeers {
    function owner() external view returns (address);
    function peers(uint32 _eid) external view returns (bytes32);
}

/**
 * @title FixFraxtalToEthereumEnforcedOptions
 * @notice Raise the enforced lzReceive gas on the Fraxtal lockboxes for messages going to Ethereum:
 *         350,000 for SEND (type 1) and 450,000 for SEND_AND_CALL (type 2).
 * @dev EIP-8037 and EIP-8038 raise the cost of a new storage slot on Ethereum from 22,100 to 110,020 gas.
 *      A delivery to a new frxUSD holder then needs about 247k gas and a Hop compose receive about 370k.
 *      With 200k/250k options the Ethereum executor gives 222k (type 1) and 273k (type 2), so those
 *      deliveries would stay stuck until someone re-executes them with more gas.
 *
 * Run command:
 * forge script scripts/ops/fix/FixEthereumEnforcedOptions/FixFraxtalToEthereumEnforcedOptions.s.sol --rpc-url https://rpc.frax.com --ffi
 */
contract FixFraxtalToEthereumEnforcedOptions is DeployFraxOFTProtocol {
    using OptionsBuilder for bytes;

    uint32 constant ETHEREUM_EID = 30101;
    uint128 constant SEND_GAS = 350_000;
    uint128 constant SEND_AND_CALL_GAS = 450_000;

    L0Config[] ethereumConfigAsArray;

    function setEvmEnforcedOptions(
        address[] memory _connectedOfts,
        L0Config[] memory _configs
    ) public override {
        bytes memory optionsTypeOne = OptionsBuilder.newOptions().addExecutorLzReceiveOption(SEND_GAS, 0);
        bytes memory optionsTypeTwo = OptionsBuilder.newOptions().addExecutorLzReceiveOption(SEND_AND_CALL_GAS, 0);

        setEnforcedOptions({
            _connectedOfts: _connectedOfts,
            _configs: _configs,
            _optionsTypeOne: optionsTypeOne,
            _optionsTypeTwo: optionsTypeTwo
        });
    }

    function filename() public view override returns (string memory) {
        string memory root = vm.projectRoot();
        return string.concat(
            root, "/scripts/ops/fix/FixEthereumEnforcedOptions/txs/FixFraxtalToEthereumEnforcedOptions.json"
        );
    }

    function run() public override simulateAndWriteTxs(broadcastConfig) {
        build();
    }

    /// @notice Builds the batch on the current fork; the caller must be pranking as the Fraxtal Safe.
    function build() public {
        require(block.chainid == 252, "Run against Fraxtal");

        delete proxyOfts;
        proxyOfts.push(fraxtalFrxUsdLockbox);
        proxyOfts.push(fraxtalSFrxUsdLockbox);
        proxyOfts.push(fraxtalFrxEthLockbox);
        proxyOfts.push(fraxtalSFrxEthLockbox);
        proxyOfts.push(fraxtalFraxLockbox);
        // The FPI lockbox has no Ethereum peer, so it gets no Ethereum options.

        for (uint256 i = 0; i < proxyOfts.length; i++) {
            require(IOwnerAndPeers(proxyOfts[i]).peers(ETHEREUM_EID) != bytes32(0), "Lockbox has no Ethereum peer");
            require(IOwnerAndPeers(proxyOfts[i]).owner() == broadcastConfig.delegate, "Fraxtal Safe does not own the lockbox");
        }

        delete ethereumConfigAsArray;
        for (uint256 i = 0; i < proxyConfigs.length; i++) {
            if (proxyConfigs[i].eid == ETHEREUM_EID) {
                ethereumConfigAsArray.push(proxyConfigs[i]);
            }
        }
        require(ethereumConfigAsArray.length == 1, "Ethereum config not found or duplicated");

        setEvmEnforcedOptions({
            _connectedOfts: proxyOfts,
            _configs: ethereumConfigAsArray
        });
    }
}
