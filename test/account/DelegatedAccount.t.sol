// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract AuthorityHarness {
    address private immutable ADAPTER;

    constructor(address adapter) {
        ADAPTER = adapter;
    }

    fallback() external {
        address adapter = ADAPTER;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let success := delegatecall(gas(), adapter, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(success) {
                revert(0, returndatasize())
            }
            return(0, returndatasize())
        }
    }
}

contract TargetHarness {
    uint256 public lastValue;
    uint256 public callCount;
    uint256 public received;

    receive() external payable {
        received += msg.value;
    }

    function recordValue(uint256 value) external payable {
        lastValue = value;
        callCount++;
        received += msg.value;
    }
}

contract DelegatedAccountTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    AuthorityHarness private authorityHarness;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authorityHarness = new AuthorityHarness(address(adapter));
    }

    function test_ArchitecturalDelegatecall_WritesAndReadsAuthorityStorage() public {
        _callAuthority(abi.encodeCall(VerbExecutor.setValue, (123)));

        assertEq(_readAuthorityValue(), 123);
        assertEq(executor.readStoredValue(), 0);
    }

    function test_ArchitecturalDelegatecall_PreservesExecutionContext() public {
        address caller = address(0x1234);
        vm.deal(address(authorityHarness), 3 ether);
        vm.prank(caller);

        bytes memory result = _callAuthority(abi.encodeCall(VerbExecutor.executionContext, ()));
        (address account, address actualCaller, uint256 balance) = abi.decode(result, (address, address, uint256));

        assertEq(account, address(authorityHarness));
        assertEq(actualCaller, caller);
        assertEq(balance, 3 ether);
    }

    function test_ArchitecturalDelegatecall_BubblesRevertData() public {
        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ValueReverted.selector, 77));

        _callAuthority(abi.encodeCall(VerbExecutor.setValueThenRevert, (77)));
    }

    function test_ArchitecturalDelegatecall_RevertRollsBackStorage() public {
        _callAuthority(abi.encodeCall(VerbExecutor.setValue, (11)));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ValueReverted.selector, 77));
        _callAuthority(abi.encodeCall(VerbExecutor.setValueThenRevert, (77)));

        assertEq(_readAuthorityValue(), 11);
    }

    function test_DirectExecutorExecutionUsesExecutorStorage() public {
        executor.setValue(7);

        assertEq(executor.readStoredValue(), 7);
        assertEq(_readAuthorityValue(), 0);
    }

    function test_EIP7702Delegation_UsesAuthorityContext() public {
        Vm.Wallet memory authorityWallet = vm.createWallet("eip7702-authority");
        vm.deal(authorityWallet.addr, 2 ether);

        vm.signAndAttachDelegation(address(adapter), authorityWallet.privateKey);
        (bool success,) = authorityWallet.addr.call(abi.encodeCall(VerbExecutor.setValue, (55)));
        assertTrue(success);

        (bool readSuccess, bytes memory readResult) =
            authorityWallet.addr.call(abi.encodeCall(VerbExecutor.readStoredValue, ()));
        assertTrue(readSuccess);
        assertEq(abi.decode(readResult, (uint256)), 55);

        (bool contextSuccess, bytes memory contextResult) =
            authorityWallet.addr.call(abi.encodeCall(VerbExecutor.executionContext, ()));
        assertTrue(contextSuccess);
        (address account, address caller, uint256 balance) = abi.decode(contextResult, (address, address, uint256));

        assertEq(account, authorityWallet.addr);
        assertEq(caller, address(this));
        assertEq(balance, 2 ether);
    }

    function test_EIP712Authorization_ValidSignatureExecutes() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("valid-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (42));
        uint256 value = 0.25 ether;
        uint256 nonce = 0;
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, value, data, nonce, validAfter, validUntil, chainId
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        _executeAuthorization(
            authority.addr, authority.addr, target, value, data, nonce, validAfter, validUntil, chainId, signature
        );

        assertEq(target.lastValue(), 42);
        assertEq(target.callCount(), 1);
        assertEq(address(target).balance, value);
        assertEq(_readNonce(authority.addr), 1);
    }

    function test_EIP712Authorization_InvalidSignatureReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("invalid-signature-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;

        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        (uint8 v, bytes32 r,) = vm.sign(authority.privateKey, digest);
        bytes memory invalidSignature = abi.encodePacked(r, bytes32(0), v);

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, invalidSignature
        );
    }

    function test_EIP712Authorization_UnauthorizedSignerReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("authorized-authority");
        Vm.Wallet memory unauthorized = vm.createWallet("unauthorized-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;

        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        bytes memory signature = _sign(unauthorized.privateKey, digest);

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.UnauthorizedSigner.selector, unauthorized.addr, authority.addr)
        );
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_WrongChainIdReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("wrong-chain-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 wrongChainId = block.chainid + 1;
        uint256 validUntil = type(uint256).max;

        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, wrongChainId);
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ChainIdMismatch.selector, wrongChainId, block.chainid));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, wrongChainId, signature
        );
    }

    function test_EIP712Authorization_WrongAccountReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("wrong-account-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        address wrongAccount = address(0xBEEF);
        uint256 validUntil = type(uint256).max;

        bytes32 digest =
            _authorizationDigest(wrongAccount, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.WrongAccount.selector, wrongAccount, authority.addr));
        _executeAuthorization(authority.addr, wrongAccount, target, 0, data, 0, 0, validUntil, block.chainid, signature);
    }

    function test_EIP712Authorization_ModifiedCalldataReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("modified-calldata-authority");
        TargetHarness target = new TargetHarness();
        bytes memory signedData = abi.encodeCall(TargetHarness.recordValue, (42));
        bytes memory modifiedData = abi.encodeCall(TargetHarness.recordValue, (43));
        uint256 validUntil = type(uint256).max;

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, signedData, 0, 0, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert();
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, modifiedData, 0, 0, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_ModifiedTargetReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("modified-target-authority");
        TargetHarness signedTarget = new TargetHarness();
        TargetHarness modifiedTarget = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (42));
        uint256 validUntil = type(uint256).max;

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, signedTarget, 0, data, 0, 0, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert();
        _executeAuthorization(
            authority.addr, authority.addr, modifiedTarget, 0, data, 0, 0, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_ModifiedValueReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("modified-value-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (42));
        uint256 signedValue = 0.1 ether;
        uint256 modifiedValue = 0.2 ether;
        uint256 validUntil = type(uint256).max;

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, signedValue, data, 0, 0, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert();
        _executeAuthorization(
            authority.addr, authority.addr, target, modifiedValue, data, 0, 0, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_BoundToVerifyingContract() public {
        Vm.Wallet memory signingAuthority = _createDelegatedAuthority("signing-authority");
        Vm.Wallet memory receivingAuthority = _createDelegatedAuthority("receiving-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (42));
        uint256 validUntil = type(uint256).max;

        bytes32 digest = _authorizationDigest(
            receivingAuthority.addr, signingAuthority.addr, target, 0, data, 0, 0, validUntil, block.chainid
        );
        bytes memory signature = _sign(receivingAuthority.privateKey, digest);

        vm.expectRevert();
        _executeAuthorization(
            receivingAuthority.addr,
            receivingAuthority.addr,
            target,
            0,
            data,
            0,
            0,
            validUntil,
            block.chainid,
            signature
        );
    }

    function test_EIP712Authorization_BeforeValidAfterReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("before-valid-after-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 100;
        uint256 validUntil = 200;
        vm.warp(validAfter - 1);

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.AuthorizationNotYetValid.selector, validAfter - 1, validAfter)
        );
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_AtValidAfterBoundaryExecutes() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("at-valid-after-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 100;
        uint256 validUntil = 200;
        vm.warp(validAfter);

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );

        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_BeforeValidUntilExecutes() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("before-valid-until-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 100;
        uint256 validUntil = 200;
        vm.warp(validUntil - 1);

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );

        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_AtExpiryBoundaryExecutes() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("at-expiry-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 100;
        uint256 validUntil = 200;
        vm.warp(validUntil);

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );

        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_AfterExpiryReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("after-expiry-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 100;
        uint256 validUntil = 200;
        vm.warp(validUntil + 1);

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.AuthorizationExpired.selector, validUntil + 1, validUntil));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_InvalidTimeRangeReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("invalid-time-range-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validAfter = 200;
        uint256 validUntil = 199;

        bytes32 digest = _authorizationDigest(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid
        );
        bytes memory signature = _sign(authority.privateKey, digest);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidTimeRange.selector, validAfter, validUntil));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, validAfter, validUntil, block.chainid, signature
        );
    }

    function test_EIP712Authorization_ReplayReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("replay-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;

        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        bytes memory signature = _sign(authority.privateKey, digest);

        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        assertEq(target.callCount(), 1);
    }

    function test_FrontendEIP712Signature_ValidAgainstContract() public {
        string memory json = vm.readFile("test/fixtures/frontend-authorization.json");
        uint256 privateKey = vm.parseJsonUint(json, ".privateKey");
        address account = vm.parseJsonAddress(json, ".account");
        address target = vm.parseJsonAddress(json, ".target");
        uint256 value = vm.parseJsonUint(json, ".value");
        bytes memory data = vm.parseJsonBytes(json, ".data");
        uint256 nonce = vm.parseJsonUint(json, ".nonce");
        uint256 validAfter = vm.parseJsonUint(json, ".validAfter");
        uint256 validUntil = vm.parseJsonUint(json, ".validUntil");
        uint256 chainId = vm.parseJsonUint(json, ".chainId");
        bytes memory signature = vm.parseJsonBytes(json, ".signature");

        vm.signAndAttachDelegation(address(adapter), privateKey);
        vm.deal(account, 1 ether);

        _callAccount(
            account,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (account, target, value, data, nonce, validAfter, validUntil, chainId, signature)
            )
        );

        assertEq(_readNonce(account), 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, nonce, 1));
        _callAccount(
            account,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (account, target, value, data, nonce, validAfter, validUntil, chainId, signature)
            )
        );
    }

    function _readAuthorityValue() private returns (uint256) {
        bytes memory result = _callAuthority(abi.encodeCall(VerbExecutor.readStoredValue, ()));
        return abi.decode(result, (uint256));
    }

    function _callAuthority(bytes memory data) private returns (bytes memory) {
        (bool success, bytes memory result) = address(authorityHarness).call(data);
        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        return result;
    }

    function _createDelegatedAuthority(string memory name) private returns (Vm.Wallet memory authority) {
        authority = vm.createWallet(name);
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);
        vm.deal(authority.addr, 10 ether);
    }

    function _authorizationDigest(
        address account,
        address caller,
        TargetHarness target,
        uint256 value,
        bytes memory data,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private returns (bytes32) {
        bytes memory result = _callAccount(
            caller,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (account, address(target), value, keccak256(data), nonce, validAfter, validUntil, chainId)
            )
        );
        return abi.decode(result, (bytes32));
    }

    function _sign(uint256 privateKey, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _executeAuthorization(
        address caller,
        address account,
        TargetHarness target,
        uint256 value,
        bytes memory data,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes memory signature
    ) private returns (bytes memory) {
        return _callAccount(
            caller,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (account, address(target), value, data, nonce, validAfter, validUntil, chainId, signature)
            )
        );
    }

    function _readNonce(address account) private returns (uint256) {
        bytes memory result = _callAccount(account, abi.encodeCall(VerbExecutor.currentNonce, ()));
        return abi.decode(result, (uint256));
    }

    function _callAccount(address account, bytes memory data) private returns (bytes memory) {
        (bool success, bytes memory result) = account.call(data);
        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        return result;
    }
}
