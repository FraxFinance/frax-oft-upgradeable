// SPDX-License-Identifier: ISC
pragma solidity ^0.8.22;

import { UlnConfig } from "@fraxfinance/layerzero-v2-upgradeable/messagelib/contracts/uln/UlnBase.sol";

interface ILaneReadsEndpoint {
    function outboundNonce(address sender, uint32 dstEid, bytes32 receiver) external view returns (uint64);

    function inboundPayloadHash(address receiver, uint32 srcEid, bytes32 sender, uint64 nonce)
        external
        view
        returns (bytes32);
}

interface ILaneReadsUln {
    function getUlnConfig(address oapp, uint32 remoteEid) external view returns (UlnConfig memory);

    function getAppUlnConfig(address oapp, uint32 remoteEid) external view returns (UlnConfig memory);
}

/// @dev Never deployed: LaneDVNs.s.sol runs it with eth_call, its code set at an empty address by a state override, to
///      read in one call, so from one state, what it must not take from two.
contract LaneReads {
    bytes32 internal constant NILIFIED = bytes32(type(uint256).max);

    /// @dev One inbound path's payload hashes from `_from` to `_to`: the nonces whose hash the OApp nilified and, from
    ///      `_emptyFrom` on, those with no hash (not verified yet).
    function scan(
        address _endpoint,
        address _receiver,
        uint32 _srcEid,
        bytes32 _sender,
        uint64 _from,
        uint64 _to,
        uint64 _emptyFrom
    ) external view returns (uint64[] memory nilified, uint64[] memory unverified) {
        uint256 size = _to >= _from ? _to - _from + 1 : 0;
        nilified = new uint64[](size);
        unverified = new uint64[](size);
        uint256 n;
        uint256 u;
        for (uint64 nonce = _from; nonce <= _to; ++nonce) {
            bytes32 stored = ILaneReadsEndpoint(_endpoint).inboundPayloadHash(_receiver, _srcEid, _sender, nonce);
            if (stored == NILIFIED) nilified[n++] = nonce;
            else if (stored == bytes32(0) && nonce >= _emptyFrom) unverified[u++] = nonce;
        }
        assembly {
            mstore(nilified, n)
            mstore(unverified, u)
        }
    }

    /// @dev One outbound path: the packets sent, the send config in force (merged with the default) and the OApp's own
    ///      send config. Read together, a count read with the send step in force includes every packet sent before it.
    function sendSide(address _endpoint, address _lib, address _sender, uint32 _dstEid, bytes32 _receiver)
        external
        view
        returns (uint64 sent, UlnConfig memory inForce, UlnConfig memory app)
    {
        sent = ILaneReadsEndpoint(_endpoint).outboundNonce(_sender, _dstEid, _receiver);
        inForce = ILaneReadsUln(_lib).getUlnConfig(_sender, _dstEid);
        app = ILaneReadsUln(_lib).getAppUlnConfig(_sender, _dstEid);
    }
}
