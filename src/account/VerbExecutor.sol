// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title VerbExecutor
/// @notice EIP-7702 delegated account executor with OpenZeppelin EIP-712 verification.
contract VerbExecutor is EIP712 {
    bytes32 private constant VERB_EXECUTOR_STORAGE_SLOT =
        0xd6427ce0d93e500682b205f8e381d2d976b439e3ada5008ce227c2e9087e6de5;

    bytes32 private constant VERB_EXECUTOR_NONCE_STORAGE_SLOT =
        0xb76b84b55c0081ead60cfe2f1f1e9959cc7c79aba64fe886ecffe6ece4e12fdd;

    bytes32 private constant SESSION_STORAGE_SLOT = keccak256("verb.storage.VerbExecutor.session.v1");

    bytes32 private constant AUTHORIZATION_TYPEHASH = keccak256(
        "Authorization(address account,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    bytes32 private constant SESSION_AUTHORIZATION_TYPEHASH = keccak256(
        "SessionAuthorization(address account,address sessionKey,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    struct SessionPolicy {
        address sessionKey;
        address target;
        bytes4 selector;
        uint256 validAfter;
        uint256 validUntil;
        uint256 maxValuePerTransaction;
        uint256 maxCumulativeValue;
        uint256 spent;
        uint256 nonce;
        bool revoked;
        bool exists;
    }

    struct SessionStorage {
        mapping(address => SessionPolicy) policies;
        bytes32 authorizedManagementCall;
    }

    error ValueReverted(uint256 value);
    error InvalidTarget(address target);
    error WrongAccount(address supplied, address expected);
    error ChainIdMismatch(uint256 supplied, uint256 expected);
    error InvalidTimeRange(uint256 validAfter, uint256 validUntil);
    error AuthorizationNotYetValid(uint256 timestamp, uint256 validAfter);
    error AuthorizationExpired(uint256 timestamp, uint256 validUntil);
    error NonceMismatch(uint256 supplied, uint256 expected);
    error NonceExhausted();
    error InvalidSignature();
    error UnauthorizedSigner(address recovered, address expected);
    error UnauthorizedManagementCaller();
    error InvalidSessionKey(address sessionKey);
    error InvalidSessionTarget(address target);
    error InvalidSessionSelector(bytes4 selector);
    error InvalidSessionValidityRange(uint256 validAfter, uint256 validUntil);
    error InvalidSessionSpendingLimits(uint256 maxValuePerTransaction, uint256 maxCumulativeValue);
    error SessionAlreadyRegistered(address sessionKey);
    error SessionNotRegistered(address sessionKey);
    error SessionAlreadyRevoked(address sessionKey);
    error SessionRevoked(address sessionKey);
    error SessionNotYetValid(uint256 timestamp, uint256 validAfter);
    error SessionExpired(uint256 timestamp, uint256 validUntil);
    error SessionTargetMismatch(address supplied, address expected);
    error SessionSelectorMismatch(bytes4 supplied, bytes4 expected);
    error InvalidSessionCalldata();
    error SessionManagementCallNotAllowed();
    error SessionPerTransactionLimitExceeded(uint256 supplied, uint256 maximum);
    error SessionCumulativeLimitExceeded(uint256 supplied, uint256 spent, uint256 maximum);
    error SessionNonceMismatch(uint256 supplied, uint256 expected);
    error SessionNonceExhausted();
    error ManagementAuthorizationNotConsumed();

    constructor() EIP712("Verb", "1") {}

    function setValue(uint256 value) external {
        assembly {
            sstore(VERB_EXECUTOR_STORAGE_SLOT, value)
        }
    }

    function readStoredValue() external view returns (uint256 value) {
        assembly {
            value := sload(VERB_EXECUTOR_STORAGE_SLOT)
        }
    }

    function executionContext() external view returns (address account, address caller, uint256 balance) {
        account = address(this);
        caller = msg.sender;
        balance = address(this).balance;
    }

    function setValueThenRevert(uint256 value) external {
        assembly {
            sstore(VERB_EXECUTOR_STORAGE_SLOT, value)
        }
        revert ValueReverted(value);
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function authorizationStructHash(
        address account,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) external pure returns (bytes32) {
        return _authorizationStructHash(account, target, value, calldataHash, nonce, validAfter, validUntil, chainId);
    }

    function authorizationDigest(
        address account,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) external view returns (bytes32) {
        return _authorizationDigest(account, target, value, calldataHash, nonce, validAfter, validUntil, chainId);
    }

    function currentNonce() external view returns (uint256 nonce) {
        assembly {
            nonce := sload(VERB_EXECUTOR_NONCE_STORAGE_SLOT)
        }
    }

    function sessionPolicy(address sessionKey) external view returns (SessionPolicy memory policy) {
        policy = _sessionStorage().policies[sessionKey];
    }

    function sessionAuthorizationDigest(
        address account,
        address sessionKey,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 chainId
    ) external view returns (bytes32) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }

        SessionPolicy storage policy = _sessionStorage().policies[sessionKey];
        if (!policy.exists) {
            revert SessionNotRegistered(sessionKey);
        }

        return _sessionAuthorizationDigest(
            account, sessionKey, target, value, calldataHash, nonce, policy.validAfter, policy.validUntil, chainId
        );
    }

    function registerSessionKey(
        address sessionKey,
        address target,
        bytes4 selector,
        uint256 validAfter,
        uint256 validUntil,
        uint256 maxValuePerTransaction,
        uint256 maxCumulativeValue
    ) external {
        _consumeManagementAuthorization();
        if (sessionKey == address(0)) {
            revert InvalidSessionKey(sessionKey);
        }
        if (target == address(0)) {
            revert InvalidSessionTarget(target);
        }
        if (selector == bytes4(0)) {
            revert InvalidSessionSelector(selector);
        }
        if (validUntil < validAfter || validUntil < block.timestamp) {
            revert InvalidSessionValidityRange(validAfter, validUntil);
        }
        if (maxValuePerTransaction == 0 || maxCumulativeValue == 0 || maxValuePerTransaction > maxCumulativeValue) {
            revert InvalidSessionSpendingLimits(maxValuePerTransaction, maxCumulativeValue);
        }

        SessionPolicy storage policy = _sessionStorage().policies[sessionKey];
        if (policy.exists) {
            revert SessionAlreadyRegistered(sessionKey);
        }

        policy.sessionKey = sessionKey;
        policy.target = target;
        policy.selector = selector;
        policy.validAfter = validAfter;
        policy.validUntil = validUntil;
        policy.maxValuePerTransaction = maxValuePerTransaction;
        policy.maxCumulativeValue = maxCumulativeValue;
        policy.exists = true;
    }

    function revokeSessionKey(address sessionKey) external {
        _consumeManagementAuthorization();

        SessionPolicy storage policy = _sessionStorage().policies[sessionKey];
        if (!policy.exists) {
            revert SessionNotRegistered(sessionKey);
        }
        if (policy.revoked) {
            revert SessionAlreadyRevoked(sessionKey);
        }

        policy.revoked = true;
    }

    function executeSessionAuthorized(
        address account,
        address sessionKey,
        address target,
        uint256 value,
        bytes calldata data,
        uint256 nonce,
        uint256 chainId,
        bytes calldata signature
    ) external returns (bytes memory result) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }
        if (chainId != block.chainid) {
            revert ChainIdMismatch(chainId, block.chainid);
        }

        SessionPolicy storage policy = _sessionStorage().policies[sessionKey];
        if (!policy.exists) {
            revert SessionNotRegistered(sessionKey);
        }
        if (policy.revoked) {
            revert SessionRevoked(sessionKey);
        }
        if (block.timestamp < policy.validAfter) {
            revert SessionNotYetValid(block.timestamp, policy.validAfter);
        }
        if (block.timestamp > policy.validUntil) {
            revert SessionExpired(block.timestamp, policy.validUntil);
        }
        if (target == address(0)) {
            revert InvalidSessionTarget(target);
        }
        if (target != policy.target) {
            revert SessionTargetMismatch(target, policy.target);
        }

        bytes4 selector = _sessionCallSelector(data);
        if (selector != policy.selector) {
            revert SessionSelectorMismatch(selector, policy.selector);
        }
        if (
            target == address(this)
                && (selector == this.registerSessionKey.selector || selector == this.revokeSessionKey.selector)
        ) {
            revert SessionManagementCallNotAllowed();
        }
        if (value > policy.maxValuePerTransaction) {
            revert SessionPerTransactionLimitExceeded(value, policy.maxValuePerTransaction);
        }
        if (value > policy.maxCumulativeValue - policy.spent) {
            revert SessionCumulativeLimitExceeded(value, policy.spent, policy.maxCumulativeValue);
        }
        if (nonce != policy.nonce) {
            revert SessionNonceMismatch(nonce, policy.nonce);
        }

        bytes32 digest = _sessionAuthorizationDigest(
            account, sessionKey, target, value, keccak256(data), nonce, policy.validAfter, policy.validUntil, chainId
        );
        (address recovered, ECDSA.RecoverError recoverError,) = ECDSA.tryRecover(digest, signature);
        if (recoverError != ECDSA.RecoverError.NoError) {
            revert InvalidSignature();
        }
        if (recovered != sessionKey) {
            revert UnauthorizedSigner(recovered, sessionKey);
        }
        if (nonce == type(uint256).max) {
            revert SessionNonceExhausted();
        }

        policy.nonce = nonce + 1;
        policy.spent += value;

        (bool success, bytes memory callResult) = target.call{value: value}(data);
        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
        }

        return callResult;
    }

    function executeAuthorized(
        address account,
        address target,
        uint256 value,
        bytes calldata data,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes calldata signature
    ) external payable returns (bytes memory result) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }

        if (target == address(0)) {
            revert InvalidTarget(target);
        }

        if (validUntil < validAfter) {
            revert InvalidTimeRange(validAfter, validUntil);
        }

        if (chainId != block.chainid) {
            revert ChainIdMismatch(chainId, block.chainid);
        }

        if (block.timestamp < validAfter) {
            revert AuthorizationNotYetValid(block.timestamp, validAfter);
        }

        if (block.timestamp > validUntil) {
            revert AuthorizationExpired(block.timestamp, validUntil);
        }

        uint256 expectedNonce = _currentNonce();

        if (nonce != expectedNonce) {
            revert NonceMismatch(nonce, expectedNonce);
        }

        bytes32 digest =
            _authorizationDigest(account, target, value, keccak256(data), nonce, validAfter, validUntil, chainId);

        (address recovered, ECDSA.RecoverError recoverError,) = ECDSA.tryRecover(digest, signature);

        if (recoverError != ECDSA.RecoverError.NoError) {
            revert InvalidSignature();
        }

        if (recovered != account) {
            revert UnauthorizedSigner(recovered, account);
        }

        _incrementNonce(expectedNonce);
        bool managementCall = _isManagementCall(target, data);
        if (managementCall) {
            SessionStorage storage sessionStorage = _sessionStorage();
            if (sessionStorage.authorizedManagementCall != bytes32(0)) {
                revert UnauthorizedManagementCaller();
            }
            sessionStorage.authorizedManagementCall = keccak256(data);
        }

        (bool success, bytes memory callResult) = target.call{value: value}(data);
        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
        }
        if (managementCall && _sessionStorage().authorizedManagementCall != bytes32(0)) {
            revert ManagementAuthorizationNotConsumed();
        }

        return callResult;
    }

    function _authorizationStructHash(
        address account,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AUTHORIZATION_TYPEHASH, account, target, value, calldataHash, nonce, validAfter, validUntil, chainId
            )
        );
    }

    function _authorizationDigest(
        address account,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private view returns (bytes32) {
        bytes32 structHash = _authorizationStructHash(
            account, target, value, calldataHash, nonce, validAfter, validUntil, chainId
        );

        return _hashTypedDataV4(structHash);
    }

    function _sessionAuthorizationDigest(
        address account,
        address sessionKey,
        address target,
        uint256 value,
        bytes32 calldataHash,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                SESSION_AUTHORIZATION_TYPEHASH,
                account,
                sessionKey,
                target,
                value,
                calldataHash,
                nonce,
                validAfter,
                validUntil,
                chainId
            )
        );

        return _hashTypedDataV4(structHash);
    }

    function _sessionCallSelector(bytes calldata data) private pure returns (bytes4 selector) {
        if (data.length < 4) {
            revert InvalidSessionCalldata();
        }

        assembly ("memory-safe") {
            selector := calldataload(data.offset)
        }
    }

    function _sessionStorage() private pure returns (SessionStorage storage sessionStorage) {
        bytes32 slot = SESSION_STORAGE_SLOT;
        assembly ("memory-safe") {
            sessionStorage.slot := slot
        }
    }

    function _consumeManagementAuthorization() private {
        SessionStorage storage sessionStorage = _sessionStorage();
        bytes32 authorizedCall = sessionStorage.authorizedManagementCall;
        if (msg.sender != address(this) || authorizedCall == bytes32(0) || authorizedCall != keccak256(msg.data)) {
            revert UnauthorizedManagementCaller();
        }

        sessionStorage.authorizedManagementCall = bytes32(0);
    }

    function _isManagementCall(address target, bytes calldata data) private view returns (bool) {
        if (target != address(this) || data.length < 4) {
            return false;
        }

        bytes4 selector;
        assembly ("memory-safe") {
            selector := calldataload(data.offset)
        }

        return selector == this.registerSessionKey.selector || selector == this.revokeSessionKey.selector;
    }

    function _currentNonce() private view returns (uint256 nonce) {
        assembly {
            nonce := sload(VERB_EXECUTOR_NONCE_STORAGE_SLOT)
        }
    }

    function _incrementNonce(uint256 nonce) private {
        if (nonce == type(uint256).max) {
            revert NonceExhausted();
        }

        assembly {
            sstore(VERB_EXECUTOR_NONCE_STORAGE_SLOT, add(nonce, 1))
        }
    }
}
