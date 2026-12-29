// SPDX-License-Identifier: ISC
pragma solidity ^0.8.19;

import { Token } from "scripts/L0Constants.sol";

/// @title Rate limits of the OFT mesh
/// @notice Every number `RateLimits.s.sol` applies, in whole tokens. Change a limit here, then run
///         the script for each chain it touches (see README.md in this folder).
/// @dev The mesh is hub-and-spoke: a spoke peers only Fraxtal, and Fraxtal peers every spoke. A
///      lane is one spoke's link to Fraxtal. Its limit applies in both directions and at both ends:
///      as the spoke's default config, and as Fraxtal's config for the spoke's eid. Fraxtal's
///      default is the token's floor, so only lanes above the floor need a per-eid config there.
library RateLimitTable {
    /// @notice Every limit refills continuously over this window.
    uint32 internal constant WINDOW = 8 hours;

    /// @notice Inbound limits sit this far above the far side's outbound limit, in basis points.
    /// @dev Delivery delays bunch messages together. With 10% on an 8-hour window, a destination
    ///      absorbs about 48 minutes of delay without refusing a message its source let through.
    uint256 internal constant INBOUND_HEADROOM_BPS = 1_000;

    /// @notice Limit of the lane between Fraxtal and `_chainid`, in whole tokens.
    function laneLimit(Token _token, uint256 _chainid) internal pure returns (uint256) {
        if (_token == Token.FRXUSD) {
            if (_chainid == 1) return 10_000_000; // Ethereum
            if (_chainid == 988) return 4_000_000; // Stable
            if (_chainid == 5031) return 2_500_000; // Somnia
        } else if (_token == Token.SFRXUSD) {
            if (_chainid == 1) return 5_000_000; // Ethereum
            if (_chainid == 42220) return 1_500_000; // Celo
        }
        return floorLimit(_token);
    }

    /// @notice Limit of every lane without an exception in `laneLimit`, in whole tokens.
    function floorLimit(Token _token) internal pure returns (uint256) {
        if (_token == Token.WFRAX) return 5_000_000;
        if (_token == Token.SFRXUSD) return 800_000;
        if (_token == Token.SFRXETH) return 500;
        if (_token == Token.FRXUSD) return 1_000_000;
        if (_token == Token.FRXETH) return 600;
        revert("RateLimitTable: token has no limit");
    }
}
