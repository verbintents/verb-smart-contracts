# Verb Security Threat Model

## Executive summary

This threat model describes the implementation in this repository as inspected on 2026-12-15. It covers the `DelegatedAdapter`, `VerbExecutor`, their Foundry tests, the repository configuration and README, and the Day 13 frontend signing notes. It is a design-level assessment, not a penetration test or a claim that any listed scenario has occurred.

The current execution path delegates an EOA to a thin adapter, which `delegatecall`s a fixed executor. The executor checks an EIP-712 signature from the account, account and chain binding, a validity interval, and a sequential nonce before making an arbitrary external call with the signed ETH value and calldata. The signature binds the target and calldata hash, but the executor does not restrict targets or calldata beyond rejecting the zero address. Several important protections therefore depend on the user's signing interface, wallet key security, and eventual deployment and relayer operations rather than on these contracts.

The contracts and tests provide meaningful authorization and replay checks, but they do not establish that a user understood the authorization, that a target is safe, or that a deployed adapter points to audited code. Production deployment, relayer submission, and transaction execution from the frontend are not implemented in the inspected repository. The findings below are risks to consider, not evidence of exploitable vulnerabilities.

The 14 scenarios are organized by STRIDE category. Severity reflects potential impact and is assessed separately from likelihood; T-05 and T-13 have context-dependent / not assessed likelihoods because deployment or operational evidence is unavailable.

## Scope and evidence

Reviewed implementation: `src/account/DelegatedAdapter.sol`, `src/account/VerbExecutor.sol`, `test/account/DelegatedAccount.t.sol`, `foundry.toml`, `README.md`, and `verb-app-ui/docs/day-13-frontend-eip712-signing.md`.

The target is the standalone `verb-smart-contracts` repository. The UI tree also contains `verb-contracts`, an older copy: its adapter matches the standalone adapter, but its executor differs. The assessment does not treat the older copy as the source of truth.

The tests use Foundry's EIP-7702 delegation simulation (`vm.signAndAttachDelegation`) and harnesses; they do not demonstrate a production deployment or a live relayer. The README explicitly describes live deployment, production relayer integration, and end-to-end execution as separate integration steps. Day 13's notes state that the frontend signs and displays an authorization but does not submit it.

## System architecture and execution flow

### Components and responsibilities

- **EOA / user wallet:** Holds the account key. Under EIP-7702, the EOA can authorize delegated code. The key also signs the EIP-712 execution authorization, and the account address is the expected recovered signer.
- **Signing interface:** The Day 13 notes describe a frontend that constructs typed data, reads the account nonce, checks signer and chain, and asks the connected wallet to sign. This interface is outside the Solidity repository. Its described flow does not submit the authorization.
- **EIP-712 authorization:** The signed `Authorization` fields are `account`, `target`, `value`, `calldataHash`, `nonce`, `validAfter`, `validUntil`, and `chainId`. The EIP-712 domain uses name `Verb`, version `1`, the chain ID, and the delegated account as verifying contract.
- **Delegated account / `DelegatedAdapter`:** The account's delegated code enters the adapter fallback. The adapter holds a fixed, immutable executor address, rejects a zero address at construction, and forwards calldata to that address using `delegatecall`. It bubbles up return and revert data.
- **`VerbExecutor`:** Runs in the delegated account's context. It validates the supplied account, nonzero target, time range, chain ID, current nonce, and recovered signature; it increments a dedicated nonce storage slot and then calls the signed target with the signed value and calldata. A failed target call reverts and bubbles the target's revert data.
- **Relayer / transaction submitter:** Needed to submit a signed authorization on-chain in a production flow, but not implemented in the inspected repository. `executeAuthorized` is externally callable and has no caller/relayer allowlist.
- **External target:** Receives the account's call and any signed ETH value. The executor accepts any nonzero target and does not inspect target code or calldata semantics.
- **Blockchain infrastructure:** The chain executes the delegated code and records public transactions. Wallet RPC endpoints, public mempools, block builders, and relayer infrastructure are not components implemented here.

