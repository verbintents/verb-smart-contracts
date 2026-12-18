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

## Stateful Invariants

`test/account/SessionInvariant.t.sol` uses bounded, signed handler actions to check owner/session nonce monotonicity, session spending bounds, revocation and execution-policy enforcement, owner-only management, and rollback after failed owner, session, and batch executions. Foundry runs these invariants with 32 runs and depth 16. These tests are regression checks, not formal verification or a complete security audit.

## Swap Authorization PoC

`executeSwapAuthorized()` accepts an owner EIP-712 signature binding the delegated account, router, input/output tokens, input amount, minimum output, shared owner nonce, validity window, and chain ID. It calls the project-defined `IVerbSwapRouter.swapExactInput` interface; this does not imply integration with any particular DEX. The recipient is fixed to the delegated account, the router deadline is the signed `validUntil`, and the account checks the actual output-token balance increase against the signed minimum. The input-token allowance is temporarily set to the signed amount and the prior allowance is restored afterward.

The swap tests use local mock tokens and a mock router only. The signed `amountIn` caps the temporary allowance; a router may consume less and still succeed if the output balance increase meets `amountOutMin`. Positive rebases during the router call also contribute to that balance increase, while negative rebases reduce it. The owner must trust the signed router and token contracts; balance-based checks cannot make a malicious token truthful, quote prices, or guarantee execution quality beyond the signed minimum. No live router address, deployment, or transaction is included.

## Relayer and Sponsorship PoC

Owner-signed execution remains permissionless: a relayer can submit the signed operation, while its signed `value` is transferred from the delegated account. `test/account/RelayerSponsorship.t.sol` demonstrates this separation locally. Foundry unit tests do not charge transaction gas to the relayer, so they do not prove gas reimbursement or real network sponsorship. The repository has no production relayer service, paymaster, reimbursement policy, or inclusion guarantee.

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
│   │   ├── SessionInvariant.t.sol
│   │   ├── SessionKey.t.sol
│   │   ├── Reentrancy.t.sol
│   │   ├── RelayerSponsorship.t.sol
│   │   ├── SwapAuthorization.t.sol
│   │   └── TokenExecution.t.sol
│   └── Counter.t.sol
├── script/
│   ├── Counter.s.sol
│   └── DeployVerb.s.sol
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
- Native ETH and ERC-20 transfers, including SafeERC20 return conventions, transfer failures, replay, and token callbacks.
- Owner-authorized atomic batches, including EIP-712 field binding, ordered return data, rollback, and reentrancy.
- Owner-authorized ERC-20 approval and `transferFrom` return-value handling, zero-first approvals, failure rollback, and session rejection of direct ERC-20 `transfer`, `approve`, and `transferFrom` selectors.
- Day 26 advanced session-key security boundaries: inclusive `validAfter` / `validUntil` behavior, exact per-transaction and remaining-cumulative ETH limits, malformed signatures, cross-account authorization isolation, nonce replay fuzzing, and bounded cumulative-spending fuzzing.
- Day 28 session signature hardening for high-`s` malleability, invalid recovery values and malformed lengths; target/selector and malformed calldata behavior; cumulative limits during callbacks; and rollback when a successful nested execution is followed by an outer revert.
- Stateful session and batch invariants using bounded authorized and failing actions.
- Day 27 signed swap binding, exact temporary approvals, actual-output slippage enforcement, expiry, chain separation, replay rejection, router failure rollback, and reentrancy rejection, all with local mocks.
- Day 28 local relayer submission demonstrating that operation value comes from the delegated account; network gas sponsorship is not simulated.

**Current test status:** 189 tests passed, 0 failed, 0 skipped.

### Test Organization

