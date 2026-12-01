# OLYMPIX_SUBMISSION

## 1. Summary

- Project: Scalehouse (`ScaleTicket` contract)
- Date: 2026-12-01
- Review level: max (Critical, High, Medium, Low), plus Slither static analysis and Foundry unit tests
- Solidity compiler version: 0.8.26 (`contracts/foundry.toml`; the source pragma is pinned to `0.8.26`)
- Scope: every production Solidity contract. Tests, scripts and dependencies (`contracts/lib/`) were excluded. There is one in-scope file.
- Result: 19 findings. No finding is Open. 11 are Fixed, 4 are Accepted risk (F-05, F-11, F-14, F-16) and 4 are False positive (F-06, F-07, F-08, F-19).

| File | SHA-256 before the review | SHA-256 after the fixes |
|---|---|---|
| `contracts/src/ScaleTicket.sol` | `9230c2e249e626b6a24dfb0c5a9ed864dafb5e0b5328938bbcdd136e0603327a` | `1919bd2684f431874222fe857fc0f9f5a120b0e2543076662ed3982b6e7ca786` |

Behavior changes made by the fixes:

- F-01: `confirmBySig` rejects a witness signature whose digest was already used (error `SignatureAlreadyUsed`, public getter `usedConfirmDigest`).
- F-12: the signed `Confirm` message now includes a per-ticket `round`: `Confirm(uint256 ticketId,uint64 observedQuantity,address payee,bytes32 evidenceHash,uint256 round,uint256 deadline)`. A new public mapping `confirmRound(ticketId)` starts at 0 and `reopen` adds 1. `confirmBySig` and `confirmDigest` use the current round, so every signature from an earlier round fails. The `Ticket` struct and the `tickets()` getter are unchanged. **This changes the signed format, so a deployment of this version is not compatible with signers built for the old format.** All web signers were updated (see below).
- F-03: a witness reading that would price the ticket at zero now freezes it (reason `QuantityMismatch`) instead of confirming it.
- F-04: `release` no longer reverts when a token transfer fails. The two payout transfers run together in one self-call (`executePayout`, callable only by the contract itself), so either both happen or neither does. On failure the contract restores the ticket (still `Confirmed`, not `Paid`) and the daily spend, emits `ReleaseRefused` with the new reason `TransferFailed` (value 13, appended last so existing reason numbers are unchanged) and returns `(false, TransferFailed)`. The owner can then void the ticket or fix the levy recipient. `release` is still `nonReentrant`.
- F-15: the balance and allowance check before payment goes through a self-call (`floatCovers`). A token that reverts on those reads now gives a public `TransferFailed` refusal instead of a revert. Insufficient balance or allowance is still `InsufficientFloat`.
- F-17 and F-18: token calls get all remaining gas except a reserve (`TOKEN_CALL_GAS_RESERVE` = 80,000). If a token call fails and left too little gas (below reserve + `TOKEN_CALL_GAS_SLACK` of 20,000 + one sixteenth of the gas given), `release` reverts with `TokenCallOutOfGas` instead of recording a refusal. A call with less than reserve + slack gas reverts with `InsufficientGas`. A healthy release needs about 157,000 gas (about 183,000 with a levy) as a transaction gas limit.
- F-10: `acceptHouse` reverts with `RoleConflict` when the new owner is the house's agent.
- F-13 (and F-02): `renounceOwnership()` always reverts with `RenounceDisabled`. Two-step `transferOwnership` / `acceptOwnership` still works. The F-02 error `RenounceWhilePaused` no longer exists.
- F-09: the pragma changed from `^0.8.26` to `0.8.26`. No runtime change.
- F-14: documentation only (a `@dev` note on `createHouse`: fee-on-transfer and rebasing tokens are not supported).
- New public surface: `confirmRound`, `usedConfirmDigest`, `executePayout`, `floatCovers`, `TOKEN_CALL_GAS_RESERVE`, `TOKEN_CALL_GAS_SLACK`; new errors `SignatureAlreadyUsed`, `RenounceDisabled`, `NotSelf`, `InsufficientGas`, `TokenCallOutOfGas`; new reason `TransferFailed`.

Web files changed to match (not part of the reviewed contract hash):

- `web/lib/typed.ts` adds `round` to the `Confirm` type and message.
- Every signer reads `confirmRound` and includes it: `web/lib/relay.ts`, `web/lib/autoapprove.ts`, `web/app/api/attack/route.ts`, `web/app/api/confirmers/confirm/route.ts`, `web/components/ConfirmAll.tsx`, `web/components/WitnessPanel.tsx`, `web/scripts/live-ticket.mjs`, `web/scripts/testnet-e2e.mjs`, `web/scripts/probe-circle-typed.mjs`. A new helper `readConfirmRound` is in `web/lib/chain.ts`.
- `web/lib/types.ts` and `web/app/docs/page.tsx` show the new `TransferFailed` reason; `web/scripts/testnet-e2e.mjs` also lists it.
- `web/lib/abi.ts` and `web/lib/bytecode.ts` were regenerated with `npm run abi` (111 ABI entries). `npx tsc --noEmit` in `web/` passes.
- Deployment note: the contract address hard-coded in the web scripts was deployed from the old source, which uses the old signed format. The updated web app and scripts only work against a deployment of this version. No deployment was made in this review.