### Execution sequence

1. A user or frontend prepares the exact target, ETH value, calldata hash, account, nonce, validity window, and chain ID.
2. The wallet signs the EIP-712 payload. The contract itself does not verify what the user interface displayed.
3. A submitter (not implemented here) calls `executeAuthorized` on the delegated account with the authorization fields and signature.
4. The EOA's delegated code routes through `DelegatedAdapter`; `delegatecall` preserves the EOA as `address(this)`, its storage, balance, and the original caller.
5. `VerbExecutor` validates the authorization, advances the account's nonce, and calls `target` from the account with `value` and `data`.
6. If the target call reverts, the whole transaction reverts, including the nonce update. If it succeeds, the returned bytes are returned to the submitter.

`VerbExecutor` also exposes `setValue`, `readStoredValue`, `setValueThenRevert`, and `executionContext`. In particular, `setValue` is an unrestricted external storage write to its dedicated value slot when called through delegated code. In the inspected implementation, that slot is only read by `readStoredValue` and is not used by authorization or execution logic.

### Current implementation boundaries

The contracts implement ETH-value calls; they do not implement a token-specific execution policy, target allowlist, relayer fee or identity policy, pause mechanism, session keys, spending limits, authorization revocation interface, or execution events. This document does not assume these features exist.

## Security assets

| Asset | Security importance |
|---|---|
| EOA funds and account balance | The executor can spend the delegated account's ETH balance through an authorized target call. Loss can be irreversible. |
| EOA signing and delegation keys | Control of the key permits authorizations to be signed and EIP-7702 delegation authority to be exercised. A compromised key can defeat contract-level signature checks. |
| User authorization and signature | A signature is the execution authority accepted by the contract. Its intended target, value, calldata, account, chain, nonce, and time window must not be changed or misrepresented. |
| Delegated execution authority and implementation | Delegated code runs with the account's address, storage, and balance. A malicious or incorrect implementation could act with the account's authority. |
| Nonce and authorization state | The nonce determines whether an authorization is current and prevents successful reuse of an already-consumed authorization. Incorrect state handling could enable replay or block intended execution. |
| Target address, ETH value, and calldata | These directly determine the external effect of an authorization. A user may lose funds or invoke unintended behavior if they sign an unsafe or misunderstood call. |
| Contract storage and configuration | The nonce slot and executor binding must remain correct and isolated from other account state. The public diagnostic setter also changes a separate account storage slot. |
| Submission and execution integrity | A submitter affects when and whether a valid authorization is included. The contract does not authenticate or constrain the submitter. |
| Public transaction data | Signed fields and calldata may become visible to observers, enabling analysis, copying, and transaction ordering before inclusion. |

## Trust boundaries

| Boundary | Trust assessment and security consequence |
|---|---|
| User / EOA wallet | The account key and wallet are trusted by the design to authorize delegations and sign. They are outside the contract's control; compromise grants account authority. |
| Wallet signing interface | Partially trusted. The contract verifies the signature and its signed values, not the accuracy or clarity of the user's screen. Day 13 documentation describes frontend checks, but they do not make a compromised interface trustworthy. |
| EIP-712 payload | Untrusted input until the contract validates it. The contract validates the account, domain-bound chain, time window, nonce, signature, target nonzero-ness, and signed payload hash. |
| EIP-7702 delegated account | Trusted only insofar as the account has deliberately authorized its delegated code and the deployed code is verified. Account storage and ETH are used in delegated execution context. |
| `DelegatedAdapter` | Partially trusted code. Its executor pointer is immutable and nonzero after construction; the source does not prove a particular deployed adapter or its executor bytecode is authentic. |
| `VerbExecutor` | Trusted security-critical implementation, subject to source/build/deployment verification. The source has no upgrade/admin function, but an account's delegation and deployed implementation provenance remain operational concerns. |
| Relayer / transaction submitter | Untrusted in the current design. The executor accepts calls from any sender. No production relayer is implemented or authenticated here. |
| External target and recipient | Untrusted unless independently reviewed. The executor forwards a user-authorized call to any nonzero target and does not constrain its behavior. |
| RPC, mempool, builders, and chain infrastructure | Partially trusted. The contract checks `block.chainid` and its own state, but RPCs can misreport data or be unavailable, and transaction inclusion/order is not guaranteed by this application. Consensus and EVM execution are protocol assumptions. |

