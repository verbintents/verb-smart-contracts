# Day 29 — Arbitrum Testnet Validation

## 1. Executive summary

**VERIFIED FROM REPOSITORY** — Verb's implementation is deployable as two contracts: `VerbExecutor`, then `DelegatedAdapter` constructed with the executor address. An EOA must separately authorize delegation to the adapter using EIP-7702. There is no initializer. The executor verifies owner and session authorizations using EIP-712 in the delegated EOA's context.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — ArbOS 40 Callisto includes EIP-7702. Arbitrum's network-upgrade status page records Callisto activation on Arbitrum Sepolia on 2025-05-06 and Arbitrum One on 2025-06-17. Official chain information lists chain IDs 421614 and 42161 and the supplied public Sepolia RPC URL.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — Official chain information lists chain ID 421614 for the supplied Sepolia RPC. A separate read-only `eth_chainId` request during this investigation returned `0x66eee` (421614); this did not test transaction submission.

**VERIFIED BY LOCAL NON-BROADCAST SIMULATION** — Foundry 1.10.1 with Solidity 0.8.39 compiled and ran `script/DeployVerb.s.sol:DeployVerb` successfully in a local simulation without an RPC URL or `--broadcast`. The script's deployment and runtime checks passed in that simulation. The printed addresses are simulation-only and are not deployed addresses.

**VERIFIED FROM THE CURRENT LOCAL COMPILER ARTIFACT** — With the settings in `foundry.toml`, `DelegatedAdapter` runtime bytecode is 125 bytes and the compiler artifact lists the executor immutable at byte offset 18 with length 32. The script's expected length, offset, and immutable width match that artifact.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — No contracts have been deployed to Arbitrum Sepolia and no transactions have been broadcast. In particular, the endpoint's acceptance of type-0x04 transactions, wallet signing/submission compatibility, live deployed bytecode, delegation, delegated storage behavior, and end-to-end execution remain untested.

**PREVIOUSLY REPORTED LOCAL TEST RESULT** — The prior Day 29 investigation recorded `forge test -vv` as 132 passing tests, 0 failures, and 0 skipped. The EIP-7702 coverage uses Foundry's `vm.signAndAttachDelegation` cheatcode; it is not evidence of live Arbitrum compatibility. Tests were not rerun as part of this document update. The repository README describes the implementation as a proof of concept, not production-ready.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — The repository and official activation records support proceeding to controlled Sepolia integration testing, but do not establish production readiness. Complete the live checklist and separate production/security review before production deployment.

## 2. Arbitrum support and network details

