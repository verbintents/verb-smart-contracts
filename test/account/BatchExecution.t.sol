// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract BatchTarget {
    error BatchTargetFailure(uint256 reason);

    uint256[] private _order;
    uint256 public callCount;

    function record(uint256 value) external returns (uint256) {
        _order.push(value);
        callCount++;
        return value * 10;
    }

    function fail(uint256 reason) external pure {
        revert BatchTargetFailure(reason);
    }

    function orderAt(uint256 index) external view returns (uint256) {
        return _order[index];
    }

    function orderLength() external view returns (uint256) {
        return _order.length;
    }
}

contract BatchOrderTracker {
    uint256[] private _order;

    function record(uint256 value) external {
        _order.push(value);
    }

    function orderAt(uint256 index) external view returns (uint256) {
        return _order[index];
    }

    function orderLength() external view returns (uint256) {
        return _order.length;
    }
}

contract OrderedBatchTarget {
    BatchOrderTracker private immutable _tracker;

    constructor(BatchOrderTracker tracker) {
        _tracker = tracker;
    }

    function record(uint256 value) external returns (uint256) {
        _tracker.record(value);
        return value * 10;
    }
}

contract BatchToken {
    mapping(address => uint256) public balanceOf;

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[recipient] += amount;
        return true;
    }
}

contract BatchCallbackTarget {
    address public account;
    bytes public callbackData;
    uint256 public executionCount;
    bool public callbackAttempted;
    bool public callbackSucceeded;
    bytes public callbackResult;

    function configure(address account_, bytes calldata callbackData_) external {
        account = account_;
        callbackData = callbackData_;
    }

    function execute() external {
        executionCount++;
        if (!callbackAttempted) {
            callbackAttempted = true;
            (callbackSucceeded, callbackResult) = account.call(callbackData);
        }
    }
}