## Threat actors and attack surfaces

| Actor | Relevant attack surfaces |
|---|---|
| Malicious external user | Public `executeAuthorized` entry point; attempts to submit fabricated or modified payloads, race valid transactions, or call diagnostic methods on delegated accounts. |
| Compromised or malicious relayer | Submission timing, censorship, transaction ordering, public signature handling, calldata construction, and target-dependent caller behavior. No relayer exists in the inspected code. |
| Malicious target contract | The executor's arbitrary `target.call{value: value}(data)`, including revert behavior, reentry, and state changes conditional on caller or timing. |
| Compromised frontend or signing interface | Typed-data contents, displayed intent, target/calldata interpretation, chain/account/nonce information, and wallet signing prompts. On-chain checks cannot establish what the user saw. |
| Public transaction observer / block builder | Observation and copying of signed transaction data, transaction ordering, front-running, and censorship. |
| RPC or infrastructure attacker | False chain/account/nonce data to the client, selective transaction propagation, unavailable RPC or relayer services, and misleading transaction status. |
| EOA key thief | Signing arbitrary valid authorizations and authorizing EIP-7702 delegation changes, subject to the wallet and chain's delegation rules. |

## STRIDE-based threat analysis

Likelihood is a qualitative estimate for the stated scenario, not a finding of exploitability. Severity reflects potential impact if the scenario occurs. "Addressed" means the source contains a directly relevant control; it does not mean the risk is eliminated.

### Spoofing

#### T-01 — Misrepresented signing intent

- **Threat description:** A malicious or compromised signing interface presents a benign summary but asks the wallet to sign a different target, value, or calldata. The resulting signature is valid if the user approves the actual typed data.
- **Affected component:** Signing interface, wallet, EIP-712 authorization, `VerbExecutor`.
- **Required attacker capability:** Control or influence over the frontend, wallet integration, or user-facing transaction summary.
- **Potential impact:** User authorizes an unintended transfer or target action, potentially losing account funds.
- **Likelihood:** Medium.
- **Severity:** High.
- **Recommended mitigation:** Treat the UI and wallet display as security-critical. Render and verify exact chain, account, target, method/calldata, ETH value, and validity; use transaction simulation and clear warnings for opaque calldata. Verify client artifacts and transport integrity.
- **Current status:** **Not addressed by the contracts.** The contract verifies that the signature matches the payload; it cannot verify that the interface represented that payload honestly. Day 13 documents frontend checks, but no transaction submission is implemented.

#### T-02 — Misleading account, chain, or nonce information

- **Threat description:** A compromised or faulty RPC/client reports a wrong account, chain, or nonce, causing confusing or unusable signing requests, or steering the user toward a different environment.
- **Affected component:** Wallet, signing interface, RPC provider, EIP-712 authorization.
- **Required attacker capability:** Influence the client’s RPC responses or its chain/account presentation.
- **Potential impact:** Failed execution, wasted signatures, or a user signing for an unintended account or network. A chain mismatch is rejected by the contract; same-chain deception can still mislead the signer.
- **Likelihood:** Medium.
- **Severity:** Medium.
- **Recommended mitigation:** Cross-check chain ID and account with the wallet, show the verifying account and network in the signing review, and independently validate RPC responses where practical.
- **Current status:** **Partially addressed.** `VerbExecutor` checks the supplied chain ID against `block.chainid`, includes chain ID and account in the signed authorization/domain, and checks the account is `address(this)`. The UI notes describe signer/chain checks. These controls do not establish the truth of all RPC data or of the displayed intent.

### Tampering

#### T-03 — Modification of signed authorization fields