## 2. Findings

Line numbers refer to `contracts/src/ScaleTicket.sol` after the fixes. Source "Review" means the rule-corpus and functional reviews, plus my own read-through where noted.

| ID | Severity | Source | Title | File and line | Status | Fix or reason |
|---|---|---|---|---|---|---|
| F-01 | High | Review | A used witness signature can be replayed after the owner reopens a ticket | `contracts/src/ScaleTicket.sol:363-383` (`confirmBySig`) | Fixed | Each signature digest is marked used and a second use reverts. Unsubmitted signatures are handled by F-12. |
| F-02 | High | Review | Admin can pause and then renounce ownership, permanently halting all houses | `contracts/src/ScaleTicket.sol:495-497` (`renounceOwnership`) | Fixed | First limited to the paused state; fully closed by F-13 (renounce always reverts). |
| F-03 | Medium | Review | A lower witness reading can round the payable amount to zero and settle a ticket for nothing | `contracts/src/ScaleTicket.sol:529-553` (`_confirm`) | Fixed | A reading whose accepted quantity prices to zero gross freezes the ticket. |
| F-04 | High | Review | A failed token transfer (for example a blocklisted payee or levy recipient) makes `release` revert with no public refusal | `contracts/src/ScaleTicket.sol:388-445` (`release`, `executePayout`) | Fixed | Both transfers run in one self-call. On failure nothing moves, the ticket stays `Confirmed`, the daily spend is unchanged and `ReleaseRefused(TransferFailed)` is emitted. |
| F-05 | Low | Review | Custom errors carry no context (house, ticket, caller, status) | `contracts/src/ScaleTicket.sol:168-196` (error declarations) | Accepted risk | Adding parameters changes the error selectors that the web app decodes. Diagnostics only. |
| F-06 | High | Slither | `arbitrary-send-erc20`: payout uses `from` = the house owner in `transferFrom` (two instances, now in `executePayout`) | `contracts/src/ScaleTicket.sol:438-445` | False positive | `from` is the house owner who granted the allowance on purpose. Only the house's agent can trigger a release, the payee and amount must match the ticket, and `executePayout` reverts unless the contract calls it itself. |
| F-07 | Low | Slither | `timestamp`: rate expiry compared with `block.timestamp` | `contracts/src/ScaleTicket.sol:331` (`cut`) | False positive | Rate expiry has to use time. A drift of seconds does not matter for a validity window of days. |
| F-08 | Low | Slither | `timestamp`: signature deadline compared with `block.timestamp` | `contracts/src/ScaleTicket.sol:370` (`confirmBySig`) | False positive | A signature deadline has to use time. This is the standard pattern. |
| F-09 | Informational | Review | Floating pragma `^0.8.26` | `contracts/src/ScaleTicket.sol:2` | Fixed | Pinned to `0.8.26`, the version the project compiles with. |
| F-10 | Low | Review | `acceptHouse` does not re-check role separation, so the pending owner can be the house agent | `contracts/src/ScaleTicket.sol:239-246` (`acceptHouse`) | Fixed | Reverts with `RoleConflict` when the new owner is the house's agent. |
| F-11 | Informational | Review | The agent can lower a payee cap to 0, which blocks that payee until the owner raises it | `contracts/src/ScaleTicket.sol:299-308` (`setPayeeCap`) | Accepted risk | By design: the agent may only lower caps and the owner can always override. |
| F-12 | High | Review (re-review) | Signatures that were never submitted stay valid after a reopen, so an old signature can restore a confirmation without a fresh count | `contracts/src/ScaleTicket.sol:130`, `363-383`, `460-469`, `516-525` (`confirmRound`, `confirmBySig`, `reopen`, `confirmDigest`) | Fixed | A per-ticket `round` is part of the signed message and `reopen` adds 1, so every earlier-round signature fails. The used-digest check from F-01 is kept. |
| F-13 | Informational | Review | The protocol admin could still renounce ownership while unpaused, removing the emergency pause for good | `contracts/src/ScaleTicket.sol:495-497` | Fixed | `renounceOwnership` always reverts with `RenounceDisabled`. Ownership still moves by two-step transfer. |
| F-14 | Medium | Review (re-review) | A fee-on-transfer token can leave a ticket `Paid` while the payee received less | `contracts/src/ScaleTicket.sol:210-216` (`createHouse` note), `438-445` (`executePayout`) | Accepted risk | Only standard exact-transfer tokens such as USDC and EURC are supported, and this is now documented in the code. Checking balances after each transfer would be a new feature. |
| F-15 | Medium | Review (re-review) | A token that reverts on `balanceOf` or `allowance` makes `release` revert with no public refusal | `contracts/src/ScaleTicket.sol:448-450`, `555-583` (`floatCovers`, `_releaseCheck`) | Fixed | The balance and allowance check runs in a self-call. A failure gives a public `TransferFailed` refusal and changes no state. |
| F-16 | Low | Review (re-review) | `setAgent` lets the house owner appoint themselves as agent, so the separation rule enforced in `acceptHouse` can be reached another way | `contracts/src/ScaleTicket.sol:248-252` (`setAgent`) | Accepted risk | You asked for the check in `acceptHouse` only. The owner already controls every setting of their own house and cannot reach another house's funds. |
| F-17 | High | Review (re-review) | A token call that runs out of gas can be recorded as a refusal, or revert and erase the refusal | `contracts/src/ScaleTicket.sol:585-598` (`_tokenCallGas`, `_requireNotGasStarved`) | Fixed | A gas reserve is held back for recording the refusal. A failure that left too little gas reverts instead of being recorded as a refusal. |
| F-18 | High | Review (re-review) | The out-of-gas check missed gas-burning tokens at multi-million gas limits, because nested calls hand gas back | `contracts/src/ScaleTicket.sol:595-598` (`_requireNotGasStarved`) | Fixed | The threshold now includes one sixteenth of the gas given to the call. Burn-all-gas tokens now revert at every tested limit from 200,000 to 1,000,000,000. |
| F-19 | Medium | Slither | `reentrancy-no-eth`: `release` writes state after the self-call (the restore on failure) | `contracts/src/ScaleTicket.sol:388-434` (`release`) | False positive | `release` is `nonReentrant`, `executePayout` can only be called by the contract itself, and the writes after the call are the deliberate undo of the effects made before it. Tests with a reentering token show no double payment. |

