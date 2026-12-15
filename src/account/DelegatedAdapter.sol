// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @title DelegatedAdapter
/// @notice Thin adapter that delegatecalls a fixed VerbExecutor implementation.
contract DelegatedAdapter {
    address private immutable EXECUTOR;

    error ZeroExecutorAddress();

    /// @param executor_ Fixed executor implementation address.
    constructor(address executor_) {
        if (executor_ == address(0)) {
            revert ZeroExecutorAddress();
        }
        EXECUTOR = executor_;
    }

    /// @notice Forwards all calldata to the fixed executor implementation.
    /// @dev Revert data is copied and bubbled to the original caller.
    fallback() external {
        address executor = EXECUTOR;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let success := delegatecall(gas(), executor, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(success) {
                revert(0, returndatasize())
            }
            return(0, returndatasize())
        }
    }
}
