// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract RelayerValueTarget {
    uint256 public callCount;
    uint256 public lastMarker;
    uint256 public received;
    address public lastSender;

    function receiveValue(uint256 marker) external payable {
        callCount++;
        lastMarker = marker;
        received += msg.value;
        lastSender = msg.sender;
    }
}

contract RelayerSponsorshipTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    Vm.Wallet private authority;
    RelayerValueTarget private target;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authority = vm.createWallet("relayer-sponsorship-authority");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);
        vm.deal(authority.addr, 1 ether);
        target = new RelayerValueTarget();
    }

    function test_RelayerSubmitsSignedOperationWithoutSupplyingItsValue() public {
        address relayer = address(0xBEEF);
        uint256 operationValue = 0.2 ether;
        bytes memory data = abi.encodeCall(RelayerValueTarget.receiveValue, (17));
        bytes memory executionCall = _signedExecutionCall(address(target), operationValue, data);
        vm.deal(relayer, 0);

        vm.prank(relayer);
        (bool success, bytes memory result) = authority.addr.call(executionCall);

        assertTrue(success);
        assertEq(abi.decode(result, (bytes)).length, 0);
        assertEq(authority.addr.balance, 0.8 ether);
        assertEq(relayer.balance, 0);
        assertEq(target.callCount(), 1);
        assertEq(target.lastMarker(), 17);
        assertEq(target.received(), operationValue);
        assertEq(target.lastSender(), authority.addr);
        assertEq(_readNonce(), 1);
    }

    function _signedExecutionCall(address callTarget, uint256 value, bytes memory data) private returns (bytes memory) {
        uint256 nonce = _readNonce();
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes memory digestResult = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (authority.addr, callTarget, value, keccak256(data), nonce, validAfter, validUntil, chainId)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, abi.decode(digestResult, (bytes32)));
        bytes memory signature = abi.encodePacked(r, s, v);
        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (authority.addr, callTarget, value, data, nonce, validAfter, validUntil, chainId, signature)
        );
    }

    function _readNonce() private returns (uint256) {
        return abi.decode(_call(authority.addr, abi.encodeCall(VerbExecutor.currentNonce, ())), (uint256));
    }

    function _call(address callTarget, bytes memory data) private returns (bytes memory returnData) {
        (bool success, bytes memory result) = callTarget.call(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 0x20), mload(result))
            }
        }
        return result;
    }
}
