// SPDX-License-Identifier: ISC
pragma solidity ^0.8.19;

import "scripts/DeployFraxOFTProtocol/DeployFraxOFTProtocol.s.sol";

interface ILegacyOftOwnerAndPeers {
    function owner() external view returns (address);
    function peers(uint32 _eid) external view returns (bytes32);
}

/**
 * @title FixBaseLegacyToEthereumEnforcedOptions
 * @notice Raise the enforced lzReceive gas on the legacy Base OFTs for messages going to Ethereum.
 *         FRAX, sFRAX, frxETH and sfrxETH get 350,000 for SEND (type 1) and 450,000 for SEND_AND_CALL (type 2).
 *         FXS gets 700,000 and 850,000.
 * @dev EIP-8037 and EIP-8038 raise the cost of a new storage slot on Ethereum from 22,100 to 110,020 gas.
 *      Measured on the Ethereum legacy lockboxes, a delivery to a new holder then needs about 170k (type 1)
 *      and 290k (type 2), so a 250k type 2 option leaves the executor short. Those deliveries would stay
 *      stuck until someone re-executes them with more gas.
 *      FXS writes vote checkpoints on every transfer, up to four new slots per delivery, so it needs about
 *      534k (type 1) and 649k (type 2), even an existing holder about 335k and 452k. The shared helper's
 *      Ethereum values do not cover that, so this script writes its options directly instead of going
 *      through setEnforcedOptions.
 *      The legacy FPI OFT has no Ethereum peer and is left out.
 *
 * Run command:
 * forge script scripts/ops/fix/FixEthereumEnforcedOptions/FixBaseLegacyToEthereumEnforcedOptions.s.sol --rpc-url https://base-rpc.publicnode.com --ffi
 */
contract FixBaseLegacyToEthereumEnforcedOptions is DeployFraxOFTProtocol {
    using OptionsBuilder for bytes;

    uint32 constant ETHEREUM_EID = 30101;
    uint128 constant SEND_GAS = 350_000;
    uint128 constant SEND_AND_CALL_GAS = 450_000;
    uint128 constant FXS_SEND_GAS = 700_000;
    uint128 constant FXS_SEND_AND_CALL_GAS = 850_000;

    function filename() public view override returns (string memory) {
        string memory root = vm.projectRoot();
        return string.concat(
            root, "/scripts/ops/fix/FixEthereumEnforcedOptions/txs/FixBaseLegacyToEthereumEnforcedOptions.json"
        );
    }

    function run() public override simulateAndWriteTxs(broadcastConfig) {
        build();
    }

    /// @notice Builds the batch on the current fork; the caller must be pranking as the Base Safe.
    function build() public {
        require(block.chainid == 8453, "Run against Base");
        require(_hasEthereumLegacyConfig(), "Ethereum legacy config not found");

        delete legacyOfts;
        for (uint256 i = 0; i < ethLockboxesLegacy.length; i++) {
            address oft = ethLockboxesLegacy[i];
            if (ILegacyOftOwnerAndPeers(oft).peers(ETHEREUM_EID) == bytes32(0)) continue;
            // An OFT with an Ethereum peer that the Safe cannot reconfigure would break at the fork, so stop here.
            require(ILegacyOftOwnerAndPeers(oft).owner() == broadcastConfig.delegate, "Base Safe does not own the OFT");
            legacyOfts.push(oft);
        }

        for (uint256 i = 0; i < legacyOfts.length; i++) {
            (uint128 sendGas, uint128 sendAndCallGas) = ethereumGas(legacyOfts[i]);

            delete enforcedOptionParams;
            enforcedOptionParams.push(
                EnforcedOptionParam(
                    ETHEREUM_EID, 1, OptionsBuilder.newOptions().addExecutorLzReceiveOption(sendGas, 0)
                )
            );
            enforcedOptionParams.push(
                EnforcedOptionParam(
                    ETHEREUM_EID, 2, OptionsBuilder.newOptions().addExecutorLzReceiveOption(sendAndCallGas, 0)
                )
            );
            setEnforcedOption({ _connectedOft: legacyOfts[i] });
        }
    }

    function ethereumGas(address _oft) public view returns (uint128 sendGas, uint128 sendAndCallGas) {
        if (_oft == ethFraxLockboxLegacy) return (FXS_SEND_GAS, FXS_SEND_AND_CALL_GAS);
        return (SEND_GAS, SEND_AND_CALL_GAS);
    }

    function _hasEthereumLegacyConfig() internal view returns (bool) {
        for (uint256 i = 0; i < legacyConfigs.length; i++) {
            if (legacyConfigs[i].eid == ETHEREUM_EID) return true;
        }
        return false;
    }
}
