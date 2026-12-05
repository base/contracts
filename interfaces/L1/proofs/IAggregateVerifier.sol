// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { IAnchorStateRegistry } from "./IAnchorStateRegistry.sol";
import { IDisputeGameFactory } from "./IDisputeGameFactory.sol";
import { IDelayedWETH } from "./IDelayedWETH.sol";
import { IVerifier } from "./IVerifier.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";
import { GameStatus, GameType, Hash } from "src/libraries/bridge/Types.sol";
import { Claim, Timestamp } from "src/libraries/bridge/LibUDT.sol";

interface IAggregateVerifier {
    enum ProofType {
        TEE,
        ZK
    }

    struct ZkHashes {
        bytes32 rangeHash;
        bytes32 aggregateHash;
    }

    struct ScheduleConfig {
        IProtocolVersions protocolVersions;
        uint256 genesisBlockNumber;
        uint64 genesisTimestamp;
        uint64 blockTime;
    }

    struct IntervalConfig {
        uint256 slowBlockInterval;
        uint256 slowIntermediateBlockInterval;
        uint256 fastBlockInterval;
        uint256 fastIntermediateBlockInterval;
    }

    event Resolved(GameStatus status);
    event Challenged(address indexed challenger, uint256 intermediateRootIndex);
    event Proved(address indexed proposer, ProofType indexed proofType);
    event Nullified(address indexed nullifier, uint256 intermediateRootIndex, bytes32 intermediateRoot);
    event CreditClaimed(address indexed recipient, uint256 amount);

    error AlreadyInitialized();
    error AlreadyProven(ProofType proofType);
    error BondTransferFailed();
    error ClaimAlreadyResolved();
    error GameNotFinalized();
    error GameNotInProgress();
    error GameNotOver();
    error GameNotResolved();
    error GameOver();
    error GamePaused();
    error IntermediateRootMismatch(bytes32 intermediateRoot, bytes32 claim);
    error IntermediateRootSameAsProposed();
    error InvalidBlockInterval(uint256 slowBlockInterval, uint256 slowIntermediateBlockInterval);
    error InvalidGame();
    error InvalidIntermediateRootIndex();
    error InvalidL2BlockTime();
    error InvalidParentGame();
    error InvalidProof();
    error InvalidProofType();
    error L1OriginHashMismatch(bytes32 claimed, bytes32 actual);
    error L1OriginInFuture(uint256 l1OriginNumber, uint256 currentBlock);
    error L1OriginTooOld(uint256 l1OriginNumber, uint256 currentBlock);
    error L2BlockBeforeGenesis(uint256 blockNumber, uint256 genesisBlockNumber);
    error L2TimestampInFuture(uint64 claimTimestamp, uint256 l1Timestamp);
    error L2TimestampOverflow(uint256 blockNumber);
    error MismatchedIntermediateRootCount(uint256 slowCount, uint256 fastCount);
    error MissingProof(ProofType proofType);
    error NoCreditToClaim();
    error NotEnoughProofs();
    error ParentGameNotResolved();
    error Reentrancy();
    error UnexpectedBlockNumber(uint256 expectedBlockNumber, uint256 actualBlockNumber);

    function __constructor__(
        GameType gameType_,
        IAnchorStateRegistry anchorStateRegistry_,
        IDelayedWETH delayedWETH,
        IVerifier teeVerifier,
        IVerifier zkVerifier,
        bytes32 teeImageHash,
        ZkHashes memory zkHashes,
        bytes32 configHash,
        uint256 l2ChainId,
        IntervalConfig memory intervalConfig,
        ScheduleConfig memory scheduleConfig
    ) external;

    function SLOW_FINALIZATION_DELAY() external view returns (uint64);
    function FAST_FINALIZATION_DELAY() external view returns (uint64);
    function EIP2935_CONTRACT() external view returns (address);
    function BLOCKHASH_WINDOW() external view returns (uint256);
    function EIP2935_WINDOW() external view returns (uint256);
    function PROOF_THRESHOLD() external view returns (uint256);
    function DISPUTE_GAME_FACTORY() external view returns (IDisputeGameFactory);
    function DELAYED_WETH() external view returns (IDelayedWETH);
    function TEE_VERIFIER() external view returns (IVerifier);
    function TEE_IMAGE_HASH() external view returns (bytes32);
    function ZK_VERIFIER() external view returns (IVerifier);
    function ZK_RANGE_HASH() external view returns (bytes32);
    function ZK_AGGREGATE_HASH() external view returns (bytes32);
    function CONFIG_HASH() external view returns (bytes32);
    function PROTOCOL_VERSIONS() external view returns (IProtocolVersions);
    function L2_CHAIN_ID() external view returns (uint256);
    function L2_GENESIS_BLOCK_NUMBER() external view returns (uint256);
    function L2_GENESIS_TIMESTAMP() external view returns (uint64);
    function L2_BLOCK_TIME() external view returns (uint64);
    function SLOW_BLOCK_INTERVAL() external view returns (uint256);
    function SLOW_INTERMEDIATE_BLOCK_INTERVAL() external view returns (uint256);
    function FAST_BLOCK_INTERVAL() external view returns (uint256);
    function FAST_INTERMEDIATE_BLOCK_INTERVAL() external view returns (uint256);
    function intervalsForStartingBlock(uint256 startingBlock) external view returns (uint256, uint256);

    function startingOutputRoot() external view returns (Hash root, uint256 l2SequenceNumber);
    function bondRecipient() external view returns (address);
    function bondUnlocked() external view returns (bool);
    function bondClaimed() external view returns (bool);
    function bondAmount() external view returns (uint256);
    function counteredByIntermediateRootIndexPlusOne() external view returns (uint256);
    function expectedResolution() external view returns (Timestamp);
    function proofCount() external view returns (uint8);
    function scheduleId() external view returns (bytes32);

    function initializeWithInitData(bytes calldata proof) external payable;
    function verifyProposalProof(bytes calldata proofBytes) external;
    function challenge(
        bytes calldata proofBytes,
        uint256 intermediateRootIndex,
        bytes32 intermediateRootToProve
    )
        external;
    function nullify(
        bytes calldata proofBytes,
        uint256 intermediateRootIndex,
        bytes32 intermediateRootToProve
    )
        external;
    function claimCredit() external;
    function closeGame() external;

    function startingBlockNumber() external view returns (uint256);
    function startingRootHash() external view returns (Hash);
    function teeProver() external view returns (address);
    function zkProver() external view returns (address);
    function gameOver() external view returns (bool);
    function intermediateOutputRootsCount() external view returns (uint256);
    function intermediateOutputRoots() external view returns (bytes memory);
    function intermediateOutputRoot(uint256 index) external view returns (bytes32);
    function parentAddress() external pure returns (address);

    function resolve() external returns (GameStatus);
    function createdAt() external view returns (Timestamp);
    function resolvedAt() external view returns (Timestamp);
    function status() external view returns (GameStatus);
    function gameType() external view returns (GameType);
    function gameData() external view returns (GameType, Claim, bytes memory);
    function extraData() external view returns (bytes memory);
    function anchorStateRegistry() external view returns (IAnchorStateRegistry);
    function wasRespectedGameTypeWhenCreated() external view returns (bool);
    function gameCreator() external pure returns (address);
    function rootClaim() external pure returns (Claim);
    function l1Head() external pure returns (Hash);
    function l2SequenceNumber() external pure returns (uint256);
    function version() external pure returns (string memory);
}
