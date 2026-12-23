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
import { Clone } from "lib/solady/src/utils/Clone.sol";
import { FixedPointMathLib } from "lib/solady/src/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "lib/solady/src/utils/ReentrancyGuard.sol";

import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";

contract AggregateVerifier is Clone, ReentrancyGuard, ISemver {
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

    /// @notice The timeout after which an unresolved game's bond can be claimed.
    uint64 public constant CREDIT_CLAIM_TIMEOUT = 14 days;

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

    /// @notice The ProtocolVersions upgrade index at which L2 blocks switch to the fast cadence.
    /// @dev    This is the one place the contract is tied to a specific hardfork: index 13 is Denim,
    ///         which drops the L2 block time from 2s to 200ms. Everything downstream is expressed as
    ///         slow-vs-fast blocks, so a later cadence change is a new index and new interval pair
    ///         rather than new machinery.
    /// @dev    Index 13 is one past the end of the current Base mainnet schedule, so `getSchedule()`
    ///         returns a shorter array until Denim is registered. `_firstFastBlock()` treats that as
    ///         unscheduled, which is the same state an index-in-range zero timestamp produces.
    uint256 private constant FAST_BLOCK_UPGRADE_INDEX = 13;

    /// @notice The number of whole fast-cadence L2 blocks produced per second.
    uint256 private constant FAST_BLOCKS_PER_SECOND = 5;

    /// @notice Minimum byte length of an initialization proof:
    ///         uint8 proofType (1) || bytes32 l1OriginHash (32) || uint256 l1OriginNumber (32) || payload (>=1).
    uint256 private constant MIN_INIT_PROOF_LENGTH = 66;

    /// @notice Minimum byte length of a non-init proof: uint8 proofType (1) || payload (>=1).
    uint256 private constant MIN_PROOF_LENGTH = 2;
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

    /// @notice The size of the initialize call data.
    uint256 internal immutable INITIALIZE_CALLDATA_SIZE;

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

    /// @notice Emitted when the credit is claimed.
    /// @param recipient The address of the recipient.
    /// @param amount The amount of credit claimed.
    event CreditClaimed(address indexed recipient, uint256 amount);

    ////////////////////////////////////////////////////////////////
    //                         Errors                             //
    ////////////////////////////////////////////////////////////////
    /// @notice When the block interval or intermediate block interval is invalid.
    error InvalidBlockInterval(uint256 blockInterval, uint256 intermediateBlockInterval);

    /// @notice When the slow- and fast-block intervals do not yield the same intermediate root count.
    error MismatchedIntermediateRootCount(uint256 slowCount, uint256 fastCount);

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

    /// @notice Thrown when the L1 origin block is too old to verify.
    error L1OriginTooOld(uint256 l1OriginNumber, uint256 currentBlock);

    /// @notice Thrown when the L1 origin block number is in the future.
    error L1OriginInFuture(uint256 l1OriginNumber, uint256 currentBlock);

    /// @notice Thrown when the L1 origin hash doesn't match the actual blockhash.
    error L1OriginHashMismatch(bytes32 claimed, bytes32 actual);

    /// @notice Thrown when the configured L2 block time is zero.
    error InvalidL2BlockTime();

    /// @notice Thrown when an L2 block precedes the configured genesis block.
    error L2BlockBeforeGenesis(uint256 blockNumber, uint256 genesisBlockNumber);

    /// @notice Thrown when an L2 block timestamp cannot be represented as a uint64.
    error L2TimestampOverflow(uint256 blockNumber);

    /// @notice Thrown when the claimed L2 block's timestamp has not yet been reached on L1.
    error L2TimestampInFuture(uint64 claimTimestamp, uint256 l1Timestamp);

    /// @notice Thrown when there are not enough proofs to resolve the game.
    error NotEnoughProofs();

    /// @notice Thrown when a required address argument is the zero address.
    error ZeroAddress();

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
    ) {
        _validateIntervals(intervalConfig);
        if (scheduleConfig.blockTime == 0) revert InvalidL2BlockTime();
        if (address(anchorStateRegistry_) == address(0)) revert ZeroAddress();
        if (address(delayedWETH) == address(0)) revert ZeroAddress();
        if (address(teeVerifier) == address(0)) revert ZeroAddress();
        if (address(zkVerifier) == address(0)) revert ZeroAddress();
        if (address(scheduleConfig.protocolVersions) == address(0)) revert ZeroAddress();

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
        SLOW_BLOCK_INTERVAL = intervalConfig.slowBlockInterval;
        SLOW_INTERMEDIATE_BLOCK_INTERVAL = intervalConfig.slowIntermediateBlockInterval;
        FAST_BLOCK_INTERVAL = intervalConfig.fastBlockInterval;
        FAST_INTERMEDIATE_BLOCK_INTERVAL = intervalConfig.fastIntermediateBlockInterval;
        PROTOCOL_VERSIONS = scheduleConfig.protocolVersions;

        INITIALIZE_CALLDATA_SIZE = 0x8E + 0x20 * intermediateOutputRootsCount();

        // Lock the implementation contract against direct initialization; CWIA clones start uninitialized.
        initialized = true;
    }

    /// @notice Initializes the contract.
    /// @param proof Encoding: uint8 proofType || bytes32 l1OriginHash || uint256 l1OriginNumber || verifier payload.
    /// @dev This function may only be called once.
    /// @dev The proof-supplied L1 origin hash is verified against the supplied block number and journaled. It need not
    /// equal `l1Head()`, which the factory captures at game creation for proofs submitted after initialization.
    function initializeWithInitData(bytes calldata proof) external payable virtual {
        // The game must not have already been initialized.
        if (initialized) revert AlreadyInitialized();

        // Revert if the calldata size is not the expected length.
        //
        // This is to prevent adding extra or omitting bytes from to `extraData` that result in a different game UUID
        // in the factory, but are not used by the game, which would allow for multiple dispute games for the same
        // output proposal to be created.
        //
        // Expected length: 0x8E + 0x20 * intermediateOutputRootsCount()
        // - 0x04 selector
        // - 0x14 creator address (CWIA data offset: 0x00)
        // - 0x20 root claim (CWIA data offset: 0x14)
        // - 0x20 l1 head (CWIA data offset: 0x34)
        // - 0x20 extraData (l2BlockNumber) (CWIA data offset: 0x54)
        // - 0x14 extraData (parent game address) (CWIA data offset: 0x74)
        // - 0x20 x (SLOW_BLOCK_INTERVAL / SLOW_INTERMEDIATE_BLOCK_INTERVAL) extraData (intermediate roots) (CWIA data
        // offset: 0x88)
        // - 0x02 CWIA bytes

        // - 0x20 proof length location
        // - 0x20 proof length
        // - ((proof.length + 32 - 1)/ 32) * 32 (round up to the nearest 32 bytes)
        uint256 proofLength = (proof.length + 32 - 1) / 32 * 32;
        uint256 expectedCallDataSize = INITIALIZE_CALLDATA_SIZE + 0x40 + proofLength;
        assembly {
            if iszero(eq(calldatasize(), expectedCallDataSize)) {
                // Store the selector for `BadExtraData()` & revert.
                mstore(0x00, 0x9824bdab)
                revert(0x1C, 0x04)
            }
        }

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
        uint256 claimBlock = l2SequenceNumber();
        if (claimBlock < L2_GENESIS_BLOCK_NUMBER) {
            revert L2BlockBeforeGenesis(claimBlock, L2_GENESIS_BLOCK_NUMBER);
        }

        uint64 claimTimestamp = _l2Timestamp(claimBlock, firstFastBlock);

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
        if (proof.length < MIN_INIT_PROOF_LENGTH) revert InvalidProof();
        ProofType proofType = _decodeProofType(proof[0]);

        bytes32 l1OriginHash = bytes32(proof[1:33]);
        uint256 l1OriginNumber = uint256(bytes32(proof[33:65]));
        // Verify claimed L1 origin hash matches actual blockhash
        _verifyL1Origin(l1OriginHash, l1OriginNumber);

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

        if (proofBytes.length < MIN_PROOF_LENGTH) revert InvalidProof();
        ProofType proofType = _decodeProofType(proofBytes[0]);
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
        if (proofBytes.length < MIN_PROOF_LENGTH) revert InvalidProof();
        if (proofBytes[0] != bytes1(uint8(ProofType.ZK))) revert InvalidProofType();

        _checkIntermediateRoot(intermediateRootIndex, intermediateRootToProve);

        (bytes32 startingRoot, uint64 startingL2SequenceNumber, uint64 endingL2SequenceNumber) =
            _getStartingIntermediateRootAndL2SequenceNumbers(intermediateRootIndex);

        _verifyProof(
            proofBytes[1:],
            ProofType.ZK,
            msg.sender,
            l1Head().raw(),
            startingRoot,
            startingL2SequenceNumber,
            intermediateRootToProve,
            endingL2SequenceNumber,
            abi.encodePacked(intermediateRootToProve)
        );

        // This allows a ZK nullification to be performed.
        proofTypeToProver[ProofType.ZK] = msg.sender;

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

        if (proofBytes.length < MIN_PROOF_LENGTH) revert InvalidProof();
        ProofType proofType = _decodeProofType(proofBytes[0]);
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

        // The game must have resolved or `CREDIT_CLAIM_TIMEOUT` has passed since creation.
        // 14 days chosen as the proof system should have progressed enough so this can't update the
        // anchor state registry anymore.
        if (expectedResolution.raw() != type(uint64).max) {
            if (resolvedAt.raw() == 0) revert GameNotResolved();
        } else {
            if (block.timestamp < createdAt.raw() + CREDIT_CLAIM_TIMEOUT) revert GameNotOver();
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

    /// @notice The number of intermediate output roots.
    /// @dev At least one as the proposal's root claim is considered an intermediate root.
    ///      The constructor requires both interval pairs to yield the same count, so this is constant
    ///      across the speedup activation and the CWIA `extraData` layout never changes.
    function intermediateOutputRootsCount() public view returns (uint256) {
        return (SLOW_BLOCK_INTERVAL / SLOW_INTERMEDIATE_BLOCK_INTERVAL);
    }

    /// @notice The intermediate output roots of the game.
    function intermediateOutputRoots() public view returns (bytes memory) {
        return _getArgBytes(0x88, 0x20 * intermediateOutputRootsCount());
    }

    /// @notice The intermediate output root at the given index.
    /// @param index The index of the intermediate output root.
    function intermediateOutputRoot(uint256 index) public view returns (bytes32) {
        if (index >= intermediateOutputRootsCount()) revert InvalidIntermediateRootIndex();
        return _getArgBytes32(0x88 + 0x20 * index);
    }

    /// @notice Getter for the extra data.
    function extraData() public view returns (bytes memory) {
        // The extra data starts at the second word within the cwia calldata and
        // is 52 + 32 x intermediateRootsCount() bytes long.
        // 32 bytes are for the l2BlockNumber
        // 20 bytes are for the parent address
        // 32 bytes are for each intermediate root
        return _getArgBytes(0x54, 0x34 + 0x20 * intermediateOutputRootsCount());
    }

    /// @notice Getter for the creator of the dispute game.
    function gameCreator() public pure returns (address) {
        return _getArgAddress(0x00);
    }

    /// @notice Getter for the root claim.
    function rootClaim() public pure returns (Claim) {
        return Claim.wrap(_getArgBytes32(0x14));
    }

    /// @notice Getter for the parent hash of the L1 block when the dispute game was created.
    /// @dev Proofs submitted through `verifyProposalProof`, `challenge`, and `nullify` journal this factory-captured
    /// hash. Initialization instead journals the independently verified L1 origin hash supplied to
    /// `initializeWithInitData`.
    function l1Head() public pure returns (Hash) {
        return Hash.wrap(_getArgBytes32(0x34));
    }

    /// @notice The L2 sequence number for which this game is proposing an output root (in this case - the block
    /// number).
    function l2SequenceNumber() public pure returns (uint256) {
        return _getArgUint256(0x54);
    }

    /// @notice The parent UUID of the game.
    function parentAddress() public pure returns (address) {
        return _getArgAddress(0x74);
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

    /// @notice Verifies that the claimed L1 origin hash matches the actual blockhash.
    /// @param l1OriginHash The L1 block hash claimed in the proof.
    /// @param l1OriginNumber The L1 block number claimed in the proof.
    function _verifyL1Origin(bytes32 l1OriginHash, uint256 l1OriginNumber) internal view {
        // Check for future block
        if (l1OriginNumber >= block.number) {
            revert L1OriginInFuture(l1OriginNumber, block.number);
        }

        bytes32 actualHash;
        uint256 blockAge = block.number - l1OriginNumber;

        // Prefer blockhash() over EIP-2935 when possible since it's cheaper (no external call).
        if (blockAge <= BLOCKHASH_WINDOW) {
            actualHash = blockhash(l1OriginNumber);
        } else if (blockAge <= EIP2935_WINDOW) {
            // EIP-2935 expects raw calldata: exactly 32 bytes containing the block number.
            // Using a Solidity interface would add a 4-byte function selector, causing a revert.
            // We use a low-level staticcall with raw 32-byte calldata instead.
            (bool success, bytes memory result) = EIP2935_CONTRACT.staticcall(abi.encode(l1OriginNumber));
            if (!success || result.length != 32) {
                revert L1OriginTooOld(l1OriginNumber, block.number);
            }
            actualHash = abi.decode(result, (bytes32));
        } else {
            revert L1OriginTooOld(l1OriginNumber, block.number);
        }

        if (actualHash == bytes32(0)) {
            revert L1OriginTooOld(l1OriginNumber, block.number);
        }

        if (actualHash != l1OriginHash) {
            revert L1OriginHashMismatch(l1OriginHash, actualHash);
        }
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
        // casting to 'uint64' is safe because initializeWithInitData enforces claimTimestamp <= block.timestamp
        // (keeping l2SequenceNumber() well within uint64 for real L1 timestamps and configured genesis/intervals)
        // and callers validate intermediateRootIndex < intermediateOutputRootsCount().
        // forge-lint: disable-start(unsafe-typecast)
        uint64 startingL2SequenceNumber =
            uint64(startingOutputRoot.l2SequenceNumber + intermediateRootIndex * intermediateBlockInterval);
        uint64 endingL2SequenceNumber = startingL2SequenceNumber + uint64(intermediateBlockInterval);
        // forge-lint: disable-end(unsafe-typecast)
        return (startingRoot, startingL2SequenceNumber, endingL2SequenceNumber);
    }

    /// @notice Semantic version.
    /// @custom:semver 0.3.2
    function version() public pure virtual returns (string memory) {
        return "0.3.2";
    }

    /// @notice Derives an L2 block timestamp: the slow cadence before the speedup, whole-second groups after it.
    /// @param claimBlock The L2 block number to derive a timestamp for.
    /// @param firstFastBlock The speedup activation block, as returned by `_firstFastBlock()`.
    function _l2Timestamp(uint256 claimBlock, uint256 firstFastBlock) private view returns (uint64) {
        if (claimBlock < firstFastBlock) return _slowL2Timestamp(claimBlock);

        uint256 claimTimestamp =
            uint256(_slowL2Timestamp(firstFastBlock)) + (claimBlock - firstFastBlock) / FAST_BLOCKS_PER_SECOND;
        if (claimTimestamp > type(uint64).max) revert L2TimestampOverflow(claimBlock);
        // casting to 'uint64' is safe because claimTimestamp <= type(uint64).max is enforced above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(claimTimestamp);
    }

    /// @notice Reverts unless both interval pairs are positive, divisible, and yield the same
    ///         intermediate root count.
    function _validateIntervals(IntervalConfig memory intervalConfig) private pure {
        uint256 slowBlockInterval = intervalConfig.slowBlockInterval;
        uint256 slowIntermediateBlockInterval = intervalConfig.slowIntermediateBlockInterval;
        uint256 fastBlockInterval = intervalConfig.fastBlockInterval;
        uint256 fastIntermediateBlockInterval = intervalConfig.fastIntermediateBlockInterval;

        if (
            slowBlockInterval == 0 || slowIntermediateBlockInterval == 0
                || slowBlockInterval % slowIntermediateBlockInterval != 0
        ) {
            revert InvalidBlockInterval(slowBlockInterval, slowIntermediateBlockInterval);
        }
        if (
            fastBlockInterval == 0 || fastIntermediateBlockInterval == 0
                || fastBlockInterval % fastIntermediateBlockInterval != 0
        ) {
            revert InvalidBlockInterval(fastBlockInterval, fastIntermediateBlockInterval);
        }

        // The intermediate root count fixes the CWIA `extraData` layout, which is frozen for the
        // lifetime of this implementation. Both interval pairs must therefore agree on it.
        uint256 slowCount = slowBlockInterval / slowIntermediateBlockInterval;
        uint256 fastCount = fastBlockInterval / fastIntermediateBlockInterval;
        if (slowCount != fastCount) revert MismatchedIntermediateRootCount(slowCount, fastCount);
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
        uint64[] memory schedule = PROTOCOL_VERSIONS.getSchedule();
        if (schedule.length <= FAST_BLOCK_UPGRADE_INDEX) return type(uint256).max;

        uint64 fastActivationTimestamp = schedule[FAST_BLOCK_UPGRADE_INDEX];
        if (fastActivationTimestamp == 0) return type(uint256).max;

        if (fastActivationTimestamp <= L2_GENESIS_TIMESTAMP) {
            return L2_GENESIS_BLOCK_NUMBER;
        }

        return L2_GENESIS_BLOCK_NUMBER
            + FixedPointMathLib.divUp(fastActivationTimestamp - L2_GENESIS_TIMESTAMP, L2_BLOCK_TIME);
    }

    /// @notice Selects the proposal intervals governing a game, from its starting block number and an
    ///         already-resolved speedup activation block.
    /// @dev    Takes `firstFastBlock` rather than resolving it so a caller making more than one
    ///         fork-sensitive decision pays for `PROTOCOL_VERSIONS.getSchedule()` once.
    function _intervalsAt(uint256 startingBlock, uint256 firstFastBlock) private view returns (uint256, uint256) {
        if (startingBlock < firstFastBlock) return (SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
        return (FAST_BLOCK_INTERVAL, FAST_INTERMEDIATE_BLOCK_INTERVAL);
    }

    /// @notice Derives an L2 block timestamp using the slow block cadence.
    function _slowL2Timestamp(uint256 claimBlock) private view returns (uint64) {
        uint256 blocksSinceGenesis = claimBlock - L2_GENESIS_BLOCK_NUMBER;
        uint256 maxBlocks = (type(uint64).max - L2_GENESIS_TIMESTAMP) / L2_BLOCK_TIME;
        if (blocksSinceGenesis > maxBlocks) revert L2TimestampOverflow(claimBlock);
        // casting to 'uint64' is safe because blocksSinceGenesis <= maxBlocks bounds the product to uint64.
        // forge-lint: disable-next-line(unsafe-typecast)
        return L2_GENESIS_TIMESTAMP + uint64(blocksSinceGenesis * uint256(L2_BLOCK_TIME));
    }

    /// @notice Decodes a leading proof-type byte, reverting with `InvalidProofType` instead of
    ///         panicking on out-of-range enum values.
    function _decodeProofType(bytes1 rawProofType) private pure returns (ProofType) {
        uint8 proofType = uint8(rawProofType);
        if (proofType > uint8(type(ProofType).max)) revert InvalidProofType();
        return ProofType(proofType);
    }
}
