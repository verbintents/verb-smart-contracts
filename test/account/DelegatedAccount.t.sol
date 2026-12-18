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

contract StorageProbeExecutor {
    bytes32 private constant TEST_STORAGE_SLOT = keccak256("verb.test.StorageProbeExecutor.storage");

    error ValueReverted(uint256 value);

    function setValue(uint256 value) external {
        bytes32 slot = TEST_STORAGE_SLOT;
        assembly {
            sstore(slot, value)
        }
    }

    function readStoredValue() external view returns (uint256 value) {
        bytes32 slot = TEST_STORAGE_SLOT;
        assembly {
            value := sload(slot)
        }
    }

    function executionContext() external view returns (address account, address caller, uint256 balance) {
        return (address(this), msg.sender, address(this).balance);
    }

    function setValueThenRevert(uint256 value) external {
        bytes32 slot = TEST_STORAGE_SLOT;
        assembly {
            sstore(slot, value)
        }
        revert ValueReverted(value);
    }
}

contract TargetHarness {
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

    function recordThenRevert(uint256 value) external {
        lastValue = value;
        callCount++;
        revert TargetFailure();
    }

    function returnValue(uint256 value) external pure returns (uint256) {
        return value;
    }
}

contract DelegatedAccountTest is Test {
    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    VerbExecutor private executor;
    DelegatedAdapter private adapter;
    StorageProbeExecutor private probe;
    DelegatedAdapter private probeAdapter;
    AuthorityHarness private authorityHarness;

    function setUp() public {
        executor = new VerbExecutor();
        adapter = new DelegatedAdapter(address(executor));

        probe = new StorageProbeExecutor();
        probeAdapter = new DelegatedAdapter(address(probe));

        authorityHarness = new AuthorityHarness(address(probeAdapter));
    }

    function test_SessionManagement_DirectUnauthorizedRegistrationReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-management-authority");

        vm.expectRevert(VerbExecutor.UnauthorizedManagementCaller.selector);
        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.registerSessionKey,
                (
                    address(0xBEEF),
                    address(0xCAFE),
                    TargetHarness.recordValue.selector,
                    block.timestamp,
                    block.timestamp + 1 days,
                    1 ether,
                    5 ether
                )
            )
        );
    }

    function test_SessionManagement_OwnerAuthorizationRegistersSessionKey() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-owner-authority");
        address sessionKey = address(0xBEEF);
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 5 ether;

        bytes memory data = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                sessionKey,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 nonce = _readNonce(authority.addr);
        uint256 chainId = block.chainid;

        bytes memory digestResult = _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.authorizationDigest,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    keccak256(data),
                    nonce,
                    validAfter,
                    validUntil,
                    chainId
                )
            )
        );
        bytes32 digest = abi.decode(digestResult, (bytes32));
        bytes memory signature = _sign(authority.privateKey, digest);

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    data,
                    nonce,
                    validAfter,
                    validUntil,
                    chainId,
                    signature
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (sessionKey))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(policy.sessionKey, sessionKey);
        assertEq(policy.target, address(target));
        assertEq(policy.selector, TargetHarness.recordValue.selector);
        assertEq(policy.validAfter, validAfter);
        assertEq(policy.validUntil, validUntil);
        assertEq(policy.maxValuePerTransaction, maxPerTx);
        assertEq(policy.maxCumulativeValue, maxCumulative);
        assertEq(policy.spent, 0);
        assertEq(policy.nonce, 0);
    }

    function test_SessionManagement_CannotReduceCumulativeLimitBelowSpent() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-limit-update-owner");
        Vm.Wallet memory session = vm.createWallet("session-limit-update-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 registrationDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, registrationDigest)
                )
            )
        );

        uint256 spentValue = 1 ether;
        bytes memory sessionCallData = abi.encodeCall(TargetHarness.recordValue, (1001));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        spentValue,
                        keccak256(sessionCallData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    spentValue,
                    sessionCallData,
                    sessionNonce,
                    block.chainid,
                    _sign(session.privateKey, sessionDigest)
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );
        assertEq(policy.spent, spentValue);
        assertEq(policy.nonce, 1);

        uint256 reducedMaxPerTx = 0.5 ether;
        uint256 reducedMaxCumulative = 0.9 ether;
        bytes memory updateData = abi.encodeCall(
            VerbExecutor.updateSessionSpendingLimits,
            (session.addr, reducedMaxPerTx, reducedMaxCumulative)
        );
        ownerNonce = _readNonce(authority.addr);
        bytes32 updateDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(updateData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );
        bytes memory updateExecution = abi.encodeCall(
            VerbExecutor.executeAuthorized,
            (
                authority.addr,
                authority.addr,
                0,
                updateData,
                ownerNonce,
                validAfter,
                validUntil,
                block.chainid,
                _sign(authority.privateKey, updateDigest)
            )
        );

        bytes memory expectedRevert = abi.encodeWithSelector(
            VerbExecutor.SessionCumulativeLimitBelowSpent.selector, reducedMaxCumulative, spentValue
        );
        vm.expectRevert(expectedRevert);
        _callAccount(authority.addr, updateExecution);

        policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );
        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(policy.maxValuePerTransaction, maxPerTx);
        assertEq(policy.maxCumulativeValue, maxCumulative);
        assertEq(policy.spent, spentValue);
        assertEq(policy.nonce, 1);
        assertEq(_readNonce(authority.addr), ownerNonce);

        vm.expectRevert(expectedRevert);
        _callAccount(authority.addr, updateExecution);

        policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );
        assertEq(policy.maxValuePerTransaction, maxPerTx);
        assertEq(policy.maxCumulativeValue, maxCumulative);
        assertEq(policy.spent, spentValue);
        assertEq(policy.nonce, 1);
        assertEq(_readNonce(authority.addr), ownerNonce);
    }

    function test_SessionExecution_ValidSessionSignatureUpdatesNonceAndSpent() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-execution-owner");
        Vm.Wallet memory session = vm.createWallet("valid-session-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;

        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        uint256 value = 0.1 ether;
        bytes memory callData = abi.encodeCall(TargetHarness.recordValue, (123));
        uint256 sessionNonce = 0;

        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        value,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    value,
                    callData,
                    sessionNonce,
                    block.chainid,
                    _sign(session.privateKey, sessionDigest)
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertEq(policy.nonce, 1);
        assertEq(policy.spent, value);
        assertEq(target.lastValue(), 123);
        assertEq(target.callCount(), 1);
        assertEq(target.received(), value);
    }

    function test_SessionExecution_TargetRevertRollsBackNonceAndSpent() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-target-revert-owner");
        Vm.Wallet memory session = vm.createWallet("session-target-revert-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordThenRevert.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        uint256 value = 0;
        bytes memory callData = abi.encodeCall(TargetHarness.recordThenRevert, (99));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        value,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        vm.expectRevert(TargetHarness.TargetFailure.selector);
        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    value,
                    callData,
                    sessionNonce,
                    block.chainid,
                    _sign(session.privateKey, sessionDigest)
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.lastValue(), 0);
        assertEq(target.callCount(), 0);
        assertEq(target.received(), 0);
    }

    function test_SessionExecution_ReplayedSessionNonceIsRejected() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-replay-owner");
        Vm.Wallet memory session = vm.createWallet("session-replay-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        uint256 value = 0.1 ether;
        bytes memory callData = abi.encodeCall(TargetHarness.recordValue, (789));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        value,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );
        bytes memory executionCall = abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (
                authority.addr,
                session.addr,
                address(target),
                value,
                callData,
                sessionNonce,
                block.chainid,
                _sign(session.privateKey, sessionDigest)
            )
        );

        _callAccount(authority.addr, executionCall);

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.SessionNonceMismatch.selector, sessionNonce, sessionNonce + 1)
        );
        _callAccount(authority.addr, executionCall);

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertEq(policy.nonce, 1);
        assertEq(policy.spent, value);
        assertEq(target.callCount(), 1);
        assertEq(target.received(), value);
        assertEq(target.lastValue(), 789);
    }

    function test_SessionExecution_RevokedSessionKeyCannotExecute() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-revocation-owner");
        Vm.Wallet memory session = vm.createWallet("session-revocation-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 registrationDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, registrationDigest)
                )
            )
        );

        uint256 value = 0.1 ether;
        bytes memory callData = abi.encodeCall(TargetHarness.recordValue, (321));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        value,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );
        bytes memory sessionExecution = abi.encodeCall(
            VerbExecutor.executeSessionAuthorized,
            (
                authority.addr,
                session.addr,
                address(target),
                value,
                callData,
                sessionNonce,
                block.chainid,
                _sign(session.privateKey, sessionDigest)
            )
        );

        bytes memory revocationData = abi.encodeCall(VerbExecutor.revokeSessionKey, (session.addr));
        ownerNonce = _readNonce(authority.addr);
        bytes32 revocationDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(revocationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    revocationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, revocationDigest)
                )
            )
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.SessionRevoked.selector, session.addr));
        _callAccount(authority.addr, sessionExecution);

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertTrue(policy.exists);
        assertTrue(policy.revoked);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(target.received(), 0);
    }

    function test_SessionExecution_CumulativeLimitExceededDoesNotUpdateState() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-cumulative-owner");
        Vm.Wallet memory session = vm.createWallet("session-cumulative-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 1.5 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        uint256 firstValue = 1 ether;
        bytes memory firstCallData = abi.encodeCall(TargetHarness.recordValue, (123));
        uint256 firstNonce = 0;
        bytes32 firstDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        firstValue,
                        keccak256(firstCallData),
                        firstNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    firstValue,
                    firstCallData,
                    firstNonce,
                    block.chainid,
                    _sign(session.privateKey, firstDigest)
                )
            )
        );

        uint256 secondValue = 0.6 ether;
        bytes memory secondCallData = abi.encodeCall(TargetHarness.recordValue, (456));
        uint256 secondNonce = 1;
        bytes32 secondDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        secondValue,
                        keccak256(secondCallData),
                        secondNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                VerbExecutor.SessionCumulativeLimitExceeded.selector, secondValue, firstValue, maxCumulative
            )
        );
        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    secondValue,
                    secondCallData,
                    secondNonce,
                    block.chainid,
                    _sign(session.privateKey, secondDigest)
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertEq(policy.nonce, 1);
        assertEq(policy.spent, firstValue);
        assertEq(target.callCount(), 1);
        assertEq(target.received(), firstValue);
        assertEq(target.lastValue(), 123);
    }

    function test_SessionExecution_PerTransactionLimitExceededDoesNotUpdateState() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-limit-owner");
        Vm.Wallet memory session = vm.createWallet("session-limit-key");
        TargetHarness target = new TargetHarness();

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                address(target),
                TargetHarness.recordValue.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        uint256 value = 1.1 ether;
        bytes memory callData = abi.encodeCall(TargetHarness.recordValue, (456));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        address(target),
                        value,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        vm.expectRevert(
            abi.encodeWithSelector(VerbExecutor.SessionPerTransactionLimitExceeded.selector, value, maxPerTx)
        );
        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    address(target),
                    value,
                    callData,
                    sessionNonce,
                    block.chainid,
                    _sign(session.privateKey, sessionDigest)
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
        assertEq(target.callCount(), 0);
        assertEq(target.received(), 0);
        assertEq(address(target).balance, 0);
    }

    function test_SessionExecution_SessionKeyCannotManageItsOwnPolicy() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("session-self-management-owner");
        Vm.Wallet memory session = vm.createWallet("session-self-management-key");

        uint256 validAfter = block.timestamp;
        uint256 validUntil = block.timestamp + 1 days;
        uint256 maxPerTx = 1 ether;
        uint256 maxCumulative = 2 ether;
        bytes memory registrationData = abi.encodeCall(
            VerbExecutor.registerSessionKey,
            (
                session.addr,
                authority.addr,
                VerbExecutor.revokeSessionKey.selector,
                validAfter,
                validUntil,
                maxPerTx,
                maxCumulative
            )
        );

        uint256 ownerNonce = _readNonce(authority.addr);
        bytes32 ownerDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.authorizationDigest,
                    (
                        authority.addr,
                        authority.addr,
                        0,
                        keccak256(registrationData),
                        ownerNonce,
                        validAfter,
                        validUntil,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );

        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeAuthorized,
                (
                    authority.addr,
                    authority.addr,
                    0,
                    registrationData,
                    ownerNonce,
                    validAfter,
                    validUntil,
                    block.chainid,
                    _sign(authority.privateKey, ownerDigest)
                )
            )
        );

        bytes memory callData = abi.encodeCall(VerbExecutor.revokeSessionKey, (session.addr));
        uint256 sessionNonce = 0;
        bytes32 sessionDigest = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(
                    VerbExecutor.sessionAuthorizationDigest,
                    (
                        authority.addr,
                        session.addr,
                        authority.addr,
                        0,
                        keccak256(callData),
                        sessionNonce,
                        block.chainid
                    )
                )
            ),
            (bytes32)
        );
        bytes memory sessionSignature = _sign(session.privateKey, sessionDigest);

        vm.expectRevert(VerbExecutor.SessionManagementCallNotAllowed.selector);
        _callAccount(
            authority.addr,
            abi.encodeCall(
                VerbExecutor.executeSessionAuthorized,
                (
                    authority.addr,
                    session.addr,
                    authority.addr,
                    0,
                    callData,
                    sessionNonce,
                    block.chainid,
                    sessionSignature
                )
            )
        );

        VerbExecutor.SessionPolicy memory policy = abi.decode(
            _callAccount(
                authority.addr,
                abi.encodeCall(VerbExecutor.sessionPolicy, (session.addr))
            ),
            (VerbExecutor.SessionPolicy)
        );

        assertTrue(policy.exists);
        assertFalse(policy.revoked);
        assertEq(policy.maxValuePerTransaction, maxPerTx);
        assertEq(policy.maxCumulativeValue, maxCumulative);
        assertEq(policy.nonce, 0);
        assertEq(policy.spent, 0);
    }

    function test_ArchitecturalDelegatecall_WritesAndReadsAuthorityStorage() public {
        _callAuthority(abi.encodeCall(StorageProbeExecutor.setValue, (123)));

        assertEq(_readAuthorityValue(), 123);
        assertEq(probe.readStoredValue(), 0);
    }

    function test_ArchitecturalDelegatecall_PreservesExecutionContext() public {
        address caller = address(0x1234);
        vm.deal(address(authorityHarness), 3 ether);
        vm.prank(caller);

        bytes memory result = _callAuthority(abi.encodeCall(StorageProbeExecutor.executionContext, ()));
        (address account, address actualCaller, uint256 balance) = abi.decode(result, (address, address, uint256));

        assertEq(account, address(authorityHarness));
        assertEq(actualCaller, caller);
        assertEq(balance, 3 ether);
    }

    function test_ArchitecturalDelegatecall_BubblesRevertData() public {
        vm.expectRevert(abi.encodeWithSelector(StorageProbeExecutor.ValueReverted.selector, 77));
        _callAuthority(abi.encodeCall(StorageProbeExecutor.setValueThenRevert, (77)));
    }

    function test_ArchitecturalDelegatecall_RevertRollsBackStorage() public {
        _callAuthority(abi.encodeCall(StorageProbeExecutor.setValue, (11)));

        vm.expectRevert(abi.encodeWithSelector(StorageProbeExecutor.ValueReverted.selector, 77));
        _callAuthority(abi.encodeCall(StorageProbeExecutor.setValueThenRevert, (77)));

        assertEq(_readAuthorityValue(), 11);
    }

    function test_DirectExecutorExecutionUsesExecutorStorage() public {
        probe.setValue(7);
        assertEq(probe.readStoredValue(), 7);
        assertEq(_readAuthorityValue(), 0);
    }

    function test_EIP7702Delegation_UsesAuthorityContext() public {
        Vm.Wallet memory authorityWallet = vm.createWallet("eip7702-authority");
        vm.deal(authorityWallet.addr, 2 ether);

        vm.signAndAttachDelegation(address(probeAdapter), authorityWallet.privateKey);

        (bool success,) = authorityWallet.addr.call(abi.encodeCall(StorageProbeExecutor.setValue, (55)));
        assertTrue(success);
        assertEq(authorityWallet.addr.code, abi.encodePacked(hex"ef0100", address(probeAdapter)));

        (bool readSuccess, bytes memory readResult) =
            authorityWallet.addr.call(abi.encodeCall(StorageProbeExecutor.readStoredValue, ()));
        assertTrue(readSuccess);
        assertEq(abi.decode(readResult, (uint256)), 55);

        (bool contextSuccess, bytes memory contextResult) =
            authorityWallet.addr.call(abi.encodeCall(StorageProbeExecutor.executionContext, ()));
        assertTrue(contextSuccess);

        (address account, address caller, uint256 balance) = abi.decode(contextResult, (address, address, uint256));
        assertEq(account, authorityWallet.addr);
        assertEq(caller, address(this));
        assertEq(balance, 2 ether);
    }

    function test_EIP7702Delegation_StorageIsolatedAcrossAuthorities() public {
        Vm.Wallet memory firstAuthority = vm.createWallet("first-eip7702-storage-authority");
        Vm.Wallet memory secondAuthority = vm.createWallet("second-eip7702-storage-authority");

        vm.signAndAttachDelegation(address(probeAdapter), firstAuthority.privateKey);
        (bool firstWriteSuccess,) = firstAuthority.addr.call(abi.encodeCall(StorageProbeExecutor.setValue, (111)));
        assertTrue(firstWriteSuccess);

        vm.signAndAttachDelegation(address(probeAdapter), secondAuthority.privateKey);
        (bool secondWriteSuccess,) = secondAuthority.addr.call(abi.encodeCall(StorageProbeExecutor.setValue, (222)));
        assertTrue(secondWriteSuccess);

        assertEq(
            abi.decode(
                _callAccount(firstAuthority.addr, abi.encodeCall(StorageProbeExecutor.readStoredValue, ())), (uint256)
            ),
            111
        );
        assertEq(
            abi.decode(
                _callAccount(secondAuthority.addr, abi.encodeCall(StorageProbeExecutor.readStoredValue, ())), (uint256)
            ),
            222
        );
        assertEq(probe.readStoredValue(), 0);
    }

    function test_EIP7702Delegation_CanRepeatChangeClearAndRedelegate() public {
        Vm.Wallet memory authority = vm.createWallet("eip7702-lifecycle-authority");
        StorageProbeExecutor alternateProbe = new StorageProbeExecutor();
        DelegatedAdapter alternateAdapter = new DelegatedAdapter(address(alternateProbe));
        bytes memory setValueCall = abi.encodeCall(StorageProbeExecutor.setValue, (11));

        vm.signAndAttachDelegation(address(probeAdapter), authority.privateKey);
        _callAccount(authority.addr, setValueCall);
        assertEq(authority.addr.code, abi.encodePacked(hex"ef0100", address(probeAdapter)));

        vm.signAndAttachDelegation(address(probeAdapter), authority.privateKey);
        _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.setValue, (22)));
        assertEq(
            abi.decode(
                _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.readStoredValue, ())), (uint256)
            ),
            22
        );

        vm.signAndAttachDelegation(address(alternateAdapter), authority.privateKey);
        _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.setValue, (33)));
        assertEq(authority.addr.code, abi.encodePacked(hex"ef0100", address(alternateAdapter)));
        assertEq(
            abi.decode(
                _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.readStoredValue, ())), (uint256)
            ),
            33
        );
        assertEq(probe.readStoredValue(), 0);
        assertEq(alternateProbe.readStoredValue(), 0);

        vm.signAndAttachDelegation(address(0), authority.privateKey);
        (bool clearedCallSuccess, bytes memory clearedCallResult) =
            authority.addr.call(abi.encodeCall(StorageProbeExecutor.readStoredValue, ()));
        assertTrue(clearedCallSuccess);
        assertEq(clearedCallResult.length, 0);
        assertEq(authority.addr.code.length, 0);

        vm.signAndAttachDelegation(address(alternateAdapter), authority.privateKey);
        _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.setValue, (44)));
        assertEq(
            abi.decode(
                _callAccount(authority.addr, abi.encodeCall(StorageProbeExecutor.readStoredValue, ())), (uint256)
            ),
            44
        );
    }

    function test_DirectVerbExecutorUsesImplementationContextAndRejectsAuthorityClaim() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("direct-implementation-context-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        bytes32 delegatedDomain = _readDomainSeparator(authority.addr);
        bytes32 implementationDomain = executor.domainSeparator();

        assertTrue(delegatedDomain != implementationDomain);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.WrongAccount.selector, authority.addr, address(executor)));
        executor.executeAuthorized(
            authority.addr, address(target), 0, data, 0, 0, type(uint256).max, block.chainid, bytes("")
        );
        assertEq(target.callCount(), 0);
    }

    function test_EIP712Authorization_ValidSignatureExecutes() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("valid-authority");
        assertEq(authority.addr.code, abi.encodePacked(hex"ef0100", address(adapter)));
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (42));
        uint256 value = 0.25 ether;
        uint256 nonce = 0;
        uint256 validAfter = 0;
        uint256 validUntil = type(uint256).max;
        uint256 chainId = block.chainid;

        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(executor.currentNonce(), 0);
    }

    function test_EIP712Authorization_ReturnsTargetReturnData() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("return-data-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.returnValue, (42));
        uint256 validUntil = type(uint256).max;
        bytes memory signature = _sign(
            authority.privateKey,
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid)
        );

        bytes memory result = _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        bytes memory targetResult = abi.decode(result, (bytes));
        assertEq(abi.decode(targetResult, (uint256)), 42);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(receivingAuthority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 1);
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
        assertEq(_readNonce(authority.addr), 1);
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
        assertEq(_readNonce(authority.addr), 1);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 0);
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
        assertEq(_readNonce(authority.addr), 1);
    }

    function test_EIP712Authorization_PermissionlessRelayerCanSubmitSignedIntentOnlyOnce() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("relayer-front-run-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (7));
        uint256 validUntil = type(uint256).max;
        bytes memory signature = _sign(
            authority.privateKey,
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid)
        );

        address frontRunningRelayer = address(0xBEEF);
        vm.prank(frontRunningRelayer);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        assertEq(target.lastValue(), 7);
        assertEq(target.callCount(), 1);
        assertEq(_readNonce(authority.addr), 1);

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );
        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_FutureAndOutdatedNoncesRevert() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("nonce-order-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 1, 0));
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 1, 0, validUntil, block.chainid, bytes("")
        );
        assertEq(_readNonce(authority.addr), 0);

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
        assertEq(_readNonce(authority.addr), 1);
    }

    function test_EIP712Authorization_TwoAuthorizationsCannotConsumeSameNonce() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("same-nonce-authority");
        TargetHarness firstTarget = new TargetHarness();
        TargetHarness secondTarget = new TargetHarness();
        bytes memory firstData = abi.encodeCall(TargetHarness.recordValue, (1));
        bytes memory secondData = abi.encodeCall(TargetHarness.recordValue, (2));
        uint256 validUntil = type(uint256).max;

        bytes memory firstSignature = _sign(
            authority.privateKey,
            _authorizationDigest(
                authority.addr, authority.addr, firstTarget, 0, firstData, 0, 0, validUntil, block.chainid
            )
        );
        bytes memory secondSignature = _sign(
            authority.privateKey,
            _authorizationDigest(
                authority.addr, authority.addr, secondTarget, 0, secondData, 0, 0, validUntil, block.chainid
            )
        );

        _executeAuthorization(
            authority.addr, authority.addr, firstTarget, 0, firstData, 0, 0, validUntil, block.chainid, firstSignature
        );

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.NonceMismatch.selector, 0, 1));
        _executeAuthorization(
            authority.addr,
            authority.addr,
            secondTarget,
            0,
            secondData,
            0,
            0,
            validUntil,
            block.chainid,
            secondSignature
        );

        assertEq(firstTarget.callCount(), 1);
        assertEq(secondTarget.callCount(), 0);
        assertEq(_readNonce(authority.addr), 1);
    }

    function test_EIP712Authorization_FailedTargetRollsBackNonceAndTargetState() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("reverting-target-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordThenRevert, (99));
        uint256 validUntil = type(uint256).max;

        bytes memory signature = _sign(
            authority.privateKey,
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid)
        );

        vm.expectRevert(TargetHarness.TargetFailure.selector);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        assertEq(_readNonce(authority.addr), 0);
        assertEq(target.lastValue(), 0);
        assertEq(target.callCount(), 0);
    }

    function test_EIP712Authorization_NoncesAreIsolatedAcrossDelegatedAccounts() public {
        Vm.Wallet memory firstAuthority = _createDelegatedAuthority("first-nonce-isolation-authority");
        Vm.Wallet memory secondAuthority = _createDelegatedAuthority("second-nonce-isolation-authority");
        TargetHarness firstTarget = new TargetHarness();
        TargetHarness secondTarget = new TargetHarness();
        bytes memory firstData = abi.encodeCall(TargetHarness.recordValue, (1));
        bytes memory secondData = abi.encodeCall(TargetHarness.recordValue, (2));
        uint256 validUntil = type(uint256).max;
        bytes memory firstSignature = _sign(
            firstAuthority.privateKey,
            _authorizationDigest(
                firstAuthority.addr, firstAuthority.addr, firstTarget, 0, firstData, 0, 0, validUntil, block.chainid
            )
        );
        bytes memory secondSignature = _sign(
            secondAuthority.privateKey,
            _authorizationDigest(
                secondAuthority.addr, secondAuthority.addr, secondTarget, 0, secondData, 0, 0, validUntil, block.chainid
            )
        );

        _executeAuthorization(
            firstAuthority.addr,
            firstAuthority.addr,
            firstTarget,
            0,
            firstData,
            0,
            0,
            validUntil,
            block.chainid,
            firstSignature
        );

        assertEq(_readNonce(firstAuthority.addr), 1);
        assertEq(_readNonce(secondAuthority.addr), 0);

        _executeAuthorization(
            secondAuthority.addr,
            secondAuthority.addr,
            secondTarget,
            0,
            secondData,
            0,
            0,
            validUntil,
            block.chainid,
            secondSignature
        );

        assertEq(_readNonce(firstAuthority.addr), 1);
        assertEq(_readNonce(secondAuthority.addr), 1);
    }

    function test_EIP712Authorization_NonceIsBoundIntoSignature() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("nonce-signature-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes memory signature = _sign(
            authority.privateKey,
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid)
        );

        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, signature
        );

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 1, 0, validUntil, block.chainid, signature
        );

        assertEq(_readNonce(authority.addr), 1);
        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_ValidityFieldsAreBoundIntoSignature() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("validity-signature-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes memory signature = _sign(
            authority.privateKey,
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid)
        );

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 1, validUntil, block.chainid, signature
        );

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeAuthorization(
            authority.addr, authority.addr, target, 0, data, 0, 0, validUntil - 1, block.chainid, signature
        );
    }

    function test_EIP712Domain_UsesExpectedNameVersionChainAndVerifyingContract() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("domain-fields-authority");
        bytes memory result = _callAccount(authority.addr, abi.encodeWithSignature("eip712Domain()"));
        (bytes1 fields, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            abi.decode(result, (bytes1, string, string, uint256, address, bytes32, uint256[]));

        assertEq(fields, hex"0f");
        assertEq(name, "Verb");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(verifyingContract, authority.addr);
        assertEq(_readDomainSeparator(authority.addr), _expectedDomainSeparator(authority.addr, block.chainid));
    }

    function test_EIP712Domain_RebuildsAfterRuntimeChainIdChange() public {
        uint256 chainA = vm.getChainId();
        uint256 chainB = chainA + 1;
        Vm.Wallet memory authority = vm.createWallet("runtime-chain-domain-authority");
        vm.signAndAttachDelegation(address(adapter), authority.privateKey, true);
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes32 digestOnA =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, chainA);
        bytes memory signatureOnA = _sign(authority.privateKey, digestOnA);

        vm.chainId(chainB);

        bytes32 digestWithAFieldOnB =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, chainA);
        assertTrue(digestWithAFieldOnB != digestOnA);
        assertEq(_readDomainSeparator(authority.addr), _expectedDomainSeparator(authority.addr, chainB));

        vm.expectRevert(abi.encodeWithSelector(VerbExecutor.ChainIdMismatch.selector, chainA, chainB));
        _executeAuthorization(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, chainA, signatureOnA);

        vm.expectPartialRevert(VerbExecutor.UnauthorizedSigner.selector);
        _executeAuthorization(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, chainB, signatureOnA);

        bytes32 digestOnB =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, chainB);
        _executeAuthorization(
            authority.addr,
            authority.addr,
            target,
            0,
            data,
            0,
            0,
            validUntil,
            chainB,
            _sign(authority.privateKey, digestOnB)
        );
        assertEq(target.callCount(), 1);
    }

    function test_EIP712Authorization_MalformedSignatureLengthsRevert() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("malformed-signature-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes[] memory malformedSignatures = new bytes[](3);
        malformedSignatures[0] = bytes("");
        malformedSignatures[1] = new bytes(64);
        malformedSignatures[2] = new bytes(66);

        for (uint256 i = 0; i < malformedSignatures.length; i++) {
            vm.expectRevert(VerbExecutor.InvalidSignature.selector);
            _executeAuthorization(
                authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid, malformedSignatures[i]
            );
        }

        assertEq(_readNonce(authority.addr), 0);
    }

    function test_EIP712Authorization_InvalidRecoveryValuesRevert() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("invalid-recovery-value-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        (, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, digest);
        uint8[4] memory invalidValues = [uint8(0), uint8(1), uint8(29), uint8(255)];

        for (uint256 i = 0; i < invalidValues.length; i++) {
            vm.expectRevert(VerbExecutor.InvalidSignature.selector);
            _executeAuthorization(
                authority.addr,
                authority.addr,
                target,
                0,
                data,
                0,
                0,
                validUntil,
                block.chainid,
                abi.encodePacked(r, s, invalidValues[i])
            );
        }
    }

    function test_EIP712Authorization_HighSSignatureReverts() public {
        Vm.Wallet memory authority = _createDelegatedAuthority("high-s-signature-authority");
        TargetHarness target = new TargetHarness();
        bytes memory data = abi.encodeCall(TargetHarness.recordValue, (1));
        uint256 validUntil = type(uint256).max;
        bytes32 digest =
            _authorizationDigest(authority.addr, authority.addr, target, 0, data, 0, 0, validUntil, block.chainid);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(authority.privateKey, digest);
        bytes32 highS = bytes32(SECP256K1_ORDER - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;

        vm.expectRevert(VerbExecutor.InvalidSignature.selector);
        _executeAuthorization(
            authority.addr,
            authority.addr,
            target,
            0,
            data,
            0,
            0,
            validUntil,
            block.chainid,
            abi.encodePacked(r, highS, flippedV)
        );

        assertEq(_readNonce(authority.addr), 0);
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
        bytes memory result = _callAuthority(abi.encodeCall(StorageProbeExecutor.readStoredValue, ()));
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

    function _readDomainSeparator(address account) private returns (bytes32) {
        bytes memory result = _callAccount(account, abi.encodeCall(VerbExecutor.domainSeparator, ()));
        return abi.decode(result, (bytes32));
    }

    function _expectedDomainSeparator(address verifyingContract, uint256 chainId) private pure returns (bytes32) {
        return
            keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, keccak256("Verb"), keccak256("1"), chainId, verifyingContract));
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