- **Threat description:** An attacker changes the account, target, value, calldata, nonce, validity period, or chain ID after signing and submits the altered request.
- **Affected component:** EIP-712 authorization, `VerbExecutor`.
- **Required attacker capability:** Ability to alter submitted transaction calldata.
- **Potential impact:** Unauthorized execution if altered fields were accepted.
- **Likelihood:** Low for a successful alteration under the current checks.
- **Severity:** High.
- **Recommended mitigation:** Preserve regression tests for every signed field and domain parameter; review typed-data schema changes against the frontend and contract together.
- **Current status:** **Addressed for payload integrity.** The struct hash covers these fields, calldata is hashed, the EIP-712 domain is bound to the chain and delegated account, and the tests reject modified calldata, target, value, account, and chain cases.

#### T-04 — Unsafe arbitrary target or target behavior

- **Threat description:** A user signs an action to a malicious or unintended contract. A target can implement arbitrary behavior, including forwarding or consuming the signed ETH value, reverting, or responding differently to call context. The executor accepts any nonzero target and does not validate target code or calldata semantics.
- **Affected component:** Signing interface, `VerbExecutor`, external target, account funds.
- **Required attacker capability:** Convince a user or signing interface to authorize the target, or operate a target the user intentionally calls.
- **Potential impact:** Loss of the signed value or other unintended effects of the target call. This is not an unauthenticated bypass: execution still requires the account's valid signature.
- **Likelihood:** Medium.
- **Severity:** High.
- **Recommended mitigation:** Clearly display and simulate target calls; apply application-level target/method policies where appropriate; review spender/recipient and value limits before signing. Keep arbitrary-call and relayer analysis for Day 17.
- **Current status:** **Partially addressed.** The target, value, and calldata hash are signed and verified, and the zero address is rejected. There is no target allowlist or semantic safety check.

#### T-05 — Delegated implementation integrity or misconfiguration

- **Threat description:** An account is delegated to an adapter whose fixed executor address is incorrect, untrusted, or not the intended deployed implementation. Because delegated code executes in account context, a malicious implementation could exercise the account's authority.
- **Affected component:** EIP-7702 delegation, `DelegatedAdapter`, `VerbExecutor`, deployment process.
- **Required attacker capability:** Cause a user or deployment process to use an adapter bound to an unsafe executor, or compromise the code/deployment supply chain.
- **Potential impact:** Unauthorized account storage changes or asset transfers for accounts using the affected implementation.
- **Likelihood:** Context-dependent / Not assessed; no deployment or operational evidence is available to estimate exposure.
- **Severity:** High.
- **Recommended mitigation:** Independently verify deployed addresses and runtime bytecode, record chain-specific deployment configuration, review build reproducibility and release approvals, and test the actual delegation setup before user funds are used.
- **Current status:** **Partially addressed.** The adapter has an immutable executor address and rejects zero, but it does not verify executor code or deployment provenance. The repository README says production deployment is separate; no live deployment is established by this review.

#### T-06 — Unrestricted diagnostic storage mutation

- **Threat description:** Any caller can invoke `setValue` through a delegated account and successfully overwrite `VERB_EXECUTOR_STORAGE_SLOT`; this is a reachable storage mutation and is not signature-gated. `setValueThenRevert` writes before deliberately reverting, so its write is rolled back with the transaction.
- **Affected component:** `VerbExecutor`, delegated account storage.
- **Required attacker capability:** Reach an account delegated through the adapter and call the public method.
- **Potential impact:** The persistent mutation is limited to the dedicated value slot. In the inspected source that slot is only read by `readStoredValue`, is separate from the nonce slot, and is not used in authorization or execution. No broader state or fund impact from this write is demonstrated by the source.
- **Likelihood:** High that the callable method can be invoked; low impact in the current implementation.
- **Severity:** Low.
- **Recommended mitigation:** Confirm these architectural/test helpers are intended for deployed code. If they are not production functionality, exclude or gate them in a future implementation and add a regression check that production entry points cannot mutate unintended account state.
- **Current status:** **Not addressed.** The methods are external and have no authorization check. This is a narrow storage-integrity risk, not evidence that the nonce or funds can be changed through this slot.

