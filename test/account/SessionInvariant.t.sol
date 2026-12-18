// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract StatefulSessionTarget {
    error ForcedFailure();

    uint256 public callCount;
    uint256 public lastValue;
    uint256 public received;
    uint256 public batchCallCount;
    uint256 public lastBatchValue;

    function run(uint256 value, bool shouldRevert) external payable {
        lastValue = value;
        callCount++;
        received += msg.value;
        if (shouldRevert) {
            revert ForcedFailure();
        }
    }

    function alternate(uint256 value) external {
        lastValue = value;
        callCount++;
    }

    function recordBatch(uint256 value) external {
        batchCallCount++;
        lastBatchValue = value;
    }
}

contract SessionInvariantHandler {
    struct TargetSnapshot {
        uint256 callCount;
        uint256 lastValue;
        uint256 received;
        uint256 batchCallCount;
        uint256 lastBatchValue;
    }

    Vm private immutable _vm;
    address public immutable account;
    uint256 private immutable _ownerPrivateKey;
    address public immutable activeSession;
    uint256 private immutable _activeSessionPrivateKey;
    address public immutable timedSession;
    uint256 private immutable _timedSessionPrivateKey;
    address public immutable managementSession;
    uint256 private immutable _managementSessionPrivateKey;
    StatefulSessionTarget public immutable target;
    address private immutable _wrongTarget;
    uint256 public immutable baseTimestamp;

    uint256 public ownerNonceHighWater;
    mapping(address sessionKey => uint256 nonce) public sessionNonceHighWater;

    uint256 public unexpectedValidExecutionFailures;
    uint256 public unexpectedSessionSuccesses;
    uint256 public wrongSessionRevertData;
    uint256 public failedSessionStateChanges;
    uint256 public failedOwnerStateChanges;
    uint256 public batchRollbackViolations;
    uint256 public unauthorizedManagementSuccesses;
    uint256 public unauthorizedManagementStateChanges;
    uint256 public sessionManagementSuccesses;
    uint256 public sessionManagementStateChanges;
    uint256 public invalidWindowSuccesses;
    uint256 public invalidWindowFailures;

    constructor(
        Vm vm_,
        address account_,
        Vm.Wallet memory owner,
        Vm.Wallet memory active,
        Vm.Wallet memory timed,
        Vm.Wallet memory manager,
        StatefulSessionTarget target_,
        address wrongTarget_
    ) {
        _vm = vm_;
        account = account_;
        _ownerPrivateKey = owner.privateKey;
        activeSession = active.addr;
        _activeSessionPrivateKey = active.privateKey;
        timedSession = timed.addr;
        _timedSessionPrivateKey = timed.privateKey;
        managementSession = manager.addr;
        _managementSessionPrivateKey = manager.privateKey;
        target = target_;
        _wrongTarget = wrongTarget_;
        baseTimestamp = block.timestamp;

        _registerSession(
            active.addr,
            address(target_),
            StatefulSessionTarget.run.selector,
            baseTimestamp,
            type(uint256).max,
            1 ether,
            2 ether
        );
        _registerSession(
            timed.addr,
            address(target_),
            StatefulSessionTarget.run.selector,
            baseTimestamp + 100,
            baseTimestamp + 200,
            1 ether,
            2 ether
        );
        _registerSession(
            manager.addr,
            account_,
            VerbExecutor.updateSessionSpendingLimits.selector,
            baseTimestamp,
            type(uint256).max,
            1 ether,
            2 ether
        );

        _recordHighWater();
    }

    function ownerNonce() external view returns (uint256) {
        return _readOwnerNonce();
    }

    function policy(address sessionKey) external view returns (VerbExecutor.SessionPolicy memory) {
        return _readPolicy(sessionKey);
    }

    function executeActive(uint256 valueSeed, uint256 callValue) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (!sessionPolicy.revoked) {
            uint256 remaining = sessionPolicy.maxCumulativeValue - sessionPolicy.spent;
            uint256 maximum = _min(sessionPolicy.maxValuePerTransaction, remaining);
            uint256 value = valueSeed % (maximum + 1);
            _runActive(value, callValue, false);
        }
        _recordHighWater();
    }

    function spendActiveToLimit(uint256 callValue) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (!sessionPolicy.revoked) {
            uint256 remaining = sessionPolicy.maxCumulativeValue - sessionPolicy.spent;
            uint256 value = _min(sessionPolicy.maxValuePerTransaction, remaining);
            _runActive(value, callValue, false);
        }
        _recordHighWater();
    }

    function failActiveExecution(uint256 callValue) external {
        _runActive(0, callValue, true);
        _recordHighWater();
    }

    function attemptWrongTarget(uint256 callValue) external {
        bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        bytes memory expectedError = sessionPolicy.revoked
            ? abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession)
            : abi.encodeWithSelector(VerbExecutor.SessionTargetMismatch.selector, _wrongTarget, address(target));
        _expectSessionFailure(
            activeSession, _activeSessionPrivateKey, _wrongTarget, 0, data, sessionPolicy.nonce, expectedError
        );
        _recordHighWater();
    }

    function attemptWrongSelector(uint256 callValue) external {
        bytes memory data = abi.encodeCall(StatefulSessionTarget.alternate, (callValue));
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        bytes memory expectedError = sessionPolicy.revoked
            ? abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession)
            : abi.encodeWithSelector(
                VerbExecutor.SessionSelectorMismatch.selector,
                StatefulSessionTarget.alternate.selector,
                StatefulSessionTarget.run.selector
            );
        _expectSessionFailure(
            activeSession, _activeSessionPrivateKey, address(target), 0, data, sessionPolicy.nonce, expectedError
        );
        _recordHighWater();
    }

    function attemptPerTransactionOverrun(uint256 callValue) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        uint256 value = sessionPolicy.maxValuePerTransaction + 1;
        bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
        bytes memory expectedError = sessionPolicy.revoked
            ? abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession)
            : abi.encodeWithSelector(
                VerbExecutor.SessionPerTransactionLimitExceeded.selector, value, sessionPolicy.maxValuePerTransaction
            );
        _expectSessionFailure(
            activeSession, _activeSessionPrivateKey, address(target), value, data, sessionPolicy.nonce, expectedError
        );
        _recordHighWater();
    }

    function attemptCumulativeOverrun(uint256 callValue) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (sessionPolicy.revoked) {
            bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
            _expectSessionFailure(
                activeSession,
                _activeSessionPrivateKey,
                address(target),
                0,
                data,
                sessionPolicy.nonce,
                abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession)
            );
        } else {
            uint256 remaining = sessionPolicy.maxCumulativeValue - sessionPolicy.spent;
            if (remaining >= sessionPolicy.maxValuePerTransaction) {
                _runActive(sessionPolicy.maxValuePerTransaction, callValue, false);
            } else {
                uint256 value = remaining + 1;
                bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
                _expectSessionFailure(
                    activeSession,
                    _activeSessionPrivateKey,
                    address(target),
                    value,
                    data,
                    sessionPolicy.nonce,
                    abi.encodeWithSelector(
                        VerbExecutor.SessionCumulativeLimitExceeded.selector,
                        value,
                        sessionPolicy.spent,
                        sessionPolicy.maxCumulativeValue
                    )
                );
            }
        }
        _recordHighWater();
    }

    function attemptRevokedSession(uint256 callValue) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (sessionPolicy.revoked) {
            bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
            _expectSessionFailure(
                activeSession,
                _activeSessionPrivateKey,
                address(target),
                0,
                data,
                sessionPolicy.nonce,
                abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession)
            );
        }
        _recordHighWater();
    }

    function attemptTimedSession(uint256 modeSeed, uint256 callValue) external {
        uint256 mode = modeSeed % 4;
        uint256 timestamp = baseTimestamp + (mode == 0 ? 99 : mode == 1 ? 100 : mode == 2 ? 200 : 201);
        _vm.warp(timestamp);

        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(timedSession);
        bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, false));
        TargetSnapshot memory beforeTarget = _snapshotTarget();
        (bool success, bytes memory result) =
            _executeSession(timedSession, _timedSessionPrivateKey, address(target), 0, data, sessionPolicy.nonce);
        VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(timedSession);
        TargetSnapshot memory afterTarget = _snapshotTarget();

        bool isValidTime = mode == 1 || mode == 2;
        if (isValidTime) {
            if (
                !success || afterPolicy.nonce != sessionPolicy.nonce + 1 || afterPolicy.spent != sessionPolicy.spent
                    || afterTarget.callCount != beforeTarget.callCount + 1 || afterTarget.lastValue != callValue
                    || afterTarget.received != beforeTarget.received
            ) {
                invalidWindowFailures++;
            }
        } else {
            bytes memory expectedError = mode == 0
                ? abi.encodeWithSelector(VerbExecutor.SessionNotYetValid.selector, timestamp, sessionPolicy.validAfter)
                : abi.encodeWithSelector(VerbExecutor.SessionExpired.selector, timestamp, sessionPolicy.validUntil);
            if (success) {
                invalidWindowSuccesses++;
            } else if (
                keccak256(result) != keccak256(expectedError) || afterPolicy.nonce != sessionPolicy.nonce
                    || afterPolicy.spent != sessionPolicy.spent || !_sameTarget(beforeTarget, afterTarget)
            ) {
                invalidWindowFailures++;
            }
        }
        _recordHighWater();
    }

    function updateActiveLimits(uint256 seed) external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (!sessionPolicy.revoked) {
            uint256 ownerBefore = _readOwnerNonce();
            uint256 perTransaction = 1 + (seed % 1 ether);
            uint256 cumulative = sessionPolicy.spent + perTransaction + ((seed / 1 ether) % 1 ether);
            bytes memory data =
                abi.encodeCall(VerbExecutor.updateSessionSpendingLimits, (activeSession, perTransaction, cumulative));
            (bool success,) = _ownerExecute(account, 0, data);
            VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(activeSession);
            if (
                !success || _readOwnerNonce() != ownerBefore + 1 || afterPolicy.nonce != sessionPolicy.nonce + 1
                    || afterPolicy.maxValuePerTransaction != perTransaction
                    || afterPolicy.maxCumulativeValue != cumulative || afterPolicy.spent != sessionPolicy.spent
            ) {
                unexpectedValidExecutionFailures++;
            }
        }
        _recordHighWater();
    }

    function revokeActiveSession() external {
        VerbExecutor.SessionPolicy memory sessionPolicy = _readPolicy(activeSession);
        if (!sessionPolicy.revoked) {
            uint256 ownerBefore = _readOwnerNonce();
            bytes memory data = abi.encodeCall(VerbExecutor.revokeSessionKey, (activeSession));
            (bool success,) = _ownerExecute(account, 0, data);
            VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(activeSession);
            if (
                !success || _readOwnerNonce() != ownerBefore + 1 || !afterPolicy.revoked
                    || afterPolicy.nonce != sessionPolicy.nonce || afterPolicy.spent != sessionPolicy.spent
            ) {
                unexpectedValidExecutionFailures++;
            }
        }
        _recordHighWater();
    }

    function attemptUnauthorizedManagement(uint256 seed) external {
        VerbExecutor.SessionPolicy memory beforePolicy = _readPolicy(activeSession);
        uint256 ownerBefore = _readOwnerNonce();
        bytes memory data = abi.encodeCall(
            VerbExecutor.updateSessionSpendingLimits, (activeSession, 1 + (seed % 1 ether), 2 ether + (seed % 1 ether))
        );
        (bool success, bytes memory result) = account.call(data);
        VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(activeSession);
        if (success) {
            unauthorizedManagementSuccesses++;
        } else if (
            _selector(result) != VerbExecutor.UnauthorizedManagementCaller.selector
                || !_samePolicy(beforePolicy, afterPolicy) || _readOwnerNonce() != ownerBefore
        ) {
            unauthorizedManagementStateChanges++;
        }
        _recordHighWater();
    }

    function attemptSessionManagement(uint256 seed) external {
        VerbExecutor.SessionPolicy memory activeBefore = _readPolicy(activeSession);
        VerbExecutor.SessionPolicy memory managerBefore = _readPolicy(managementSession);
        bytes memory data = abi.encodeCall(
            VerbExecutor.updateSessionSpendingLimits, (activeSession, 1 + (seed % 1 ether), 2 ether + (seed % 1 ether))
        );
        (bool success, bytes memory result) =
            _executeSession(managementSession, _managementSessionPrivateKey, account, 0, data, managerBefore.nonce);
        VerbExecutor.SessionPolicy memory activeAfter = _readPolicy(activeSession);
        VerbExecutor.SessionPolicy memory managerAfter = _readPolicy(managementSession);
        if (success) {
            sessionManagementSuccesses++;
        } else if (
            _selector(result) != VerbExecutor.SessionManagementCallNotAllowed.selector
                || !_samePolicy(activeBefore, activeAfter) || !_samePolicy(managerBefore, managerAfter)
        ) {
            sessionManagementStateChanges++;
        }
        _recordHighWater();
    }

    function failOwnerExecution(uint256 callValue) external {
        uint256 ownerBefore = _readOwnerNonce();
        TargetSnapshot memory beforeTarget = _snapshotTarget();
        bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, true));
        (bool success, bytes memory result) = _ownerExecute(address(target), 0.1 ether, data);
        TargetSnapshot memory afterTarget = _snapshotTarget();
        if (
            success || _selector(result) != StatefulSessionTarget.ForcedFailure.selector
                || _readOwnerNonce() != ownerBefore || !_sameTarget(beforeTarget, afterTarget)
        ) {
            failedOwnerStateChanges++;
        }
        _recordHighWater();
    }

    function failBatchAfterRecord(uint256 callValue) external {
        uint256 ownerBefore = _readOwnerNonce();
        TargetSnapshot memory beforeTarget = _snapshotTarget();
        VerbExecutor.SessionPolicy memory zeroPolicyBefore = _readPolicy(address(0));
        bytes memory invalidRegistration = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (address(0), address(target), StatefulSessionTarget.run.selector, 0, type(uint256).max, 1 ether, 2 ether)
        );
        VerbExecutor.BatchCall[] memory calls = new VerbExecutor.BatchCall[](2);
        calls[0] = VerbExecutor.BatchCall({
            target: address(target), value: 0, data: abi.encodeCall(StatefulSessionTarget.recordBatch, (callValue))
        });
        calls[1] = VerbExecutor.BatchCall({target: account, value: 0, data: invalidRegistration});
        (bool success, bytes memory result) = _executeBatch(calls);

        if (
            success || _selector(result) != VerbExecutor.InvalidSessionKey.selector || _readOwnerNonce() != ownerBefore
                || !_sameTarget(beforeTarget, _snapshotTarget())
                || !_samePolicy(zeroPolicyBefore, _readPolicy(address(0)))
        ) {
            batchRollbackViolations++;
        }
        _recordHighWater();
    }

    function violationCount() external view returns (uint256) {
        return unexpectedValidExecutionFailures + unexpectedSessionSuccesses + wrongSessionRevertData
            + failedSessionStateChanges + failedOwnerStateChanges + batchRollbackViolations
            + unauthorizedManagementSuccesses + unauthorizedManagementStateChanges + sessionManagementSuccesses
            + sessionManagementStateChanges + invalidWindowSuccesses + invalidWindowFailures;
    }

    function _registerSession(
        address sessionKey,
        address sessionTarget,
        bytes4 selector,
        uint256 validAfter,
        uint256 validUntil,
        uint256 maxPerTransaction,
        uint256 maxCumulative
    ) private {
        bytes memory data = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (sessionKey, sessionTarget, selector, validAfter, validUntil, maxPerTransaction, maxCumulative)
        );
        (bool success, bytes memory result) = _ownerExecute(account, 0, data);
        require(success, string(result));
        _recordHighWater();
    }

    function _ownerExecute(address callTarget, uint256 value, bytes memory data)
        private
        returns (bool success, bytes memory result)
    {
        uint256 nonce = _readOwnerNonce();
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes32 digest = abi.decode(
            _staticAccountCall(
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (account, callTarget, value, keccak256(data), nonce, validAfter, validUntil, chainId)
                )
            ),
            (bytes32)
        );
        bytes memory signature = _sign(_ownerPrivateKey, digest);
        return account.call(
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (account, callTarget, value, data, nonce, validAfter, validUntil, chainId, signature)
            )
        );
    }

    function _executeSession(
        address sessionKey,
        uint256 privateKey,
        address callTarget,
        uint256 value,
        bytes memory data,
        uint256 nonce
    ) private returns (bool success, bytes memory result) {
        uint256 chainId = block.chainid;
        bytes32 digest = abi.decode(
            _staticAccountCall(
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (account, sessionKey, callTarget, value, keccak256(data), nonce, chainId)
                )
            ),
            (bytes32)
        );
        bytes memory signature = _sign(privateKey, digest);
        return account.call(
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (account, sessionKey, callTarget, value, data, nonce, chainId, signature)
            )
        );
    }

    function _executeBatch(VerbExecutor.BatchCall[] memory calls) private returns (bool success, bytes memory result) {
        uint256 nonce = _readOwnerNonce();
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;
        bytes32 digest = abi.decode(
            _staticAccountCall(
                abi.encodeCall(
                    VerbExecutor.batchAuthorizationDigest, (account, calls, nonce, validAfter, validUntil, chainId)
                )
            ),
            (bytes32)
        );
        bytes memory signature = _sign(_ownerPrivateKey, digest);
        return account.call(
            abi.encodeCall(
                VerbExecutor.executeBatchAuthorized, (account, calls, nonce, validAfter, validUntil, chainId, signature)
            )
        );
    }

    function _runActive(uint256 value, uint256 callValue, bool shouldRevert) private {
        VerbExecutor.SessionPolicy memory beforePolicy = _readPolicy(activeSession);
        TargetSnapshot memory beforeTarget = _snapshotTarget();
        bytes memory data = abi.encodeCall(StatefulSessionTarget.run, (callValue, shouldRevert));
        (bool success, bytes memory result) =
            _executeSession(activeSession, _activeSessionPrivateKey, address(target), value, data, beforePolicy.nonce);
        VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(activeSession);
        TargetSnapshot memory afterTarget = _snapshotTarget();

        if (success) {
            if (beforePolicy.revoked || shouldRevert) {
                unexpectedSessionSuccesses++;
            } else if (
                value > beforePolicy.maxValuePerTransaction
                    || value > beforePolicy.maxCumulativeValue - beforePolicy.spent
                    || block.timestamp < beforePolicy.validAfter || block.timestamp > beforePolicy.validUntil
            ) {
                unexpectedSessionSuccesses++;
            } else if (
                afterPolicy.nonce != beforePolicy.nonce + 1 || afterPolicy.spent != beforePolicy.spent + value
                    || afterTarget.callCount != beforeTarget.callCount + 1 || afterTarget.lastValue != callValue
                    || afterTarget.received != beforeTarget.received + value
            ) {
                unexpectedValidExecutionFailures++;
            }
        } else {
            if (
                afterPolicy.nonce != beforePolicy.nonce || afterPolicy.spent != beforePolicy.spent
                    || !_sameTarget(beforeTarget, afterTarget)
            ) {
                failedSessionStateChanges++;
            }
            if (
                !beforePolicy.revoked && !shouldRevert && value <= beforePolicy.maxValuePerTransaction
                    && value <= beforePolicy.maxCumulativeValue - beforePolicy.spent
                    && block.timestamp >= beforePolicy.validAfter && block.timestamp <= beforePolicy.validUntil
            ) {
                unexpectedValidExecutionFailures++;
            } else if (beforePolicy.revoked) {
                if (
                    keccak256(result)
                        != keccak256(abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, activeSession))
                ) {
                    wrongSessionRevertData++;
                }
            } else if (shouldRevert && _selector(result) != StatefulSessionTarget.ForcedFailure.selector) {
                wrongSessionRevertData++;
            }
        }
    }

    function _expectSessionFailure(
        address sessionKey,
        uint256 privateKey,
        address callTarget,
        uint256 value,
        bytes memory data,
        uint256 nonce,
        bytes memory expectedError
    ) private {
        VerbExecutor.SessionPolicy memory beforePolicy = _readPolicy(sessionKey);
        TargetSnapshot memory beforeTarget = _snapshotTarget();
        (bool success, bytes memory result) = _executeSession(sessionKey, privateKey, callTarget, value, data, nonce);
        VerbExecutor.SessionPolicy memory afterPolicy = _readPolicy(sessionKey);
        TargetSnapshot memory afterTarget = _snapshotTarget();

        if (success) {
            unexpectedSessionSuccesses++;
        } else if (
            keccak256(result) != keccak256(expectedError) || afterPolicy.nonce != beforePolicy.nonce
                || afterPolicy.spent != beforePolicy.spent || !_sameTarget(beforeTarget, afterTarget)
        ) {
            if (
                afterPolicy.nonce != beforePolicy.nonce || afterPolicy.spent != beforePolicy.spent
                    || !_sameTarget(beforeTarget, afterTarget)
            ) {
                failedSessionStateChanges++;
            }
            if (keccak256(result) != keccak256(expectedError)) {
                wrongSessionRevertData++;
            }
        }
    }

    function _staticAccountCall(bytes memory data) private view returns (bytes memory result) {
        (bool success, bytes memory returnData) = account.staticcall(data);
        require(success, "account view call failed");
        return returnData;
    }

    function _readOwnerNonce() private view returns (uint256) {
        return abi.decode(_staticAccountCall(abi.encodeCall(VerbExecutor.currentNonce, ())), (uint256));
    }

    function _readPolicy(address sessionKey) private view returns (VerbExecutor.SessionPolicy memory) {
        return abi.decode(
            _staticAccountCall(abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey))), (VerbExecutor.SessionPolicy)
        );
    }

    function _recordHighWater() private {
        uint256 ownerNow = _readOwnerNonce();
        if (ownerNow > ownerNonceHighWater) {
            ownerNonceHighWater = ownerNow;
        }
        _recordSessionHighWater(activeSession);
        _recordSessionHighWater(timedSession);
        _recordSessionHighWater(managementSession);
    }

    function _recordSessionHighWater(address sessionKey) private {
        uint256 nonce = _readPolicy(sessionKey).nonce;
        if (nonce > sessionNonceHighWater[sessionKey]) {
            sessionNonceHighWater[sessionKey] = nonce;
        }
    }

    function _snapshotTarget() private view returns (TargetSnapshot memory snapshot) {
        snapshot.callCount = target.callCount();
        snapshot.lastValue = target.lastValue();
        snapshot.received = target.received();
        snapshot.batchCallCount = target.batchCallCount();
        snapshot.lastBatchValue = target.lastBatchValue();
    }

    function _sameTarget(TargetSnapshot memory first, TargetSnapshot memory second) private pure returns (bool) {
        return first.callCount == second.callCount && first.lastValue == second.lastValue
            && first.received == second.received && first.batchCallCount == second.batchCallCount
            && first.lastBatchValue == second.lastBatchValue;
    }

    function _samePolicy(VerbExecutor.SessionPolicy memory first, VerbExecutor.SessionPolicy memory second)
        private
        pure
        returns (bool)
    {
        return first.sessionKey == second.sessionKey && first.target == second.target
            && first.selector == second.selector && first.validAfter == second.validAfter
            && first.validUntil == second.validUntil && first.maxValuePerTransaction == second.maxValuePerTransaction
            && first.maxCumulativeValue == second.maxCumulativeValue && first.spent == second.spent
            && first.nonce == second.nonce && first.revoked == second.revoked && first.exists == second.exists;
    }

    function _min(uint256 first, uint256 second) private pure returns (uint256) {
        return first < second ? first : second;
    }

    function _selector(bytes memory data) private pure returns (bytes4 selector) {
        if (data.length >= 4) {
            assembly ("memory-safe") {
                selector := mload(add(data, 0x20))
            }
        }
    }

    function _sign(uint256 privateKey, bytes32 digest) private view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = _vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }
}

