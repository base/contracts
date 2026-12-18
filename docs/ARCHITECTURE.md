# Base contracts architecture

This document covers the custom smart contract layer that Base builds on top of the OP Stack, along with its privileged roles, upgrade mechanics, and multiproof trust boundaries.

For release branching, release candidates, and publishing, see [docs/RELEASE.md](RELEASE.md).

## Contract inventory

Base's custom layer consists of L1 proof verification, L1 upgrade scheduling, L2 sub-second timekeeping, and L2-to-L1 fee disbursement.

| Contract | Path | Layer | Upgradeable | Purpose |
| --- | --- | --- | --- | --- |
| `AggregateVerifier` | `src/L1/proofs/AggregateVerifier.sol` | L1 | Clone per game | Multiproof dispute game aggregating TEE and ZK proofs (`GameTypes.AGGREGATE_VERIFIER = 621`). |
| `Verifier` | `src/L1/proofs/Verifier.sol` | L1 | Abstract base | Shared nullification state and game-caller validation for proof verifiers. |
| `TEEVerifier` | `src/L1/proofs/tee/TEEVerifier.sol` | L1 | No (immutable) | Verifies enclave signatures over proof journals against `TEEProverRegistry`. |
| `TEEProverRegistry` | `src/L1/proofs/tee/TEEProverRegistry.sol` | L1 | Yes (proxy) | Registers AWS Nitro enclave signers and manages the TEE proposer allowlist. |
| `ZKVerifier` | `src/L1/proofs/zk/ZKVerifier.sol` | L1 | No (immutable) | Adapts `IVerifier` to a Succinct SP1 verifier gateway (`ISP1Verifier`). |
| `ProtocolVersions` | `src/L1/ProtocolVersions.sol` | L1 | Yes (proxy) | Append-only hardfork activation schedule and hash-chain commitment (`scheduleId`). |
| `BalanceTracker` | `src/L1/BalanceTracker.sol` | L1 | Yes (proxy) | Refills L1 system addresses to target balances and forwards remaining ETH to `PROFIT_WALLET`. |
| `BaseTime` | `src/L2/BaseTime.sol` | L2 | Yes (predeploy proxy) | Stores the millisecond component of the current L2 block timestamp at `0x4200000000000000000000000000000000000030`. |
| `FeeDisburser` | `src/L2/FeeDisburser.sol` | L2 | Yes (proxy) | Withdraws ETH from L2 fee vaults and bridges it to `L1_WALLET`. |

### Inherited OP Stack boundary

Base's custom contracts rely on inherited OP Stack contracts for game creation, anchor state tracking, withdrawal finalization, pausing, and proxy administration:

- `src/L1/proofs/DisputeGameFactory.sol` deploys `AggregateVerifier` clones with immutable arguments (CWIA) via `createWithInitData`, holds the per-game-type `initBonds`, and maps `GameType` to its implementation.
- `src/L1/proofs/AnchorStateRegistry.sol` tracks the latest finalized anchor game, `respectedGameType`, `disputeGameBlacklist`, `retirementTimestamp`, and the post-resolution `DISPUTE_GAME_FINALITY_DELAY_SECONDS` airgap.
- `src/L1/proofs/DelayedWETH.sol` holds game bonds and enforces `DELAY_SECONDS` between `unlock` and `withdraw`.
- `src/L1/OptimismPortal2.sol` validates withdrawal proofs against `AnchorStateRegistry.isGameProper`, `isGameRespected`, and `isGameClaimValid`.
- `src/L1/SystemConfig.sol` stores `GUARDIAN`, `INCIDENT_RESPONDER`, and the system-wide `pauseTimestamp` (which expires after `PAUSE_EXPIRY = 7_884_000` seconds).
- `src/universal/ProxyAdmin.sol` and `src/universal/ProxyAdminOwnedBase.sol` govern ERC-1967 proxy upgrades and owner-gated initialization.

L1/L2 bridges, cross-domain messengers, `L1Block`, `GasPriceOracle`, `L2ToL1MessagePasser`, and the `FeeVault` predeploys follow standard OP Stack behavior.

## Multiproof verification

`AggregateVerifier` (`0.3.0`) is deployed as a Solady `Clone` with immutable arguments per output proposal. Each game chains onto a valid parent game (or onto `ANCHOR_STATE_REGISTRY` for the first game) and commits to a fixed number of intermediate output roots in `extraData`, where the final intermediate root must equal `rootClaim()`.

