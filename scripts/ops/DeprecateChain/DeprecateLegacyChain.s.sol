// SPDX-License-Identifier: ISC
pragma solidity ^0.8.0;

import "./DeprecateChain.s.sol";

/// @notice DeprecateChain for the legacy OFT sets: disconnects one chain from the L0Config `Legacy`
///         chains (Ethereum, Metis, Blast, Base) and from Fraxtal.
///
///         Differences from DeprecateChain:
///           - OFTs on the `Legacy` chains are L0Constants' `ethLockboxesLegacy`, at the same address
///             on each of them; on Fraxtal they are the OFTs its lockboxes replaced
///           - the Solana peers are the legacy program's OFT stores, which NonEvmPeers.json does not hold
///           - the receive library is pinned to BlockedMessageLib instead of reset to DEFAULT, so
///             nothing from the chain can be verified again even if a peer were restored
///           - files are named `<symbol>-legacy`, as the legacy symbols predate the FXS -> FRAX rename
///
///         The current OFT set is untouched. Settings that are already reset produce no call.
///
/// Usage (Solana; set TARGET_CHAIN_ID to generate for one chain only):
///   DEPRECATE_CHAIN_ID=111111111 \
///     forge script scripts/ops/DeprecateChain/DeprecateLegacyChain.s.sol --ffi
///
/// Env vars: those of DeprecateChain, plus
///   RPC_URL_<chainid>  Overrides a chain's L0Config RPC. One dead RPC stops the whole run.
contract DeprecateLegacyChain is DeprecateChain {
    using Strings for uint256;

    uint256 internal constant FRAXTAL_CHAIN_ID = 252;
    uint256 internal constant SOLANA_EID = 30168;

    /// @dev DeprecateChain iterates `proxyConfigs`, so the legacy chains and Fraxtal take their place.
    function loadJsonConfig() public override {
        super.loadJsonConfig();

        L0Config memory fraxtalConfig;
        for (uint256 i = 0; i < proxyConfigs.length; i++) {
            if (proxyConfigs[i].chainid == FRAXTAL_CHAIN_ID) fraxtalConfig = proxyConfigs[i];
        }
        require(fraxtalConfig.chainid == FRAXTAL_CHAIN_ID, "Fraxtal not found in Proxy configs");

        delete proxyConfigs;
        for (uint256 i = 0; i < legacyConfigs.length; i++) {
            _pushChain(legacyConfigs[i]);
        }
        _pushChain(fraxtalConfig);
    }

    function _pushChain(L0Config memory _config) internal {
        _config.RPC = vm.envOr(string.concat("RPC_URL_", _config.chainid.toString()), _config.RPC);
        proxyConfigs.push(_config);
    }

    function _legacyOfts(uint256 _chainId) internal view returns (address[] memory) {
        return _chainId == FRAXTAL_CHAIN_ID ? expectedProxyOfts : ethLockboxesLegacy;
    }

    function _populateConnectedOfts() public override {
        connectedOfts = _legacyOfts(simulateConfig.chainid);
    }

    function _tokenNameForIndex(uint256 _idx) internal pure override returns (string memory) {
        if (_idx == uint256(Token.WFRAX)) return "fxs-legacy";
        if (_idx == uint256(Token.SFRXUSD)) return "sfrax-legacy";
        if (_idx == uint256(Token.SFRXETH)) return "sfrxeth-legacy";
        if (_idx == uint256(Token.FRXUSD)) return "frax-legacy";
        if (_idx == uint256(Token.FRXETH)) return "frxeth-legacy";
        if (_idx == uint256(Token.FPI)) return "fpi-legacy";
        revert("unknown token index");
    }

    function _expectedPeerForConfig(L0Config memory _peer, uint256 _tokenIndex)
        internal
        view
        override
        returns (bytes32)
    {
        for (uint256 i = 0; i < nonEvmConfigs.length; i++) {
            if (nonEvmConfigs[i].eid != _peer.eid) continue;
            return _peer.eid == SOLANA_EID ? _legacySolanaPeer(_tokenIndex) : bytes32(0);
        }
        return addressToBytes32(_legacyOfts(_peer.chainid)[_tokenIndex]);
    }

    /// @dev OFT stores of the legacy Solana program DBQQ2NrApPx8uarKmBtZGTg6jsPk4ya2Mi2hRKZvV2tY.
    function _legacySolanaPeer(uint256 _tokenIndex) internal pure returns (bytes32) {
        if (_tokenIndex == uint256(Token.WFRAX)) {
            return 0x402e86d1cfd2cde4fac63aa8d9892eca6d3c0e08e8335622124332a95df6c10c;
        }
        if (_tokenIndex == uint256(Token.SFRXUSD)) {
            return 0x206fdd7d0be90d8ff93f6f7f4bd4d8b42ca8977317da0b7d2861299e3c589dd8;
        }
        if (_tokenIndex == uint256(Token.SFRXETH)) {
            return 0x6a7942e4eb4938d5490d8187183d01123f515025f4244670aff7f8ecd2250d50;
        }
        if (_tokenIndex == uint256(Token.FRXUSD)) {
            return 0x656d91ab3d464c05cd1345ce21c78e36140a36491e102fbb08c58af73aafe89b;
        }
        if (_tokenIndex == uint256(Token.FRXETH)) {
            return 0x94791ba0aae2b57460c63d36346392d849b22f39fd3eafad5bc82d01e352dde6;
        }
        return bytes32(0); // legacy FPI never reached Solana
    }

    /// @dev Pins BlockedMessageLib instead of DEFAULT. A wired route always has its send side blocked
    ///      by now, either queued in this file or already on-chain; any other route is left alone.
    function _resetReceiveLibraryToDefaultIfNeeded(L0Config memory _connectedConfig, address _connectedOft, uint32 _eid)
        internal
        override
    {
        IMessageLibManager endpoint = IMessageLibManager(_connectedConfig.endpoint);
        address blocked = IEndpointBlockedLibrary(_connectedConfig.endpoint).blockedLibrary();

        if (serializedTxs.length == 0) {
            try endpoint.getSendLibrary(_connectedOft, _eid) returns (address currentSendLib) {
                if (currentSendLib != blocked) return;
            } catch {
                return;
            }
        }

        try endpoint.getReceiveLibrary(_connectedOft, _eid) returns (address currentReceiveLib, bool) {
            if (currentReceiveLib == blocked) return;
        } catch {} // no default library for this eid: pin the blocked one

        bytes memory data = abi.encodeCall(IMessageLibManager.setReceiveLibrary, (_connectedOft, _eid, blocked, 0));
        if (!_bypassChainCalls()) {
            _safeCall(_connectedConfig.endpoint, data, "setReceiveLibrary(blocked)");
        }
        pushSerializedTx({_name: "setReceiveLibrary", _to: _connectedConfig.endpoint, _value: 0, _data: data});
    }
}
