// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {DelegatedAdapter} from "../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../src/account/VerbExecutor.sol";

contract DeployVerb is Script {
    uint256 private constant EXECUTOR_IMMUTABLE_OFFSET = 18;
    uint256 private constant EXECUTOR_IMMUTABLE_LENGTH = 32;
    uint256 private constant EXPECTED_RUNTIME_BYTECODE_LENGTH = 125;

    error ZeroPrivateKey();
    error DeploymentHasNoCode(address deployment);
    error DeploymentsShareAddress();
    error AdapterExecutorMismatch(address expectedExecutor);

    event VerbExecutorDeployed(address indexed executor);
    event DelegatedAdapterDeployed(address indexed adapter, address indexed executor);

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        if (deployerPrivateKey == 0) {
            revert ZeroPrivateKey();
        }

        vm.startBroadcast(deployerPrivateKey);
        VerbExecutor executor = new VerbExecutor();
        DelegatedAdapter adapter = new DelegatedAdapter(address(executor));
        vm.stopBroadcast();

        address executorAddress = address(executor);
        address adapterAddress = address(adapter);

        if (executorAddress.code.length == 0) {
            revert DeploymentHasNoCode(executorAddress);
        }
        if (adapterAddress.code.length == 0) {
            revert DeploymentHasNoCode(adapterAddress);
        }
        if (executorAddress == adapterAddress) {
            revert DeploymentsShareAddress();
        }

        if (!_adapterUsesExecutor(adapterAddress, executorAddress)) {
            revert AdapterExecutorMismatch(executorAddress);
        }

        emit VerbExecutorDeployed(executorAddress);
        emit DelegatedAdapterDeployed(adapterAddress, executorAddress);
        console.log("VerbExecutor deployed at:", executorAddress);
        console.log("DelegatedAdapter deployed at:", adapterAddress);
    }

    function _adapterUsesExecutor(address adapterAddress, address executorAddress) private view returns (bool) {
        bytes memory actualCode = adapterAddress.code;
        bytes memory expectedCode = vm.getDeployedCode("src/account/DelegatedAdapter.sol:DelegatedAdapter");
        if (
            actualCode.length != expectedCode.length || expectedCode.length != EXPECTED_RUNTIME_BYTECODE_LENGTH
                || EXECUTOR_IMMUTABLE_OFFSET > expectedCode.length
                || EXECUTOR_IMMUTABLE_LENGTH > expectedCode.length - EXECUTOR_IMMUTABLE_OFFSET
        ) {
            return false;
        }

        for (uint256 i; i < EXECUTOR_IMMUTABLE_LENGTH; ++i) {
            if (expectedCode[EXECUTOR_IMMUTABLE_OFFSET + i] != 0) {
                return false;
            }
        }

        bytes32 encodedExecutor = bytes32(uint256(uint160(executorAddress)));
        uint256 immutableOffset = EXECUTOR_IMMUTABLE_OFFSET;
        assembly ("memory-safe") {
            mstore(add(add(expectedCode, 0x20), immutableOffset), encodedExecutor)
        }

        return keccak256(actualCode) == keccak256(expectedCode);
    }
}