### Game initialization and L1 origin binding

`DisputeGameFactory.createWithInitData` deploys the clone and calls `AggregateVerifier.initializeWithInitData(bytes proof)` with the bond (`msg.value`), depositing it into `DELAYED_WETH`. Initialization enforces:

1. **Exact calldata size.** `calldatasize()` must equal `INITIALIZE_CALLDATA_SIZE + 0x40 + paddedProofLength`, preventing extra bytes in `extraData` from creating duplicate UUIDs for the same proposal.
2. **Valid parent and contiguous block interval.** If `parentAddress() != address(ANCHOR_STATE_REGISTRY)`, the parent game must be registered, respected, not blacklisted, not retired, and not resolved as `CHALLENGER_WINS`. The claimed `l2SequenceNumber()` must equal `startingOutputRoot.l2SequenceNumber + blockInterval`, where `blockInterval` is selected from `startingOutputRoot.l2SequenceNumber` via `intervalsForStartingBlock`.
3. **Pinned upgrade schedule.** The game derives the ending block's L2 timestamp (`claimTimestamp`), requires `claimTimestamp <= block.timestamp`, and stores `scheduleId = PROTOCOL_VERSIONS.activatedScheduleId(claimTimestamp)`.
4. **Verified L1 origin.** Initialization accepts an explicit `(l1OriginHash, l1OriginNumber)` in the proof prefix and verifies it against `blockhash()` within `BLOCKHASH_WINDOW` (256 blocks) or against the EIP-2935 history contract (`0x0000F90827F1C53a10cb7A02335B175320002935`) within `EIP2935_WINDOW` (8191 blocks). Subsequent proofs in `verifyProposalProof`, `challenge`, and `nullify` journal the factory-captured `l1Head()` instead.
5. **Initial proof verification.** The game verifies the initial TEE or ZK proof and sets `bondRecipient = gameCreator()`.

### Proof journals and verifiers

Both verifiers inherit `src/L1/proofs/Verifier.sol`, which holds `ANCHOR_STATE_REGISTRY` and the `nullified` boolean checked by the `notNullified` modifier.

Every proof commits to a `keccak256` journal packing:

```text
proposer || l1OriginHash || startingRoot || startingL2SequenceNumber ||
endingRoot || endingL2SequenceNumber || intermediateRoots ||
CONFIG_HASH || programOrImageHash || scheduleId
```

- **TEE path (`ProofType.TEE`, `TEEVerifier` `0.2.1`).** `AggregateVerifier` sets `programOrImageHash = TEE_IMAGE_HASH` and passes `proposer (20 bytes) || signature (65 bytes)` to `TEE_VERIFIER.verify`. `TEEVerifier` recovers the signer with `ECDSA.tryRecover(journal, signature)` (raw hash, no Ethereum signed-message prefix) and requires three checks against `TEEProverRegistry`: `isValidProposer(proposer)`, `isRegisteredSigner(signer)`, and `signerImageHash(signer) == imageId`.
- **ZK path (`ProofType.ZK`, `ZKVerifier` `0.1.0`).** `AggregateVerifier` sets `programOrImageHash = ZK_RANGE_HASH` and passes `(proofBytes, ZK_AGGREGATE_HASH, journal)` to `ZK_VERIFIER.verify`, which calls `SP1_VERIFIER.verifyProof(imageId, abi.encodePacked(journal), proofBytes)`.
- **Domain separation.** `ProtocolVersions.scheduleId` commits only to upgrade IDs and timestamps. `AggregateVerifier` does not separately pack `L2_CHAIN_ID` or `PROTOCOL_VERSIONS` into the journal, so deployment-level domain separation depends on `CONFIG_HASH`.

### Enclave registration (`TEEProverRegistry`)

`TEEProverRegistry` (`0.6.2`) registers enclave signers via `registerSigner(attestationTbs, signature, hints)`. It delegates COSE Sign1 and P-384 verification to the immutable `NITRO_VALIDATOR` (whose certificate chain must be pre-cached), checks that the attestation timestamp is strictly before `block.timestamp` and less than `MAX_AGE` (60 minutes) old, extracts the 48-byte SHA-384 PCR0 measurement, rejects debug-mode enclaves (`DEBUG_MODE_PCR0_HASH`), and derives the signer address from the 65-byte uncompressed secp256k1 public key.