- `test/account/DelegatedAccount.t.sol` currently covers delegated execution and EIP-712 owner authorization, including nonce, chain, and validity checks. Keep that coverage rather than duplicating it in a new authorization or nonce suite; split it only if it becomes difficult to navigate.
- `test/account/SessionKey.t.sol` owns session registration, execution permissions, revocation, per-session nonces, and the existing ETH spending-limit tests.
- `test/account/SessionInvariant.t.sol` checks stateful session and batch invariants.
- `test/account/Reentrancy.t.sol` covers callback behavior and nested authorized execution.
- `test/account/TokenExecution.t.sol` covers the single-call ETH and ERC-20 transfer paths.
- `test/account/SwapAuthorization.t.sol` covers the isolated signed swap flow with local mocks.
- `test/account/RelayerSponsorship.t.sol` documents the limits of the local relayer sponsorship proof of concept.
- `test/account/BatchExecution.t.sol` covers owner-authorized batch hashing, ordered execution, atomic rollback, and callback behavior.
- If account-wide spending limits are added separately from session limits, use a dedicated `SpendingLimits.t.sol`; do not duplicate the current session-limit cases.
- Keep shared account signing/delegation helpers in reusable test bases or harnesses rather than adding parallel copies.

## Security Considerations

**Proof of concept only — not production-ready.** Focused tests now cover reentrant callbacks, nonce handling, nested authorized execution, failed-call rollback, and permissionless relaying. Separately signed next-nonce authorizations may execute during callbacks. Session-key ETH limits account only for direct ETH value sent by successful session-authorized calls; they do not constrain indirect effects or ERC-20 movements. Arbitrary target behavior and relayer ordering and liveness remain risks.

`SECURITY_THREAT_MODEL.md` is a historical assessment that predates the session, batch, token, invariant, swap, and relayer PoC additions; its implementation-status statements do not describe the complete current codebase. This README summarizes the current PoC boundaries but is not a full security audit.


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

### Day 26 — Advanced Session-Key Security Testing

Advanced session-key tests add adversarial coverage for the remaining authorization and policy boundaries:

- Validity boundaries follow the implementation semantics: `block.timestamp == validAfter` and `block.timestamp == validUntil` execute successfully; immediately before `validAfter` and immediately after `validUntil` revert.
- A signed authorization for one delegated account cannot execute successfully against a second delegated account, and session policies remain isolated by account storage.
- Exact per-transaction limits and exact remaining-cumulative limits execute successfully. One wei above the remaining cumulative limit reverts without changing nonce or spending state.
- Empty and malformed session signatures revert as invalid signatures without updating session state.
- Fuzz tests verify that replayed or mismatched session nonces do not consume or advance the active nonce, and that two bounded ETH executions cannot drive cumulative spending above a configured limit.

Existing unit coverage already verifies replayed authorizations, incorrect session keys and signers, altered value/calldata/target inputs, revocation and stale authorizations, target/selector restrictions, management-call restrictions, failed-call rollback, reentrancy, ERC-20 transfer/approval restrictions, and live spending-limit updates. The selector check is a calldata-signature discriminator, not a complete semantic policy: only the exact registered first-four-byte selector and target are enforced, with the explicit current implementation restrictions for ERC-20 transfer and approval and account-management selectors.

**Remaining limitations:** Session ETH limits cover only direct `msg.value` delivered to the external target by a successful session call. They do not infer or constrain ERC-20 movement, protocol liabilities, nested or indirect ETH effects, oracle risk, malicious target behavior, or unrelated arbitrary-call semantics. The session PoC does not provide formal verification or a production security audit. Revocation and nonce/policy updates are tested locally in the delegated-account model; production key custody, relayer liveness, gas policy, upgrade controls, and target-specific allowances require separate operational review.

### Day 28 — Advanced Session-Key Security Test Hardening

Additional Foundry tests use the repository's OpenZeppelin ECDSA verification path to reject mathematically malleable high-`s` signatures, invalid `v` recovery values, and malformed signature lengths without consuming session state; a canonical signature still executes. Selector tests exercise the same selector on different target addresses, empty and short calldata, and a selector-valid but ABI-malformed call that reverts without retaining nonce or spending changes. Callback tests show that the outer session spend is visible to a nested next-nonce call, cumulative spending remains capped, and a later outer revert rolls back a successful nested execution and both calls' state.

These are local behavioral tests, not proofs of semantic target safety. ETH limits do not impose ERC-20 spending limits. Selector permissions constrain a target address and the first four calldata bytes but do not establish that arbitrary target behavior is safe. Existing token allowances and indirect protocol effects remain outside direct ETH accounting. Local Foundry tests do not establish live Arbitrum activation, wallet or RPC compatibility, or production deployment behavior.

### Day 21 — Nonce Management and Intent Execution

