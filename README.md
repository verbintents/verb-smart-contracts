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
│   │   └── DelegatedAccount.t.sol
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

**Current test status:** 25 tests passed, 0 failed.

## Security Considerations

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