contract BatchExecutionTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    Vm.Wallet private authority;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authority = vm.createWallet("batch-execution-authority");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);
        vm.deal(authority.addr, 10 ether);
    }

    function test_BatchETHTransfersExecuteAtomicallyInOrderAndConsumeOneNonce() public {
        address firstRecipient = address(0xBEEF);
        address secondRecipient = address(0xCAFE);
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(firstRecipient, 0.4 ether, bytes(""));
        calls[1] = _batchCall(secondRecipient, 0.7 ether, bytes(""));

        bytes[] memory results = _executeBatch(calls, 0);

        assertEq(results.length, 2);
        assertEq(results[0].length, 0);
        assertEq(results[1].length, 0);
        assertEq(firstRecipient.balance, 0.4 ether);
        assertEq(secondRecipient.balance, 0.7 ether);
        assertEq(authority.addr.balance, 8.9 ether);
        assertEq(_readNonce(), 1);
    }

    function test_BatchCallsDifferentTargetsInSignedOrderAndReturnsOrderedData() public {
        BatchOrderTracker tracker = new BatchOrderTracker();
        OrderedBatchTarget firstTarget = new OrderedBatchTarget(tracker);
        OrderedBatchTarget secondTarget = new OrderedBatchTarget(tracker);
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](3);
        calls[0] = _batchCall(address(firstTarget), 0, abi.encodeCall(OrderedBatchTarget.record, (2)));
        calls[1] = _batchCall(address(secondTarget), 0, abi.encodeCall(OrderedBatchTarget.record, (5)));
        calls[2] = _batchCall(address(firstTarget), 0, abi.encodeCall(OrderedBatchTarget.record, (7)));

        bytes[] memory results = _executeBatch(calls, 0);

        assertEq(results.length, 3);
        assertEq(abi.decode(results[0], (uint256)), 20);
        assertEq(abi.decode(results[1], (uint256)), 50);
        assertEq(abi.decode(results[2], (uint256)), 70);
        assertEq(tracker.orderLength(), 3);
        assertEq(tracker.orderAt(0), 2);
        assertEq(tracker.orderAt(1), 5);
        assertEq(tracker.orderAt(2), 7);
        assertEq(_readNonce(), 1);
    }

    function test_BatchERC20TransferUsesSafeTransferPath() public {
        BatchToken token = new BatchToken();
        address recipient = address(0xBEEF);
        token.mint(authority.addr, 300);
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(address(token), 0, abi.encodeCall(IERC20.transfer, (recipient, 125)));

        bytes[] memory results = _executeBatch(calls, 0);

        assertTrue(abi.decode(results[0], (bool)));
        assertEq(token.balanceOf(authority.addr), 175);
        assertEq(token.balanceOf(recipient), 125);
        assertEq(_readNonce(), 1);
    }

    function test_BatchCanRegisterSessionKeyAndConsumesManagementAuthorization() public {
        BatchTarget target = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-register-session");
        bytes memory registrationData = _registrationCallData(sessionKey.addr, address(target));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(authority.addr, 0, registrationData);

        bytes[] memory results = _executeBatch(calls, 0);

        assertEq(results.length, 1);
        assertEq(results[0].length, 0);
        VerbExecutor.SessionPolicy memory policy = _readPolicy(sessionKey.addr);
        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(policy.sessionKey, sessionKey.addr);
        assertEq(policy.target, address(target));
        assertEq(policy.selector, BatchTarget.record.selector);
        assertEq(policy.validAfter, 0);
        assertEq(policy.validUntil, type(uint256).max);
        assertEq(policy.maxValuePerTransaction, 0.5 ether);
        assertEq(policy.maxCumulativeValue, 2 ether);
        assertEq(policy.nonce, 0);
        assertEq(_readNonce(), 1);

        _expectDirectUnauthorizedManagement(registrationData);
        assertFalse(_readPolicy(vm.createWallet("batch-register-unauthorized").addr).exists);
        assertEq(_readNonce(), 1);
    }

    function test_BatchCanRevokeSessionKeyAndConsumesManagementAuthorization() public {
        BatchTarget target = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-revoke-session");
        VerbExecutor.BatchCall[] memory registrationCalls = new VerbExecutor.BatchCall[](1);
        registrationCalls[0] = _batchCall(authority.addr, 0, _registrationCallData(sessionKey.addr, address(target)));
        _executeBatch(registrationCalls, 0);

        bytes memory revocationData = abi.encodeCall(VerbExecutor.revokeSessionKey, (sessionKey.addr));
        VerbExecutor.BatchCall[] memory revocationCalls = new VerbExecutor.BatchCall[](1);
        revocationCalls[0] = _batchCall(authority.addr, 0, revocationData);
        bytes[] memory results = _executeBatch(revocationCalls, 1);

        assertEq(results.length, 1);
        assertEq(results[0].length, 0);
        VerbExecutor.SessionPolicy memory policy = _readPolicy(sessionKey.addr);
        assertTrue(policy.exists);
        assertTrue(policy.revoked);
        assertEq(policy.nonce, 0);
        assertEq(_readNonce(), 2);

        _expectDirectUnauthorizedManagement(revocationData);
        assertTrue(_readPolicy(sessionKey.addr).revoked);
        assertEq(_readNonce(), 2);
    }

    function test_BatchCanUpdateSessionSpendingLimits() public {
        BatchTarget target = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-update-session-limits");
        VerbExecutor.BatchCall[] memory registrationCalls = new VerbExecutor.BatchCall[](1);
        registrationCalls[0] = _batchCall(authority.addr, 0, _registrationCallData(sessionKey.addr, address(target)));
        _executeBatch(registrationCalls, 0);

        bytes memory updateData =
            abi.encodeCall(VerbExecutor.updateSessionSpendingLimits, (sessionKey.addr, 0.25 ether, 1 ether));
        VerbExecutor.BatchCall[] memory updateCalls = new VerbExecutor.BatchCall[](1);
        updateCalls[0] = _batchCall(authority.addr, 0, updateData);
        bytes[] memory results = _executeBatch(updateCalls, 1);

        assertEq(results.length, 1);
        assertEq(results[0].length, 0);
        VerbExecutor.SessionPolicy memory policy = _readPolicy(sessionKey.addr);
        assertEq(policy.maxValuePerTransaction, 0.25 ether);
        assertEq(policy.maxCumulativeValue, 1 ether);
        assertEq(policy.spent, 0);
        assertEq(policy.nonce, 1);
        assertEq(_readNonce(), 2);

        _expectDirectUnauthorizedManagement(updateData);
        assertEq(_readPolicy(sessionKey.addr).nonce, 1);
        assertEq(_readNonce(), 2);
    }

    function test_LaterBatchFailureRollsBackSpendingLimitUpdateAndNonce() public {
        BatchTarget target = new BatchTarget();
        BatchTarget revertingTarget = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-update-rollback-session");
        VerbExecutor.BatchCall[] memory registrationCalls = new VerbExecutor.BatchCall[](1);
        registrationCalls[0] = _batchCall(authority.addr, 0, _registrationCallData(sessionKey.addr, address(target)));
        _executeBatch(registrationCalls, 0);

        bytes memory updateData =
            abi.encodeCall(VerbExecutor.updateSessionSpendingLimits, (sessionKey.addr, 0.25 ether, 1 ether));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(authority.addr, 0, updateData);
        calls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (97)));
        bytes memory executionCall = _signedBatchCall(calls, 1);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 97));
        _call(authority.addr, executionCall);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(sessionKey.addr);
        assertEq(policy.maxValuePerTransaction, 0.5 ether);
        assertEq(policy.maxCumulativeValue, 2 ether);
        assertEq(policy.spent, 0);
        assertEq(policy.nonce, 0);
        assertEq(_readNonce(), 1);
        _expectDirectUnauthorizedManagement(updateData);
    }

    function test_BatchManagementCallCanBeFollowedByNormalCall() public {
        BatchTarget target = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-management-and-call");
        bytes memory registrationData = _registrationCallData(sessionKey.addr, address(target));
        bytes memory targetData = abi.encodeCall(BatchTarget.record, (7));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(authority.addr, 0, registrationData);
        calls[1] = _batchCall(address(target), 0, targetData);

        bytes[] memory results = _executeBatch(calls, 0);

        assertEq(results.length, 2);
        assertEq(results[0].length, 0);
        assertEq(abi.decode(results[1], (uint256)), 70);
        assertTrue(_readPolicy(sessionKey.addr).exists);
        assertEq(target.callCount(), 1);
        assertEq(target.orderAt(0), 7);
        assertEq(_readNonce(), 1);

        _expectDirectUnauthorizedManagement(registrationData);
        assertEq(target.callCount(), 1);
        assertEq(_readNonce(), 1);
    }

    function test_FailedBatchManagementCallRollsBackNonceAndPolicy() public {
        BatchTarget target = new BatchTarget();
        bytes memory invalidRegistration = _registrationCallData(address(0), address(target));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(authority.addr, 0, invalidRegistration);
        bytes memory executionCall = _signedBatchCall(calls, 0);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidSessionKey.selector, address(0)));
        _call(authority.addr, executionCall);

        assertFalse(_readPolicy(address(0)).exists);
        assertEq(_readNonce(), 0);
        _expectDirectUnauthorizedManagement(invalidRegistration);
        assertEq(_readNonce(), 0);
    }

    function test_EarlierSuccessfulCallRollsBackWhenLaterManagementCallFails() public {
        BatchTarget target = new BatchTarget();
        bytes memory invalidRegistration = _registrationCallData(address(0), address(target));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (42)));
        calls[1] = _batchCall(authority.addr, 0, invalidRegistration);
        bytes memory executionCall = _signedBatchCall(calls, 0);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidSessionKey.selector, address(0)));
        _call(authority.addr, executionCall);

        assertEq(target.callCount(), 0);
        assertEq(target.orderLength(), 0);
        assertFalse(_readPolicy(address(0)).exists);
        assertEq(_readNonce(), 0);
    }

    function test_LaterBatchFailureRollsBackSessionRegistrationAndNonce() public {
        BatchTarget successfulTarget = new BatchTarget();
        BatchTarget revertingTarget = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-rollback-session");
        bytes memory registrationData = _registrationCallData(sessionKey.addr, address(successfulTarget));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(authority.addr, 0, registrationData);
        calls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (73)));
        bytes memory executionCall = _signedBatchCall(calls, 0);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 73));
        _call(authority.addr, executionCall);

        assertFalse(_readPolicy(sessionKey.addr).exists);
        assertEq(successfulTarget.callCount(), 0);
        assertEq(_readNonce(), 0);
        _expectDirectUnauthorizedManagement(registrationData);
        assertEq(_readNonce(), 0);
    }

    function test_LaterBatchFailureRollsBackSessionRevocationAndNonce() public {
        BatchTarget target = new BatchTarget();
        BatchTarget revertingTarget = new BatchTarget();
        Vm.Wallet memory sessionKey = vm.createWallet("batch-revoke-rollback-session");
        VerbExecutor.BatchCall[] memory registrationCalls = new VerbExecutor.BatchCall[](1);
        registrationCalls[0] = _batchCall(authority.addr, 0, _registrationCallData(sessionKey.addr, address(target)));
        _executeBatch(registrationCalls, 0);

        bytes memory revocationData = abi.encodeCall(VerbExecutor.revokeSessionKey, (sessionKey.addr));
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(authority.addr, 0, revocationData);
        calls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (91)));
        bytes memory executionCall = _signedBatchCall(calls, 1);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 91));
        _call(authority.addr, executionCall);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(sessionKey.addr);
        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(_readNonce(), 1);
        _expectDirectUnauthorizedManagement(revocationData);
        assertFalse(_readPolicy(sessionKey.addr).revoked);
        assertEq(_readNonce(), 1);
    }

    function test_DirectUnauthorizedSessionManagementCallsRemainRejected() public {
        Vm.Wallet memory sessionKey = vm.createWallet("batch-direct-management");
        BatchTarget target = new BatchTarget();
        bytes memory registrationData = _registrationCallData(sessionKey.addr, address(target));
        bytes memory revocationData = abi.encodeCall(VerbExecutor.revokeSessionKey, (sessionKey.addr));

        _expectDirectUnauthorizedManagement(registrationData);
        _expectDirectUnauthorizedManagement(revocationData);

        assertFalse(_readPolicy(sessionKey.addr).exists);
        assertEq(_readNonce(), 0);
    }

    function test_BatchSignatureRejectsModifiedTargetValueCalldataOrderAndLength() public {
        BatchTarget firstTarget = new BatchTarget();
        BatchTarget secondTarget = new BatchTarget();
        VerbExecutor.BatchCall[] memory signedCalls = new VerbExecutor.BatchCall[](2);
        signedCalls[0] = _batchCall(address(firstTarget), 0, abi.encodeCall(BatchTarget.record, (3)));
        signedCalls[1] = _batchCall(address(secondTarget), 0, abi.encodeCall(BatchTarget.record, (8)));
        bytes memory signature = _sign(
            authority.privateKey, _batchDigest(authority.addr, signedCalls, 0, 0, type(uint256).max, block.chainid)
        );

        VerbExecutor.BatchCall[] memory modified = _copyCalls(signedCalls);
        modified[0].target = address(secondTarget);
        _expectUnauthorizedBatch(modified, signature);

        modified = _copyCalls(signedCalls);
        modified[0].value = 1;
        _expectUnauthorizedBatch(modified, signature);

        modified = _copyCalls(signedCalls);
        modified[0].data = abi.encodeCall(BatchTarget.record, (4));
        _expectUnauthorizedBatch(modified, signature);

        modified = _copyCalls(signedCalls);
        (modified[0], modified[1]) = (modified[1], modified[0]);
        _expectUnauthorizedBatch(modified, signature);

        modified = new VerbExecutor.BatchCall[](1);
        modified[0] = signedCalls[0];
        _expectUnauthorizedBatch(modified, signature);

        assertEq(_readNonce(), 0);
        assertEq(firstTarget.callCount(), 0);
        assertEq(secondTarget.callCount(), 0);
    }

    function test_BatchSignatureBindsAccountValidityAndChain() public {
        BatchTarget target = new BatchTarget();
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (1)));
        uint256 validUntil = type(uint256).max;
        bytes memory signature =
            _sign(authority.privateKey, _batchDigest(authority.addr, calls, 0, 0, validUntil, block.chainid));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.WrongAccount.selector, address(0x1234), authority.addr));
        _executeBatchAs(address(0x1234), calls, 0, 0, validUntil, block.chainid, signature);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ChainIdMismatch.selector, block.chainid + 1, block.chainid));
        _executeBatchAs(authority.addr, calls, 0, 0, validUntil, block.chainid + 1, signature);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeBatchAs(authority.addr, calls, 0, 1, validUntil, block.chainid, signature);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeBatchAs(authority.addr, calls, 0, 0, validUntil - 1, block.chainid, signature);

        assertEq(target.callCount(), 0);
        assertEq(_readNonce(), 0);
    }

    function test_BatchRejectsUnauthorizedSignerAndInvalidSignature() public {
        BatchTarget target = new BatchTarget();
        Vm.Wallet memory unauthorized = vm.createWallet("unauthorized-batch-signer");
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (1)));
        bytes32 digest = _batchDigest(authority.addr, calls, 0, 0, type(uint256).max, block.chainid);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeBatchWithSignature(calls, _sign(unauthorized.privateKey, digest));

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _executeBatchWithSignature(calls, bytes(""));

        assertEq(target.callCount(), 0);
        assertEq(_readNonce(), 0);
    }

    function test_BatchNonceValidationAndReplayConsumeExactlyOneNonce() public {
        BatchTarget target = new BatchTarget();
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](3);
        calls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (1)));
        calls[1] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (2)));
        calls[2] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (3)));
        bytes memory executionCall = _signedBatchCall(calls, 0);
        bytes memory wrongNonceSignature =
            _sign(authority.privateKey, _batchDigest(authority.addr, calls, 1, 0, type(uint256).max, block.chainid));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 1, 0));
        _executeBatchAs(authority.addr, calls, 1, 0, type(uint256).max, block.chainid, wrongNonceSignature);

        _call(authority.addr, executionCall);
        assertEq(target.callCount(), 3);
        assertEq(_readNonce(), 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _call(authority.addr, executionCall);
        assertEq(target.callCount(), 3);
        assertEq(_readNonce(), 1);
    }

    function test_EmptyOversizedAndZeroTargetBatchesAreRejected() public {
        VerbExecutor.BatchCall[] memory emptyCalls = new VerbExecutor.BatchCall[](0);
        bytes memory emptyBatchCall = _signedBatchCall(emptyCalls, 0);
        vm.expectRevert(VerbExecutor.EmptyBatch.selector);
        _call(authority.addr, emptyBatchCall);

        VerbExecutor.BatchCall[] memory oversized = new VerbExecutor.BatchCall[](executor.MAX_BATCH_CALLS() + 1);
        bytes memory oversizedBatchCall = _signedBatchCall(oversized, 0);
        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.BatchTooLarge.selector, oversized.length, executor.MAX_BATCH_CALLS())
        );
        _call(authority.addr, oversizedBatchCall);

        VerbExecutor.BatchCall[] memory invalidTarget = new VerbExecutor.BatchCall[](1);
        invalidTarget[0] = _batchCall(address(0), 0, bytes(""));
        bytes memory invalidTargetBatchCall = _signedBatchCall(invalidTarget, 0);
        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.InvalidTarget.selector, address(0)));
        _call(authority.addr, invalidTargetBatchCall);

        assertEq(_readNonce(), 0);
    }

    function test_MaximumBatchSizeIsAccepted() public {
        BatchTarget target = new BatchTarget();
        uint256 maximum = executor.MAX_BATCH_CALLS();
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](maximum);
        for (uint256 i; i < maximum; ++i) {
            calls[i] = _batchCall(address(target), 0, abi.encodeCall(BatchTarget.record, (i + 1)));
        }

        bytes[] memory results = _executeBatch(calls, 0);

        assertEq(results.length, maximum);
        assertEq(target.callCount(), maximum);
        assertEq(target.orderLength(), maximum);
        assertEq(target.orderAt(maximum - 1), maximum);
        assertEq(_readNonce(), 1);
    }

    function test_FailedSecondCallRollsBackFirstTargetStateAndNonce() public {
        BatchTarget successfulTarget = new BatchTarget();
        BatchTarget revertingTarget = new BatchTarget();
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = _batchCall(address(successfulTarget), 0, abi.encodeCall(BatchTarget.record, (11)));
        calls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (42)));
        bytes memory executionCall = _signedBatchCall(calls, 0);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 42));
        _call(authority.addr, executionCall);

        assertEq(successfulTarget.callCount(), 0);
        assertEq(successfulTarget.orderLength(), 0);
        assertEq(_readNonce(), 0);
    }

    function test_FailedBatchRollsBackETHAndERC20BalanceChanges() public {
        BatchTarget revertingTarget = new BatchTarget();
        BatchToken token = new BatchToken();
        address recipient = address(0xBEEF);
        token.mint(authority.addr, 80);

        VerbExecutor.BatchCall[] memory ethCalls = new VerbExecutor.BatchCall[](2);
        ethCalls[0] = _batchCall(recipient, 0.5 ether, bytes(""));
        ethCalls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (1)));
        bytes memory ethExecutionCall = _signedBatchCall(ethCalls, 0);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 1));
        _call(authority.addr, ethExecutionCall);
        assertEq(authority.addr.balance, 10 ether);
        assertEq(recipient.balance, 0);
        assertEq(_readNonce(), 0);

        VerbExecutor.BatchCall[] memory tokenCalls = new VerbExecutor.BatchCall[](2);
        tokenCalls[0] = _batchCall(address(token), 0, abi.encodeCall(IERC20.transfer, (recipient, 30)));
        tokenCalls[1] = _batchCall(address(revertingTarget), 0, abi.encodeCall(BatchTarget.fail, (2)));
        bytes memory tokenExecutionCall = _signedBatchCall(tokenCalls, 0);

        vm.expectRevert(abi.encodeWithSelector(BatchTarget.BatchTargetFailure.selector, 2));
        _call(authority.addr, tokenExecutionCall);
        assertEq(token.balanceOf(authority.addr), 80);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(_readNonce(), 0);
    }

    function test_ReentrantReplayOfSameBatchAuthorizationFails() public {
        BatchCallbackTarget target = new BatchCallbackTarget();
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](1);
        calls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchCallbackTarget.execute, ()));
        bytes memory executionCall = _signedBatchCall(calls, 0);
        target.configure(authority.addr, executionCall);

        _call(authority.addr, executionCall);

        assertTrue(target.callbackAttempted());
        assertFalse(target.callbackSucceeded());
        assertEq(target.callbackResult(), abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        assertEq(target.executionCount(), 1);
        assertEq(_readNonce(), 1);
    }

    function test_FreshNextNonceBatchCanExecuteDuringCallback() public {
        BatchCallbackTarget target = new BatchCallbackTarget();
        VerbExecutor.BatchCall[] memory outerCalls = new VerbExecutor.BatchCall[](1);
        outerCalls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchCallbackTarget.execute, ()));
        VerbExecutor.BatchCall[] memory nestedCalls = new VerbExecutor.BatchCall[](1);
        nestedCalls[0] = _batchCall(address(target), 0, abi.encodeCall(BatchCallbackTarget.execute, ()));
        bytes memory nestedCall = _signedBatchCall(nestedCalls, 1);
        bytes memory outerCall = _signedBatchCall(outerCalls, 0);
        target.configure(authority.addr, nestedCall);

        _call(authority.addr, outerCall);

        assertTrue(target.callbackAttempted());
        assertTrue(target.callbackSucceeded());
        assertEq(target.executionCount(), 2);
        assertEq(_readNonce(), 2);
    }

    function _batchCall(address target, uint256 value, bytes memory data)
        private
        pure
        returns (VerbExecutor.BatchCall memory)
    {
        return VerbExecutor.BatchCall({target: target, value: value, data: data});
    }

    function _registrationCallData(address sessionKey, address target) private pure returns (bytes memory) {
        return abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (sessionKey, target, BatchTarget.record.selector, 0, type(uint256).max, 0.5 ether, 2 ether)
        );
    }

    function _readPolicy(address sessionKey) private returns (VerbExecutor.SessionPolicy memory policy) {
        bytes memory result = _call(authority.addr, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey)));
        policy = abi.decode(result, (VerbExecutor.SessionPolicy));
    }

    function _expectDirectUnauthorizedManagement(bytes memory managementData) private {
        (bool success, bytes memory result) = authority.addr.call(managementData);
        assertFalse(success);
        assertEq(result, abi.encodeWithSelector(VerbExecutor.UnauthorizedManagementCaller.selector));
    }

    function _copyCalls(VerbExecutor.BatchCall[] memory calls)
        private
        pure
        returns (VerbExecutor.BatchCall[] memory copied)
    {
        copied = new VerbExecutor.BatchCall[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            copied[i] = calls[i];
        }
    }

    function _executeBatch(VerbExecutor.BatchCall[] memory calls, uint256 nonce)
        private
        returns (bytes[] memory results)
    {
        bytes memory result = _call(authority.addr, _signedBatchCall(calls, nonce));
        results = abi.decode(result, (bytes[]));
    }

    function _executeBatchAs(
        address account,
        VerbExecutor.BatchCall[] memory calls,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes memory signature
    ) private {
        _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeBatchAuthorized, (account, calls, nonce, validAfter, validUntil, chainId, signature)
            )
        );
    }

    function _executeBatchWithSignature(VerbExecutor.BatchCall[] memory calls, bytes memory signature) private {
        _executeBatchAs(authority.addr, calls, 0, 0, type(uint256).max, block.chainid, signature);
    }

    function _expectUnauthorizedBatch(VerbExecutor.BatchCall[] memory calls, bytes memory signature) private {
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeBatchWithSignature(calls, signature);
    }

    function _signedBatchCall(VerbExecutor.BatchCall[] memory calls, uint256 nonce) private returns (bytes memory) {
        uint256 validUntil = type(uint256).max;
        bytes memory signature =
            _sign(authority.privateKey, _batchDigest(authority.addr, calls, nonce, 0, validUntil, block.chainid));
        return abi.encodeCall(
            VerbExecutor.executeBatchAuthorized, (authority.addr, calls, nonce, 0, validUntil, block.chainid, signature)
        );
    }

    function _batchDigest(
        address account,
        VerbExecutor.BatchCall[] memory calls,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private returns (bytes32) {
        bytes memory result = _call(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.batchAuthorizationDigest, (account, calls, nonce, validAfter, validUntil, chainId)
            )
        );
        return abi.decode(result, (bytes32));
    }

    function _readNonce() private returns (uint256) {
        bytes memory result = _call(authority.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        return abi.decode(result, (uint256));
    }

    function _sign(uint256 privateKey, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _call(address account, bytes memory data) private returns (bytes memory result) {
        (bool success, bytes memory callResult) = account.call(data);
        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
        }
        return callResult;
    }
}