Owner authorizations use a dedicated storage slot that is zero-initialized independently for each delegated authority. Session policies are stored separately in a namespaced slot and keyed by session key; their nonce sequences are independent from the owner nonce and from other delegated accounts. Revocation does not reset session nonce or spending state, and a previously registered key cannot be registered again.

Both owner and session execution require the exact current nonce and advance it before making the external target call. A repeated authorization therefore fails, including during a callback. A separately signed authorization using the next nonce may execute reentrantly; this remains intentional behavior. If target execution reverts, the entire transaction rolls back, including nonce and session spending updates. Any relayer may submit an authorization, but cannot alter its signed account, target, value, calldata, nonce, validity window, or chain. The first successful submission consumes that nonce; permissionless submission does not guarantee inclusion or ordering.

`executeAuthorized()` returns the target's return data and bubbles target revert data. Day 21 tests add owner same-authorization callback replay rejection, explicit nonce-preservation assertions for rejected authorizations, and successful target return-data forwarding. Existing session tests continue to cover independent nonces, account isolation, revocation, replay, and failed-call rollback.

These are local Foundry results, not evidence of live relayer behavior or production deployment readiness.

### Day 22 — Native ETH and ERC-20 Transfers

Native ETH transfers use the existing signed call path: the recipient is the authorization target, the ETH amount is its signed `value`, and the calldata hash covers the exact call data. Transfers spend the delegated account's existing ETH balance; this change adds no deposit or funding path.

The owner execution path recognizes the canonical `IERC20.transfer(address,uint256)` selector and dispatches it through OpenZeppelin `SafeERC20.safeTransfer`. The token contract is the signed target; the recipient and token amount are encoded in the signed calldata hash, with signed ETH value set to zero. The call requires the standard 68-byte encoding. A call using the transfer selector with extra calldata or nonzero ETH value is rejected. Other target calls continue through the existing low-level call path. Successful safe transfers return ABI-encoded `true` from the executor, including for tokens that return no data.

`SafeERC20` accepts standard `true` returns and no-return tokens with code, and reverts on `false`, invalid nonempty return data, missing token code, or a token revert. Nonces (and session spending state) are advanced before the external interaction; a failed transfer reverts the entire transaction and restores all state. Token callbacks can reenter, but the same authorization is rejected after its nonce is consumed; separately signed fresh-nonce execution remains possible.

**Session-key restrictions:** `executeSessionAuthorized` rejects the standard ERC-20 `transfer(address,uint256)`, `approve(address,uint256)`, and `transferFrom(address,address,uint256)` selectors with their corresponding `SessionERC20*Unsupported` errors, before changing the session nonce or spending state. These restrictions apply only to session-authorized calls. Owner-authorized calls and batches retain their existing behavior.

**Other limitations:** Owner-authorized `transfer`, `approve`, and `transferFrom` use SafeERC20 return-value handling; approvals use `forceApprove` to support tokens requiring a zero-first allowance update. Specialized token batch methods remain ordinary target calls. The selector-based session restrictions do not prevent indirect token movement through another permitted target or nonstandard token methods, and session ETH limits do not account for ERC-20 amounts. Safe return-value handling does not establish that a token is trustworthy or that the recipient receives the nominal amount; fee-on-transfer, rebasing, malicious, and other nonstandard token behavior remains a risk. The adapter fallback remains nonpayable, so native transfers draw on the account balance rather than attached transaction value. All transfer tests are local Foundry tests; no live network or Arbitrum behavior is verified.

### Day 23 — Owner-Authorized Atomic Batch Execution

`executeBatchAuthorized()` accepts an ordered array of `(target, value, data)` calls and returns one return-data entry per successful call in the same order. It uses the existing `Verb` version `1` EIP-712 domain, owner signer, delegated-account context, chain check, validity window, and owner nonce storage. The existing single-call authorization type and signing format are unchanged.

The batch EIP-712 struct uses `BatchAuthorization(address account,bytes32 batchHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)`. Each call is first hashed as `keccak256(abi.encode(target, value, keccak256(data)))`. The ordered array of those fixed-size hashes is committed as `keccak256(abi.encode(callHashes))`; ABI encoding the dynamic array includes its length, so count, contents, values, calldata, and ordering are bound without packed encoding. The batch hash and authorization fields are then included in the EIP-712 struct hash.