Registration does not compare PCR0 against the active `AggregateVerifier.TEE_IMAGE_HASH`. Enclaves running an upcoming hardfork image can register ahead of time without producing valid proofs until a new `AggregateVerifier` with that `TEE_IMAGE_HASH` is deployed, because `TEEVerifier.verify` enforces `signerImageHash(signer) == imageId` on every proof.

### Finalization timing and block cadence

`AggregateVerifier` requires `PROOF_THRESHOLD = 1` proof to resolve:

- One valid proof sets `expectedResolution` using `SLOW_FINALIZATION_DELAY` (5 days).
- Submitting the second proof type via `verifyProposalProof` reduces `expectedResolution` using `FAST_FINALIZATION_DELAY` (1 day), clamped to never increase an earlier deadline.
- `resolve()` requires the parent game to be resolved first. If the parent resolved as `CHALLENGER_WINS` (or is blacklisted or retired in `AnchorStateRegistry`), the child resolves immediately to `CHALLENGER_WINS`. Otherwise, once `gameOver()` (`expectedResolution <= block.timestamp`) holds and `proofCount >= PROOF_THRESHOLD`, `resolve()` sets `DEFENDER_WINS` (or `CHALLENGER_WINS` if challenged).
- `closeGame()` requires the system not to be paused and `ANCHOR_STATE_REGISTRY.isGameFinalized(this)` to be true, then attempts `ANCHOR_STATE_REGISTRY.setAnchorState(this)`.

`AggregateVerifier` supports the L2 block-time speedup (hardfork index `FAST_BLOCK_UPGRADE_INDEX = 13`, switching from `L2_BLOCK_TIME` to `FAST_BLOCKS_PER_SECOND = 5` blocks per second). Both interval pairs (`SLOW_BLOCK_INTERVAL` / `SLOW_INTERMEDIATE_BLOCK_INTERVAL` and `FAST_BLOCK_INTERVAL` / `FAST_INTERMEDIATE_BLOCK_INTERVAL`) must divide evenly and yield the same `intermediateOutputRootsCount()` so the CWIA `extraData` layout stays fixed across the fork.

## Challenge, nullification, and fallback flows

### ZK challenge against a TEE proposal

If an in-progress game has a TEE proof and no ZK proof, anyone can call `AggregateVerifier.challenge(proofBytes, intermediateRootIndex, intermediateRootToProve)` with a `ProofType.ZK` proof for a single intermediate segment whose ending root differs from the proposed intermediate root.

The game must pass `_isValidGame(this)` and its parent must not be `CHALLENGER_WINS`. On a valid ZK proof:

- `AggregateVerifier` sets `proofTypeToProver[ProofType.ZK]` to `msg.sender` and increments `proofCount`.
- `AggregateVerifier` sets `counteredByIntermediateRootIndexPlusOne` to `intermediateRootIndex + 1`.
- `AggregateVerifier` extends `expectedResolution` to `block.timestamp + SLOW_FINALIZATION_DELAY` (5 days) to leave a window for ZK nullification if the ZK proof itself is unsound.
- When `resolve()` executes after that delay, the game resolves to `CHALLENGER_WINS` and `bondRecipient` switches to `proofTypeToProver[ProofType.ZK]`.

A ZK-only proposal cannot be challenged by a TEE proof; contesting a ZK proof requires `nullify()`.

### Soundness nullification

`AggregateVerifier.nullify(proofBytes, intermediateRootIndex, intermediateRootToProve)` handles a soundness break where a single proof system produces valid proofs for two conflicting output roots on the same segment:

- **Unchallenged game.** Any proof type already recorded in `proofTypeToProver` (TEE or ZK) can be nullified by submitting a valid proof of the same type for a different intermediate root at `intermediateRootIndex`.
- **Challenged game (`counteredByIntermediateRootIndexPlusOne > 0`).** Only `ProofType.ZK` can be nullified, and only at the challenged `intermediateRootIndex` by proving the original proposed intermediate root.

When `nullify()` succeeds:

