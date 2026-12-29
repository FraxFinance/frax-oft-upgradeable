// SPDX-License-Identifier: ISC
pragma solidity ^0.8.22;

/// @title Calls back the contract that calls it
/// @dev Forge refuses `address(this)` in a script contract, so a script cannot call itself to catch a revert,
///      but it can call this. It has a file of its own because `forge script` needs the script's file to hold
///      a single contract.
contract CallBack {
    function callSender(bytes calldata _data) external returns (bool ok, bytes memory ret) {
        (ok, ret) = msg.sender.call(_data);
    }
}
