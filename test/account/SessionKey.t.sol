// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {DelegatedAdapter} from "../../src/account/DelegatedAdapter.sol";
import {VerbExecutor} from "../../src/account/VerbExecutor.sol";

contract SessionTargetHarness {
    error TargetFailure();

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

    function recordThenRevert(uint256 value) external payable {
        lastValue = value;
        callCount++;
        received += msg.value;
        revert TargetFailure();
    }

    function otherCall() external payable {
        callCount++;
        received += msg.value;
    }
}

abstract contract SessionKeyTestBase is Test {
    VerbExecutor internal executor;
    DelegatedAdapter internal adapter;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));
    }

    function _newOwner(string memory name) internal returns (Vm.Wallet memory owner) {
        owner = vm.createWallet(name);
        vm.signAndAttachDelegation(address(adapter), owner.privateKey);
        vm.deal(owner.addr, 10 ether);
    }

    function _register(
        Vm.Wallet memory owner,
        address sessionKey,
        address target,
        bytes4 selector,
        uint256 validAfter,
        uint256 validUntil,
        uint256 maxValuePerTransaction,
        uint256 maxCumulativeValue
    ) internal {
        _ownerAuthorizeSelfCall(
            owner,
            _registrationCallData(
                sessionKey, target, selector, validAfter, validUntil, maxValuePerTransaction, maxCumulativeValue
            )
        );
    }

    function _registrationCallData(
        address sessionKey,
        address target,
        bytes4 selector,
        uint256 validAfter,
        uint256 validUntil,
        uint256 maxValuePerTransaction,
        uint256 maxCumulativeValue
    ) internal pure returns (bytes memory) {
        return abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (sessionKey, target, selector, validAfter, validUntil, maxValuePerTransaction, maxCumulativeValue)
        );
    }

    function _spendingLimitUpdateCallData(address sessionKey, uint256 maxPerTransaction, uint256 maxCumulative)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(VerbExecutor.updateSessionSpendingLimits, (sessionKey, maxPerTransaction, maxCumulative));
    }

    function _updateSpendingLimits(
        Vm.Wallet memory owner,
        address sessionKey,
        uint256 maxPerTransaction,
        uint256 maxCumulative
    ) internal {
        _ownerAuthorizeSelfCall(owner, _spendingLimitUpdateCallData(sessionKey, maxPerTransaction, maxCumulative));
    }

    function _expectOwnerSelfCallFailure(Vm.Wallet memory owner, bytes memory selfCallData, bytes memory expectedRevert)
        internal
    {
        bytes memory executionData = _ownerExecutionCalldata(owner, selfCallData);
        vm.expectRevert(expectedRevert);
        _call(owner.addr, executionData);
    }

    function _revoke(Vm.Wallet memory owner, address sessionKey) internal {
        _ownerAuthorizeSelfCall(owner, abi.encodeCall(VerbExecutor.revokeSessionKey, (sessionKey)));
    }

    function _ownerAuthorizeSelfCall(Vm.Wallet memory owner, bytes memory data) private {
        _call(owner.addr, _ownerExecutionCalldata(owner, data));
    }

    function _ownerExecutionCalldata(Vm.Wallet memory owner, bytes memory data) private returns (bytes memory) {
        uint256 nonce = _readOwnerNonce(owner.addr);
        uint256 validUntil = type(uint256).max;
        bytes memory digestResult = _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (owner.addr, owner.addr, 0, keccak256(data), nonce, 0, validUntil, block.chainid)
            )
        );
        bytes memory signature = _sign(owner.privateKey, abi.decode(digestResult, (bytes32)));

        return abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (owner.addr, owner.addr, 0, data, nonce, 0, validUntil, block.chainid, signature)
        );
    }

    function _sessionDigest(
        address account,
        address sessionKey,
        address target,
        uint256 value,
        bytes memory data,
        uint256 nonce
    ) internal returns (bytes32) {
        bytes memory result = _call(
            account,
            abi.encodeCall(
                VerbExecutor.sessionAuthorizationDigest,
                (account, sessionKey, target, value, keccak256(data), nonce, block.chainid)
            )
        );
        return abi.decode(result, (bytes32));
    }

    function _sessionSignature(
        address account,
        Vm.Wallet memory sessionKey,
        address target,
        uint256 value,
        bytes memory data,
        uint256 nonce
    ) internal returns (bytes memory) {
        return _sign(sessionKey.privateKey, _sessionDigest(account, sessionKey.addr, target, value, data, nonce));
    }

    function _executeSession(
        address account,
        address sessionKey,
        address target,
        uint256 value,
        bytes memory data,
        uint256 nonce,
        bytes memory signature
    ) internal returns (bytes memory) {
        return _call(
            account,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (account, sessionKey, target, value, data, nonce, block.chainid, signature)
            )
        );
    }

    function _readPolicy(address account, address sessionKey)
        internal
        returns (VerbExecutor.SessionPolicy memory policy)
    {
        bytes memory result = _call(account, abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey)));
        policy = abi.decode(result, (VerbExecutor.SessionPolicy));
    }

    function _readOwnerNonce(address account) internal returns (uint256) {
        bytes memory result = _call(account, abi.encodeCall(VerbExecutor.currentNonce, ()));
        return abi.decode(result, (uint256));
    }

    function _sign(uint256 privateKey, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _call(address account, bytes memory data) internal returns (bytes memory result) {
        (bool success, bytes memory callResult) = account.call(data);
        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
        }
        return callResult;
    }
}