1. `_proofRefutedUpdate(proofType)` clears `proofTypeToProver[proofType]`, clears `counteredByIntermediateRootIndexPlusOne` if `proofType == ProofType.ZK`, decrements `proofCount`, and resets `expectedResolution` to `block.timestamp + SLOW_FINALIZATION_DELAY` if one proof remains or `type(uint64).max` if zero proofs remain.
2. `AggregateVerifier` calls `IVerifier.nullify()` on `ZK_VERIFIER` or `TEE_VERIFIER`.
3. `Verifier.nullify()` verifies via `ANCHOR_STATE_REGISTRY` that `msg.sender` is a registered, respected, non-blacklisted, non-retired dispute game, then sets `nullified = true` permanently.

### Propagation and recovery after nullification

- **Immediate block on new proofs.** Any further call to `verify()` on the nullified verifier reverts with `Nullified()`.
- **Existing in-progress games.** When `resolve()` runs on another game that accepted a proof from the nullified verifier, `_updateProofCount()` detects `TEE_VERIFIER.nullified()` or `ZK_VERIFIER.nullified()`, calls `_proofRefutedUpdate`, and returns `GameStatus.IN_PROGRESS` without resolving the game.
- **Fallback to the remaining proof system.** If a game still has the other proof type (or receives it via `verifyProposalProof`), `proofCount` is 1 and the game can still resolve after `SLOW_FINALIZATION_DELAY`.
- **Unprovable games and bond recovery.** If `proofCount` drops to 0, `expectedResolution` becomes `type(uint64).max`. The game cannot resolve unless another valid proof is submitted. After 14 days from `createdAt`, `claimCredit()` allows unlocking and withdrawing the bond through `DELAYED_WETH`.
- **Verifier replacement.** `Verifier.nullified` has no reset function. Restoring the nullified proof system requires deploying a fixed verifier contract and a new `AggregateVerifier` implementation pointing to it, then registering that implementation in `DisputeGameFactory` via `setImplementation`.

### Guardian emergency controls

If both proof systems fail or a bad game threatens withdrawals, the `SystemConfig.guardian()` role provides emergency controls through `AnchorStateRegistry` and `SystemConfig`:

- `AnchorStateRegistry.blacklistDisputeGame(game)` invalidates a specific game and causes its descendants to resolve to `CHALLENGER_WINS`.
- `AnchorStateRegistry.updateRetirementTimestamp()` retires all games created at or before `block.timestamp`.
- `AnchorStateRegistry.setRespectedGameType(gameType)` switches the game type accepted by `OptimismPortal2`.
- `SystemConfig.pause()` (also callable by `SystemConfig.incidentResponder()`) blocks `closeGame()`, `DelayedWETH.withdraw()`, and withdrawal finalization until the Guardian calls `unpause()` or `PAUSE_EXPIRY` elapses.

## Upgrade schedule and L2/L1 operations

### `ProtocolVersions` (`src/L1/ProtocolVersions.sol`, `1.0.0`)

`ProtocolVersions` maintains an append-only array of hardfork activation timestamps indexed by ascending numeric `id` (0, 1, 2, ...). Human-readable names live offchain.

- **Hash-chain commitment.** `_upgradeScheduleId[0]` is `bytes32(0)`, and each link is `keccak256(abi.encode(_upgradeScheduleId[i], i, _timestamps[i]))`. `scheduleId()` returns the tail; `activatedScheduleId(l2Timestamp)` returns the cumulative link through the highest upgrade with `0 < timestamp <= l2Timestamp`.
- **Timing guards.** Every non-zero post-initialization timestamp must be at least `MIN_NOTICE` (1 hour) in the future. Once a scheduled activation is within `FREEZE_WINDOW` (1 hour) of `block.timestamp` or has already passed, `_assertNotFrozen` rejects all changes from both `setTimestamp` and `delayTimestamp`.
- **Ordering guards.** Non-zero timestamps must be monotonically non-decreasing by `id`, and `_assertNoScheduledSuccessor` prevents creating or filling a zero-valued hole below a scheduled successor. Together with the freeze window, these rules ensure that `activatedScheduleId(claimTimestamp)` pinned by an initialized `AggregateVerifier` game cannot change retroactively.
- **Minimum protocol version.** `minimumProtocolVersion` (non-zero, up to 128 bits) is an offchain client signal and is excluded from `scheduleId`.

### `BaseTime` (`src/L2/BaseTime.sol`, `1.0.0`)

