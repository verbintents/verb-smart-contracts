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
│   ├── Counter.sol
│   └── account/
│       ├── DelegatedAdapter.sol
│       └── VerbExecutor.sol
├── test/
│   ├── account/
│   │   ├── DelegatedAccount.t.sol
│   │   ├── SessionKey.t.sol
│   │   └── Reentrancy.t.sol
│   └── Counter.t.sol
├── script/
│   └── Counter.s.sol
├── lib/
│   ├── forge-std/ (Git submodule)
│   └── openzeppelin-contracts/ (Git submodule)
├── foundry.toml
├── foundry.lock
└── README.md
```

## Getting Started

### Prerequisites

- Git and the Foundry toolchain: `forge`, `cast`, `anvil`, and `chisel`.
- The project is configured for Solidity `0.8.39`; Forge downloads or selects that compiler as needed.

Install Foundry using the official instructions: https://getfoundry.sh/
The project was verified with Foundry `1.10.1`; no Foundry version is currently pinned by the repository.

### Clone the Repository

```bash
git clone --recurse-submodules <repository-url>
cd verb-smart-contracts
```

For an existing clone, initialize or refresh its pinned dependencies with:

```bash
git submodule update --init --recursive
```

The repository pins `forge-std` and OpenZeppelin Contracts as Git submodules; their revisions are recorded in `foundry.lock`.

### Build Contracts

```bash
forge build
```

### Run Tests

```bash
forge test -vvv
```

### Check Formatting

```bash
forge fmt --check
```

### Local Anvil

Start a local development node in one terminal:

```bash
anvil
```

In another terminal, confirm its local chain ID:

```bash
cast chain-id --rpc-url http://127.0.0.1:8545
```

Anvil's default accounts and private keys are publicly known. Use them only on the local Anvil instance; never use them on a public network. Do not use real funds for development tests.

### Development Workflow

1. Add implementation-specific tests alongside the related account tests.
2. Run focused tests while iterating, then run `forge fmt --check`, `forge build`, and the full `forge test -vvv` suite.
3. Reuse suite-local helpers within each suite. If multiple suites need the same signing/delegation setup, extract a shared base or harness rather than copying it.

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
- EIP-7702 designation bytes, account-context execution, authority storage isolation, and delegation lifecycle operations.
- Session-key registration, execution permissions, expiry, ETH limits, nonce isolation, revocation, and storage isolation.
- Reentrant replay rejection and nested execution with separately signed next-nonce authorizations.
- ETH callback accounting, failed-call rollback, and permissionless relayer submission with replay rejection.

**Current test status:** 73 tests passed, 0 failed, 0 skipped.

### Test Organization for Upcoming Work

- `test/account/DelegatedAccount.t.sol` currently covers delegated execution and EIP-712 owner authorization, including nonce, chain, and validity checks. Keep that coverage rather than duplicating it in a new authorization or nonce suite; split it only if it becomes difficult to navigate.
- `test/account/SessionKey.t.sol` owns session registration, execution permissions, revocation, per-session nonces, and the existing ETH spending-limit tests.
- `test/account/Reentrancy.t.sol` covers callback behavior and nested authorized execution.
- For future distinct implementations, add focused suites such as `EthExecution.t.sol`, `ERC20Execution.t.sol`, and `BatchExecution.t.sol`. Define batch failure semantics before writing batch assertions.
- If account-wide spending limits are added separately from session limits, use a dedicated `SpendingLimits.t.sol`; do not duplicate the current session-limit cases.
- Keep shared account signing/delegation helpers in reusable test bases or harnesses rather than adding parallel copies.

## Security Considerations

**Proof of concept only — not production-ready.** Focused tests now cover reentrant callbacks, nonce handling, nested authorized execution, failed-call rollback, and permissionless relaying. Separately signed next-nonce authorizations may execute during callbacks. Session-key ETH limits account only for direct ETH value sent by successful session-authorized calls; they do not constrain indirect effects or ERC-20 movements. Arbitrary target behavior and relayer ordering and liveness remain risks.


- Authorization is bound to the account, target, value, calldata hash, nonce, validity window, and chain ID.
- Signatures are validated using OpenZeppelin ECDSA.
- Nonces prevent replay of previously executed authorizations.
- Dedicated namespaced storage slots avoid unintended collisions with unrelated account storage.
- Failed target execution reverts the transaction, including the nonce update.

### Day 17 — Reentrancy, Arbitrary Calls, and Relayer Review

The Day 17 security review adds focused Foundry tests for callback execution, authorization replay, nested execution, ETH accounting, failed-call rollback, and permissionless relayer submission.

Reviewed behavior:

- Owner and session execution update their respective nonces before making external calls.
- Re-entering with the same authorization is rejected because its nonce has already been consumed.
- A nested call with a separately signed, valid next-nonce authorization can succeed. This is permitted by the current execution model and is not treated as an authorization bypass.
- Session ETH spending and nonce accounting include successful nested calls. Failed target execution reverts the transfer and associated state changes.
- Session keys cannot use `executeAuthorized()` to bypass owner signature verification.
- Any relayer may submit an exact signed authorization. The signed payload cannot be changed, and the same authorization cannot be executed twice. Permissionless submission still permits transaction-ordering and liveness risks.

The review also removed unauthenticated test/debug storage functions from the production `VerbExecutor`. Delegatecall storage and execution-context tests now use a test-only `StorageProbeExecutor`.

**Remaining limitations:** This review does not establish that arbitrary targets are safe or that all callback interactions are harmless. Separately signed next-nonce authorizations can execute during callbacks. Permissionless relaying does not guarantee transaction ordering or inclusion. Session spending limits account only for direct ETH value, not indirect ETH effects or ERC-20 movements.

This remains a proof of concept and is not production-ready. Further audit, target-specific risk controls, and production relayer design are required.

### Day 19 — EIP-7702 Delegated Account PoC

This design does not deploy a conventional wallet contract at the user's EOA. An EIP-7702 authorization sets the EOA's code to the 23-byte delegation indicator `0xef0100 || DelegatedAdapter`. Calls to the authority execute the adapter in the authority's context; the adapter's fallback then `delegatecall`s the fixed `VerbExecutor`, preserving the authority as `address(this)` and using its storage. `msg.sender` remains the caller of the authority.

Foundry tests use `vm.signAndAttachDelegation` to sign and apply EIP-7702 authorizations in the local EVM. They check the designation bytes, authority and caller context, writes and reads in authority storage, isolation between delegated EOAs, direct implementation behavior, and repeated, changed, and cleared delegations. Production EIP-712 authorization tests also execute through the delegated adapter. `StorageProbeExecutor` and `AuthorityHarness` are test-only: the former exposes context and storage for assertions; the latter demonstrates ordinary `delegatecall` and is not treated as an EIP-7702 test.

**Local-test limitation:** These tests use Foundry's EIP-7702 cheatcode, not a broadcast set-code transaction or an Arbitrum network. In the current local test environment, clearing a delegation with a zero-address authorization causes the probe storage slot to read as zero after delegation is restored. The lifecycle test verifies code clearing and re-delegation but does not assert storage continuity across that transition. Verify that edge case against a spec-compliant client before relying on it. Local tests do not establish Arbitrum activation, wallet/RPC support, or production deployment behavior.

## Development Status

This repository contains the smart contract implementation and its Foundry test suite.

Live deployment, production relayer integration, and end-to-end transaction execution are separate integration steps.

## License

MIT