contract SessionKeyRegistrationTest is SessionKeyTestBase {
    function test_OwnerAuthorizedSessionRegistrationSucceeds() public {
        Vm.Wallet memory owner = _newOwner("registration-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("registration-session");
        SessionTargetHarness target = new SessionTargetHarness();

        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            3 ether
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(policy.sessionKey, sessionKey.addr);
        assertEq(policy.target, address(target));
        assertEq(bytes32(policy.selector), bytes32(SessionTargetHarness.recordValue.selector));
        assertEq(policy.validAfter, 0);
        assertEq(policy.validUntil, type(uint256).max);
        assertEq(policy.maxValuePerTransaction, 1 ether);
        assertEq(policy.maxCumulativeValue, 3 ether);
        assertEq(policy.spent, 0);
        assertEq(policy.nonce, 0);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function test_DirectSessionRegistrationByUntrustedCallerFails() public {
        Vm.Wallet memory owner = _newOwner("direct-registration-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("direct-registration-session");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                sessionKey.addr,
                address(target),
                SessionTargetHarness.recordValue.selector,
                0,
                type(uint256).max,
                1 ether,
                2 ether
            )
        );

        vm.expectRevert(VerbExecutor.UnauthorizedManagementCaller.selector);
        _call(owner.addr, data);

        assertFalse(_readPolicy(owner.addr, sessionKey.addr).exists);
        assertEq(_readOwnerNonce(owner.addr), 0);
    }

    function test_DirectAccountSelfCallCannotRegisterOrRevokeWithoutOwnerAuthorization() public {
        Vm.Wallet memory owner = _newOwner("direct-self-call-owner");
        Vm.Wallet memory registeredSession = vm.createWallet("direct-self-call-registered-session");
        Vm.Wallet memory newSession = vm.createWallet("direct-self-call-new-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _register(
            owner,
            registeredSession.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );

        bytes memory registerData = _registrationCallData(
            newSession.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );
        vm.expectRevert(VerbExecutor.UnauthorizedManagementCaller.selector);
        vm.prank(owner.addr);
        _call(owner.addr, registerData);

        bytes memory revokeData = abi.encodeCall(VerbExecutor.revokeSessionKey, (registeredSession.addr));
        vm.expectRevert(VerbExecutor.UnauthorizedManagementCaller.selector);
        vm.prank(owner.addr);
        _call(owner.addr, revokeData);

        assertFalse(_readPolicy(owner.addr, newSession.addr).exists);
        assertFalse(_readPolicy(owner.addr, registeredSession.addr).revoked);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function test_InvalidSessionPolicyParametersAreRejected() public {
        Vm.Wallet memory owner = _newOwner("invalid-policy-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("invalid-policy-session");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes4 selector = SessionTargetHarness.recordValue.selector;
        uint256 validUntil = type(uint256).max;

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(address(0), address(target), selector, 0, validUntil, 1 ether, 2 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionKey.selector, address(0))
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(sessionKey.addr, address(0), selector, 0, validUntil, 1 ether, 2 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionTarget.selector, address(0))
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(sessionKey.addr, address(target), bytes4(0), 0, validUntil, 1 ether, 2 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSelector.selector, bytes4(0))
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(sessionKey.addr, address(target), selector, 200, 199, 1 ether, 2 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionValidityRange.selector, 200, 199)
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(sessionKey.addr, address(target), selector, 0, validUntil, 0, 2 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSpendingLimits.selector, 0, 2 ether)
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(sessionKey.addr, address(target), selector, 0, validUntil, 2 ether, 1 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSpendingLimits.selector, 2 ether, 1 ether)
        );

        assertEq(_readOwnerNonce(owner.addr), 0);
    }

    function test_DuplicateSessionRegistrationIsRejectedEvenAfterRevocation() public {
        Vm.Wallet memory owner = _newOwner("duplicate-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("duplicate-session-key");
        SessionTargetHarness target = new SessionTargetHarness();

        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );

        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(
                sessionKey.addr,
                address(target),
                SessionTargetHarness.recordValue.selector,
                0,
                type(uint256).max,
                1 ether,
                2 ether
            ),
            abi.encodeWithSelector(VerbExecutor.SessionAlreadyRegistered.selector, sessionKey.addr)
        );

        _revoke(owner, sessionKey.addr);
        _expectOwnerSelfCallFailure(
            owner,
            _registrationCallData(
                sessionKey.addr,
                address(target),
                SessionTargetHarness.recordValue.selector,
                0,
                type(uint256).max,
                1 ether,
                2 ether
            ),
            abi.encodeWithSelector(VerbExecutor.SessionAlreadyRegistered.selector, sessionKey.addr)
        );

        assertEq(_readOwnerNonce(owner.addr), 2);
    }
}

contract SessionKeyExecutionPolicyTest is SessionKeyTestBase {
    function test_SessionValidityBoundariesAreInclusive() public {
        Vm.Wallet memory owner = _newOwner("session-validity-boundary-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-validity-boundary-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 initialTimestamp = vm.getBlockTimestamp();
        uint256 validAfter = initialTimestamp + 10;
        uint256 validUntil = initialTimestamp + 20;
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            validAfter,
            validUntil,
            1 ether,
            2 ether
        );

        vm.warp(validAfter - 1);
        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNotYetValid.selector, validAfter - 1, validAfter));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 0, bytes(""));

        vm.warp(validAfter);
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), 0, data, 0)
        );

        vm.warp(validUntil);
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0,
            data,
            1,
            _sessionSignature(owner.addr, sessionKey, address(target), 0, data, 1)
        );

        vm.warp(validUntil + 1);
        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionExpired.selector, validUntil + 1, validUntil));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 2, bytes(""));

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 2);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 2);
    }

    function test_SessionSpendingBoundariesAtPerTransactionAndCumulativeLimits() public {
        Vm.Wallet memory owner = _newOwner("session-spending-boundary-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-spending-boundary-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 perTransaction = 0.4 ether;
        uint256 cumulative = 0.7 ether;
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            perTransaction,
            cumulative
        );

        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            perTransaction,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), perTransaction, data, 0)
        );
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0.3 ether,
            data,
            1,
            _sessionSignature(owner.addr, sessionKey, address(target), 0.3 ether, data, 1)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                VerbExecutor.SessionCumulativeLimitExceeded.selector, 0.1 ether, 0.7 ether, cumulative
            )
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.1 ether, data, 2, bytes(""));

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 2);
        assertEq(policy.spent, 0.7 ether);
        assertEq(target.callCount(), 2);
    }

    function test_SessionAuthorizationCannotCrossDelegatedAccounts() public {
        Vm.Wallet memory firstOwner = _newOwner("session-cross-account-first");
        Vm.Wallet memory secondOwner = _newOwner("session-cross-account-second");
        Vm.Wallet memory sessionKey = vm.createWallet("session-cross-account-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(firstOwner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        _registerStandard(secondOwner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);

        bytes memory signature = _sessionSignature(firstOwner.addr, sessionKey, address(target), 0.1 ether, data, 0);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeSession(secondOwner.addr, sessionKey.addr, address(target), 0.1 ether, data, 0, signature);

        assertEq(_readPolicy(secondOwner.addr, sessionKey.addr).nonce, 0);
        assertEq(_readPolicy(secondOwner.addr, sessionKey.addr).spent, 0);
        assertEq(target.callCount(), 0);
    }

    function test_SessionAuthorizationRejectsMalformedSignature() public {
        Vm.Wallet memory owner = _newOwner("session-malformed-signature-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-malformed-signature-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes[] memory malformedSignatures = new bytes[](4);
        malformedSignatures[0] = bytes("");
        malformedSignatures[1] = hex"00";
        malformedSignatures[2] = new bytes(64);
        malformedSignatures[3] = new bytes(66);

        for (uint256 i; i < malformedSignatures.length; ++i) {
            vm.expectRevert(VerbExecutor.InvalidSignature.selector);
            _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 0, malformedSignatures[i]);
        }

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
    }

    function test_SessionHighSSignatureIsRejectedButCanonicalSignatureSucceeds() public {
        Vm.Wallet memory owner = _newOwner("session-high-s-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-high-s-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        uint256 value = 0.1 ether;
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes32 digest = _sessionDigest(owner.addr, sessionKey.addr, address(target), value, data, 0);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sessionKey.privateKey, digest);
        bytes32 highS = bytes32(SECP256K1_ORDER - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;

        assertEq(ecrecover(digest, v, r, s), sessionKey.addr);
        assertEq(ecrecover(digest, flippedV, r, highS), sessionKey.addr);

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _executeSession(
            owner.addr, sessionKey.addr, address(target), value, data, 0, abi.encodePacked(r, highS, flippedV)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);

        _executeSession(owner.addr, sessionKey.addr, address(target), value, data, 0, abi.encodePacked(r, s, v));

        policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 1);
        assertEq(policy.spent, value);
        assertEq(target.callCount(), 1);
        assertEq(target.received(), value);
    }

    function test_SessionInvalidRecoveryValuesDoNotConsumeState() public {
        Vm.Wallet memory owner = _newOwner("session-invalid-recovery-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-invalid-recovery-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes32 digest = _sessionDigest(owner.addr, sessionKey.addr, address(target), 0, data, 0);
        (, bytes32 r, bytes32 s) = vm.sign(sessionKey.privateKey, digest);
        uint8[4] memory invalidValues = [uint8(0), uint8(1), uint8(29), uint8(255)];

        for (uint256 i; i < invalidValues.length; ++i) {
            vm.expectRevert(VerbExecutor.InvalidSignature.selector);
            _executeSession(
                owner.addr, sessionKey.addr, address(target), 0, data, 0, abi.encodePacked(r, s, invalidValues[i])
            );
        }

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
    }

    function test_SessionMalformedPermittedCalldataRollsBackState() public {
        Vm.Wallet memory owner = _newOwner("session-malformed-calldata-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-malformed-calldata-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory malformedData = abi.encodePacked(SessionTargetHarness.recordValue.selector);
        uint256 value = 0.1 ether;
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), value, malformedData, 0);

        vm.expectRevert();
        _executeSession(owner.addr, sessionKey.addr, address(target), value, malformedData, 0, signature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(target.received(), 0);
    }

    function testFuzz_SessionNonceCannotBeReplayed(uint256 suppliedNonce) public {
        Vm.Wallet memory owner = _newOwner("session-fuzz-replay-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-fuzz-replay-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), 0, data, 0)
        );

        suppliedNonce = bound(suppliedNonce, 0, type(uint64).max);
        vm.assume(suppliedNonce != 1);
        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNonceMismatch.selector, suppliedNonce, 1));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, suppliedNonce, bytes(""));

        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 1);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0);
        assertEq(target.callCount(), 1);
    }

    function testFuzz_SessionCumulativeSpendingNeverExceeds(
        uint256 cumulativeSeed,
        uint256 perTransactionSeed,
        uint256 firstSeed,
        uint256 secondSeed
    ) public {
        Vm.Wallet memory owner = _newOwner("session-fuzz-cumulative-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-fuzz-cumulative-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        uint256 perTransaction = bound(perTransactionSeed, 1, 3 ether);
        uint256 cumulative = bound(cumulativeSeed, perTransaction, 6 ether);
        uint256 first = bound(firstSeed, 0, perTransaction);
        uint256 second = bound(secondSeed, 0, perTransaction);
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            perTransaction,
            cumulative
        );

        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            first,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), first, data, 0)
        );

        bytes memory secondSignature = _sessionSignature(owner.addr, sessionKey, address(target), second, data, 1);
        if (second > cumulative - first) {
            vm.expectRevert(
                abi.encodeWithSelector(VerbExecutor.SessionCumulativeLimitExceeded.selector, second, first, cumulative)
            );
        }
        _executeSession(owner.addr, sessionKey.addr, address(target), second, data, 1, secondSignature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        if (second <= cumulative - first) {
            assertEq(policy.spent, first + second);
            assertEq(policy.nonce, 2);
        } else {
            assertEq(policy.spent, first);
            assertEq(policy.nonce, 1);
            assertLe(policy.spent, cumulative);
        }
    }

    function test_RegisteredSessionExecutesAllowedTargetAndSelector() public {
        Vm.Wallet memory owner = _newOwner("allowed-execution-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("allowed-execution-session");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (7));
        uint256 value = 0.25 ether;
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), value, data, 0);

        _executeSession(owner.addr, sessionKey.addr, address(target), value, data, 0, signature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(target.lastValue(), 7);
        assertEq(target.callCount(), 1);
        assertEq(target.received(), value);
        assertEq(policy.nonce, 1);
        assertEq(policy.spent, value);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function test_UnregisteredSessionKeyCannotExecute() public {
        Vm.Wallet memory owner = _newOwner("unregistered-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("unregistered-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNotRegistered.selector, sessionKey.addr));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 0, bytes(""));
    }

    function test_SessionAuthorizationRejectsWrongAccount() public {
        Vm.Wallet memory owner = _newOwner("wrong-session-account-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("wrong-session-account-key");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.WrongAccount.selector, address(0xBEEF), owner.addr));
        _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (address(0xBEEF), sessionKey.addr, address(target), 0, data, 0, block.chainid, bytes(""))
            )
        );
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
    }

    function test_UnauthorizedSessionSignerCannotExecute() public {
        Vm.Wallet memory owner = _newOwner("unauthorized-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("authorized-session-key");
        Vm.Wallet memory unauthorizedKey = vm.createWallet("unauthorized-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes32 digest = _sessionDigest(owner.addr, sessionKey.addr, address(target), 0, data, 0);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeSession(
            owner.addr, sessionKey.addr, address(target), 0, data, 0, _sign(unauthorizedKey.privateKey, digest)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
    }

    function test_SessionExecutionRejectsWrongTargetAndSelector() public {
        Vm.Wallet memory owner = _newOwner("target-selector-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("target-selector-session");
        SessionTargetHarness target = new SessionTargetHarness();
        SessionTargetHarness otherTarget = new SessionTargetHarness();
        bytes memory allowedData = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.SessionTargetMismatch.selector, address(otherTarget), address(target))
        );
        _executeSession(owner.addr, sessionKey.addr, address(otherTarget), 0, allowedData, 0, bytes(""));

        bytes memory wrongSelectorData = abi.encodeCall(SessionTargetHarness.otherCall, ());
        vm.expectRevert(
            abi.encodeWithSelector(
                VerbExecutor.SessionSelectorMismatch.selector,
                SessionTargetHarness.otherCall.selector,
                SessionTargetHarness.recordValue.selector
            )
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, wrongSelectorData, 0, bytes(""));

        vm.expectRevert(VerbExecutor.InvalidSessionCalldata.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, hex"1234", 0, bytes(""));

        vm.expectRevert(VerbExecutor.InvalidSessionCalldata.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, bytes(""), 0, bytes(""));

        vm.expectRevert(VerbExecutor.InvalidSessionCalldata.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, hex"123456", 0, bytes(""));

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(otherTarget.callCount(), 0);
    }

    function test_ExpiredSessionCannotExecute() public {
        Vm.Wallet memory owner = _newOwner("expired-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("expired-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 validUntil = vm.getBlockTimestamp() + 10;
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            validUntil,
            1 ether,
            2 ether
        );
        vm.warp(validUntil + 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionExpired.selector, validUntil + 1, validUntil));
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0,
            abi.encodeCall(SessionTargetHarness.recordValue, (1)),
            0,
            bytes("")
        );
    }

    function test_SessionCannotExecuteBeforeValidAfter() public {
        Vm.Wallet memory owner = _newOwner("not-yet-valid-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("not-yet-valid-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 validAfter = block.timestamp + 100;
        uint256 validUntil = validAfter + 100;
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            validAfter,
            validUntil,
            1 ether,
            2 ether
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNotYetValid.selector, block.timestamp, validAfter));
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0,
            abi.encodeCall(SessionTargetHarness.recordValue, (1)),
            0,
            bytes("")
        );
    }

    function test_PerTransactionSpendingLimitIsEnforced() public {
        Vm.Wallet memory owner = _newOwner("per-transaction-limit-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("per-transaction-limit-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 maximum = 0.5 ether;
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            maximum,
            2 ether
        );
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.SessionPerTransactionLimitExceeded.selector, 0.6 ether, maximum)
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.6 ether, data, 0, bytes(""));

        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
        assertEq(target.callCount(), 0);
    }

    function test_CumulativeSpendingLimitIsEnforcedAcrossExecutions() public {
        Vm.Wallet memory owner = _newOwner("cumulative-limit-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("cumulative-limit-key");
        SessionTargetHarness target = new SessionTargetHarness();
        uint256 perTransactionLimit = 0.6 ether;
        uint256 cumulativeLimit = 1 ether;
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            perTransactionLimit,
            cumulativeLimit
        );
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        bytes memory firstSignature = _sessionSignature(owner.addr, sessionKey, address(target), 0.6 ether, data, 0);

        _executeSession(owner.addr, sessionKey.addr, address(target), 0.6 ether, data, 0, firstSignature);

        bytes memory secondSignature = _sessionSignature(owner.addr, sessionKey, address(target), 0.5 ether, data, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                VerbExecutor.SessionCumulativeLimitExceeded.selector, 0.5 ether, 0.6 ether, cumulativeLimit
            )
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.5 ether, data, 1, secondSignature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(target.callCount(), 1);
        assertEq(policy.spent, 0.6 ether);
        assertEq(policy.nonce, 1);
    }

    function test_SessionSignatureBindsValueAndCalldata() public {
        Vm.Wallet memory owner = _newOwner("session-payload-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-payload-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        bytes memory signature = _registerAndSign(owner, sessionKey, address(target), data, 0.2 ether);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.3 ether, data, 0, signature);

        bytes memory modifiedData = abi.encodeCall(SessionTargetHarness.recordValue, (2));
        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.2 ether, modifiedData, 0, signature);

        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
        assertEq(target.callCount(), 0);
    }

    function test_SessionExecutionChecksChainId() public {
        Vm.Wallet memory owner = _newOwner("session-chain-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-chain-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), 0, data, 0);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ChainIdMismatch.selector, block.chainid + 1, block.chainid));
        _call(
            owner.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (owner.addr, sessionKey.addr, address(target), 0, data, 0, block.chainid + 1, signature)
            )
        );
    }

    function test_SessionNonceIsIndependentForEachSessionKey() public {
        Vm.Wallet memory owner = _newOwner("independent-session-nonce-owner");
        Vm.Wallet memory firstSession = vm.createWallet("independent-session-first");
        Vm.Wallet memory secondSession = vm.createWallet("independent-session-second");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, firstSession, address(target), SessionTargetHarness.recordValue.selector);
        _registerStandard(owner, secondSession, address(target), SessionTargetHarness.recordValue.selector);

        _executeSession(
            owner.addr,
            firstSession.addr,
            address(target),
            0,
            data,
            0,
            _sessionSignature(owner.addr, firstSession, address(target), 0, data, 0)
        );
        _executeSession(
            owner.addr,
            secondSession.addr,
            address(target),
            0,
            data,
            0,
            _sessionSignature(owner.addr, secondSession, address(target), 0, data, 0)
        );

        assertEq(_readPolicy(owner.addr, firstSession.addr).nonce, 1);
        assertEq(_readPolicy(owner.addr, secondSession.addr).nonce, 1);
        assertEq(_readOwnerNonce(owner.addr), 2);
    }

    function test_SessionExecutionRejectsIncorrectNonce() public {
        Vm.Wallet memory owner = _newOwner("incorrect-session-nonce-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("incorrect-session-nonce-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), 0, data, 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNonceMismatch.selector, 1, 0));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 1, signature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
    }

    function test_FailedSessionTargetRollsBackNonceAndSpending() public {
        Vm.Wallet memory owner = _newOwner("failed-session-target-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("failed-session-target-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordThenRevert, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordThenRevert.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), 0.2 ether, data, 0);

        vm.expectRevert(SessionTargetHarness.TargetFailure.selector);
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.2 ether, data, 0, signature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(target.received(), 0);
    }

    function test_ReplayedSessionAuthorizationFails() public {
        Vm.Wallet memory owner = _newOwner("replayed-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("replayed-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target), SessionTargetHarness.recordValue.selector);
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), 0.1 ether, data, 0);

        _executeSession(owner.addr, sessionKey.addr, address(target), 0.1 ether, data, 0, signature);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNonceMismatch.selector, 0, 1));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.1 ether, data, 0, signature);

        assertEq(target.callCount(), 1);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0.1 ether);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 1);
    }

    function test_SessionKeyCannotInvokeOwnerManagementFunctions() public {
        Vm.Wallet memory owner = _newOwner("session-management-owner");
        Vm.Wallet memory registerSession = vm.createWallet("session-register-attempt");
        Vm.Wallet memory revokeSession = vm.createWallet("session-revoke-attempt");
        Vm.Wallet memory updateSession = vm.createWallet("session-update-attempt");
        SessionTargetHarness target = new SessionTargetHarness();
        _register(
            owner,
            registerSession.addr,
            owner.addr,
            VerbExecutor.registerSessionKey.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );
        _register(
            owner,
            updateSession.addr,
            owner.addr,
            VerbExecutor.updateSessionSpendingLimits.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );
        _register(
            owner,
            revokeSession.addr,
            owner.addr,
            VerbExecutor.revokeSessionKey.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );

        bytes memory registerData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                address(target),
                address(target),
                SessionTargetHarness.recordValue.selector,
                0,
                type(uint256).max,
                1 ether,
                2 ether
            )
        );
        bytes memory registerSignature = _sessionSignature(owner.addr, registerSession, owner.addr, 0, registerData, 0);
        vm.expectRevert(VerbExecutor.SessionManagementCallNotAllowed.selector);
        _executeSession(owner.addr, registerSession.addr, owner.addr, 0, registerData, 0, registerSignature);

        bytes memory revokeData = abi.encodeCall(VerbExecutor.revokeSessionKey, (registerSession.addr));
        bytes memory revokeSignature = _sessionSignature(owner.addr, revokeSession, owner.addr, 0, revokeData, 0);
        vm.expectRevert(VerbExecutor.SessionManagementCallNotAllowed.selector);
        _executeSession(owner.addr, revokeSession.addr, owner.addr, 0, revokeData, 0, revokeSignature);

        bytes memory updateData = _spendingLimitUpdateCallData(registerSession.addr, 0.5 ether, 1 ether);
        bytes memory updateSignature = _sessionSignature(owner.addr, updateSession, owner.addr, 0, updateData, 0);
        vm.expectRevert(VerbExecutor.SessionManagementCallNotAllowed.selector);
        _executeSession(owner.addr, updateSession.addr, owner.addr, 0, updateData, 0, updateSignature);

        assertFalse(_readPolicy(owner.addr, address(target)).exists);
        assertFalse(_readPolicy(owner.addr, registerSession.addr).revoked);
        assertEq(_readPolicy(owner.addr, registerSession.addr).nonce, 0);
        assertEq(_readPolicy(owner.addr, revokeSession.addr).nonce, 0);
        assertEq(_readPolicy(owner.addr, updateSession.addr).nonce, 0);
    }

    function test_SessionCannotInvokeOwnerExecutionWithoutOwnerSignature() public {
        Vm.Wallet memory owner = _newOwner("session-owner-execution-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("session-owner-execution-key");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, owner.addr, VerbExecutor.executeAuthorized.selector);

        bytes memory targetData = abi.encodeCall(SessionTargetHarness.recordValue, (42));
        bytes memory ownerExecution = abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (owner.addr, address(target), 0, targetData, 1, 0, type(uint256).max, block.chainid, bytes(""))
        );
        bytes memory sessionSignature = _sessionSignature(owner.addr, sessionKey, owner.addr, 0, ownerExecution, 0);

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _executeSession(owner.addr, sessionKey.addr, owner.addr, 0, ownerExecution, 0, sessionSignature);

        assertEq(_readOwnerNonce(owner.addr), 1);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0);
        assertEq(target.callCount(), 0);
    }

    function _registerStandard(Vm.Wallet memory owner, Vm.Wallet memory sessionKey, address target, bytes4 selector)
        private
    {
        _register(owner, sessionKey.addr, target, selector, 0, type(uint256).max, 1 ether, 3 ether);
    }

    function _registerAndSign(
        Vm.Wallet memory owner,
        Vm.Wallet memory sessionKey,
        address target,
        bytes memory data,
        uint256 value
    ) private returns (bytes memory signature) {
        _registerStandard(owner, sessionKey, target, SessionTargetHarness.recordValue.selector);
        signature = _sessionSignature(owner.addr, sessionKey, target, value, data, 0);
    }
}