`BaseTime` is a proxied predeploy at `0x4200000000000000000000000000000000000030` that exposes sub-second L2 block time for 200 ms blocks:

- `setTimestampMillisPart(uint16)` accepts only `0`, `200`, `400`, `600`, or `800` and reverts unless `msg.sender == Constants.DEPOSITOR_ACCOUNT` (`0xDeaDDEaDDeAdDeAdDEAdDEaddeAddEAdDEAd0001`), the protocol system-transaction sender.
- `timestampMs()` returns `uint64(block.timestamp * 1000 + timestampMillisPart)`.

### `FeeDisburser` (`src/L2/FeeDisburser.sol`, `1.0.0`) and `BalanceTracker` (`src/L1/BalanceTracker.sol`)

These two contracts form the permissionless L2-to-L1 fee pipeline:

1. On L2, anyone can call `FeeDisburser.disburseFees()` once `FEE_DISBURSEMENT_INTERVAL` (at least 24 hours, set as an immutable) has elapsed since `lastDisbursementTime`. It checks that `SEQUENCER_FEE_WALLET`, `BASE_FEE_VAULT`, and `L1_FEE_VAULT` each withdraw on L2 to the `FeeDisburser` address, withdraws from each vault whose balance meets `MIN_WITHDRAWAL_AMOUNT()`, and bridges the entire contract balance via `L2StandardBridge.bridgeETHTo` to `L1_WALLET` with `WITHDRAWAL_MIN_GAS = 35_000`. `OPERATOR_FEE_VAULT` is intentionally omitted.
2. On L1, `BalanceTracker` receives ETH (typically as `L1_WALLET` or via top-ups). Anyone can call `BalanceTracker.processFees()` to refill up to `MAX_SYSTEM_ADDRESS_COUNT` (20) configured `systemAddresses` up to their `targetBalances` via `SafeCall.send`, then forward all remaining ETH to the immutable `PROFIT_WALLET`. Failed sends emit `ProcessedFunds` or `SentProfit` with `success = false` rather than reverting the loop.

## Privileged roles and trust boundaries

| Role | Where defined | Capabilities | Explicit limits |
| --- | --- | --- | --- |
| `ProxyAdmin` owner | `ProxyAdmin.owner()` (read via `ProxyAdminOwnedBase.proxyAdminOwner()`) | Upgrades proxied contracts via `ProxyAdmin.upgrade` and `upgradeAndCall`; initializes `ProxyAdminOwnedBase` contracts; registers and schedules upgrades, sets `minimumProtocolVersion`, and appoints `incidentResponder` in `ProtocolVersions`; calls `DelayedWETH.recover` and `hold`. | Cannot modify or clear a `ProtocolVersions` timestamp within `FREEZE_WINDOW` or after activation, cannot bypass `MIN_NOTICE`, and cannot un-nullify a `Verifier`. |
| `ProtocolVersions.incidentResponder` | `ProtocolVersions.incidentResponder` | Calls `ProtocolVersions.delayTimestamp(id, newTimestamp)` to push an already-scheduled upgrade later. | Cannot register upgrades, schedule an unscheduled upgrade, clear a timestamp, move an activation earlier, or touch a frozen/passed activation. |
| `TEEProverRegistry` owner | `OwnableManagedUpgradeable.owner()` | Calls `setProposer`, `setGameType`, `registerSigner`, `deregisterSigner`, `transferOwnership`, `renounceOwnership`, `transferManagement`, and `renounceManagement`. | `registerSigner` still requires a valid `NITRO_VALIDATOR` attestation; `setGameType` requires a non-zero `TEE_IMAGE_HASH` on the factory implementation. |
| `TEEProverRegistry` manager | `OwnableManagedUpgradeable.manager()` | Calls `registerSigner`, `deregisterSigner`, `transferManagement`, and `renounceManagement`. | Cannot modify the proposer allowlist (`setProposer`) or `gameType` (`setGameType`). |
| `DisputeGameFactory` owner | `DisputeGameFactory.owner()` (`OwnableUpgradeable`) | Calls `setImplementation` and `setInitBond` per `GameType`. | Does not directly control `AnchorStateRegistry.respectedGameType` or blacklist existing games. |
| `SystemConfig` guardian | `SystemConfig.guardian()` (`GUARDIAN` immutable) | Calls `AnchorStateRegistry.blacklistDisputeGame`, `updateRetirementTimestamp`, and `setRespectedGameType`; calls `SystemConfig.pause`, `unpause`, and `extend`. | Cannot upgrade proxies or forge proofs. |
| `SystemConfig` incident responder | `SystemConfig.incidentResponder()` (`INCIDENT_RESPONDER` immutable) | Calls `SystemConfig.pause()`. | Cannot call `unpause()` or `extend()`, and cannot re-pause after a pause expires until the Guardian unpauses. |
| Registered TEE proposer | `TEEProverRegistry.isValidProposer` | Can submit TEE proofs in `AggregateVerifier` (proposer address is bound into the signed journal). | Proof still requires a valid signature from a registered Nitro enclave whose `signerImageHash` matches `TEE_IMAGE_HASH`. |
| Registered TEE signer | `TEEProverRegistry.isRegisteredSigner` + `signerImageHash` | Signs TEE proof journals for a specific PCR0 image hash. | Bound to a single `TEE_IMAGE_HASH`; can be challenged by any ZK prover via `challenge()` or nullified via `nullify()`. |
| Permissionless callers | Anyone | Can submit ZK proofs (`initializeWithInitData` with ZK, `verifyProposalProof` with ZK, `challenge`, `nullify`), resolve and close games (`resolve`, `closeGame`, `claimCredit`), and run `FeeDisburser.disburseFees()` and `BalanceTracker.processFees()`. | Bound by cryptographic proof verification, time delays, and immutable target addresses. |
| L2 depositor account | `Constants.DEPOSITOR_ACCOUNT` | Calls `BaseTime.setTimestampMillisPart`. | Protocol-injected system transaction only; cannot set values outside `{0, 200, 400, 600, 800}`. |