#### T-07 — Replay or nonce/domain state failure

- **Threat description:** A replay, nonce-state regression, storage collision, or domain mismatch causes an old or cross-context authorization to be accepted or a current authorization to be rejected.
- **Affected component:** EIP-712 domain, signature validation, account nonce slot, delegated account storage.
- **Required attacker capability:** Exploit a future regression, deployment mismatch, or state/domain edge case; no such exploit is established here.
- **Potential impact:** Repeated or unintended execution, or inability to execute valid authorizations.
- **Likelihood:** Low for the specific replay tested; other edge cases require dedicated analysis.
- **Severity:** High.
- **Recommended mitigation:** Preserve domain/account/chain/nonce binding and replay tests; perform the dedicated nonce, replay, and signature review on Day 15, including storage-context and deployment-version assumptions.
- **Current status:** **Partially addressed.** The contract uses a per-account nonce slot, checks exact nonce equality, increments before the target call, checks chain ID, and uses OpenZeppelin EIP-712/ECDSA. Tests cover a successful execution followed by replay rejection. This is not a substitute for Day 15's deeper review.

### Repudiation

#### T-08 — Limited application-level execution audit trail

- **Threat description:** A user, operator, or incident responder cannot rely on an application event to summarize the authorization and result because `VerbExecutor` emits no execution event. Chain transactions still record caller and calldata, and the signature can be verified against the payload.
- **Affected component:** `VerbExecutor`, relayer monitoring, incident response.
- **Required attacker capability:** No special capability; the risk arises during reconciliation or dispute investigation.
- **Potential impact:** Slower or less convenient attribution, monitoring, and incident reconstruction. A signature proves key use, not the identity or intent of the person controlling the key.
- **Likelihood:** Medium during an incident or operational dispute.
- **Severity:** Low.
- **Recommended mitigation:** Define an auditable execution record and monitoring requirements for any production relayer. Consider whether an event is appropriate when execution integration is designed.
- **Current status:** **Partially addressed.** On-chain transaction data is public, but the executor emits no event and no relayer audit trail is implemented.

### Information disclosure

#### T-09 — Public disclosure and copying of signed transactions

- **Threat description:** Once submitted to a public mempool or included on-chain, the signature, target, value, calldata, and other authorization parameters can be observed and copied.
- **Affected component:** Wallet, relayer, public mempool, target.
- **Required attacker capability:** Observe public transaction propagation or chain data.
- **Potential impact:** Loss of privacy, transaction copying, and opportunities to race or reorder execution. The copied authorization remains bound to its exact signed fields and nonce.
- **Likelihood:** High for public-chain submissions.
- **Severity:** Medium.
- **Recommended mitigation:** Do not put secrets or personal data in calldata; consider appropriate private transaction submission where available, while recognizing that on-chain execution remains public. Assess target behavior under copied execution.
- **Current status:** **Not addressed by the contracts.** Public transaction visibility is inherent to the deployment environment; no private submission mechanism exists in this repository.

### Denial of service

#### T-10 — Relayer censorship, delay, or transaction ordering

- **Threat description:** A relayer or block builder withholds, delays, or reorders a valid authorization. Since `executeAuthorized` has no caller restriction, an observer may also submit a copied authorization first.
- **Affected component:** Relayer, public mempool, block builder, target, nonce sequence.
- **Required attacker capability:** Control or influence transaction submission or inclusion, or observe a valid authorization before inclusion.
- **Potential impact:** Delayed or censored execution; a copied submission can execute the same signed fields first, and target behavior may depend on caller or state at execution time. A later submission with the consumed nonce reverts.
- **Likelihood:** Medium.
- **Severity:** Medium.
- **Recommended mitigation:** Define relayer availability and submission integrity requirements; account for front-running and state changes in target selection and expiry. Decide whether future authorization should constrain submitter identity or execution conditions. Review deeply on Day 17.
- **Current status:** **Not addressed.** The contract is permissionless and no relayer is implemented.