contract SessionSpendingLimitUpdateTest is SessionKeyTestBase {
    bytes32 private constant SESSION_STORAGE_SLOT = keccak256("verb.storage.VerbExecutor.session.v1");

    function test_OwnerUpdatesLimitsPreservingSpentAndIncrementingSessionNonceOnce() public {
        Vm.Wallet memory owner = _newOwner("limit-update-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("limit-update-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target));

        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0.3 ether,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), 0.3 ether, data, 0)
        );

        VerbExecutor.SessionPolicy memory beforeUpdate = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(beforeUpdate.spent, 0.3 ether);
        assertEq(beforeUpdate.nonce, 1);
        _updateSpendingLimits(owner, sessionKey.addr, 0.7 ether, 1.5 ether);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.maxValuePerTransaction, 0.7 ether);
        assertEq(policy.maxCumulativeValue, 1.5 ether);
        assertEq(policy.spent, 0.3 ether);
        assertEq(policy.nonce, 2);
        assertEq(_readOwnerNonce(owner.addr), 2);
    }

    function test_PreviouslySignedUnusedAuthorizationFailsAfterLimitUpdate() public {
        Vm.Wallet memory owner = _newOwner("limit-invalidate-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("limit-invalidate-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target));
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (2));
        bytes memory oldSignature = _sessionSignature(owner.addr, sessionKey, address(target), 0.2 ether, data, 0);

        _updateSpendingLimits(owner, sessionKey.addr, 0.5 ether, 1.5 ether);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionNonceMismatch.selector, 0, 1));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.2 ether, data, 0, oldSignature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 1);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(_readOwnerNonce(owner.addr), 2);
    }

    function test_UpdatedLimitsAreEnforcedForSubsequentSessionExecutions() public {
        Vm.Wallet memory owner = _newOwner("limit-enforcement-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("limit-enforcement-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            0.6 ether,
            1.5 ether
        );
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (3));
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0.3 ether,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), 0.3 ether, data, 0)
        );
        _updateSpendingLimits(owner, sessionKey.addr, 0.2 ether, 0.5 ether);

        bytes memory overPerTransactionSignature =
            _sessionSignature(owner.addr, sessionKey, address(target), 0.21 ether, data, 2);
        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.SessionPerTransactionLimitExceeded.selector, 0.21 ether, 0.2 ether)
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.21 ether, data, 2, overPerTransactionSignature);

        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0.2 ether,
            data,
            2,
            _sessionSignature(owner.addr, sessionKey, address(target), 0.2 ether, data, 2)
        );
        bytes memory overCumulativeSignature =
            _sessionSignature(owner.addr, sessionKey, address(target), 0.01 ether, data, 3);
        vm.expectRevert(
            abi.encodeWithSelector(
                VerbExecutor.SessionCumulativeLimitExceeded.selector, 0.01 ether, 0.5 ether, 0.5 ether
            )
        );
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.01 ether, data, 3, overCumulativeSignature);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, 3);
        assertEq(policy.spent, 0.5 ether);
        assertEq(target.callCount(), 2);
    }

    function test_InvalidSpendingLimitUpdatesAreRejected() public {
        Vm.Wallet memory owner = _newOwner("invalid-limit-update-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("invalid-limit-update-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target));

        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(sessionKey.addr, 0, 1 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSpendingLimits.selector, 0, 1 ether)
        );
        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(sessionKey.addr, 0.5 ether, 0),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSpendingLimits.selector, 0.5 ether, 0)
        );
        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(sessionKey.addr, 1.1 ether, 1 ether),
            abi.encodeWithSelector(VerbExecutor.InvalidSessionSpendingLimits.selector, 1.1 ether, 1 ether)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.maxValuePerTransaction, 1 ether);
        assertEq(policy.maxCumulativeValue, 3 ether);
        assertEq(policy.nonce, 0);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function test_CumulativeLimitCannotBeLoweredBelowSpent() public {
        Vm.Wallet memory owner = _newOwner("spent-limit-update-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("spent-limit-update-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target));
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (4));
        _executeSession(
            owner.addr,
            sessionKey.addr,
            address(target),
            0.4 ether,
            data,
            0,
            _sessionSignature(owner.addr, sessionKey, address(target), 0.4 ether, data, 0)
        );

        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(sessionKey.addr, 0.2 ether, 0.3 ether),
            abi.encodeWithSelector(VerbExecutor.SessionCumulativeLimitBelowSpent.selector, 0.3 ether, 0.4 ether)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.maxValuePerTransaction, 1 ether);
        assertEq(policy.maxCumulativeValue, 3 ether);
        assertEq(policy.spent, 0.4 ether);
        assertEq(policy.nonce, 1);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function test_MissingAndRevokedSessionsCannotHaveLimitsUpdated() public {
        Vm.Wallet memory owner = _newOwner("missing-limit-update-owner");
        Vm.Wallet memory missingSession = vm.createWallet("missing-limit-update-session");
        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(missingSession.addr, 0.5 ether, 1 ether),
            abi.encodeWithSelector(VerbExecutor.SessionNotRegistered.selector, missingSession.addr)
        );
        assertEq(_readOwnerNonce(owner.addr), 0);

        Vm.Wallet memory revokedSession = vm.createWallet("revoked-limit-update-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, revokedSession, address(target));
        _revoke(owner, revokedSession.addr);
        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(revokedSession.addr, 0.5 ether, 1 ether),
            abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, revokedSession.addr)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, revokedSession.addr);
        assertTrue(policy.revoked);
        assertEq(policy.nonce, 0);
        assertEq(policy.maxValuePerTransaction, 1 ether);
        assertEq(policy.maxCumulativeValue, 3 ether);
        assertEq(_readOwnerNonce(owner.addr), 2);
    }

    function test_DirectUnauthorizedLimitUpdateFails() public {
        Vm.Wallet memory owner = _newOwner("unauthorized-limit-update-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("unauthorized-limit-update-session");
        bytes memory updateData = _spendingLimitUpdateCallData(sessionKey.addr, 0.5 ether, 1 ether);

        vm.expectRevert(VerbExecutor.UnauthorizedManagementCaller.selector);
        _call(owner.addr, updateData);

        assertEq(_readOwnerNonce(owner.addr), 0);
        assertFalse(_readPolicy(owner.addr, sessionKey.addr).exists);
    }

    function test_LimitUpdateRejectsExhaustedSessionNonce() public {
        Vm.Wallet memory owner = _newOwner("exhausted-limit-update-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("exhausted-limit-update-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _registerStandard(owner, sessionKey, address(target));

        bytes32 policySlot = keccak256(abi.encode(sessionKey.addr, SESSION_STORAGE_SLOT));
        // SessionPolicy.nonce is the eighth word in the mapping value.
        vm.store(owner.addr, bytes32(uint256(policySlot) + 7), bytes32(type(uint256).max));
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, type(uint256).max);

        _expectOwnerSelfCallFailure(
            owner,
            _spendingLimitUpdateCallData(sessionKey.addr, 0.5 ether, 1 ether),
            abi.encodeWithSelector(VerbExecutor.SessionNonceExhausted.selector)
        );

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertEq(policy.nonce, type(uint256).max);
        assertEq(policy.maxValuePerTransaction, 1 ether);
        assertEq(policy.maxCumulativeValue, 3 ether);
        assertEq(_readOwnerNonce(owner.addr), 1);
    }

    function _registerStandard(Vm.Wallet memory owner, Vm.Wallet memory sessionKey, address target) private {
        _register(
            owner,
            sessionKey.addr,
            target,
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            3 ether
        );
    }
}

