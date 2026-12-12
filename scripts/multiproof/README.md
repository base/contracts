# Multiproof Deployment Guide

This guide covers deploying the multiproof contracts and registering a prover on Sepolia.

---

## ⚠️ Dev/Test Scripts Only

The scripts in this directory are **development and testing tools only**. They are not suitable for production deployments. Specifically, the NoNitro path (`DeployDevNoNitro.s.sol`):

- Does **no AWS Nitro attestation checking**. Instead it uses a bypass function for quickly registering provers: [`MockDevTEEProverRegistry.addDevSigner()`](https://github.com/base/contracts/blob/main/test/mocks/MockDevTEEProverRegistry.sol#L22)
- Uses a simplified mock `AnchorStateRegistry` (with some differences from the real one): [`MockAnchorStateRegistry`](https://github.com/base/contracts/blob/main/scripts/multiproof/mocks/MockAnchorStateRegistry.sol)

---

## Prerequisites

Install dependencies if you haven't already (required after any `lib/` changes):

```bash
just deps
```

---

## Path 1: NoNitro (Dev — No Attestation)

Use this when you don't have access to an AWS Nitro enclave and want to quickly test the prover without attestation overhead.

### Step 1: Create and configure a local Sepolia deploy config

Use the tracked local config as a schema template. The copied file is ignored by Git:

```bash
cp deploy-config/local.json deploy-config/sepolia.local.json
```

Replace every local-network value with the current Sepolia deployment values before running the script. The local template omits `l2BlockTime` and `l2GenesisTimestamp`; add the non-zero Base Sepolia values shown below because deployment preflight requires both. Ensure `finalSystemOwner` is set to the address you will deploy from (i.e. the address on your Ledger at the HD path you intend to use). This address becomes the owner of all deployed contracts and must sign all subsequent admin calls.

```json
{
  "finalSystemOwner": "0xYOUR_DEPLOYER_ADDRESS",
  "l2BlockTime": 2,
  "l2GenesisTimestamp": 1691802540,
  ...
}
```

Other relevant fields:

| Field                          | Description                                                                       |
| ------------------------------ | --------------------------------------------------------------------------------- |
| `teeProposer`                  | Address to be registered as the TEE proposer                                      |
| `teeImageHash`                 | PCR0 hash used when registering the dev signer (use `bytes32(0x01...01)` for dev) |
| `multiproofGameType`           | Game type ID for the dispute game                                                 |
| `multiproofGenesisOutputRoot`  | Initial anchor output root                                                        |
| `multiproofGenesisBlockNumber` | Initial anchor L2 block number                                                    |
| `protocolVersionsInitialSchedule` | Hardfork activation timestamps in the node's fork order, `0` for unscheduled forks. Omit for a chain with no history; past activations cannot be added after deployment |
| `protocolVersionsInitialMinimumVersion` | Non-zero packed semver required by nodes |

### Step 2: Deploy contracts

```bash
DEPLOY_CONFIG_PATH=deploy-config/sepolia.local.json forge script scripts/multiproof/DeployDevNoNitro.s.sol --rpc-url https://sepolia.base.org --broadcast --ledger --hd-paths "m/44'/60'/1'/0/0"
```

On success, deployed addresses are printed to the console and saved to `deployments/<chainId>-dev-no-nitro.json`. You will need the `AnchorStateRegistry` and `TEEProverRegistry` addresses for the steps below.

### Step 3: Set the anchor state

The proving system needs a recent anchor state to catch up to chain tip. Set this immediately after deployment using a fresh block.

Replace `<L2_ARCHIVE_RPC_URL>` with your Base Sepolia archive RPC URL and `<L2_ROLLUP_RPC_URL>` with the Base Sepolia op-node RPC URL that supports `optimism_outputAtBlock`. Use your Ethereum Sepolia RPC URL for `<L1_SEPOLIA_RPC_URL>` and your enclave RPC URL for `<ENCLAVE_RPC_URL>`.

```bash
# 1. Get the latest L2 block number
BLOCK=$(cast block-number --rpc-url "<L2_ARCHIVE_RPC_URL>")

# 2. Get the output root at that block
OUTPUT_ROOT=$(cast rpc optimism_outputAtBlock $(cast 2h $BLOCK) --rpc-url "<L2_ROLLUP_RPC_URL>" | jq -r '.outputRoot')

# 3. Set the anchor state on the deployed MockAnchorStateRegistry
#    Replace 0x983b... with the AnchorStateRegistry address from your deployment output
cast send 0x983bD53AE522C74F1d505fb3A55d5d5B774573A7 \
  "setAnchorState(bytes32,uint256)" $OUTPUT_ROOT $BLOCK \
  --rpc-url "<L1_SEPOLIA_RPC_URL>" \
  --ledger --mnemonic-derivation-path "m/44'/60'/1'/0/0"
```

> **Note:** `MockAnchorStateRegistry.setAnchorState()` has no access control — any address can call it.

### Step 4: Get the enclave signer public key

Query the enclave for its signer public key:

```bash
cast rpc enclave_signerPublicKey -r "<ENCLAVE_RPC_URL>"
```

This returns a raw byte array representing an uncompressed secp256k1 public key (65 bytes, starting with `0x04`). To convert it to an Ethereum address, strip the `0x04` prefix byte, keccak256-hash the remaining 64 bytes, and take the last 20 bytes:

```bash
# Example — replace the array with the actual bytes returned by enclave_signerPublicKey
% PUB_KEY_HEX=$(python3 -c 'data=[4,100,32,206,76,214,221,167,247,152,244,81,135,139,245,114,92,16,194,181,5,126,180,170,159,214,176,6,51,103,228,117,224,176,243,160,107,112,6,214,20,46,169,42,75,45,190,178,224,54,111,208,42,6,11,198,138,118,144,226,1,147,38,86,196]; print("0x" + bytes(data[1:]).hex())')
% HASH=$(cast keccak $PUB_KEY_HEX)
% RAW_ADDRESS="0x${HASH: -40}"
% cast to-check-sum-address $RAW_ADDRESS
0x0cbe4A965B41DA6B2D5AF4d53c0C16a37d6f9F7D
```

### Step 5: Register the dev signer

Call `addDevSigner` on the deployed `DevTEEProverRegistry` with the **signer address** derived in Step 4.

> **Note:** PCR0 enforcement is handled by `AggregateVerifier` (which bakes `teeImageHash` into the
> journal the enclave signs). The registry only tracks which signer addresses are valid.

```bash
# Replace:
#   0x587d... with the TEEProverRegistry address from your deployment output
#   0x080f... with the signer address derived in Step 4
cast send 0x587d410B205449fB889EC4a5b351D375C656d084 \
  "addDevSigner(address)" \
  0x080f42420846c613158D7b4334257C78bE5A9B90 \
  --rpc-url "<L1_SEPOLIA_RPC_URL>" \
  --ledger --mnemonic-derivation-path "m/44'/60'/1'/0/0"
```

The deployer address (`finalSystemOwner`) is the owner of `DevTEEProverRegistry` and must sign this call.

---

## Path 2: WithNitro (Dev — Real Attestation)

Deploy the hinted validator stack, using production-controlled owner and revoker addresses:

```bash
forge script scripts/multiproof/DeployNitroValidatorStack.s.sol:DeployNitroValidatorStack \
  --sig "run(address,address)" <CERT_MANAGER_OWNER> <CERT_MANAGER_REVOKER> \
  --broadcast --rpc-url <RPC_URL> --private-key <DEPLOYER_KEY>
```

Copy the `NitroValidator` address from `deployments/<chain-id>-nitro-validator.json` into the
deploy config's `nitroValidator` field.

Run `DeployDevWithNitro.s.sol`. Before registering a signer, pre-cache every non-root CA and the
leaf certificate in the validator's `CertManager`. The dependency's call-plan tool can generate
the ordered certificate calls and hints for development:

```bash
node lib/nitro-validator/tools/hinted_attestation_calls.js fixture \
  --cert-manager <CERT_MANAGER> --validator <NITRO_VALIDATOR>
```

After the certificate chain is cached, submit the signed TBS and attestation-signature hints:

```bash
cast send <TEE_PROVER_REGISTRY> \
  "registerSigner(bytes,bytes,bytes)" \
  <ATTESTATION_TBS> <SIGNATURE> <ATTESTATION_HINTS> \
  --rpc-url <RPC_URL> --private-key <OWNER_OR_MANAGER_KEY>
```

The Registry requires a 48-byte PCR0, a 65-byte `0x04 || x || y` secp256k1 `public_key`, and an
attestation timestamp strictly within the previous 60 minutes.

---

## Pre-Seeding Games (Post-Deployment)

After deploying via either path, you can pre-seed the `DisputeGameFactory` with a chain of `AggregateVerifier` games. This is useful for testing forward traversal at proposer restart — the proposer can walk the linked list of games to find where to resume.

Games are created using `ProofType.ZK` with the `MockVerifier` (deployed by both WithNitro and NoNitro), which auto-accepts any proof. The output roots themselves are real values fetched from an L2 archive node.

### Step 1: Set the anchor state

Pick an anchor block far enough behind the L2 tip to cover all the games you want to create. Each game covers one block interval of L2 blocks — 600 on slow (pre-Cobalt) blocks, 6,000 on fast (post-Cobalt) ones — so for 500 slow-block games you need 300,000 blocks of headroom.

`SeedGames.s.sol` reads the interval off the deployed `AggregateVerifier` and picks the side that matches the anchor block, so nothing needs changing here for Cobalt. The contract exposes the two pairs as `SLOW_BLOCK_INTERVAL` / `SLOW_INTERMEDIATE_BLOCK_INTERVAL` and `FAST_BLOCK_INTERVAL` / `FAST_INTERMEDIATE_BLOCK_INTERVAL`. `generate-roots.sh` cannot see the chain, so pass `BLOCK_INTERVAL=6000 INTERMEDIATE_BLOCK_INTERVAL=300` when seeding a devnet on which Cobalt is already active; seeding will abort on a mismatched roots file rather than create bad games.

```bash
# Calculate an anchor block 300,000 blocks behind the L2 tip
ANCHOR_BLOCK=$(( $(cast block-number --rpc-url $L2_RPC_URL) - 300000 ))

# Get the real output root at that block
OUTPUT_ROOT=$(cast rpc optimism_outputAtBlock $(printf "0x%x" $ANCHOR_BLOCK) \
  --rpc-url $L2_RPC_URL | jq -r '.outputRoot')

# Set it on the MockAnchorStateRegistry (no access control — any caller works)
cast send $ANCHOR_STATE_REGISTRY_ADDRESS \
  "setAnchorState(bytes32,uint256)" $OUTPUT_ROOT $ANCHOR_BLOCK \
  --rpc-url $L1_RPC_URL --private-key $PRIVATE_KEY
```

### Step 2: Generate real output roots

Fetch the real L2 output roots for every intermediate block across all games. This queries `optimism_outputAtBlock` on the L2 archive node (10,000 queries for 500 games, parallelized).

```bash
./scripts/multiproof/generate-roots.sh $ANCHOR_BLOCK $L2_RPC_URL 500
```

Arguments: `<anchor_block> <l2_rpc_url> [game_count] [parallelism] [output_file]`

Defaults: `game_count=500`, `parallelism=20`, `output_file=roots.json`.

### Step 3: Move roots file for Foundry access

Foundry's filesystem sandbox only allows reads from paths listed in `foundry.toml` `fs_permissions`. The `deployments/` directory already has read-write access, so move the file there:

```bash
mv roots.json deployments/roots.json
```

### Step 4: Run the seeding script

Create all games on-chain. Each game is chained to the previous one (game 0's parent is the `AnchorStateRegistry`, game N's parent is game N-1). The account running this needs enough ETH for bonds and gas (500 games at 0.00001 ETH bond = 0.005 ETH + gas).

```bash
ROOTS_FILE=./deployments/roots.json \
FACTORY_ADDRESS=$FACTORY_ADDRESS \
ANCHOR_STATE_REGISTRY_ADDRESS=$ANCHOR_STATE_REGISTRY_ADDRESS \
forge script scripts/multiproof/SeedGames.s.sol \
  --rpc-url $L1_RPC_URL --broadcast --private-key $PRIVATE_KEY
```

> **Note:** Use `--private-key` instead of `--ledger` to avoid manually confirming 500 transactions on a hardware wallet.

Optional env vars:

| Variable     | Default      | Description                   |
| ------------ | ------------ | ----------------------------- |
| `GAME_COUNT` | 500          | Number of games to create     |
| `ROOTS_FILE` | `roots.json` | Path to the output roots JSON |

### Step 5: Verify on-chain

```bash
# Check total game count
cast call $FACTORY_ADDRESS "gameCount()(uint256)" --rpc-url $L1_RPC_URL

# Check first game's parent is the AnchorStateRegistry
FIRST_GAME=$(cast call $FACTORY_ADDRESS \
  "gameAtIndex(uint256)(uint32,uint64,address)" 0 --rpc-url $L1_RPC_URL | tail -1)
cast call $FIRST_GAME "parentAddress()(address)" --rpc-url $L1_RPC_URL
```

Output metadata is saved to `deployments/<chainId>-seeded-games.json`.
