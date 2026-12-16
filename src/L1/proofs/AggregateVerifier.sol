// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Optimism
import {
    AlreadyInitialized,
    BondTransferFailed,
    ClaimAlreadyResolved,
    GameNotFinalized,
    GameNotInProgress,
    GameNotResolved,
    GamePaused,
    NoCreditToClaim
} from "src/libraries/bridge/Errors.sol";
import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { GameStatus, GameType, Hash, Proposal } from "src/libraries/bridge/Types.sol";
import { Timestamp, Claim } from "src/libraries/bridge/LibUDT.sol";

// Solady
import { FixedPointMathLib } from "lib/solady/src/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "lib/solady/src/utils/ReentrancyGuard.sol";

import { AggregateVerifierArgs } from "src/L1/proofs/AggregateVerifierArgs.sol";
import { BlockCadence } from "src/L1/proofs/BlockCadence.sol";
import { L1OriginVerifier } from "src/L1/proofs/L1OriginVerifier.sol";

import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";

contract AggregateVerifier is AggregateVerifierArgs, ReentrancyGuard, ISemver {
    ////////////////////////////////////////////////////////////////
    //                         Enums                              //
    ////////////////////////////////////////////////////////////////

    /// @notice The type of proof. Can be expanded for different types of ZK proofs.
    enum ProofType {
        TEE,
        ZK
    }

    /// @notice Hashes for the ZK proving programs.
    struct ZkHashes {
        bytes32 rangeHash;
        bytes32 aggregateHash;
    }

    /// @notice Upgrade registry and L2 timestamp anchor used to pin proof games.
    struct ScheduleConfig {
        IProtocolVersions protocolVersions;
        uint256 genesisBlockNumber;
        uint64 genesisTimestamp;
        uint64 blockTime;
        uint256 fastBlockUpgradeIndex;
        uint256 fastBlocksPerSecond;
    }

    /// @notice Proposal block intervals for each side of the block-speedup activation.
    /// @dev    Both pairs must yield the same intermediate root count, so the CWIA `extraData` layout
    ///         and `INITIALIZE_CALLDATA_SIZE` are identical on both sides of the fork.
    struct IntervalConfig {
        uint256 slowBlockInterval;
        uint256 slowIntermediateBlockInterval;
        uint256 fastBlockInterval;
        uint256 fastIntermediateBlockInterval;
    }

    ////////////////////////////////////////////////////////////////
    //                         Constants                          //
    ////////////////////////////////////////////////////////////////
    /// @notice The slow finalization delay.
    uint64 public constant SLOW_FINALIZATION_DELAY = 5 days;

    /// @notice The fast finalization delay.
    uint64 public constant FAST_FINALIZATION_DELAY = 1 days;

    /// @notice The EIP-2935 blockhash history contract address (deployed post-Pectra).
    /// @dev This contract stores blockhashes for the last ~8192 blocks, extending the
    ///      256-block window of the native blockhash() opcode.
    address public constant EIP2935_CONTRACT = 0x0000F90827F1C53a10cb7A02335B175320002935;

    /// @notice The maximum number of blocks that blockhash() can look back.
    uint256 public constant BLOCKHASH_WINDOW = 256;

    /// @notice The maximum number of blocks that EIP-2935 can look back (~8192).
    uint256 public constant EIP2935_WINDOW = 8191;

    /// @notice The minimum number of proofs required to resolve the game.
    uint256 public constant PROOF_THRESHOLD = 1;

    ////////////////////////////////////////////////////////////////
    //                         Immutables                         //
    ////////////////////////////////////////////////////////////////
    /// @notice The anchor state registry.
    IAnchorStateRegistry internal immutable ANCHOR_STATE_REGISTRY;

    /// @notice The dispute game factory.
    IDisputeGameFactory public immutable DISPUTE_GAME_FACTORY;

    /// @notice The delayed WETH contract.
    IDelayedWETH public immutable DELAYED_WETH;

    /// @notice The TEE prover.
    IVerifier public immutable TEE_VERIFIER;

    /// @notice The hash of the TEE image.
    bytes32 public immutable TEE_IMAGE_HASH;

    /// @notice The ZK prover.
    IVerifier public immutable ZK_VERIFIER;

    /// @notice The hash of the ZK range program.
    bytes32 public immutable ZK_RANGE_HASH;

    /// @notice The hash of the ZK aggregate program.
    bytes32 public immutable ZK_AGGREGATE_HASH;

    /// @notice The hash of the rollup configuration.
    bytes32 public immutable CONFIG_HASH;

    /// @notice The chain ID of the L2 network this contract argues about.
    uint256 public immutable L2_CHAIN_ID;

    /// @notice The L2 genesis block number used as the timestamp anchor.
    uint256 public immutable L2_GENESIS_BLOCK_NUMBER;

    /// @notice The timestamp of the L2 genesis block.
    uint64 public immutable L2_GENESIS_TIMESTAMP;

    /// @notice The legacy number of seconds between consecutive L2 blocks.
    uint64 public immutable L2_BLOCK_TIME;

    /// @notice The ProtocolVersions upgrade index at which L2 blocks switch to the fast cadence.
    uint256 public immutable FAST_BLOCK_UPGRADE_INDEX;

    /// @notice The number of whole fast-cadence L2 blocks produced per second.
    uint256 public immutable FAST_BLOCKS_PER_SECOND;

    /// @notice The block interval between each proposal, for games starting on slow blocks.
    /// @dev    The parent's block number + SLOW_BLOCK_INTERVAL = this proposal's block number.
    uint256 public immutable SLOW_BLOCK_INTERVAL;

    /// @notice The block interval for intermediate proposals, for games starting on slow blocks.
    /// @dev    SLOW_BLOCK_INTERVAL must be divisible by SLOW_INTERMEDIATE_BLOCK_INTERVAL.
    uint256 public immutable SLOW_INTERMEDIATE_BLOCK_INTERVAL;

    /// @notice The block interval between each proposal, for games starting on fast blocks.
    uint256 public immutable FAST_BLOCK_INTERVAL;

    /// @notice The block interval for intermediate proposals, for games starting on fast blocks.
    /// @dev    FAST_BLOCK_INTERVAL must be divisible by FAST_INTERMEDIATE_BLOCK_INTERVAL, and their
    ///         ratio must equal the slow-block one.
    uint256 public immutable FAST_INTERMEDIATE_BLOCK_INTERVAL;

    /// @notice The game type ID.
    GameType internal immutable GAME_TYPE;

    /// @notice The ProtocolVersions upgrade schedule contract.
    IProtocolVersions public immutable PROTOCOL_VERSIONS;

    ////////////////////////////////////////////////////////////////
    //                         State Vars                         //
    ////////////////////////////////////////////////////////////////
    /// @notice The starting timestamp of the game.
    Timestamp public createdAt;

    /// @notice The timestamp of the game's global resolution.
    Timestamp public resolvedAt;

    /// @notice The current status of the game.
    GameStatus public status;

    /// @notice Flag for the `initialize` function to prevent re-initialization.
    bool internal initialized;

    /// @notice A boolean for whether or not the game type was respected when the game was created.
    bool public wasRespectedGameTypeWhenCreated;

    /// @notice The starting output root of the game that is proven from in case of a challenge.
    /// @dev This should match the claim root of the parent game.
    Proposal public startingOutputRoot;

    /// @notice The address that can claim the bond.
    address public bondRecipient;

    /// @notice Whether or not the bond has been unlocked.
    bool public bondUnlocked;

    /// @notice Whether or not the bond has been claimed.
    bool public bondClaimed;

    /// @notice The amount of the bond.
    uint256 public bondAmount;

    /// @notice The index of the intermediate root that countered this game.
    /// @dev The index is 1-based, so the countered intermediate root index is counteredByIntermediateRootIndexPlusOne -
    /// 1. 0 is used to indicate that the game was not countered.
    uint256 public counteredByIntermediateRootIndexPlusOne;

    /// @notice The address that provided a proof of the given type.
    /// @dev The address is the zero address if no proof has been provided or the proof has been nullified.
    mapping(ProofType => address) internal proofTypeToProver;

    /// @notice The timestamp of the game's expected resolution.
    Timestamp public expectedResolution;

    /// @notice The number of proofs provided.
    uint8 public proofCount;

    /// @notice Commitment to upgrades activated at this game's ending L2 block.
    /// @dev Pinned once at initialization. The game's ending L2 block deterministically selects
    ///      the activation cutoff, so every proof for the game commits to the same historical
    ///      schedule even after newer upgrades are registered or activated.
    bytes32 public scheduleId;

    ////////////////////////////////////////////////////////////////
    //                         Events                             //
    ////////////////////////////////////////////////////////////////

    /// @notice Emitted when the game is resolved.
    /// @param status The status of the game.
    event Resolved(GameStatus status);

    /// @notice Emitted when a proposal with a TEE proof is challenged with a ZK proof.
    /// @param challenger The address of the challenger.
    /// @param intermediateRootIndex The index of the intermediate root that was countered.
    event Challenged(address indexed challenger, uint256 intermediateRootIndex);

    /// @notice Emitted when the game is proved.
    /// @param proposer The address of the proposer.
    /// @param proofType The type of proof.
    event Proved(address indexed proposer, ProofType indexed proofType);

    /// @notice Emitted when the game is nullified.
    /// @param nullifier The address of the nullifier.
    /// @param intermediateRootIndex The index of the intermediate root.
    /// @param intermediateRoot The intermediate root.
    event Nullified(address indexed nullifier, uint256 intermediateRootIndex, bytes32 intermediateRoot);

    /// @notice Emitted when a previously accepted proof is refuted due to verifier nullification.
    /// @param proofType The type of proof that was refuted.
    event ProofRefuted(ProofType indexed proofType);

    /// @notice Emitted when the credit is claimed.
    /// @param recipient The address of the recipient.
    /// @param amount The amount of credit claimed.
    event CreditClaimed(address indexed recipient, uint256 amount);

    ////////////////////////////////////////////////////////////////
    //                         Errors                             //
    ////////////////////////////////////////////////////////////////

    /// @notice When the block number is unexpected.
    error UnexpectedBlockNumber(uint256 expectedBlockNumber, uint256 actualBlockNumber);

    /// @notice When the game is over.
    error GameOver();

    /// @notice When the game is not over.
    error GameNotOver();

    /// @notice When the game is invalid.
    error InvalidGame();

    /// @notice When the parent game is invalid.
    error InvalidParentGame();

    /// @notice When the parent game has not resolved.
    error ParentGameNotResolved();

    /// @notice When there is no proof of the given type.
    error MissingProof(ProofType proofType);

    /// @notice When the proof has already been verified.
    error AlreadyProven(ProofType proofType);

    /// @notice When the proof is invalid.
    error InvalidProof();

    /// @notice When an invalid proof type is provided.
    error InvalidProofType();

    /// @notice When the intermediate root index is invalid.
    error InvalidIntermediateRootIndex();

    /// @notice When the intermediate root is the same as the proposed intermediate root.
    error IntermediateRootSameAsProposed();

    /// @notice When the intermediate root does not match the claim.
    error IntermediateRootMismatch(bytes32 intermediateRoot, bytes32 claim);

    /// @notice Thrown when the claimed L2 block's timestamp has not yet been reached on L1.
    error L2TimestampInFuture(uint64 claimTimestamp, uint256 l1Timestamp);

    /// @notice Thrown when there are not enough proofs to resolve the game.
    error NotEnoughProofs();

    /// @param gameType_ The game type.
    /// @param anchorStateRegistry_ The anchor state registry.
    /// @param delayedWETH The delayed WETH contract.
    /// @param teeVerifier The TEE verifier.
    /// @param zkVerifier The ZK verifier.
    /// @param teeImageHash The hash of the TEE image.
    /// @param zkHashes The hashes of the ZK range and aggregate programs.
    /// @param configHash The hash of the rollup configuration.
    /// @param l2ChainId The chain ID of the L2 network.
    /// @param intervalConfig The slow- and fast-block proposal intervals.
    /// @param scheduleConfig Upgrade registry and deterministic L2 timestamp configuration.
    constructor(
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
    )
        AggregateVerifierArgs(BlockCadence.validateIntervals(
                intervalConfig.slowBlockInterval,
                intervalConfig.slowIntermediateBlockInterval,
                intervalConfig.fastBlockInterval,
                intervalConfig.fastIntermediateBlockInterval
            ))
    {
        BlockCadence.validateSchedule(scheduleConfig.blockTime, scheduleConfig.fastBlocksPerSecond);

        // Set up initial game state.
        GAME_TYPE = gameType_;
        ANCHOR_STATE_REGISTRY = anchorStateRegistry_;
        DISPUTE_GAME_FACTORY = ANCHOR_STATE_REGISTRY.disputeGameFactory();
        DELAYED_WETH = delayedWETH;
        TEE_VERIFIER = teeVerifier;
        ZK_VERIFIER = zkVerifier;
        TEE_IMAGE_HASH = teeImageHash;
        ZK_RANGE_HASH = zkHashes.rangeHash;
        ZK_AGGREGATE_HASH = zkHashes.aggregateHash;
        CONFIG_HASH = configHash;
        L2_CHAIN_ID = l2ChainId;
        L2_GENESIS_BLOCK_NUMBER = scheduleConfig.genesisBlockNumber;
        L2_GENESIS_TIMESTAMP = scheduleConfig.genesisTimestamp;
        L2_BLOCK_TIME = scheduleConfig.blockTime;
        FAST_BLOCK_UPGRADE_INDEX = scheduleConfig.fastBlockUpgradeIndex;
        FAST_BLOCKS_PER_SECOND = scheduleConfig.fastBlocksPerSecond;
        SLOW_BLOCK_INTERVAL = intervalConfig.slowBlockInterval;
        SLOW_INTERMEDIATE_BLOCK_INTERVAL = intervalConfig.slowIntermediateBlockInterval;
        FAST_BLOCK_INTERVAL = intervalConfig.fastBlockInterval;
        FAST_INTERMEDIATE_BLOCK_INTERVAL = intervalConfig.fastIntermediateBlockInterval;
        PROTOCOL_VERSIONS = scheduleConfig.protocolVersions;
    }

    /// @notice Initializes the contract.
    /// @param proof Encoding: uint8 proofType || bytes32 l1OriginHash || uint256 l1OriginNumber || verifier payload.
    /// @dev This function may only be called once.
    /// @dev The proof-supplied L1 origin hash is verified against the supplied block number and journaled. It need not
    /// equal `l1Head()`, which the factory captures at game creation for proofs submitted after initialization.
    function initializeWithInitData(bytes calldata proof) external payable virtual {
        // The game must not have already been initialized.
        if (initialized) revert AlreadyInitialized();

        _assertInitializeCalldataSize(proof.length);

        // Last intermediate root has to match the proposal's claim
        if (intermediateOutputRoot(intermediateOutputRootsCount() - 1) != rootClaim().raw()) {
            revert IntermediateRootMismatch(
                intermediateOutputRoot(intermediateOutputRootsCount() - 1), rootClaim().raw()
            );
        }

        // The first game is initialized with a parent address of the AnchorStateRegistry.
        if (parentAddress() != address(ANCHOR_STATE_REGISTRY)) {
            // For subsequent games, get the parent game's information.
            IDisputeGame parentGame = IDisputeGame(parentAddress());

            // Parent game must be registered, respected, not blacklisted, not retired, and not challenged.
            if (!_isValidGame(parentGame)) revert InvalidParentGame();

            startingOutputRoot = Proposal({
                l2SequenceNumber: parentGame.l2SequenceNumber(), root: Hash.wrap(parentGame.rootClaim().raw())
            });
        } else {
            // When there is no parent game, the starting output root is the starting root in the AnchorStateRegistry.
            startingOutputRoot = ANCHOR_STATE_REGISTRY.getStartingAnchorRoot();
        }

        // Resolved once and threaded through both fork-sensitive decisions below, which would
        // otherwise re-read the schedule from `PROTOCOL_VERSIONS` a second time.
        uint256 firstFastBlock = _firstFastBlock();

        // The block number must be one block interval after the starting block number. The interval
        // is selected on the starting block so the game chain stays contiguous across the speedup.
        (uint256 blockInterval,) = _intervalsAt(startingOutputRoot.l2SequenceNumber, firstFastBlock);
        if (l2SequenceNumber() != startingOutputRoot.l2SequenceNumber + blockInterval) {
            revert UnexpectedBlockNumber(startingOutputRoot.l2SequenceNumber + blockInterval, l2SequenceNumber());
        }

        // Set the game as initialized.
        initialized = true;

        // Pinning the upgrades active at the ending L2 block makes the schedule independent of both
        // the proof's L1 head and the L1 block in which this game is created.
        //
        // Note that this anchors on the *ending* block while the interval selection above anchors on
        // the *starting* block. That is deliberate, and it is what makes the straddling game work: it
        // spans the slow-block interval its start selects, while pinning the post-speedup schedule
        // its end falls under, so the prover knows the fast cadence is active past the boundary.
        uint64 claimTimestamp = _l2Timestamp(l2SequenceNumber(), firstFastBlock);

        // `ProtocolVersions` freezes mutations to an activation `FREEZE_WINDOW` before it takes
        // effect. Requiring the claim timestamp to have been reached on L1 additionally ensures the
        // game's L2 time is not still in L1's future when its active schedule is pinned.
        if (claimTimestamp > block.timestamp) revert L2TimestampInFuture(claimTimestamp, block.timestamp);

        scheduleId = PROTOCOL_VERSIONS.activatedScheduleId(claimTimestamp);

        // Set the game's starting timestamp.
        createdAt = Timestamp.wrap(uint64(block.timestamp));

        // Set the game as respected if the game type is respected.
        wasRespectedGameTypeWhenCreated =
            GameType.unwrap(ANCHOR_STATE_REGISTRY.respectedGameType()) == GameType.unwrap(GAME_TYPE);

        // Set expected resolution.
        expectedResolution = Timestamp.wrap(type(uint64).max);

        // Verify the proof.
        if (proof.length < 66) revert InvalidProof();
        ProofType proofType = ProofType(uint8(proof[0]));

        bytes32 l1OriginHash = bytes32(proof[1:33]);
        uint256 l1OriginNumber = uint256(bytes32(proof[33:65]));
        // Verify claimed L1 origin hash matches actual blockhash
        L1OriginVerifier.verify(l1OriginHash, l1OriginNumber);

        _verifyProof(
            proof[65:],
            proofType,
            gameCreator(),
            l1OriginHash,
            startingOutputRoot.root.raw(),
            uint64(startingOutputRoot.l2SequenceNumber),
            rootClaim().raw(),
            uint64(l2SequenceNumber()),
            intermediateOutputRoots()
        );

        _proofVerifiedUpdate(proofType, gameCreator());

        // Set the bond recipient to the creator. It can change if challenged successfully.
        bondRecipient = gameCreator();

        // Deposit the bond.
        bondAmount = msg.value;
        DELAYED_WETH.deposit{ value: msg.value }();
    }

    /// @notice Verifies a proof for the current game.
    /// @param proofBytes The proof.
    /// @dev The first byte of the proof is the proof type.
    function verifyProposalProof(bytes calldata proofBytes) external {
        // The game must be in progress.
        if (status != GameStatus.IN_PROGRESS) revert GameNotInProgress();

        // The game must not be over.
        if (gameOver()) revert GameOver();

        if (proofBytes.length == 0) revert InvalidProof();
        ProofType proofType = ProofType(uint8(proofBytes[0]));
        if (proofTypeToProver[proofType] != address(0)) revert AlreadyProven(proofType);

        _verifyProof(
            proofBytes[1:],
            proofType,
            msg.sender,
            l1Head().raw(),
            startingOutputRoot.root.raw(),
            uint64(startingOutputRoot.l2SequenceNumber),
            rootClaim().raw(),
            uint64(l2SequenceNumber()),
            intermediateOutputRoots()
        );
        _proofVerifiedUpdate(proofType, msg.sender);
    }

    /// @notice Resolves the game after a proof has been provided and enough time has passed.
    function resolve() external returns (GameStatus) {
        // The game must be in progress.
        if (status != GameStatus.IN_PROGRESS) revert ClaimAlreadyResolved();

        GameStatus parentGameStatus = _getParentGameStatus();
        // The parent game must have resolved.
        if (parentGameStatus == GameStatus.IN_PROGRESS) revert ParentGameNotResolved();

        // If the parent game's claim is invalid, blacklisted, or retired, then the current game's claim is invalid.
        // We don't care about what happens in this game once the parent is invalid.
        if (parentGameStatus == GameStatus.CHALLENGER_WINS) {
            status = GameStatus.CHALLENGER_WINS;
        } else {
            // Game must be completed with a valid proof and enough proofs.
            if (_updateProofCount()) {
                return status;
            }
            if (!gameOver()) revert GameNotOver();
            if (proofCount < PROOF_THRESHOLD) revert NotEnoughProofs();

            // If the game is challenged, reward the challenger.
            if (counteredByIntermediateRootIndexPlusOne > 0) {
                status = GameStatus.CHALLENGER_WINS;
                bondRecipient = proofTypeToProver[ProofType.ZK];
            } else {
                status = GameStatus.DEFENDER_WINS;
            }
        }

        // Mark the game as resolved.
        resolvedAt = Timestamp.wrap(uint64(block.timestamp));
        emit Resolved(status);

        return status;
    }

    /// @notice Challenges the TEE proof with a ZK proof.
    /// @param proofBytes The proof bytes.
    /// @param intermediateRootIndex The index of the intermediate root to challenge.
    /// @param intermediateRootToProve The intermediate root that the proof claims to be correct.
    function challenge(
        bytes calldata proofBytes,
        uint256 intermediateRootIndex,
        bytes32 intermediateRootToProve
    )
        external
    {
        // Can only challenge a game that has not been challenged or resolved yet.
        if (status != GameStatus.IN_PROGRESS) revert ClaimAlreadyResolved();

        // This game cannot be blacklisted or retired.
        if (!_isValidGame(IDisputeGame(address(this)))) revert InvalidGame();

        // The parent game cannot have been challenged.
        if (_getParentGameStatus() == GameStatus.CHALLENGER_WINS) revert InvalidParentGame();

        // The TEE prover must not be empty.
        if (proofTypeToProver[ProofType.TEE] == address(0)) revert MissingProof(ProofType.TEE);
        // You should nullify the game if a ZK proof has already been provided.
        // This also prevents another challenge while the current challenge is in progress.
        if (proofTypeToProver[ProofType.ZK] != address(0)) revert AlreadyProven(ProofType.ZK);

        // Can only challenge with a ZK proof.
        if (proofBytes.length == 0) revert InvalidProof();
        ProofType proofType = ProofType(uint8(proofBytes[0]));
        if (proofType != ProofType.ZK) revert InvalidProofType();

        _checkIntermediateRoot(intermediateRootIndex, intermediateRootToProve);

        (bytes32 startingRoot, uint64 startingL2SequenceNumber, uint64 endingL2SequenceNumber) =
            _getStartingIntermediateRootAndL2SequenceNumbers(intermediateRootIndex);

        _verifyProof(
            proofBytes[1:],
            proofType,
            msg.sender,
            l1Head().raw(),
            startingRoot,
            startingL2SequenceNumber,
            intermediateRootToProve,
            endingL2SequenceNumber,
            abi.encodePacked(intermediateRootToProve)
        );

        // This allows a ZK nullification to be performed.
        proofTypeToProver[proofType] = msg.sender;

        // This is only in case the ZK proof is nullified, which would lower the proof count.
        // If the ZK is nullified, we allow the remaining TEE proof to resolve.
        // The expected resolution time can no longer be increased as both proof types have been submitted.
        // The exception is if the ZK proof is nullified, in which case the expected resolution will be
        // increased by SLOW_FINALIZATION_DELAY from the time of nullification.
        proofCount += 1;

        // We purposely increase the resolution to allow for a ZK nullification.
        expectedResolution = Timestamp.wrap(uint64(block.timestamp + SLOW_FINALIZATION_DELAY));

        // Store which intermediate root was countered.
        counteredByIntermediateRootIndexPlusOne = intermediateRootIndex + 1;

        // Emit the challenged event.
        emit Challenged(msg.sender, intermediateRootIndex);
    }

    /// @notice Nullifies the game if a soundness issue is found.
    /// @param proofBytes The proof.
    /// @param intermediateRootIndex Index of the intermediate root to challenge.
    /// @param intermediateRootToProve The intermediate root that the proof claims to be correct.
    /// @dev The first byte of the proof is the proof type.
    function nullify(
        bytes calldata proofBytes,
        uint256 intermediateRootIndex,
        bytes32 intermediateRootToProve
    )
        external
    {
        // Can only nullify if the game is still in progress.
        if (status != GameStatus.IN_PROGRESS) revert ClaimAlreadyResolved();

        if (proofBytes.length == 0) revert InvalidProof();
        ProofType proofType = ProofType(uint8(proofBytes[0]));
        if (proofTypeToProver[proofType] == address(0)) revert MissingProof(proofType);

        // If this game has been challenged, can only nullify the challenged intermediate root and only with ZK.
        if (counteredByIntermediateRootIndexPlusOne > 0) {
            if (intermediateRootIndex != counteredByIntermediateRootIndexPlusOne - 1) {
                revert InvalidIntermediateRootIndex();
            }
            if (intermediateRootToProve != intermediateOutputRoot(intermediateRootIndex)) {
                revert IntermediateRootMismatch(intermediateRootToProve, intermediateOutputRoot(intermediateRootIndex));
            }
            if (proofType != ProofType.ZK) revert InvalidProofType();
        } else {
            _checkIntermediateRoot(intermediateRootIndex, intermediateRootToProve);
        }

        (bytes32 startingRoot, uint64 startingL2SequenceNumber, uint64 endingL2SequenceNumber) =
            _getStartingIntermediateRootAndL2SequenceNumbers(intermediateRootIndex);

        _verifyProof(
            proofBytes[1:],
            proofType,
            msg.sender,
            l1Head().raw(),
            startingRoot,
            startingL2SequenceNumber,
            intermediateRootToProve,
            endingL2SequenceNumber,
            abi.encodePacked(intermediateRootToProve)
        );

        _proofRefutedUpdate(proofType);

        emit Nullified(msg.sender, intermediateRootIndex, intermediateRootToProve);

        // Nullify the verifier to prevent further proof verification.
        if (proofType == ProofType.ZK) {
            IVerifier(ZK_VERIFIER).nullify();
        } else if (proofType == ProofType.TEE) {
            IVerifier(TEE_VERIFIER).nullify();
        }
    }

    /// @notice Claim the credit belonging to the bond recipient. Reverts if the game isn't
    ///         finalized or if the bond transfer fails.
    function claimCredit() external nonReentrant {
        // The bond must not have been claimed yet.
        if (bondClaimed) revert NoCreditToClaim();

        // The game must have resolved or 14 days have passed since creation.
        // 14 days chosen as the proof system should have progressed enough so this can't update the
        // anchor state registry anymore.
        if (expectedResolution.raw() != type(uint64).max) {
            if (resolvedAt.raw() == 0) revert GameNotResolved();
        } else {
            if (block.timestamp < createdAt.raw() + 14 days) revert GameNotOver();
        }

        if (!bondUnlocked) {
            DELAYED_WETH.unlock(bondRecipient, bondAmount);
            bondUnlocked = true;
            return;
        }

        bondClaimed = true;
        DELAYED_WETH.withdraw(bondRecipient, bondAmount);

        // Transfer the credit to the bond recipient.
        (bool success,) = bondRecipient.call{ value: bondAmount }(hex"");
        if (!success) revert BondTransferFailed();

        // Emit the credit claimed event.
        emit CreditClaimed(bondRecipient, bondAmount);
    }

    /// @notice Closes the game by trying to update the anchor state.
    function closeGame() external {
        // We won't close the game if the system is currently paused.
        if (ANCHOR_STATE_REGISTRY.paused()) {
            revert GamePaused();
        }

        // Make sure that the game is resolved.
        // AnchorStateRegistry should be checking this but we're being defensive here.
        if (resolvedAt.raw() == 0) {
            revert GameNotResolved();
        }

        // Game must be finalized according to the AnchorStateRegistry.
        bool finalized = ANCHOR_STATE_REGISTRY.isGameFinalized(IDisputeGame(address(this)));
        if (!finalized) {
            revert GameNotFinalized();
        }

        // Try to update the anchor game first. Won't always succeed because delays can lead
        // to situations in which this game might not be eligible to be a new anchor game.
        // eip150-safe
        try ANCHOR_STATE_REGISTRY.setAnchorState(IDisputeGame(address(this))) { } catch { }
    }

    /// @notice The starting block number of the game.
    function startingBlockNumber() external view returns (uint256) {
        return startingOutputRoot.l2SequenceNumber;
    }

    /// @notice The starting output root of the game.
    function startingRootHash() external view returns (Hash) {
        return startingOutputRoot.root;
    }

    /// @notice A compliant implementation of this interface should return the components of the
    ///         game UUID's preimage provided in the cwia payload. The preimage of the UUID is
    ///         constructed as `keccak256(gameType . rootClaim . extraData)` where `.` denotes
    ///         concatenation.
    /// @return gameType_ The type of proof system being used.
    /// @return rootClaim_ The root claim of the DisputeGame.
    /// @return extraData_ Any extra data supplied to the dispute game contract by the creator.
    function gameData() external view returns (GameType, Claim, bytes memory) {
        return (GAME_TYPE, rootClaim(), extraData());
    }

    /// @notice Address that provided a TEE proof.
    function teeProver() external view returns (address) {
        return proofTypeToProver[ProofType.TEE];
    }

    /// @notice Address that provided a ZK proof.
    function zkProver() external view returns (address) {
        return proofTypeToProver[ProofType.ZK];
    }

    /// @notice The game type.
    /// @dev For compliance with the IDisputeGame interface.
    function gameType() external view returns (GameType) {
        return GAME_TYPE;
    }

    /// @notice The anchor state registry.
    /// @dev Needed for anchorStateRegistry.isGameRegistered()
    function anchorStateRegistry() external view returns (IAnchorStateRegistry) {
        return ANCHOR_STATE_REGISTRY;
    }

    /// @notice Determines if the game is finished.
    function gameOver() public view returns (bool) {
        return expectedResolution.raw() <= block.timestamp;
    }

    /// @notice Returns the proposal intervals that govern a game starting at `startingBlock`.
    /// @dev    Offchain proposers and challengers must resolve intervals per game through this getter
    ///         rather than reading `SLOW_BLOCK_INTERVAL` / `SLOW_INTERMEDIATE_BLOCK_INTERVAL`, which describe
    ///         only games starting on slow blocks.
    /// @dev    Selection is on the starting block rather than the ending block so the game chain stays
    ///         contiguous across the activation: every game satisfies
    ///         `end == parent.end + blockInterval` for the interval its own start selects. Exactly one
    ///         game straddles the activation and is proven under the slow-block interval, which is
    ///         correct because provers apply fork rules per block by timestamp.
    /// @param startingBlock The starting L2 block number of the game.
    /// @return The block interval and the intermediate block interval governing that game.
    function intervalsForStartingBlock(uint256 startingBlock) public view returns (uint256, uint256) {
        return _intervalsAt(startingBlock, _firstFastBlock());
    }

    function _proofVerifiedUpdate(ProofType proofType, address proposer) internal {
        proofTypeToProver[proofType] = proposer;
        proofCount += 1;

        _decreaseExpectedResolution();

        emit Proved(proposer, proofType);
    }

    /// @notice Decreases the expected resolution timestamp.
    function _decreaseExpectedResolution() internal {
        uint64 delay = _getDelay();

        if (delay == type(uint64).max) {
            // If there are no proofs, don't allow the game to resolve.
            expectedResolution = Timestamp.wrap(type(uint64).max);
            return;
        }

        // Only allow decreases to the expected resolution.
        uint64 newResolution = uint64(block.timestamp) + delay;
        expectedResolution = Timestamp.wrap(uint64(FixedPointMathLib.min(newResolution, expectedResolution.raw())));
    }

    /// @dev Should only occur if challenged or nullified.
    function _proofRefutedUpdate(ProofType proofType) internal {
        delete proofTypeToProver[proofType];
        // A ZK challenge is recorded in `counteredByIntermediateRootIndexPlusOne`; dropping the ZK proof clears it.
        if (proofType == ProofType.ZK) {
            delete counteredByIntermediateRootIndexPlusOne;
        }

        // Should not be possible, but just in case.
        if (proofCount == 0) revert NotEnoughProofs();
        unchecked {
            proofCount -= 1;
        }

        _increaseExpectedResolution();
        emit ProofRefuted(proofType);
    }

    function _increaseExpectedResolution() internal {
        uint64 delay = _getDelay();

        if (delay == type(uint64).max) {
            // If there are no proofs, don't allow the game to resolve.
            expectedResolution = Timestamp.wrap(type(uint64).max);
            return;
        }

        // We purposely increase the resolution even if it's longer than it should be
        // as this can only occur if there is an issue with the proof system so
        // we give enough time to resolve the issue and possibly blacklist this game.
        expectedResolution = Timestamp.wrap(uint64(block.timestamp) + delay);
    }

    /// @notice Updates the proof count and returns true if any proof was nullified.
    function _updateProofCount() internal returns (bool) {
        bool refuted;
        if (proofTypeToProver[ProofType.TEE] != address(0) && TEE_VERIFIER.nullified()) {
            _proofRefutedUpdate(ProofType.TEE);
            refuted = true;
        }
        if (proofTypeToProver[ProofType.ZK] != address(0) && ZK_VERIFIER.nullified()) {
            _proofRefutedUpdate(ProofType.ZK);
            refuted = true;
        }
        return refuted;
    }

    function _getDelay() internal view returns (uint64) {
        if (proofCount >= 2) {
            return FAST_FINALIZATION_DELAY;
        } else if (proofCount == 1) {
            return SLOW_FINALIZATION_DELAY;
        } else {
            return type(uint64).max;
        }
    }

    function _verifyProof(
        bytes calldata proofBytes,
        ProofType proofType,
        address proposer,
        bytes32 l1OriginHash,
        bytes32 startingRoot,
        uint64 startingL2SequenceNumber,
        bytes32 endingRoot,
        uint64 endingL2SequenceNumber,
        bytes memory intermediateRoots
    )
        internal
        view
    {
        if (proofBytes.length < 1) revert InvalidProof();

        if (proofType == ProofType.TEE) {
            _verifyTeeProof(
                proofBytes,
                proposer,
                l1OriginHash,
                startingRoot,
                startingL2SequenceNumber,
                endingRoot,
                endingL2SequenceNumber,
                intermediateRoots
            );
        } else if (proofType == ProofType.ZK) {
            _verifyZkProof(
                proofBytes,
                proposer,
                l1OriginHash,
                startingRoot,
                startingL2SequenceNumber,
                endingRoot,
                endingL2SequenceNumber,
                intermediateRoots
            );
        } else {
            revert InvalidProofType();
        }
    }

    /// @notice Verifies a TEE proof for the current game.
    /// @param proofBytes The proof: signature(65).
    function _verifyTeeProof(
        bytes calldata proofBytes,
        address proposer,
        bytes32 l1OriginHash,
        bytes32 startingRoot,
        uint64 startingL2SequenceNumber,
        bytes32 endingRoot,
        uint64 endingL2SequenceNumber,
        bytes memory intermediateRoots
    )
        internal
        view
    {
        bytes32 journal = keccak256(
            abi.encodePacked(
                proposer,
                l1OriginHash,
                startingRoot,
                startingL2SequenceNumber,
                endingRoot,
                endingL2SequenceNumber,
                intermediateRoots,
                CONFIG_HASH,
                TEE_IMAGE_HASH,
                scheduleId
            )
        );

        // Validate the proof.
        bytes memory proof = abi.encodePacked(proposer, proofBytes);
        if (!TEE_VERIFIER.verify(proof, TEE_IMAGE_HASH, journal)) revert InvalidProof();
    }

    /// @notice Verifies a ZK proof for the current game.
    /// @param proofBytes The proof: zkProof (variable).
    function _verifyZkProof(
        bytes calldata proofBytes,
        address proposer,
        bytes32 l1OriginHash,
        bytes32 startingRoot,
        uint64 startingL2SequenceNumber,
        bytes32 endingRoot,
        uint64 endingL2SequenceNumber,
        bytes memory intermediateRoots
    )
        internal
        view
    {
        bytes32 journal = keccak256(
            abi.encodePacked(
                proposer,
                l1OriginHash,
                startingRoot,
                startingL2SequenceNumber,
                endingRoot,
                endingL2SequenceNumber,
                intermediateRoots,
                CONFIG_HASH,
                ZK_RANGE_HASH,
                scheduleId
            )
        );

        // Validate the proof.
        if (!ZK_VERIFIER.verify(proofBytes, ZK_AGGREGATE_HASH, journal)) revert InvalidProof();
    }

    /// @notice Returns the status of the parent game.
    /// @dev If the parent game address is `address(ANCHOR_STATE_REGISTRY)`, then the parent game's status is considered
    /// as `DEFENDER_WINS`.
    function _getParentGameStatus() internal view returns (GameStatus) {
        if (parentAddress() != address(ANCHOR_STATE_REGISTRY)) {
            IDisputeGame parentGame = IDisputeGame(parentAddress());
            if (ANCHOR_STATE_REGISTRY.isGameBlacklisted(parentGame) || ANCHOR_STATE_REGISTRY.isGameRetired(parentGame))
            {
                return GameStatus.CHALLENGER_WINS;
            }
            return parentGame.status();
        }
        // If this is the first dispute game (i.e. parent game address is `address(ANCHOR_STATE_REGISTRY)`), then the
        // parent game's status is considered as `DEFENDER_WINS`.
        return GameStatus.DEFENDER_WINS;
    }

    /// @notice Checks if the game is registered, respected, not blacklisted, not retired, and not challenged.
    /// @param game The game to check.
    function _isValidGame(IDisputeGame game) internal view returns (bool) {
        return ANCHOR_STATE_REGISTRY.isGameRegistered(game) && ANCHOR_STATE_REGISTRY.isGameRespected(game)
            && !ANCHOR_STATE_REGISTRY.isGameBlacklisted(game) && !ANCHOR_STATE_REGISTRY.isGameRetired(game)
            && (game.status() != GameStatus.CHALLENGER_WINS);
    }

    /// @notice Checks if the intermediate root index is valid and that the intermediate root differs from the proposed
    /// intermediate root.
    ///@param intermediateRootIndex The index of the intermediate root to check.
    /// @param intermediateRootToProve The intermediate root that the proof claims to be correct.
    function _checkIntermediateRoot(uint256 intermediateRootIndex, bytes32 intermediateRootToProve) internal view {
        if (intermediateRootIndex >= intermediateOutputRootsCount()) revert InvalidIntermediateRootIndex();
        if (intermediateOutputRoot(intermediateRootIndex) == intermediateRootToProve) {
            revert IntermediateRootSameAsProposed();
        }
    }

    /// @notice Gets the starting intermediate root and the starting and ending L2 sequence numbers.
    /// @param intermediateRootIndex The index of the intermediate root to get the starting intermediate root and L2
    /// sequence numbers for. @return startingRoot The starting intermediate root.
    /// @return startingL2SequenceNumber The starting L2 sequence number.
    /// @return endingL2SequenceNumber The ending L2 sequence number.
    function _getStartingIntermediateRootAndL2SequenceNumbers(uint256 intermediateRootIndex)
        internal
        view
        returns (bytes32, uint64, uint64)
    {
        bytes32 startingRoot = intermediateRootIndex == 0
            ? startingOutputRoot.root.raw()
            : intermediateOutputRoot(intermediateRootIndex - 1);
        (, uint256 intermediateBlockInterval) = intervalsForStartingBlock(startingOutputRoot.l2SequenceNumber);
        uint64 startingL2SequenceNumber =
            uint64(startingOutputRoot.l2SequenceNumber + intermediateRootIndex * intermediateBlockInterval);
        uint64 endingL2SequenceNumber = startingL2SequenceNumber + uint64(intermediateBlockInterval);
        return (startingRoot, startingL2SequenceNumber, endingL2SequenceNumber);
    }

    function _revertInvalidIntermediateRootIndex() internal pure override {
        revert InvalidIntermediateRootIndex();
    }

    /// @notice Semantic version.
    /// @custom:semver 0.3.0
    function version() public pure virtual returns (string memory) {
        return "0.3.0";
    }

    /// @notice Derives an L2 block timestamp: the slow cadence before the speedup, whole-second groups after it.
    /// @param claimBlock The L2 block number to derive a timestamp for.
    /// @param firstFastBlock The speedup activation block, as returned by `_firstFastBlock()`.
    function _l2Timestamp(uint256 claimBlock, uint256 firstFastBlock) private view returns (uint64) {
        return BlockCadence.l2Timestamp(
            claimBlock,
            firstFastBlock,
            L2_GENESIS_BLOCK_NUMBER,
            L2_GENESIS_TIMESTAMP,
            L2_BLOCK_TIME,
            FAST_BLOCKS_PER_SECOND
        );
    }

    /// @notice Returns the first L2 block number produced at the fast cadence, or `type(uint256).max`
    ///         when the speedup is not scheduled.
    /// @dev    Reading the live schedule is safe despite it being mutable, in both directions:
    ///
    ///         - A game that selected the fast-block intervals has a starting block at or past the
    ///           activation, so the activation is in the past. `ProtocolVersions._assertNotFrozen`
    ///           rejects every mutation of a passed activation, from `setTimestamp` and
    ///           `delayTimestamp` alike, so that game's selection can never be revoked.
    ///         - A game that selected the slow-block intervals cannot be pulled across the boundary
    ///           either, including by the owner moving the activation *earlier* rather than later.
    ///           `initializeWithInitData` rejects a game whose ending L2 timestamp L1 has not yet
    ///           reached, so every initialized game satisfies `startingTimestamp < endingTimestamp <=
    ///           block.timestamp`, while any new activation must clear `block.timestamp + MIN_NOTICE`.
    ///           The activation therefore always lands after the game's starting block.
    function _firstFastBlock() private view returns (uint256) {
        return BlockCadence.firstFastBlock(
            PROTOCOL_VERSIONS, FAST_BLOCK_UPGRADE_INDEX, L2_GENESIS_BLOCK_NUMBER, L2_GENESIS_TIMESTAMP, L2_BLOCK_TIME
        );
    }

    /// @notice Selects the proposal intervals governing a game, from its starting block number and an
    ///         already-resolved speedup activation block.
    /// @dev    Takes `firstFastBlock` rather than resolving it so a caller making more than one
    ///         fork-sensitive decision pays for `PROTOCOL_VERSIONS.getSchedule()` once.
    function _intervalsAt(uint256 startingBlock, uint256 firstFastBlock) private view returns (uint256, uint256) {
        return BlockCadence.intervalsAt(
            startingBlock,
            firstFastBlock,
            SLOW_BLOCK_INTERVAL,
            SLOW_INTERMEDIATE_BLOCK_INTERVAL,
            FAST_BLOCK_INTERVAL,
            FAST_INTERMEDIATE_BLOCK_INTERVAL
        );
    }
}
