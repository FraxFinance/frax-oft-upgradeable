// SPDX-License-Identifier: ISC
pragma solidity ^0.8.19;

import "forge-std/StdJson.sol";

import { L0Config } from "scripts/L0Constants.sol";

import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Arrays } from "@openzeppelin-5/contracts/utils/Arrays.sol";

import { SetConfigParam, IMessageLibManager } from "@fraxfinance/layerzero-v2-upgradeable/protocol/contracts/interfaces/IMessageLibManager.sol";
import { Constant } from "@fraxfinance/layerzero-v2-upgradeable/messagelib/test/util/Constant.sol";
import { UlnConfig } from "@fraxfinance/layerzero-v2-upgradeable/messagelib/contracts/uln/UlnBase.sol";

import { BaseInherited } from "./BaseInherited.sol";
import { Script } from "forge-std/Script.sol";

/// @dev ULN302 getter for the config an OApp stored, without LayerZero's default merged in.
interface IUlnAppConfigReader {
    function getAppUlnConfig(address _oapp, uint32 _remoteEid) external view returns (UlnConfig memory);
}

contract SetDVNs is BaseInherited, Script {
    using Strings for uint256;
    using stdJson for string;

    uint8 internal constant NIL_DVN_COUNT = type(uint8).max;

    address[] public dvnStackTemp;

    struct DvnStack {
        address bcwGroup;
        address canary;
        address frax;
        address horizen;
        address lz;
        address nethermind;
        address stargate;
    }

    struct ConfirmationConfig {
        uint64 receiveConfirmations;
        uint64 sendConfirmations;
    }

    function setDVNs(
        L0Config memory _connectedConfig,
        address[] memory _connectedOfts,
        L0Config[] memory _configs
    ) public virtual {
        for (uint256 o = 0; o < _connectedOfts.length; o++) {
            for (uint256 c = 0; c < _configs.length; c++) {
                // Skip if setting config to self
                if (_connectedConfig.chainid == _configs[c].chainid) continue;
                setConfigs({
                    _connectedConfig: _connectedConfig,
                    _connectedOft: _connectedOfts[o],
                    _config: _configs[c]
                });
            }
        }
    }

    function setConfigs(
        L0Config memory _connectedConfig,
        address _connectedOft,
        L0Config memory _config
    ) public virtual {
        setConfig({
            _srcConfig: _connectedConfig,
            _dstConfig: _config,
            _lib: _connectedConfig.sendLib302,
            _oft: _connectedOft
        });
        setConfig({
            _srcConfig: _connectedConfig,
            _dstConfig: _config,
            _lib: _connectedConfig.receiveLib302,
            _oft: _connectedOft
        });
    }

    function setConfig(
        L0Config memory _srcConfig,
        L0Config memory _dstConfig,
        address _lib,
        address _oft
    ) public virtual {
        // get the config the oft stored for the given library. endpoint.getConfig() returns it merged with
        // LayerZero's default, where a NIL optional DVN count reads as 0, so it cannot be compared with the
        // desired config below
        UlnConfig memory currentUlnConfig = IUlnAppConfigReader(_lib).getAppUlnConfig(_oft, uint32(_dstConfig.eid));

        // generate the DVN stack as defined in the config
        address[] memory desiredDVNs = craftDvnStack({
            _srcChainId: _srcConfig.chainid,
            _dstChainId: _dstConfig.chainid
        });

        uint64 desiredConfirmations = getConfirmations({ _srcConfig: _srcConfig, _dstConfig: _dstConfig, _lib: _lib });

        // Determine if we are working with a different ULN config than what is currently configured
        // Do nothing if the stack, confirmations, and disabled optional DVNs are the same as before
        if (
            currentUlnConfig.confirmations == desiredConfirmations &&
            currentUlnConfig.optionalDVNCount == NIL_DVN_COUNT &&
            currentUlnConfig.optionalDVNThreshold == 0 &&
            currentUlnConfig.optionalDVNs.length == 0 &&
            arraysAreEqual(currentUlnConfig.requiredDVNs, desiredDVNs)
        ) return;

        // generate the config
        UlnConfig memory desiredUlnConfig;
        desiredUlnConfig.confirmations = desiredConfirmations;
        desiredUlnConfig.requiredDVNCount = uint8(desiredDVNs.length);
        desiredUlnConfig.optionalDVNCount = NIL_DVN_COUNT;
        desiredUlnConfig.optionalDVNThreshold = 0;
        desiredUlnConfig.requiredDVNs = desiredDVNs;

        SetConfigParam[] memory setConfigParamArray = new SetConfigParam[](1);
        setConfigParamArray[0] = SetConfigParam({
            eid: uint32(_dstConfig.eid),
            configType: Constant.CONFIG_TYPE_ULN,
            config: abi.encode(desiredUlnConfig)
        });

        // generate data and call
        bytes memory data = abi.encodeCall(IMessageLibManager.setConfig, (_oft, _lib, setConfigParamArray));
        (bool success, ) = _srcConfig.endpoint.call(data);
        require(success, "Unable to setConfig");
        pushSerializedTx({ _name: "setConfig", _to: _srcConfig.endpoint, _value: 0, _data: data });
    }

    function getConfirmations(
        L0Config memory _srcConfig,
        L0Config memory _dstConfig,
        address _lib
    ) public view returns (uint64 confirmations) {
        string memory root = vm.projectRoot();
        root = string.concat(root, "/config/confirmations/");
        string memory name = string.concat(_srcConfig.chainid.toString(), ".json");
        string memory path = string.concat(root, name);

        string memory jsonFile = vm.readFile(path);
        string memory key = string.concat(".", _dstConfig.chainid.toString());
        ConfirmationConfig memory confirmationConfig = abi.decode(jsonFile.parseRaw(key), (ConfirmationConfig));

        if (_lib == _srcConfig.sendLib302) return confirmationConfig.sendConfirmations;
        if (_lib == _srcConfig.receiveLib302) return confirmationConfig.receiveConfirmations;
        revert("Unknown ULN lib");
    }

    function arraysAreEqual(
        address[] memory _dvnStackA,
        address[] memory _dvnStackB
    ) public pure virtual returns (bool) {
        if (_dvnStackA.length != _dvnStackB.length) {
            return false;
        } else {
            for (uint256 i = 0; i < _dvnStackA.length; i++) {
                if (_dvnStackA[i] != _dvnStackB[i]) {
                    return false;
                }
            }
        }
        return true;
    }

    // Returns the ascending-sorted DVN stack of the connected chain
    function craftDvnStack(
        uint256 _srcChainId,
        uint256 _dstChainId
    ) public virtual returns (address[] memory desiredDVNs) {
        DvnStack memory srcDVNs = getDvnStack({ _srcChainId: _srcChainId, _dstChainId: _dstChainId });
        DvnStack memory dstDVNs = getDvnStack({ _srcChainId: _dstChainId, _dstChainId: _srcChainId });

        // start with a fresh array
        delete dvnStackTemp;

        // populate the temporary dvn stack array
        if (srcDVNs.bcwGroup != address(0) || dstDVNs.bcwGroup != address(0)) {
            require(
                srcDVNs.bcwGroup != address(0) && dstDVNs.bcwGroup != address(0),
                incorrectDvnMatchMsg("bcwGroup", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.bcwGroup);
        }

        if (srcDVNs.canary != address(0) || dstDVNs.canary != address(0)) {
            require(
                srcDVNs.canary != address(0) && dstDVNs.canary != address(0),
                incorrectDvnMatchMsg("canary", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.canary);
        }

        if (srcDVNs.frax != address(0) || dstDVNs.frax != address(0)) {
            require(
                srcDVNs.frax != address(0) && dstDVNs.frax != address(0),
                incorrectDvnMatchMsg("frax", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.frax);
        }

        if (srcDVNs.horizen != address(0) || dstDVNs.horizen != address(0)) {
            require(
                srcDVNs.horizen != address(0) && dstDVNs.horizen != address(0),
                incorrectDvnMatchMsg("horizen", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.horizen);
        }

        if (srcDVNs.lz != address(0) || dstDVNs.lz != address(0)) {
            require(
                srcDVNs.lz != address(0) && dstDVNs.lz != address(0),
                incorrectDvnMatchMsg("lz", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.lz);
        }

        if (srcDVNs.nethermind != address(0) || dstDVNs.nethermind != address(0)) {
            require(
                srcDVNs.nethermind != address(0) && dstDVNs.nethermind != address(0),
                incorrectDvnMatchMsg("nethermind", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.nethermind);
        }

        if (srcDVNs.stargate != address(0) || dstDVNs.stargate != address(0)) {
            require(
                srcDVNs.stargate != address(0) && dstDVNs.stargate != address(0),
                incorrectDvnMatchMsg("stargate", _srcChainId, _dstChainId)
            );
            dvnStackTemp.push(srcDVNs.stargate);
        }

        // populate the output array and sort ascending
        desiredDVNs = new address[](dvnStackTemp.length);
        for (uint256 i = 0; i < dvnStackTemp.length; i++) {
            desiredDVNs[i] = dvnStackTemp[i];
        }
        desiredDVNs = Arrays.sort(desiredDVNs);
    }

    function incorrectDvnMatchMsg(
        string memory dvnName,
        uint256 chainId1,
        uint256 chainId2
    ) public pure virtual returns (string memory) {
        string memory message = string.concat("DVN Stack misconfigured: ", chainId1.toString());
        message = string.concat(message, " <> ");
        message = string.concat(message, chainId2.toString());
        message = string.concat(message, " - ");
        message = string.concat(message, dvnName);
        return message;
    }

    function getDvnStack(
        uint256 _srcChainId,
        uint256 _dstChainId
    ) public view virtual returns (DvnStack memory dvnStack) {
        require(_srcChainId != _dstChainId, "_srcChainId == _dstChainId"); // cannot set dvn options to self

        // craft path
        string memory root = vm.projectRoot();
        root = string.concat(root, "/config/dvn/");
        string memory name = string.concat(_srcChainId.toString(), ".json");
        string memory path = string.concat(root, name);

        // load json
        string memory jsonFile = vm.readFile(path);

        // NOTE: a missing key will cause this decoding to revert
        string memory key = string.concat(".", _dstChainId.toString());
        dvnStack = abi.decode(jsonFile.parseRaw(key), (DvnStack));
    }
}
