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

    bytes32 private constant AUTHORIZATION_TYPEHASH = keccak256(
        "Authorization(address account,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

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

        (bool success, bytes memory callResult) = target.call{value: value}(data);

        if (!success) {
            assembly {
                revert(add(callResult, 32), mload(callResult))
            }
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