#### T-11 — Target revert, gas exhaustion, or execution unavailability

- **Threat description:** A target reverts, consumes excessive gas, or becomes temporarily unusable, preventing the signed call from succeeding within its validity window. Network or relayer outages can also delay inclusion.
- **Affected component:** `VerbExecutor`, external target, wallet/RPC/relayer, validity window.
- **Required attacker capability:** A target with adverse behavior, changed target state, or influence over execution availability.
- **Potential impact:** Failed or delayed execution and the need for the user to prepare another authorization. A failed target call reverts the entire transaction, including the nonce increment.
- **Likelihood:** Medium.
- **Severity:** Medium.
- **Recommended mitigation:** Simulate calls and estimate gas before signing; use appropriate validity windows; provide transparent failure reporting and retry guidance in any future integration.
- **Current status:** **Partially addressed.** Target reverts are bubbled and nonce updates roll back atomically, but there is no relayer, retry service, or target availability guarantee.

#### T-12 — RPC or infrastructure unavailability/manipulation

- **Threat description:** A wallet RPC, frontend backend, or relayer endpoint is unavailable or returns misleading state, preventing users from checking chain/account/nonce or determining execution status.
- **Affected component:** Signing interface, RPC provider, relayer, chain infrastructure.
- **Required attacker capability:** Disrupt or influence the infrastructure the client or relayer uses.
- **Potential impact:** Denial or delay of signing/submission, incorrect user status, or user confusion. A wrong supplied chain ID is rejected on-chain, but the client may still make bad decisions based on other false data.
- **Likelihood:** Medium.
- **Severity:** Medium.
- **Recommended mitigation:** Use reliable providers, cross-check critical state and transaction receipts, distinguish pending from confirmed status, and provide recovery procedures for provider outages.
- **Current status:** **Partially addressed.** On-chain chain-ID and nonce checks constrain execution, but infrastructure reliability, RPC verification, and relayer status are outside this repository.

### Elevation of privilege

#### T-13 — Compromise of the EOA signing/delegation key

- **Threat description:** An attacker obtains control of the EOA key or compromises the wallet, then signs valid authorizations or exercises EIP-7702 delegation authority.
- **Affected component:** User wallet, EOA account, EIP-712 authorization, delegated account.
- **Required attacker capability:** Steal, extract, or induce use of the account's signing key.
- **Potential impact:** Full unauthorized use of delegated account authority and loss of account assets, subject to the wallet and chain's EIP-7702 authorization rules.
- **Likelihood:** Context-dependent / Not assessed; wallet/key custody and operational controls are outside the repository and no evidence is available to estimate compromise likelihood.
- **Severity:** Critical.
- **Recommended mitigation:** Use reputable wallet/key custody, protect signing devices and recovery processes, review delegation authorizations, and consider separate limited-purpose authorization mechanisms in future design work. Do not treat signature verification as protection against a compromised signer.
- **Current status:** **Not addressed by the contracts.** ECDSA verification establishes that the expected key signed; it cannot distinguish the owner from an attacker controlling that key.

#### T-14 — Reentrant target call and nested execution

- **Threat description:** After incrementing the nonce, the executor calls an external target. The target can call back into the delegated account during that call. A nested execution would still need to satisfy the account's signature and next-nonce checks, but nested call ordering and target-dependent state may be surprising.
- **Affected component:** `VerbExecutor`, delegated account, external target, nonce state.
- **Required attacker capability:** Cause an authorized call to reach a target that calls back into the account; a further successful authorized execution requires a valid authorization for the current nonce.
- **Potential impact:** Unexpected sequencing or state interactions across authorized calls. The source alone does not demonstrate unauthorized execution or a reentrancy exploit.
- **Likelihood:** Low to medium, depending on selected targets and integrations.
- **Severity:** Medium.
- **Recommended mitigation:** Analyze callback and nested-call behavior for each supported target and for the future relayer integration; test relevant stateful interactions. Perform the dedicated reentrancy/arbitrary-call review on Day 17.
- **Current status:** **Partially addressed.** The nonce is incremented before the external call and rolls back on transaction revert. There is no reentrancy guard or explicit nested-execution policy.

