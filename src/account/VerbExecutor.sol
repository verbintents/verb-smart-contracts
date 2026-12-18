// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IVerbSwapRouter {
    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        uint256 deadline
    ) external;
}

/// @title VerbExecutor
/// @notice EIP-7702 delegated account executor with OpenZeppelin EIP-712 verification.
contract VerbExecutor is EIP712 {
    using SafeERC20 for IERC20;

    bytes32 private constant VERB_EXECUTOR_NONCE_STORAGE_SLOT =
        0xb76b84b55c0081ead60cfe2f1f1e9959cc7c79aba64fe886ecffe6ece4e12fdd;

    bytes32 private constant SESSION_STORAGE_SLOT = keccak256("verb.storage.VerbExecutor.session.v1");

    bytes32 private constant SWAP_EXECUTION_STORAGE_SLOT = keccak256("verb.storage.VerbExecutor.swap-execution.v1");

    bytes32 private constant AUTHORIZATION_TYPEHASH = keccak256(
        "Authorization(address account,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    bytes32 private constant SESSION_AUTHORIZATION_TYPEHASH = keccak256(
        "SessionAuthorization(address account,address sessionKey,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    bytes32 private constant BATCH_AUTHORIZATION_TYPEHASH = keccak256(
        "BatchAuthorization(address account,bytes32 batchHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    bytes32 private constant SWAP_AUTHORIZATION_TYPEHASH = keccak256(
        "SwapAuthorization(address account,address router,address tokenIn,address tokenOut,uint256 amountIn,uint256 amountOutMin,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)"
    );

    uint256 public constant MAX_BATCH_CALLS = 10;

    struct SwapExecutionStorage {
        bool executing;
    }

    struct BatchCall {
        address target;
        uint256 value;
        bytes data;
    }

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
    error SessionERC20TransferUnsupported();
    error SessionERC20ApprovalUnsupported();
    error SessionERC20TransferFromUnsupported();
    error SessionCumulativeLimitBelowSpent(uint256 supplied, uint256 spent);
    error ManagementAuthorizationNotConsumed();
    error InvalidERC20TransferCalldata();
    error InvalidERC20ApproveCalldata();
    error InvalidERC20TransferFromCalldata();
    error InvalidERC20Token(address token);
    error ERC20TransferCannotSendETH(uint256 value);
    error ERC20ApproveCannotSendETH(uint256 value);
    error ERC20TransferFromCannotSendETH(uint256 value);
    error EmptyBatch();
    error BatchTooLarge(uint256 supplied, uint256 maximum);
    error InvalidSwapRouter(address router);
    error InvalidSwapToken(address token);
    error IdenticalSwapTokens(address token);
    error InvalidSwapAmounts(uint256 amountIn, uint256 amountOutMin);
    error SwapReentrancy();
    error SwapSlippageExceeded(uint256 amountOut, uint256 minimum);

    constructor() EIP712("Verb", "1") {}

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

    function batchAuthorizationDigest(
        address account,
        BatchCall[] calldata calls,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) external view returns (bytes32) {
        return _batchAuthorizationDigest(account, calls, nonce, validAfter, validUntil, chainId);
    }

    function swapAuthorizationDigest(
        address account,
        address router,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) external view returns (bytes32) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }

        return _swapAuthorizationDigest(
            account, router, tokenIn, tokenOut, amountIn, amountOutMin, nonce, validAfter, validUntil, chainId
        );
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

    function updateSessionSpendingLimits(address sessionKey, uint256 maxValuePerTransaction, uint256 maxCumulativeValue)
        external
    {
        _consumeManagementAuthorization();

        SessionPolicy storage policy = _sessionStorage().policies[sessionKey];
        if (!policy.exists) {
            revert SessionNotRegistered(sessionKey);
        }
        if (policy.revoked) {
            revert SessionRevoked(sessionKey);
        }
        if (maxValuePerTransaction == 0 || maxCumulativeValue == 0 || maxValuePerTransaction > maxCumulativeValue) {
            revert InvalidSessionSpendingLimits(maxValuePerTransaction, maxCumulativeValue);
        }
        if (maxCumulativeValue < policy.spent) {
            revert SessionCumulativeLimitBelowSpent(maxCumulativeValue, policy.spent);
        }
        if (policy.nonce == type(uint256).max) {
            revert SessionNonceExhausted();
        }

        policy.maxValuePerTransaction = maxValuePerTransaction;
        policy.maxCumulativeValue = maxCumulativeValue;
        policy.nonce += 1;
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
        if (selector == IERC20.transfer.selector) {
            revert SessionERC20TransferUnsupported();
        }
        if (selector == IERC20.approve.selector) {
            revert SessionERC20ApprovalUnsupported();
        }
        if (selector == IERC20.transferFrom.selector) {
            revert SessionERC20TransferFromUnsupported();
        }
        if (
            target == address(this)
                && (selector == this.registerSessionKey.selector
                    || selector == this.revokeSessionKey.selector
                    || selector == this.updateSessionSpendingLimits.selector)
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

        return _executeTargetCall(target, value, data);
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

        bytes memory callResult = _executeTargetCall(target, value, data);
        if (managementCall && _sessionStorage().authorizedManagementCall != bytes32(0)) {
            revert ManagementAuthorizationNotConsumed();
        }

        return callResult;
    }

    function executeSwapAuthorized(
        address account,
        address router,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes calldata signature
    ) external returns (uint256 amountOut) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }
        if (router == address(0)) {
            revert InvalidSwapRouter(router);
        }
        if (tokenIn == address(0)) {
            revert InvalidSwapToken(tokenIn);
        }
        if (tokenOut == address(0)) {
            revert InvalidSwapToken(tokenOut);
        }
        if (tokenIn == tokenOut) {
            revert IdenticalSwapTokens(tokenIn);
        }
        if (amountIn == 0 || amountOutMin == 0) {
            revert InvalidSwapAmounts(amountIn, amountOutMin);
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

        SwapExecutionStorage storage swapStorage = _swapExecutionStorage();
        if (swapStorage.executing) {
            revert SwapReentrancy();
        }

        uint256 expectedNonce = _currentNonce();
        if (nonce != expectedNonce) {
            revert NonceMismatch(nonce, expectedNonce);
        }

        bytes32 digest = _swapAuthorizationDigest(
            account, router, tokenIn, tokenOut, amountIn, amountOutMin, nonce, validAfter, validUntil, chainId
        );
        (address recovered, ECDSA.RecoverError recoverError,) = ECDSA.tryRecover(digest, signature);
        if (recoverError != ECDSA.RecoverError.NoError) {
            revert InvalidSignature();
        }
        if (recovered != account) {
            revert UnauthorizedSigner(recovered, account);
        }

        _incrementNonce(expectedNonce);
        swapStorage.executing = true;

        IERC20 inputToken = IERC20(tokenIn);
        IERC20 outputToken = IERC20(tokenOut);
        uint256 previousAllowance = inputToken.allowance(address(this), router);
        uint256 outputBalanceBefore = outputToken.balanceOf(address(this));
        inputToken.forceApprove(router, amountIn);
        IVerbSwapRouter(router).swapExactInput(tokenIn, tokenOut, amountIn, amountOutMin, address(this), validUntil);
        inputToken.forceApprove(router, previousAllowance);

        uint256 outputBalanceAfter = outputToken.balanceOf(address(this));
        amountOut = outputBalanceAfter > outputBalanceBefore ? outputBalanceAfter - outputBalanceBefore : 0;
        if (amountOut < amountOutMin) {
            revert SwapSlippageExceeded(amountOut, amountOutMin);
        }

        swapStorage.executing = false;
    }

    function executeBatchAuthorized(
        address account,
        BatchCall[] calldata calls,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId,
        bytes calldata signature
    ) external payable returns (bytes[] memory results) {
        if (account != address(this)) {
            revert WrongAccount(account, address(this));
        }
        if (calls.length == 0) {
            revert EmptyBatch();
        }
        if (calls.length > MAX_BATCH_CALLS) {
            revert BatchTooLarge(calls.length, MAX_BATCH_CALLS);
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

        for (uint256 i; i < calls.length; ++i) {
            if (calls[i].target == address(0)) {
                revert InvalidTarget(calls[i].target);
            }
        }

        uint256 expectedNonce = _currentNonce();
        if (nonce != expectedNonce) {
            revert NonceMismatch(nonce, expectedNonce);
        }

        bytes32 digest = _batchAuthorizationDigest(account, calls, nonce, validAfter, validUntil, chainId);
        (address recovered, ECDSA.RecoverError recoverError,) = ECDSA.tryRecover(digest, signature);
        if (recoverError != ECDSA.RecoverError.NoError) {
            revert InvalidSignature();
        }
        if (recovered != account) {
            revert UnauthorizedSigner(recovered, account);
        }

        _incrementNonce(expectedNonce);
        results = new bytes[](calls.length);

        for (uint256 i; i < calls.length; ++i) {
            BatchCall calldata batchCall = calls[i];
            bool managementCall = _isManagementCall(batchCall.target, batchCall.data);
            if (managementCall) {
                SessionStorage storage sessionStorage = _sessionStorage();
                if (sessionStorage.authorizedManagementCall != bytes32(0)) {
                    revert UnauthorizedManagementCaller();
                }
                sessionStorage.authorizedManagementCall = keccak256(batchCall.data);
            }

            results[i] = _executeTargetCall(batchCall.target, batchCall.value, batchCall.data);

            if (managementCall && _sessionStorage().authorizedManagementCall != bytes32(0)) {
                revert ManagementAuthorizationNotConsumed();
            }
        }
    }

    function _executeTargetCall(address target, uint256 value, bytes calldata data)
        private
        returns (bytes memory callResult)
    {
        // Never treat a successful low-level call as a successful ERC-20 operation without checking its return value.
        if (data.length >= 4) {
            bytes4 selector;
            assembly ("memory-safe") {
                selector := calldataload(data.offset)
            }

            if (selector == IERC20.transfer.selector) {
                if (data.length != 68) {
                    revert InvalidERC20TransferCalldata();
                }
                if (value != 0) {
                    revert ERC20TransferCannotSendETH(value);
                }

                (address recipient, uint256 amount) = abi.decode(data[4:], (address, uint256));
                IERC20(target).safeTransfer(recipient, amount);
                return abi.encode(true);
            }

            if (selector == IERC20.approve.selector) {
                if (data.length != 68) {
                    revert InvalidERC20ApproveCalldata();
                }
                if (value != 0) {
                    revert ERC20ApproveCannotSendETH(value);
                }
                if (target.code.length == 0) {
                    revert InvalidERC20Token(target);
                }

                (address spender, uint256 amount) = abi.decode(data[4:], (address, uint256));
                IERC20(target).forceApprove(spender, amount);
                return abi.encode(true);
            }

            if (selector == IERC20.transferFrom.selector) {
                if (data.length != 100) {
                    revert InvalidERC20TransferFromCalldata();
                }
                if (value != 0) {
                    revert ERC20TransferFromCannotSendETH(value);
                }
                if (target.code.length == 0) {
                    revert InvalidERC20Token(target);
                }

                (address from, address recipient, uint256 amount) = abi.decode(data[4:], (address, address, uint256));
                IERC20(target).safeTransferFrom(from, recipient, amount);
                return abi.encode(true);
            }
        }

        (bool success, bytes memory result) = target.call{value: value}(data);
        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }

        return result;
    }

    function _batchAuthorizationDigest(
        address account,
        BatchCall[] calldata calls,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private view returns (bytes32) {
        bytes32 batchHash = _batchHash(calls);
        bytes32 structHash = keccak256(
            abi.encode(BATCH_AUTHORIZATION_TYPEHASH, account, batchHash, nonce, validAfter, validUntil, chainId)
        );
        return _hashTypedDataV4(structHash);
    }

    function _swapAuthorizationDigest(
        address account,
        address router,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        uint256 nonce,
        uint256 validAfter,
        uint256 validUntil,
        uint256 chainId
    ) private view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                SWAP_AUTHORIZATION_TYPEHASH,
                account,
                router,
                tokenIn,
                tokenOut,
                amountIn,
                amountOutMin,
                nonce,
                validAfter,
                validUntil,
                chainId
            )
        );
        return _hashTypedDataV4(structHash);
    }

    function _batchHash(BatchCall[] calldata calls) private pure returns (bytes32) {
        bytes32[] memory callHashes = new bytes32[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            callHashes[i] = keccak256(abi.encode(calls[i].target, calls[i].value, keccak256(calls[i].data)));
        }
        return keccak256(abi.encode(callHashes));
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

    function _swapExecutionStorage() private pure returns (SwapExecutionStorage storage swapStorage) {
        bytes32 slot = SWAP_EXECUTION_STORAGE_SLOT;
        assembly ("memory-safe") {
            swapStorage.slot := slot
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

        return selector == this.registerSessionKey.selector || selector == this.revokeSessionKey.selector
            || selector == this.updateSessionSpendingLimits.selector;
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
