// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract ReentrantSessionTarget {
    error TargetFailure();

    address public account;
    bytes public reentryCalldata;

    uint256 public executionCount;
    uint256 public received;
    bool public reentryAttempted;
    bool public reentrySucceeded;
    bool public revertAfterSuccessfulReentry;
    bytes public reentryResult;

    function configure(address account_, bytes calldata reentryCalldata_) external {
        account = account_;
        reentryCalldata = reentryCalldata_;
    }

    function configureToRevertAfterSuccessfulReentry(address account_, bytes calldata reentryCalldata_) external {
        account = account_;
        reentryCalldata = reentryCalldata_;
        revertAfterSuccessfulReentry = true;
    }

    function execute() external payable {
        executionCount++;
        received += msg.value;

        if (account != address(0) && !reentryAttempted) {
            reentryAttempted = true;
            (reentrySucceeded, reentryResult) = account.call(reentryCalldata);
        }

        if (revertAfterSuccessfulReentry && reentrySucceeded) {
            revert TargetFailure();
        }
    }

    function executeThenRevert() external payable {
        executionCount++;
        received += msg.value;
        revert TargetFailure();
    }
}

contract ReentrancyTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    ReentrantSessionTarget private target;

    Vm.Wallet private owner;
    Vm.Wallet private sessionKey;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        target = new ReentrantSessionTarget();

        owner = vm.createWallet("reentrancy-owner");
        sessionKey = vm.createWallet("reentrancy-session");

        vm.signAndAttachDelegation(address(adapter), owner.privateKey);
        vm.deal(owner.addr, 10 ether);

        _registerSession();
    }

    function test_ReentrantReplayOfSameSessionAuthorizationFails() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory sessionCall = _sessionExecutionCalldata(targetData, 0);

        target.configure(owner.addr, sessionCall);

        (bool success, bytes memory result) = owner.addr.call(sessionCall);
        assertTrue(success, "outer session execution should succeed");
        result;

        assertTrue(target.reentryAttempted(), "callback should attempt reentry");
        assertFalse(target.reentrySucceeded(), "same authorization replay must fail");
        assertEq(target.executionCount(), 1, "target must execute only once");

        VerbExecutor.SessionPolicy memory policy = _readPolicy();
        assertEq(policy.nonce, 1, "session nonce should increment once");
        assertEq(policy.spent, 0, "zero-value execution should not spend ETH");
    }

    function test_ReentrantExecutionWithFreshNextNonceAuthorizationSucceeds() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory outerCall = _sessionExecutionCalldata(targetData, 0);
        bytes memory nestedCall = _sessionExecutionCalldata(targetData, 1);

        target.configure(owner.addr, nestedCall);

        (bool success, bytes memory result) = owner.addr.call(outerCall);
        assertTrue(success, "outer execution should succeed");
        result;

        assertTrue(target.reentryAttempted(), "callback should attempt nested execution");
        assertTrue(target.reentrySucceeded(), "valid next-nonce authorization should succeed");
        assertEq(target.executionCount(), 2, "target should execute twice");

        VerbExecutor.SessionPolicy memory policy = _readPolicy();
        assertEq(policy.nonce, 2, "both execution nonces should be consumed");
        assertEq(policy.spent, 0, "zero-value executions should not spend ETH");
    }

    function test_ReentrantSessionETHCallbackAccountsBothSignedValues() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory outerCall = _sessionExecutionCalldata(targetData, 0, 0.2 ether);
        bytes memory nestedCall = _sessionExecutionCalldata(targetData, 1, 0.3 ether);

        target.configure(owner.addr, nestedCall);

        (bool success, bytes memory result) = owner.addr.call(outerCall);
        assertTrue(success, "outer session execution should succeed");
        result;

        assertTrue(target.reentrySucceeded(), "fresh signed nonce should execute from callback");
        assertEq(target.executionCount(), 2);
        assertEq(target.received(), 0.5 ether);
        assertEq(owner.addr.balance, 9.5 ether);

        VerbExecutor.SessionPolicy memory policy = _readPolicy();
        assertEq(policy.nonce, 2);
        assertEq(policy.spent, 0.5 ether);
    }

    function test_ReentrantSessionCannotExceedCumulativeLimit() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());

        for (uint256 nonce; nonce < 4; ++nonce) {
            _call(owner.addr, _sessionExecutionCalldata(targetData, nonce, 1 ether));
        }

        assertEq(_readPolicy().nonce, 4);
        assertEq(_readPolicy().spent, 4 ether);

        bytes memory nestedCall = _sessionExecutionCalldata(targetData, 5, 0.4 ether);
        bytes memory outerCall = _sessionExecutionCalldata(targetData, 4, 0.7 ether);
        target.configure(owner.addr, nestedCall);
        _call(owner.addr, outerCall);

        assertTrue(target.reentryAttempted());
        assertFalse(target.reentrySucceeded());
        assertEq(
            target.reentryResult(),
            abi.encodeWithSelector(VerbExecutor.SessionCumulativeLimitExceeded.selector, 0.4 ether, 4.7 ether, 5 ether)
        );
        assertEq(target.executionCount(), 5);
        assertEq(target.received(), 4.7 ether);

        VerbExecutor.SessionPolicy memory policy = _readPolicy();
        assertEq(policy.nonce, 5);
        assertEq(policy.spent, 4.7 ether);
        assertLe(policy.spent, policy.maxCumulativeValue);
    }

    function test_RevertingOuterSessionRollsBackSuccessfulNestedExecution() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory nestedCall = _sessionExecutionCalldata(targetData, 1, 0.3 ether);
        bytes memory outerCall = _sessionExecutionCalldata(targetData, 0, 0.2 ether);
        target.configureToRevertAfterSuccessfulReentry(owner.addr, nestedCall);

        vm.expectRevert(ReentrantSessionTarget.TargetFailure.selector);
        _call(owner.addr, outerCall);

        assertEq(owner.addr.balance, 10 ether);
        assertEq(target.executionCount(), 0);
        assertEq(target.received(), 0);
        assertFalse(target.reentryAttempted());
        assertFalse(target.reentrySucceeded());

        VerbExecutor.SessionPolicy memory policy = _readPolicy();
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(_readOwnerNonce(), 1);
    }

    function test_OwnerAuthorizedNestedExecutionWithFreshNonceSucceeds() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory outerCall = _ownerExecutionCalldata(targetData, 1);
        bytes memory nestedCall = _ownerExecutionCalldata(targetData, 2);

        target.configure(owner.addr, nestedCall);

        (bool success, bytes memory result) = owner.addr.call(outerCall);
        assertTrue(success, "outer owner execution should succeed");
        result;

        assertTrue(target.reentryAttempted(), "callback should attempt nested execution");
        assertTrue(target.reentrySucceeded(), "fresh owner authorization should succeed");
        assertEq(target.executionCount(), 2, "target should execute twice");

        bytes memory nonceResult = _call(owner.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        assertEq(abi.decode(nonceResult, (uint256)), 3, "both owner nonces should be consumed");
    }

    function test_ReentrantOwnerReplayOfSameAuthorizationFails() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory executionCall = _ownerExecutionCalldata(targetData, 1);

        target.configure(owner.addr, executionCall);

        (bool success, bytes memory result) = owner.addr.call(executionCall);
        assertTrue(success, "outer owner execution should succeed");
        result;

        assertTrue(target.reentryAttempted(), "callback should attempt reentry");
        assertFalse(target.reentrySucceeded(), "same owner authorization replay must fail");
        assertEq(
            target.reentryResult(),
            abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 1, 2),
            "reentry should fail because the outer call already consumed nonce 1"
        );
        assertEq(target.executionCount(), 1, "target must execute only once");

        bytes memory nonceResult = _call(owner.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        assertEq(abi.decode(nonceResult, (uint256)), 2, "outer execution should consume exactly one nonce");
    }

    function test_ReentrantOwnerETHCallbackRequiresFreshOwnerAuthorization() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.execute, ());
        bytes memory outerCall = _ownerExecutionCalldata(targetData, 1, 0.2 ether);
        bytes memory nestedCall = _ownerExecutionCalldata(targetData, 2, 0.3 ether);

        target.configure(owner.addr, nestedCall);

        (bool success, bytes memory result) = owner.addr.call(outerCall);
        assertTrue(success, "outer owner execution should succeed");
        result;

        assertTrue(target.reentrySucceeded(), "fresh owner authorization should execute from callback");
        assertEq(target.executionCount(), 2);
        assertEq(target.received(), 0.5 ether);
        assertEq(owner.addr.balance, 9.5 ether);

        bytes memory nonceResult = _call(owner.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        assertEq(abi.decode(nonceResult, (uint256)), 3);
    }

    function test_RevertingETHRecipientRollsBackOwnerNonceAndTransfer() public {
        bytes memory targetData = abi.encodeCall(ReentrantSessionTarget.executeThenRevert, ());
        bytes memory executionCall = _ownerExecutionCalldata(targetData, 1, 0.25 ether);

        vm.expectRevert(ReentrantSessionTarget.TargetFailure.selector);
        _call(owner.addr, executionCall);

        assertEq(owner.addr.balance, 10 ether);
        assertEq(target.executionCount(), 0);
        assertEq(target.received(), 0);
        assertEq(_readPolicy().nonce, 0);
        assertEq(_readPolicy().spent, 0);

        bytes memory nonceResult = _call(owner.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        assertEq(abi.decode(nonceResult, (uint256)), 1, "failed execution must not consume owner nonce");
    }

    function _registerSession() private {
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                sessionKey.addr,
                address(target),
                ReentrantSessionTarget.execute.selector,
                0,
                type(uint256).max,
                1 ether,
                5 ether
            )
        );

        bytes memory digestResult = _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (owner.addr, owner.addr, 0, keccak256(registrationData), 0, 0, type(uint256).max, block.chainid)
            )
        );

        bytes memory signature = _sign(owner.privateKey, abi.decode(digestResult, (bytes32)));

        bytes memory executionData = abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (owner.addr, owner.addr, 0, registrationData, 0, 0, type(uint256).max, block.chainid, signature)
        );

        _call(owner.addr, executionData);
    }

    function _ownerExecutionCalldata(bytes memory targetData, uint256 nonce) private returns (bytes memory) {
        return _ownerExecutionCalldata(targetData, nonce, 0);
    }

    function _ownerExecutionCalldata(bytes memory targetData, uint256 nonce, uint256 value)
        private
        returns (bytes memory)
    {
        bytes memory digestResult = _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (owner.addr, address(target), value, keccak256(targetData), nonce, 0, type(uint256).max, block.chainid)
            )
        );

        bytes memory signature = _sign(owner.privateKey, abi.decode(digestResult, (bytes32)));

        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (owner.addr, address(target), value, targetData, nonce, 0, type(uint256).max, block.chainid, signature)
        );
    }

    function _sessionExecutionCalldata(bytes memory targetData, uint256 nonce) private returns (bytes memory) {
        return _sessionExecutionCalldata(targetData, nonce, 0);
    }

    function _sessionExecutionCalldata(bytes memory targetData, uint256 nonce, uint256 value)
        private
        returns (bytes memory)
    {
        bytes memory digestResult = _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.sessionAuthorizationDigest,
                (owner.addr, sessionKey.addr, address(target), value, keccak256(targetData), nonce, block.chainid)
            )
        );

        bytes memory signature = _sign(sessionKey.privateKey, abi.decode(digestResult, (bytes32)));

        return abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (owner.addr, sessionKey.addr, address(target), value, targetData, nonce, block.chainid, signature)
        );
    }

    function _readPolicy() private returns (VerbExecutor.SessionPolicy memory policy) {
        bytes memory result = _call(owner.addr, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey.addr)));
        policy = abi.decode(result, (VerbExecutor.SessionPolicy));
    }

    function _readOwnerNonce() private returns (uint256 nonce) {
        bytes memory result = _call(owner.addr, abi.encodeCall(VerbExecutor.currentNonce, ()));
        nonce = abi.decode(result, (uint256));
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