contract SessionKeyRevocationTest is SessionKeyTestBase {
    function test_OwnerAuthorizedRevocationSucceedsAndPreservesOwnerNonce() public {
        Vm.Wallet memory owner = _newOwner("revocation-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("revocation-session");
        SessionTargetHarness target = new SessionTargetHarness();
        _register(
            owner,
            sessionKey.addr,
            address(target),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );

        assertEq(_readOwnerNonce(owner.addr), 1);
        _revoke(owner, sessionKey.addr);

        VerbExecutor.SessionPolicy memory policy = _readPolicy(owner.addr, sessionKey.addr);
        assertTrue(policy.revoked);
        assertEq(policy.nonce, 0);
        assertEq(_readOwnerNonce(owner.addr), 2);
    }

    function test_RevokedSessionCannotExecute() public {
        Vm.Wallet memory owner = _newOwner("revoked-session-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("revoked-session-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target));
        _revoke(owner, sessionKey.addr);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, sessionKey.addr));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0, data, 0, bytes(""));
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
    }

    function test_PreviouslySignedUnusedAuthorizationFailsAfterRevocation() public {
        Vm.Wallet memory owner = _newOwner("revoked-signed-auth-owner");
        Vm.Wallet memory sessionKey = vm.createWallet("revoked-signed-auth-key");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, sessionKey, address(target));
        bytes memory signature = _sessionSignature(owner.addr, sessionKey, address(target), 0.2 ether, data, 0);

        _revoke(owner, sessionKey.addr);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, sessionKey.addr));
        _executeSession(owner.addr, sessionKey.addr, address(target), 0.2 ether, data, 0, signature);

        assertEq(_readPolicy(owner.addr, sessionKey.addr).spent, 0);
        assertEq(_readPolicy(owner.addr, sessionKey.addr).nonce, 0);
        assertEq(target.callCount(), 0);
    }

    function test_RevokingOneSessionDoesNotAffectAnother() public {
        Vm.Wallet memory owner = _newOwner("independent-revocation-owner");
        Vm.Wallet memory revokedKey = vm.createWallet("revoked-independent-session");
        Vm.Wallet memory activeKey = vm.createWallet("active-independent-session");
        SessionTargetHarness target = new SessionTargetHarness();
        bytes memory data = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        _registerStandard(owner, revokedKey, address(target));
        _registerStandard(owner, activeKey, address(target));

        _revoke(owner, revokedKey.addr);
        bytes memory activeSignature = _sessionSignature(owner.addr, activeKey, address(target), 0.1 ether, data, 0);
        _executeSession(owner.addr, activeKey.addr, address(target), 0.1 ether, data, 0, activeSignature);

        assertTrue(_readPolicy(owner.addr, revokedKey.addr).revoked);
        assertFalse(_readPolicy(owner.addr, activeKey.addr).revoked);
        assertEq(_readPolicy(owner.addr, activeKey.addr).nonce, 1);
        assertEq(_readPolicy(owner.addr, activeKey.addr).spent, 0.1 ether);
        assertEq(target.callCount(), 1);
        assertEq(_readOwnerNonce(owner.addr), 3);
    }

    function _registerStandard(Vm.Wallet memory owner, Vm.Wallet memory sessionKey, address target) private {
        _register(
            owner,
            sessionKey.addr,
            target,
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            3 ether
        );
    }
}