## 3. Tests

Exact command run:

```
cd /home/user/app/contracts && forge test
```

(Earlier runs also used `forge test --gas-report`.)

Result: 135 tests passed, 0 failed, 0 skipped.

| Test file | Tests | Finding IDs covered |
|---|---|---|
| `contracts/test/ScaleTicket.t.sol` (existing, unchanged) | 27 passed | Behavior baseline. No regression from any fix. |
| `contracts/test/ScaleTicketReview.t.sol` | 108 passed (includes 5 fuzz tests, 1024 runs each) | F-01, F-02, F-03, F-04, F-10, F-11, F-12, F-13, F-14, F-15, F-16, F-17, F-18 |

Tests per finding in `ScaleTicketReview.t.sol`:

| Finding | Tests | What they cover |
|---|---|---|
| F-01 | 7 | Replay after freeze and reopen (now `BadSignature`, because the round changed), replay while Confirmed, after void, after paid (`SignatureAlreadyUsed`), a bad signature does not burn the digest, an expired signature, a fresh signature works. |
| F-02 | 5 | Renounce while paused, while unpaused and after unpause all revert `RenounceDisabled`; admin can still unpause; non-admin gets `RenounceDisabled`. |
| F-03 | 8 | Zero-gross confirmation freezes, never pays, also via signature, reopen then reconfirm, boundary cases, fuzz (no ticket reaches Paid with zero gross). |
| F-04 | 13 | Blocklisted payee gives a public refusal and no funds move; blocklisted levy recipient gives a public refusal and no partial payment; normal payee still pays with and without levy; owner can void afterwards or fix the levy recipient and release the same ticket; retry works; daily-cap accounting is exact; `executePayout` called directly reverts `NotSelf`; the reentrancy lock holds (two cases); `TransferFailed` is value 13; fuzz (failed release leaves no trace, then a retry succeeds). |
| F-10 | 7 | Agent cannot accept ownership; non-pending caller still gets `NotPendingOwner`; normal accept works; pending owner who stops being the agent can accept; pending owner made agent before accepting is blocked; owner can re-offer after a blocked accept; only the pending owner can accept. |
| F-11 | 5 | Agent can lower a cap to 0 and the ticket refuses `OverPayeeCap`; agent cannot raise caps; owner raises the cap and the ticket pays; stranger cannot set caps. |
| F-12 | 13 | Typehash includes `round`; `confirmRound` starts at 0 and goes up by exactly 1 per reopen (a failed reopen or a confirm does not bump it); `tickets()` still returns 12 fields; `confirmDigest` equals an independently computed EIP-712 digest and signing it works; an unsubmitted pre-reopen signature reverts `BadSignature` and a fresh signature works; a round N signature fails in round N+1 even if all else is identical; a signature is bound to its ticket; replay in the same round reverts `SignatureAlreadyUsed`; fuzz (the digest changes every round). |
| F-13 | 6 | Renounce always reverts for any caller, paused or not (including fuzz); two-step transfer still works; the pause still works after a failed renounce; a pending transfer is unaffected. |
| F-14 | 1 | Characterization: a fee-on-transfer token still marks the ticket Paid for the full gross. |
| F-15 | 15 | Reverting or undecodable `balanceOf` and `allowance` give a public `TransferFailed` refusal with no state change; owner can void; ticket pays once the token recovers; short balance or allowance still gives `InsufficientFloat`; exact balance pays; `floatCovers` is read-only and correct; fuzz. |
| F-16 | 1 | Characterization: owner can appoint themselves agent, and a new owner can do the same. |
| F-17 | 27 | Gas reserve and boundary tests; burn-all-gas tokens revert `TokenCallOutOfGas` on all four legs (balance, allowance, payee transfer, levy transfer) and never record a refusal; a healthy token never gets a false refusal at any gas limit (fuzz up to 50,000,000); cheap-reverting tokens still give the public refusal at limits from 250,000 to 1,000,000,000; minimum gas sweeps. |
| F-18 | (covered by the F-17 tests) | The F-17 tests named `...Large...`, `...1BGas...` and the burn fuzz test cover F-18. They were written before F-18 had its own number, so their names use F17. They assert the revert at 1.4M, 2M, 3M, 5M, 10M, 30M and 1,000,000,000 gas limits. |