## Risk severity classification

| Severity | Meaning in this assessment |
|---|---|
| Critical | Could give an attacker effective control of an account or its assets, such as compromise of its signing/delegation key. |
| High | Could cause substantial asset loss or compromise execution authority, generally requiring user deception, unsafe target authorization, or implementation/deployment compromise. |
| Medium | Could disrupt or reorder execution, produce meaningful operational impact, or expose transaction strategy/data. |
| Low | Limited current impact, such as modification of the diagnostic storage slot or reduced audit convenience. |

Likelihood is scenario-specific and qualitative: **Low** means an uncommon or conditional scenario; **Medium** means plausible given the stated attacker capability; **High** means the exposure is readily reachable (not necessarily high impact). **Context-dependent / Not assessed** is used where repository evidence is insufficient to estimate likelihood, including deployment- and operations-dependent scenarios. Severity is independent of likelihood: T-13 remains Critical because of the potential impact even though its likelihood is not assessed. The ratings are not a quantitative risk score. No Critical or High rating alone asserts a present exploitable vulnerability.

## Recommended security requirements

These are requirements for future engineering and operational work, not protections claimed to exist today:

1. **Authorization review:** The wallet prompt and frontend must show the exact account, chain, target, method/calldata, ETH value, nonce, and validity period that will be signed. Opaque or unknown calls should be clearly identified.
2. **Deployment integrity:** Production releases must verify the deployed adapter and executor addresses and bytecode against reviewed artifacts. Deployment configuration must be chain-specific, reviewed, and reproducible.
3. **Target risk controls:** Before authorization, simulate the exact call and assess target code, recipient/spender, calldata, and failure behavior. Any allowlist, policy, or limit should be an explicit product/security decision, not inferred from the current contract.
4. **Wallet/key security:** Document EOA key custody, signing confirmation, delegation authorization, recovery, and compromised-key response. Smart-contract signature checks do not mitigate a stolen key.
5. **Relayer integrity and availability:** Any future relayer must preserve signed calldata, expose submission/receipt status, handle retries and expiry safely, and document censorship, ordering, and copied-submission behavior.
6. **Infrastructure resilience:** Clients should verify chain and account with the connected wallet, cross-check critical reads where practical, and distinguish unconfirmed, failed, and confirmed transactions.
7. **Monitoring and auditability:** Define operational records for authorization submission and transaction outcome. Consider event requirements alongside the future integration design.
8. **Regression assurance:** Keep tests for signer recovery, domain separation, payload binding, nonce replay, time boundaries, delegated storage context, and target failure atomicity. Add deployment- and integration-level checks when those components exist.

## Out of scope: roadmap mapping

This document records high-level risks only for these dedicated future tasks. It does not implement mitigations or perform their deep dives.

| Roadmap day | Dedicated topic | Related scenarios here | Day 14 boundary |
|---|---|---|---|
| **Day 15** | Replay, nonce, and signature security | T-02, T-03, T-07 | Record existing checks and tests only; no signature or nonce implementation changes and no dedicated edge-case audit. |
| **Day 16** | Session keys, spending limits, and revocation | T-01, T-04, T-13 | These capabilities are not present in the inspected contracts. No session-key, limits, or revocation design is introduced here. |
| **Day 17** | Reentrancy, arbitrary calls, and relayer risks | T-04, T-09, T-10, T-11, T-14 | Identify the external-call and submission risks at a high level only; no fixes, architecture changes, or dedicated exploit analysis. |

## Files inspected

- `src/account/DelegatedAdapter.sol`
- `src/account/VerbExecutor.sol`
- `test/account/DelegatedAccount.t.sol`
- `foundry.toml`
- `README.md`
- `verb-app-ui/docs/day-13-frontend-eip712-signing.md`

Only this threat-model document is created by this task. Solidity sources and tests are not modified.