contract SessionInvariantTest is Test {
    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    Vm.Wallet private authority;
    Vm.Wallet private activeSession;
    Vm.Wallet private timedSession;
    Vm.Wallet private managementSession;
    StatefulSessionTarget private target;
    SessionInvariantHandler private handler;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
        authority = vm.createWallet("invariant-owner");
        activeSession = vm.createWallet("invariant-active-session");
        timedSession = vm.createWallet("invariant-timed-session");
        managementSession = vm.createWallet("invariant-management-session");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey);
        vm.deal(authority.addr, 1_000 ether);

        target = new StatefulSessionTarget();
        StatefulSessionTarget wrongTarget = new StatefulSessionTarget();
        handler = new SessionInvariantHandler(
            vm, authority.addr, authority, activeSession, timedSession, managementSession, target, address(wrongTarget)
        );

        targetContract(address(handler));
        bytes4[] memory actionSelectors = new bytes4[](15);
        actionSelectors[0] = SessionInvariantHandler.executeActive.selector;
        actionSelectors[1] = SessionInvariantHandler.spendActiveToLimit.selector;
        actionSelectors[2] = SessionInvariantHandler.failActiveExecution.selector;
        actionSelectors[3] = SessionInvariantHandler.attemptWrongTarget.selector;
        actionSelectors[4] = SessionInvariantHandler.attemptWrongSelector.selector;
        actionSelectors[5] = SessionInvariantHandler.attemptPerTransactionOverrun.selector;
        actionSelectors[6] = SessionInvariantHandler.attemptCumulativeOverrun.selector;
        actionSelectors[7] = SessionInvariantHandler.attemptRevokedSession.selector;
        actionSelectors[8] = SessionInvariantHandler.attemptTimedSession.selector;
        actionSelectors[9] = SessionInvariantHandler.updateActiveLimits.selector;
        actionSelectors[10] = SessionInvariantHandler.revokeActiveSession.selector;
        actionSelectors[11] = SessionInvariantHandler.attemptUnauthorizedManagement.selector;
        actionSelectors[12] = SessionInvariantHandler.attemptSessionManagement.selector;
        actionSelectors[13] = SessionInvariantHandler.failOwnerExecution.selector;
        actionSelectors[14] = SessionInvariantHandler.failBatchAfterRecord.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actionSelectors}));
    }

    function invariant_ownerAndSessionNoncesNeverDecrease() public view {
        assertGe(handler.ownerNonce(), handler.ownerNonceHighWater());
        assertGe(
            handler.policy(address(activeSession.addr)).nonce,
            handler.sessionNonceHighWater(address(activeSession.addr))
        );
        assertGe(
            handler.policy(address(timedSession.addr)).nonce, handler.sessionNonceHighWater(address(timedSession.addr))
        );
        assertGe(
            handler.policy(address(managementSession.addr)).nonce,
            handler.sessionNonceHighWater(address(managementSession.addr))
        );
    }

    function invariant_sessionPoliciesRemainBoundedAndRestricted() public view {
        _assertPolicyBounds(address(activeSession.addr));
        _assertPolicyBounds(address(timedSession.addr));
        _assertPolicyBounds(address(managementSession.addr));
        assertEq(handler.unexpectedSessionSuccesses(), 0);
        assertEq(handler.wrongSessionRevertData(), 0);
        assertEq(handler.invalidWindowSuccesses(), 0);
        assertEq(handler.invalidWindowFailures(), 0);
        assertEq(handler.sessionManagementSuccesses(), 0);
        assertEq(handler.sessionManagementStateChanges(), 0);
    }

    function invariant_failedAndUnauthorizedCallsAreAtomic() public view {
        assertEq(handler.failedSessionStateChanges(), 0);
        assertEq(handler.failedOwnerStateChanges(), 0);
        assertEq(handler.batchRollbackViolations(), 0);
        assertEq(handler.unauthorizedManagementSuccesses(), 0);
        assertEq(handler.unauthorizedManagementStateChanges(), 0);
        assertEq(handler.unexpectedValidExecutionFailures(), 0);
        assertEq(handler.violationCount(), 0);
    }

    function _assertPolicyBounds(address sessionKey) private view {
        VerbExecutor.SessionPolicy memory sessionPolicy = handler.policy(sessionKey);
        assertTrue(sessionPolicy.exists);
        assertGt(sessionPolicy.maxValuePerTransaction, 0);
        assertGe(sessionPolicy.maxCumulativeValue, sessionPolicy.maxValuePerTransaction);
        assertLe(sessionPolicy.spent, sessionPolicy.maxCumulativeValue);
    }
}