Not covered by a test: F-05 (diagnostics only), F-06, F-07, F-08, F-19 (Slither false positives), F-09 (pragma, checked by the compile).

Slither: run against `contracts/src/ScaleTicket.sol` before the fixes, after the first fixes and again on the final code. The final run reports 5 results: F-06 (two instances), F-19, F-07 and F-08. All are False positive. The web app type-checks (`npx tsc --noEmit` in `web/`, exit 0).

Measured gas (for operators): a healthy `release` succeeds from a transaction gas limit of about 156,811 (about 182,792 with a levy) and costs about 151,000 gas at most when it pays out.

## 4. Open items

None. Every finding is Fixed, Accepted risk or False positive. The Accepted risk items and the one deployment note below are things to be aware of, not pending work.

| ID | Status | Risk in plain language | Why it is accepted |
|---|---|---|---|
| F-05 | Accepted risk | Failed transactions show less detail, which makes monitoring harder. No funds or access are affected. | Richer errors would change the error selectors the web app decodes. |
| F-11 | Accepted risk | The agent can effectively block one payee by lowering their cap to 0. The owner can always undo it. | By design. |
| F-14 | Accepted risk | If a house uses a token that takes a fee on every transfer, the payee gets less than the ticket says while the ticket shows as paid in full. | The product pays in USDC or EURC, which transfer exact amounts. Supporting other tokens would be a new feature. The limit is documented in the code. |
| F-16 | Accepted risk | A house owner can name themselves as the agent, so one wallet both sets the rules and triggers payments for its own house. | You asked for the separation check in `acceptHouse` only. It affects only that owner's own house. |
| F-06, F-07, F-08, F-19 | False positive | Slither reports the owner-funded transfer design, the time-based checks, and the deliberate undo after a failed payout. | Intended behavior, checked by tests. |

Deployment note: none of these changes were deployed. The contract currently used by the web app was deployed from the old source. Deploy this version and update the contract address in the web app before the signing flow can work (the signed format changed in F-12).

## 5. Audit Provenance

Round 1 (initial review, before fixes):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 11 | permit-style-signatures-require-nonce-or-consumed-bit, pause-without-viable-unpause, integer-division-returns-zero, custom-error-context-parameters |
| functional-auditor | yes | 12 | — |

Round 2 (re-review after the first fixes):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 11 | incomplete-struct-hash-composition |
| functional-auditor | yes | 10 | — |

Round 3 (review after F-04, F-10, F-12 and F-13 were applied):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 11 | erc20-fee-on-transfer-deflation, erc20-balanceof-revert-on-critical-path-dos, inconsistent-input-validation-across-related-functions |
| functional-auditor | yes | 12 | — |

Round 4 (re-review after F-15 and F-17):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 10 | try-catch-insufficient-gas |
| functional-auditor | yes | 12 | — |

Round 5 (final re-review after the F-18 hardening, on the code with SHA-256 `1919bd2684f431874222fe857fc0f9f5a120b0e2543076662ed3982b6e7ca786`; both reported no findings):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 11 | none |
| functional-auditor | yes | 12 | — |

This review is best-effort against an internal rule set. It is not a substitute for the Olympix audit.