contract SessionKeyStorageIsolationTest is SessionKeyTestBase {
    function test_SessionPoliciesAreAccountAndImplementationStorageIsolated() public {
        Vm.Wallet memory firstOwner = _newOwner("first-session-account");
        Vm.Wallet memory secondOwner = _newOwner("second-session-account");
        Vm.Wallet memory sharedSessionKey = vm.createWallet("shared-session-key");
        SessionTargetHarness firstTarget = new SessionTargetHarness();
        SessionTargetHarness secondTarget = new SessionTargetHarness();

        _register(
            firstOwner,
            sharedSessionKey.addr,
            address(firstTarget),
            SessionTargetHarness.recordValue.selector,
            0,
            type(uint256).max,
            1 ether,
            2 ether
        );
        _register(
            secondOwner,
            sharedSessionKey.addr,
            address(secondTarget),
            SessionTargetHarness.otherCall.selector,
            0,
            type(uint256).max,
            0.5 ether,
            1 ether
        );

        VerbExecutor.SessionPolicy memory firstPolicy = _readPolicy(firstOwner.addr, sharedSessionKey.addr);
        VerbExecutor.SessionPolicy memory secondPolicy = _readPolicy(secondOwner.addr, sharedSessionKey.addr);
        assertEq(firstPolicy.target, address(firstTarget));
        assertEq(bytes32(firstPolicy.selector), bytes32(SessionTargetHarness.recordValue.selector));
        assertEq(firstPolicy.maxCumulativeValue, 2 ether);
        assertEq(secondPolicy.target, address(secondTarget));
        assertEq(bytes32(secondPolicy.selector), bytes32(SessionTargetHarness.otherCall.selector));
        assertEq(secondPolicy.maxCumulativeValue, 1 ether);
        assertEq(firstPolicy.nonce, 0);
        assertEq(secondPolicy.nonce, 0);
        assertFalse(executor.sessionPolicy(sharedSessionKey.addr).exists);

        bytes memory firstData = abi.encodeCall(SessionTargetHarness.recordValue, (1));
        bytes memory secondData = abi.encodeCall(SessionTargetHarness.otherCall, ());
        _executeSession(
            firstOwner.addr,
            sharedSessionKey.addr,
            address(firstTarget),
            0.1 ether,
            firstData,
            0,
            _sessionSignature(firstOwner.addr, sharedSessionKey, address(firstTarget), 0.1 ether, firstData, 0)
        );
        _executeSession(
            secondOwner.addr,
            sharedSessionKey.addr,
            address(secondTarget),
            0.2 ether,
            secondData,
            0,
            _sessionSignature(secondOwner.addr, sharedSessionKey, address(secondTarget), 0.2 ether, secondData, 0)
        );

        assertEq(_readPolicy(firstOwner.addr, sharedSessionKey.addr).nonce, 1);
        assertEq(_readPolicy(firstOwner.addr, sharedSessionKey.addr).spent, 0.1 ether);
        assertEq(_readPolicy(secondOwner.addr, sharedSessionKey.addr).nonce, 1);
        assertEq(_readPolicy(secondOwner.addr, sharedSessionKey.addr).spent, 0.2 ether);
        assertEq(firstTarget.callCount(), 1);
        assertEq(secondTarget.callCount(), 1);
        assertFalse(executor.sessionPolicy(sharedSessionKey.addr).exists);
    }
}
