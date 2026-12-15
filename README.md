# Verb Smart Contracts

Smart contract infrastructure for **Verb**, an intent-based transaction execution application.

This repository contains the Solidity contracts responsible for delegated account execution and EIP-712-based transaction authorization.

## Overview

Verb allows users to authorize structured transaction execution through their connected wallet.

The smart contract architecture uses:

- **EIP-7702** – Enables an EOA to execute delegated smart contract logic.
- **EIP-712** – Provides structured, human-readable transaction authorization.
- **OpenZeppelin EIP712** – Handles EIP-712 domain separation and typed-data hashing.
- **OpenZeppelin ECDSA** – Handles signature recovery and validation.
- **Foundry** – Contract development, testing, and build infrastructure.

## Architecture

The current architecture consists of two main contracts:

### 1. DelegatedAdapter

A lightweight adapter that delegates execution to a fixed `VerbExecutor` implementation.

Responsibilities:
- Holds the executor implementation address as an immutable value.
- Delegates incoming calls using `delegatecall`.
- Preserves the delegated account's execution context and storage.
- Bubbles up return data and revert data.

### 2. VerbExecutor

The core execution and authorization contract.

Responsibilities:
- Implements EIP-712 typed-data authorization.
- Verifies signatures using OpenZeppelin ECDSA.
- Validates the account, target, value, chain ID, nonce, and authorization validity window.
- Prevents replay through nonce tracking.
- Executes authorized target calls.
- Preserves execution state using dedicated namespaced storage slots.

## Authorization Flow

1. User prepares a transaction authorization.
2. Frontend generates the EIP-712 typed data.
3. User signs the authorization through their connected wallet.
4. The executor validates the signature and authorization parameters.
5. The nonce is incremented.
6. The authorized transaction is executed against the target contract.

## Session Key PoC

The session-key PoC stores one fixed target and function selector per session key, with a validity window, per-transaction ETH limit, cumulative ETH limit, spent amount, independent nonce, and revocation flag. Zero session-key/target/selector values, malformed calldata, invalid time ranges, zero limits, and per-transaction limits above the cumulative limit are rejected. A session key cannot be registered again after it has been registered, including after revocation; use a new key for a new session.

### Owner-authorized management

Registration and revocation require an exact self-call initiated by the existing `executeAuthorized()` flow. The owner signs the existing `Authorization` with the delegated account as both `account` and `target`, `value = 0`, and `calldataHash = keccak256(abi.encodeCall(VerbExecutor.registerSessionKey, (...)))` or `keccak256(abi.encodeCall(VerbExecutor.revokeSessionKey, (...)))`. The authorization uses the current owner nonce, the existing `Verb` / `1` EIP-712 domain, and the usual validity and chain fields. After validating and consuming that authorization, `executeAuthorized()` records the exact management calldata hash in account storage and calls the account itself. The management call must match and consume that hash. This also rejects a direct transaction from the EOA to itself, which otherwise would have `msg.sender == address(this)`. Direct external calls cannot register or revoke a session.

Revocation marks the session permanently revoked and does not reset its session nonce or spending. Previously signed but unused session authorizations are rejected after revocation. Session execution also rejects calls to the account's owner-only registration and revocation selectors.

### Session execution authorization

Session signatures use the existing `Verb` / `1` EIP-712 domain, with the delegated account as verifying contract, and this typed-data structure:

```text
SessionAuthorization(
  address account,
  address sessionKey,
  address target,
  uint256 value,
  bytes32 calldataHash,
  uint256 nonce,
  uint256 validAfter,
  uint256 validUntil,
  uint256 chainId
)
```

The registered target and selector are checked against the call; `calldataHash` binds the complete calldata. Session nonces are independent per key and separate from the owner nonce. The session nonce and cumulative amount are updated before the target call and roll back if that call reverts.

### Spending accounting and scope

The PoC accounts only for the ETH `value` sent directly by a successful session-authorized target call. It does not account for transaction gas fees, indirect ETH effects, or ERC-20/token movements triggered by target calldata. It does not infer token spending from arbitrary calldata and does not provide ERC-20 spending limits. Session permissions are explicit; wildcard targets and selectors are not supported.

## Technology Stack

| Technology | Purpose |
|---|---|
| Solidity 0.8.39 | Smart contract development |
| Foundry | Build and testing |
| OpenZeppelin Contracts v5.7.0 | EIP-712 and ECDSA |
| EIP-7702 | Delegated EOA execution |
| EIP-712 | Typed-data authorization |

## Project Structure

```text
verb-smart-contracts/
├── src/
│   └── account/
│       ├── DelegatedAdapter.sol
│       └── VerbExecutor.sol
├── test/
│   ├── account/
│   │   ├── DelegatedAccount.t.sol
│   │   └── SessionKey.t.sol
│   └── Counter.t.sol
├── script/
├── lib/
├── foundry.toml
└── README.md
```

## Getting Started

### Prerequisites

- Git
- Foundry

Install Foundry: https://getfoundry.sh/

### Clone the Repository

```bash
git clone <repository-url>
cd verb-smart-contracts
```

### Install Dependencies

```bash
forge install
```

### Build Contracts

```bash
forge build
```

### Run Tests

```bash
forge test -vv
```

### Check Formatting

```bash
forge fmt --check
```

## Test Coverage

The current test suite validates:

- Delegated execution context.
- Delegatecall storage behavior.
- Revert-data propagation.
- EIP-712 authorization.
- Frontend and contract signature compatibility.
- Invalid signature rejection.
- Authorization expiry and validity boundaries.
- Chain ID validation.
- Nonce validation and replay protection.
- Modified target, value, and calldata rejection.
- EIP-7702 delegated account execution.
- Session-key registration, execution permissions, expiry, ETH limits, nonce isolation, revocation, and storage isolation.

**Current test status:** 62 tests passed, 0 failed.

## Security Considerations

**Proof of concept only — not production-ready.** Session-key ETH limits account only for direct ETH value sent by successful session-authorized calls. They do not constrain indirect effects of target execution. External-call behavior, reentrancy, arbitrary-call risks, and relayer security require further review before production use.


- Authorization is bound to the account, target, value, calldata hash, nonce, validity window, and chain ID.
- Signatures are validated using OpenZeppelin ECDSA.
- Nonces prevent replay of previously executed authorizations.
- Dedicated namespaced storage slots avoid unintended collisions with unrelated account storage.
- Failed target execution reverts the transaction, including the nonce update.

## Development Status

This repository contains the smart contract implementation and its Foundry test suite.

Live deployment, production relayer integration, and end-to-end transaction execution are separate integration steps.

## License

MIT