The function rejects an empty batch, zero targets, and more than 10 calls. The initial maximum of 10 is a conservative limit to bound per-transaction call processing, calldata, and returned data; it is not a chain-specific gas guarantee and may need reevaluation before production. A valid batch consumes exactly one owner nonce before its first external call. Calls execute sequentially through the existing `_executeTargetCall`, so native ETH and canonical ERC-20 `transfer` keep their existing behavior. Session-authorized batch execution is not provided.

Execution is atomic: any target failure bubbles its revert data and reverts prior external effects and the nonce update. Reentering with the same batch authorization fails on the consumed nonce; a separately signed next-nonce authorization can execute during a callback, consistent with the existing execution model. Owner-authorized session-management calls retain their existing exact-call authorization guard.

Session registration and revocation remain available as an individual owner-authorized self-call through `executeAuthorized()`. They can also be included as management calls in `executeBatchAuthorized()`. Both paths use the same exact-calldata authorization guard: the executor records the hash of the authorized management calldata, and the management function requires `msg.sender == address(this)` and a matching calldata hash before consuming that authorization. Direct calls remain rejected, and an unconsumed authorization causes the execution to revert.

The adapter fallback is nonpayable. As with single-call execution, a batch cannot be funded by ETH attached by the submitter; each batch ETH value is paid from the delegated account's existing balance. A failed transfer or later call reverts earlier batch effects.

Foundry tests cover successful ETH and ERC-20 batches, multiple targets and ordered return data, mutations to every batch-content dimension, account/chain/validity/signature checks, nonce and replay behavior, empty/oversized/zero-target inputs, target and balance rollback, revert bubbling, callback execution, and batched session registration/revocation including management-guard consumption and rollback. These are local unit-test results only; no testnet, wallet, or Arbitrum behavior is established.

### Day 24 — Session Allowance Boundary

`executeSessionAuthorized()` rejects the standard `approve(address,uint256)` selector with `SessionERC20ApprovalUnsupported` and the standard `transferFrom(address,address,uint256)` selector with `SessionERC20TransferFromUnsupported` for every registered session target, before consuming a session nonce or updating direct-ETH spending. These are selector-based restrictions, not checks that the target is an ERC-20 contract; they can also reject non-token functions with the same selectors. The approval restriction prevents a session from using a direct standard token approval call to create a persistent allowance that could survive session revocation. The `transferFrom` restriction prevents direct session calls to that token selector. Both apply only to session-authorized calls; owner-authorized calls and owner-authorized batches retain their existing behavior.

This is deliberately narrow, not a general protection against indirect token movement. It does not reject nonstandard approval or transfer selectors, permit mechanisms, pre-existing allowances, or indirect token movement through protocol calls or other permitted contracts. ETH spending limits still account only for the signed native `value`; they do not measure token amounts or arbitrary protocol effects. Tests demonstrate rejection of direct approval and transferFrom selectors while an external/permitted spender can still use a pre-existing owner-granted allowance through its own call interface. Review token allowances independently and grant session targets only the authority the owner intends.

### Day 25 — Session ETH Spending-Limit Updates

The owner can update an existing, non-revoked session's `maxValuePerTransaction` and `maxCumulativeValue` through either `executeAuthorized()` or `executeBatchAuthorized()`. The update is an owner-only management call protected by the same exact-calldata self-call authorization guard as session registration and revocation. Direct calls and session-authorized attempts are rejected.

Both limits must be nonzero, the per-transaction limit cannot exceed the cumulative limit, and the new cumulative limit cannot be below the session's already-spent ETH. An update preserves `spent` and increments that session's nonce exactly once, invalidating previously signed but unused session authorizations without changing the session EIP-712 format. An exhausted session nonce prevents the update. A successful outer single authorization or batch still consumes its usual one owner nonce; a failed management call or later batch call reverts all corresponding changes.

These are direct native-ETH limits only. They do not measure ERC-20 amounts, existing allowances, nonstandard approvals, permit flows, or indirect protocol effects. Direct standard `approve` and `transferFrom` calls are rejected for sessions, but these selector restrictions do not provide generic token-spending protection.

## Development Status

This repository contains the smart contract implementation and its Foundry test suite.

Live deployment, production relayer integration, and end-to-end transaction execution are separate integration steps.

## License

MIT