## Upgrade mechanics

Contracts in Base's custom layer follow two upgrade patterns:

1. **Proxied contracts (`ProtocolVersions`, `TEEProverRegistry`, `FeeDisburser`, `BalanceTracker`, `BaseTime`).**
   - `ProxyAdmin.upgrade` and `ProxyAdmin.upgradeAndCall` swap the ERC-1967 implementation behind each proxy.
   - Implementations that use storage initialization (`ProtocolVersions`, `TEEProverRegistry`, `BalanceTracker`) call `_disableInitializers()` in their constructors so the bare implementation cannot be initialized.
   - `ProtocolVersions` inherits `ProxyAdminOwnedBase` and `ReinitializableBase(1)`, gating `initialize` with `reinitializer(initVersion())` and `_assertOnlyProxyAdminOrProxyAdminOwner()`.
   - `TEEProverRegistry` uses OpenZeppelin `initializer` and `OwnableManagedUpgradeable` with a 48-slot storage gap (`__gap`).
   - `BalanceTracker` uses OpenZeppelin `reinitializer(3)` on `initialize` (with no caller check in `initialize` itself, so upgrades that re-initialize it must run atomically through `upgradeAndCall`).
   - `FeeDisburser` stores `L1_WALLET` and `FEE_DISBURSEMENT_INTERVAL` as immutables; changing them requires deploying a new implementation and upgrading the proxy.
   - `BaseTime` is a proxied L2 predeploy with a single storage slot (`timestampMillisPart`) and no initializer.

2. **Immutable non-proxied contracts (`AggregateVerifier`, `TEEVerifier`, `ZKVerifier`).**
   - `TEEVerifier` and `ZKVerifier` are deployed directly with immutable dependencies (`TEE_PROVER_REGISTRY`, `SP1_VERIFIER`, `ANCHOR_STATE_REGISTRY`) and permanent `nullified` flags.
   - `AggregateVerifier` bakes all proof parameters (`TEE_VERIFIER`, `ZK_VERIFIER`, `TEE_IMAGE_HASH`, `ZK_RANGE_HASH`, `ZK_AGGREGATE_HASH`, `CONFIG_HASH`, `PROTOCOL_VERSIONS`, and slow/fast intervals) into constructor immutables.
   - Rotating a verifier, image hash, proving key, or interval config requires deploying a new `AggregateVerifier` implementation and calling `DisputeGameFactory.setImplementation(GameTypes.AGGREGATE_VERIFIER, newImpl)`. Existing clones continue running against the implementation they were cloned from.