**VERIFIED FROM OFFICIAL DOCUMENTATION** — [ArbOS 40 Callisto release notes](https://docs.arbitrum.io/run-a-node/arbos-releases/arbos40) explicitly list “EIP-7702: Set EOA Account code.”

**VERIFIED FROM OFFICIAL DOCUMENTATION** — The [Arbitrum network-upgrade status page](https://docs.arbitrum.foundation/network-upgrades) marks ArbOS 40 Callisto “Approved & executed” and gives these activation records:

| Network | Chain ID | Callisto activation recorded by Arbitrum |
|---|---:|---|
| Arbitrum Sepolia | 421614 | 2025-05-06 14:54:45 UTC |
| Arbitrum One | 42161 | 2025-06-17 22:56:23 UTC |

**VERIFIED FROM OFFICIAL DOCUMENTATION** — The [Arbitrum chain information page](https://docs.arbitrum.io/chain-info) lists:

| Network | Official public RPC | Chain ID | Explorer |
|---|---|---:|---|
| Arbitrum Sepolia | `https://sepolia-rollup.arbitrum.io/rpc` | 421614 | [Sepolia Arbiscan](https://sepolia.arbiscan.io/) |
| Arbitrum One | `https://arb1.arbitrum.io/rpc` | 42161 | [Arbiscan](https://arbiscan.io/) |

The same page warns that the public RPC has no uptime, latency, or rate-limit guarantees and does not support WebSocket. Use a provider with an appropriate service level for production.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — The protocol upgrade being active does not prove that a particular RPC provider or wallet accepts and submits EIP-7702 type-0x04 transactions. The read-only chain-ID probe did not test transaction submission.

## 3. Repository-specific deployment architecture

**VERIFIED FROM REPOSITORY** — Relevant implementation and configuration:

- [`VerbExecutor.sol`](../src/account/VerbExecutor.sol) has a no-argument constructor that initializes the EIP-712 name/version to `Verb` / `1`. It has no initializer function. Owner, session, and batch authorization paths check the supplied chain ID against `block.chainid`.
- [`DelegatedAdapter.sol`](../src/account/DelegatedAdapter.sol) takes one constructor argument, a nonzero `VerbExecutor` address, and embeds it as an immutable. Its fallback delegates calls to that executor.
- Under EIP-7702, the EOA delegates to the adapter. The adapter then `delegatecall`s the executor, so the EOA is `address(this)` and its storage is used for Verb state.
- OpenZeppelin EIP-712 runs in this delegated context. The domain verifying contract is the delegated EOA, not the executor or adapter. The domain chain ID is the execution chain ID.
- Production Solidity sources contain no hardcoded Arbitrum chain ID. Chain-specific authorization is supplied at runtime.
- [`foundry.toml`](../foundry.toml) sets Solidity 0.8.39, optimizer enabled with 200 runs, and `via_ir = true`.
- [`script/DeployVerb.s.sol`](../script/DeployVerb.s.sol) is the current Verb-specific deployment script in the worktree. It reads `PRIVATE_KEY` using `vm.envUint`, starts broadcasting, deploys `VerbExecutor`, then deploys `DelegatedAdapter` with the executor address, and stops broadcasting. These are two separate contract-creation transactions, not one atomic deployment. After `vm.stopBroadcast()`, the script checks that both addresses have code and are distinct, and validates the adapter runtime against the compiled template after inserting the executor immutable. These checks run against Foundry's script execution/simulation state; they are not independent post-broadcast RPC verification. The script expects a 125-byte runtime and a zero-filled 32-byte immutable reference at offset 18; the current local compiler artifact confirms those values.
- The deployment script is present but untracked in the worktree at the time of this update. Ensure the intended script is included in the reviewed release checkout before relying on it. The repository has no Verb-specific network alias or RPC configuration.
- `DeployVerb` emits its Solidity events after `vm.stopBroadcast()`. Those script-level events are not events in either on-chain deployment transaction; use transaction receipts and verified code for deployment evidence.

**VERIFIED FROM REPOSITORY** — Expected deployment order:

1. Deploy `VerbExecutor`.
2. Deploy `DelegatedAdapter` with the deployed executor address.
3. Have each account EOA sign an EIP-7702 authorization designating the adapter.
4. Call the delegated EOA with an EIP-712-authorized Verb operation.

Deploy separate executor and adapter instances per chain. Do not copy addresses from one chain to another; no deployment address or result is known from this investigation.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — EIP-7702 uses a persistent delegation indicator of `0xef0100 || delegated_address`; the authorization tuple can be chain-scoped, and a zero address can clear delegation. The EIP-7702 authorization is distinct from Verb's EIP-712 authorization.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — The deployed adapter's immutable executor address, verified source/bytecode match, actual EOA designation, and runtime EIP-712 domain must be inspected on Sepolia.

## 4. Prerequisites and deployment order

**VERIFIED FROM REPOSITORY** — No account initialization or post-deployment owner setup is required by these contracts. The EOA itself is the account identity; owner authorization is verified by recovering the EOA address. The adapter constructor rejects a zero executor address.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — The Arbitrum Sepolia deployment requires test ETH for the transaction sender. Arbitrum's [Foundry quickstart](https://docs.arbitrum.io/build-decentralized-apps/quickstart-create-a-token) documents the testnet RPC, chain ID, and Foundry deployment/verification workflow.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — Before deployment, select a dedicated disposable test deployer and test authority, confirm the deployer is on chain 421614, and fund it with test ETH. Do not use a production wallet or reusable production authorization for the first test. `DeployVerb` requires `PRIVATE_KEY` in its process environment. Environment variables can still be read by processes running under the same user, so use a dedicated disposable testnet account and do not run with shell tracing enabled. The RPC URL is supplied to Forge on the command line.

### Separate local validation, simulation, and deployment

**Local build and tests** — From the repository directory in WSL Bash:

```bash
forge build
forge test -vv
```

The prior investigation recorded 132 passing tests; this document update did not rerun the suite.

**Local deployment-script simulation (no RPC and no broadcast)** — With `PRIVATE_KEY` available in the local environment, run:

```bash
forge script script/DeployVerb.s.sol:DeployVerb
```

This command runs the script against Foundry's local simulation. It does not submit transactions. The successful local simulation recorded above verifies the script's local deployment flow and bytecode check only; its displayed addresses are not Sepolia addresses.

**Read-only Sepolia preflight** — Set the RPC URL and confirm the chain ID and deployer funding before any approved broadcast:

```bash
export ARB_SEPOLIA_RPC_URL="https://sepolia-rollup.arbitrum.io/rpc"
cast chain-id --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast balance "$DEPLOYER_ADDRESS" --rpc-url "$ARB_SEPOLIA_RPC_URL"
```

**Actual Sepolia deployment — operator action only, not performed here.** After explicit approval, and only after reviewing the local build/simulation and the selected test deployer, use the script itself. It deploys the executor first and the adapter second. Its `vm.envUint("PRIVATE_KEY")` means this script invocation does not use `--account`/`FOUNDRY_KEYSTORE_ACCOUNT`:

```bash
unset PRIVATE_KEY
trap 'unset PRIVATE_KEY' EXIT
if ! read -rsp "Enter the disposable Sepolia deployer private key: " PRIVATE_KEY; then
  printf '\nFailed to read PRIVATE_KEY.\n' >&2
  exit 1
fi
printf '\n'
export PRIVATE_KEY

forge script script/DeployVerb.s.sol:DeployVerb \
  --rpc-url "$ARB_SEPOLIA_RPC_URL" \
  --chain 421614 \
  --broadcast

deployment_status=$?
unset PRIVATE_KEY
trap - EXIT
if [ "$deployment_status" -ne 0 ]; then
  printf 'Deployment command failed; inspect transaction receipts and chain state before proceeding.\n' >&2
  exit "$deployment_status"
fi
```

The silent `read -rsp` prompt does not echo the key, and the key is not printed by these commands. Do not add `echo "$PRIVATE_KEY"`, enable `set -x`, or place the key in command history or a file. The `EXIT` trap unsets the variable if the shell exits early; on normal completion it is explicitly unset immediately after the Forge command. This reduces exposure but does not make an environment variable inaccessible to same-user processes.

The command above is a documented future procedure; it was not run. `--broadcast` sends the recorded contract-creation transactions. The executor and adapter creations are separate transactions: if the executor transaction succeeds and the adapter transaction fails, the executor remains deployed and its deployment gas is spent. Record the executor transaction hash, receipt, deployed address, and deployer nonce from the broadcast output; then independently inspect its receipt and code using a trusted RPC. Also record and inspect the adapter transaction result, if one was submitted. Do not assume rollback or blindly rerun the script, which would attempt to deploy a new executor. The script provides no partial-deployment recovery procedure; review the receipts, current code, and deployment state with an operator/reviewer before deciding how to proceed. Do not invent a recovery command.

The script's code and immutable checks after `vm.stopBroadcast()` inspect Foundry's script execution/simulation state. They are not independent post-broadcast RPC checks and do not prove that both transactions were included or remain deployed. After broadcast, separately query both transaction receipts and run `cast code` for the executor and adapter. Verify each runtime against the intended build, and independently decode the adapter's executor immutable (runtime bytes at offset 18, length 32) and compare the embedded executor address with the executor address from its successful receipt. Also inspect the adapter creation transaction's constructor argument. The script's post-`vm.stopBroadcast()` events are not on-chain deployment events.

**Source verification after deployment** — Load `ARBISCAN_API_KEY` from a local secret store; do not place it in the repository. This uses Etherscan's v2 API endpoint; confirm current explorer configuration and the installed Foundry options before use:

```bash
VERIFIER_URL="https://api.etherscan.io/v2/api?chainid=421614"
forge verify-contract --chain 421614 --verifier etherscan \
  --verifier-url "$VERIFIER_URL" --etherscan-api-key "$ARBISCAN_API_KEY" \
  "$EXECUTOR" src/account/VerbExecutor.sol:VerbExecutor --watch

forge verify-contract --chain 421614 --verifier etherscan \
  --verifier-url "$VERIFIER_URL" --etherscan-api-key "$ARBISCAN_API_KEY" \
  --constructor-args "$(cast abi-encode 'constructor(address)' "$EXECUTOR")" \
  "$ADAPTER" src/account/DelegatedAdapter.sol:DelegatedAdapter --watch
```

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — Local build/test/simulation does not establish live RPC acceptance, wallet signing/submission compatibility, type-0x04 transaction support, or any Arbitrum Sepolia deployment result.

## 5. Wallet and RPC compatibility requirements

**VERIFIED FROM REPOSITORY** — The account execution interface accepts a signed EIP-712 authorization as calldata. The relevant type is `Authorization(address account,address target,uint256 value,bytes32 calldataHash,uint256 nonce,uint256 validAfter,uint256 validUntil,uint256 chainId)`. Its EIP-712 domain uses `Verb`, version `1`, the active chain, and the delegated account as verifying contract.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — MetaMask documentation describes `eth_signTypedData_v4` for EIP-712 signing. That documents typed-data signing only; it is not evidence that a specific MetaMask version, browser extension, hardware-wallet combination, or provider supports EIP-7702 authorization signing or type-0x04 submission.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — viem documents `prepareAuthorization`, `signAuthorization`, and EIP-7702 transaction authorization-list handling. This is a client-library capability, not proof of wallet-provider compatibility.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — A wallet/provider must support all of the following on Arbitrum Sepolia:

1. Sign an EIP-7702 authorization tuple for the correct adapter and current EOA nonce.
2. Scope the authorization to chain ID 421614 (not chain ID zero).
3. Submit a type-0x04 transaction carrying an authorization list, either from the account itself or from a separate relayer.
4. Sign Verb's separate EIP-712 typed data with the exact account, chain, target, value, calldata hash, nonce, and validity fields.
5. Display the delegation target and execution intent accurately enough for the user to verify them.

An application should test the wallet API and RPC path independently. Do not infer EIP-7702 support from EIP-712 support.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — The official public Arbitrum RPC table lists the provided Sepolia endpoint and chain ID 421614. A separate read-only query to that endpoint returned `0x66eee` during this investigation.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — Required ordinary JSON-RPC reads include `eth_chainId`, `eth_getTransactionCount`, `eth_getCode`, `eth_getBalance`, `eth_call`, `eth_estimateGas`, `eth_getTransactionByHash`, and `eth_getTransactionReceipt`. The RPC and wallet must also accept the EIP-7702 type-0x04 envelope and authorization list. No type-0x04 transaction was constructed or submitted here.

### Direct payment and sponsorship

**VERIFIED FROM REPOSITORY** — `executeAuthorized` and related signed execution methods are callable by an arbitrary submitter; the signed authorization, not a relayer allowlist, authorizes the operation. Tests cover permissionless submission locally.

**VERIFIED FROM OFFICIAL DOCUMENTATION** — EIP-7702 allows an account other than the authority to submit a transaction containing the authority's signed authorization. The transaction sender pays the transaction gas.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — The repository does not include a production relayer service, paymaster, gas reimbursement, sponsorship policy, or wallet integration. A relayer can submit a valid signed operation and pay its transaction gas, but Verb does not compensate it or guarantee ordering, inclusion, or liveness.

## 6. Arbitrum Sepolia deployment and inspection procedure

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — After an operator explicitly approves a test deployment:

1. Build and run the local test suite. Confirm `cast chain-id --rpc-url ...` returns 421614 and verify the deployer's test ETH balance.
2. Deploy `VerbExecutor`, then `DelegatedAdapter(executorAddress)` using the script. These are separate transactions; record the executor transaction hash, receipt, and address before treating the adapter deployment as complete.
3. Independently query both transaction receipts and `cast code` for the executor and adapter. The script's post-`vm.stopBroadcast()` checks run against Foundry's script execution/simulation state and are not post-broadcast RPC verification. Verify each runtime bytecode against the local build, inspect the adapter constructor argument, and confirm the immutable at runtime offset 18/length 32 embeds the intended executor address.
4. Sign a chain-specific EIP-7702 authorization for the test EOA to designate the adapter, using the EOA's current EIP-7702 authorization nonce. Include it in a type-0x04 transaction.
5. Inspect the transaction and receipt. Confirm the transaction type is `0x04`, the authorization list points to the intended adapter and chain, and the receipt status is successful.
6. Query the EOA's code. Confirm the returned designation is the 23-byte `0xef0100 || adapterAddress` value. Also inspect the resolved implementation address and adapter/executor bytecode separately.
7. Query `eip712Domain()` through the delegated EOA. Confirm name `Verb`, version `1`, chain ID 421614, and verifying contract equal to the EOA.
8. Test execution with a separately deployed benign target such as [`Counter.sol`](../src/Counter.sol). Sign an EIP-712 authorization for `Counter.increment()`, submit it from a different test account, and confirm the counter changes once and the Verb owner nonce advances once.
9. Repeat the same operation with an altered target, calldata, chain ID, or nonce and confirm it fails without unintended target/account state changes.
10. Optionally test session registration and session execution with a disposable session key. Confirm exact target/selector policy, session nonce, revocation, and ETH accounting; do not infer ERC-20 spending limits from the ETH limits.
11. Test clearing delegation using a separately signed EIP-7702 authorization to the zero address. Confirm the EOA code clears, then re-delegate and inspect both code and existing Verb storage.

Read-only inspection examples (replace the address and transaction placeholders):

```bash
cast chain-id --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast code "$EXECUTOR" --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast code "$ADAPTER" --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast code "$ACCOUNT" --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast tx "$TX_HASH" --rpc-url "$ARB_SEPOLIA_RPC_URL"
cast receipt "$TX_HASH" --rpc-url "$ARB_SEPOLIA_RPC_URL"
```

These are inspection commands only; they do not submit transactions.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — EIP-7702 processes valid delegation authorizations before transaction execution; a later execution revert does not undo a processed delegation. Treat delegation setup/clear as an independently persistent state change and inspect the receipt and account code even if the transaction's execution portion fails.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — The repository's local lifecycle test checks clearing/redelegation but does not establish account-storage continuity across that transition. The README notes a local Foundry behavior in which a probe storage value reads as zero after clearing and re-delegating. The EIP-7702 specification's clear operation resets code; validate storage behavior against the actual Arbitrum network before relying on preserved Verb state.

## 7. Wallet and execution test plan

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — Run the following in a disposable test account and retain transaction hashes, signed-field descriptions, receipts, and before/after state:

| Test | Expected observation |
|---|---|
| Sign delegation for adapter, chain ID 421614 | Wallet shows the intended authority/adapter and signs a chain-scoped authorization. |
| Submit type-0x04 transaction through selected provider | Provider accepts it; transaction is indexed with type `0x04` and authorization list. |
| Read EOA code after delegation | Code is the EIP-7702 delegation indicator for the deployed adapter. |
| Read EIP-712 domain through EOA | `Verb`, `1`, chain 421614, verifying contract = delegated EOA. |
| Submit a valid owner-signed call via a separate relayer | Exactly the signed target call executes; account owner nonce advances once. |
| Replay the same signed operation | Rejected due to nonce/replay protection; no second target effect. |
| Alter target, calldata, value, account, chain ID, or signature | Rejected; no unintended effect. |
| Execute a two-call signed batch | Calls execute in signed order; any failing call rolls the batch back atomically. |
| Register, use, then revoke a session | Allowed session operation succeeds before revocation; revoked key cannot execute. |
| Clear and reapply delegation | Code transitions as expected; inspect whether prior Verb storage remains usable. |
| Wallet rejection, network switch, stale nonce, or dropped transaction | UI/provider reports the failure and can safely recover without reusing stale signatures. |

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — MetaMask and any other wallet/provider must be tested separately for the exact extension/app version, browser/mobile platform, hardware signer if applicable, and Arbitrum Sepolia transaction path. A test with one wallet does not establish compatibility for others.

## 8. Security and operational checklist

- **VERIFIED FROM REPOSITORY** — Verb binds owner/session authorizations to the delegated account and supplied chain ID; methods compare the supplied value to `block.chainid`. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Confirm the wallet signs the live chain's correct EIP-712 domain and the relayer submits it to the intended account.
- **VERIFIED FROM OFFICIAL DOCUMENTATION** — EIP-7702 authorization chain ID zero is valid on all chains. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Use 421614 for Sepolia and 42161 for One; reject chain ID zero for deployment authorization to avoid cross-chain delegation reuse.
- **VERIFIED FROM REPOSITORY** — The account has no initializer, and session/owner state uses dedicated namespaced slots. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Check code and state before any redelegation or executor upgrade; persistent EOA storage and a new implementation's storage expectations must be treated as an upgrade/migration concern.
- **VERIFIED FROM OFFICIAL DOCUMENTATION** — An EIP-7702 authorization can be submitted by another transaction sender; the EOA's signature authorizes the delegation. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — A third party may submit a signed delegation before the intended submitter. There is no initializer to seize, but test that early delegation alone cannot execute an unsigned Verb action.
- **VERIFIED FROM REPOSITORY** — The EOA key controls both the EIP-7702 delegation authorization and owner EIP-712 signatures. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Define a recovery procedure for compromised keys, mistaken adapters, and delegation clearing; contract-level session revocation cannot protect against a compromised owner key.
- **VERIFIED FROM REPOSITORY** — Session ETH limits account for direct ETH value, not ERC-20 amounts, gas, indirect ETH effects, or arbitrary target semantics. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Do not present session selector restrictions as proof that an arbitrary target is safe or that existing token allowances are constrained.
- **VERIFIED FROM REPOSITORY** — Local tests cover delegated context, storage isolation, replay rejection, reentrancy, batches, and rollback. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Confirm these behaviors on Arbitrum; local EVM coverage does not establish live chain, wallet, RPC, gas, or sequencer behavior.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Review the final deployed bytecode, verified source, adapter's immutable executor, transaction authorization list, calldata, and explorer records with a second reviewer before any real-asset use.

## 9. Known limitations and unresolved questions

- **VERIFIED FROM CURRENT WORKTREE** — `script/DeployVerb.s.sol` is the current two-contract deployment script and has succeeded in local non-broadcast simulation. It is untracked in the current worktree, so confirm it is present in the reviewed deployment checkout. The README project tree still lists only `Counter.s.sol`; update that separately if repository-wide documentation consistency is required.
- **VERIFIED FROM LOCAL COMPILER ARTIFACT** — Under the current `foundry.toml` settings, the adapter runtime is 125 bytes and its executor immutable reference is offset 18, length 32. The script also checks that the template reference bytes are zero before inserting the executor address.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — The successful local simulation does not establish live deployment, live bytecode, RPC compatibility, wallet compatibility, or type-0x04 support. No live deployment has happened.
- **VERIFIED FROM SCRIPT STRUCTURE** — The two creations are separate transactions, not atomic. A successful executor deployment remains on chain if adapter creation fails. `DeployVerb` has no partial-deployment recovery procedure; inspect receipts and deployed code before deciding whether or how to continue.
- **NOT AN INDEPENDENT LIVE CHECK** — The script's code and immutable checks after `vm.stopBroadcast()` run in Foundry's script execution/simulation state. Post-broadcast RPC receipt, code, and constructor/immutable binding checks remain required.
- **VERIFIED FROM SCRIPT INTERFACE** — `PRIVATE_KEY` is read by `vm.envUint` and must be available to the Forge process. A same-user process may access environment variables; use a dedicated disposable testnet account and unset the variable after use.
- **VERIFIED FROM REPOSITORY** — `DelegatedAdapter` is permanently bound to its executor implementation. A replacement implementation requires a new adapter and a new EIP-7702 delegation authorization.
- **VERIFIED FROM OFFICIAL DOCUMENTATION** — Arbitrum's public RPC has no uptime or rate-limit guarantees. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Confirm the chosen provider's type-0x04 transaction, authorization-list, receipt, and delegation-code behavior.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Confirm wallet UX, EIP-7702 signing APIs, chain switching, self-sponsored versus relayed submission, hardware-wallet support, and failure recovery.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Confirm storage state across clearing/redelegation; do not rely on the current Foundry cheatcode behavior as a live-network guarantee.
- **VERIFIED FROM REPOSITORY** — ETH spending limits do not impose ERC-20 spending limits. Selector permission does not prove the semantic safety of arbitrary targets. Existing token allowances and indirect protocol effects remain outside direct ETH accounting.
- **PREVIOUSLY REPORTED LOCAL TEST RESULT** — README records 132 passing tests at the Day 28 checkpoint, and the prior Day 29 investigation recorded the same result. Tests were not rerun during this document update. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Neither result proves compatibility with live Arbitrum or any wallet.

## 10. Arbitrum One production-readiness checklist

Do not treat Sepolia success alone as a production approval.

- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Repeat deployment, delegation, execution, replay, batch, session, revocation, clear/redelegate, and storage-continuity checks on Arbitrum One using chain ID 42161 and a reviewed production wallet/RPC provider.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Independently verify source and bytecode, constructor arguments, adapter-to-executor binding, EIP-712 domain, and type-0x04 authorization chain scope on One.
- **VERIFIED FROM REPOSITORY** — The current README labels the implementation a proof of concept, not production-ready. **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Complete a production security audit, deployment review, incident/recovery plan, monitoring plan, and target-specific threat assessment.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Define relayer trust, sponsorship economics, transaction-ordering policy, rate limiting, observability, and RPC failover; none is provided by the Solidity repository.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Test user confirmation and recovery for delegation changes and clearing, hardware wallet compatibility, and signer loss scenarios.
- **NOT YET VERIFIED — REQUIRES LIVE TESTING** — Establish limits for target allowlisting, session-key lifecycle, token approvals/allowances, and indirect effects before enabling real assets.

## What must actually happen on Arbitrum Sepolia before Day 29 is fully validated

1. Deploy and verify `VerbExecutor` and `DelegatedAdapter`; record their real addresses and receipts.
2. Use a compatible wallet or signer to create a chain-421614 EIP-7702 authorization and submit a type-0x04 transaction through the intended RPC/relayer.
3. Verify the EOA's delegation indicator, the adapter's executor binding, and the EIP-712 domain via live reads.
4. Execute and replay a signed `Counter.increment()` operation; verify the first succeeds once and replay fails without a second effect.
5. Exercise at least one invalid authorization, an atomic batch, and session registration/use/revocation on-chain.
6. Clear and reapply delegation, then verify both code and stored Verb state on the actual network.
7. Repeat the wallet and provider path for every wallet/platform combination intended to be supported, and retain the evidence for review.

**NOT YET VERIFIED — REQUIRES LIVE TESTING** — Until these steps are executed and reviewed, Day 29 is an investigation and test plan, not completed testnet validation.

## Sources

- [Arbitrum ArbOS 40 Callisto release notes](https://docs.arbitrum.io/run-a-node/arbos-releases/arbos40)
- [Arbitrum network-upgrade status](https://docs.arbitrum.foundation/network-upgrades)
- [Arbitrum chain information and public RPCs](https://docs.arbitrum.io/chain-info)
- [Ethereum EIP-7702 specification](https://eips.ethereum.org/EIPS/eip-7702)
- [Arbitrum Foundry deployment quickstart](https://docs.arbitrum.io/build-decentralized-apps/quickstart-create-a-token)
- [viem EIP-7702 authorization preparation](https://viem.sh/docs/eip7702/prepareAuthorization)
- [MetaMask typed-data signing documentation](https://docs.metamask.io/metamask-connect/evm/guides/sign-data/)
