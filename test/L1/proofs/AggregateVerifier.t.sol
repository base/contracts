// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { BadExtraData, BondTransferFailed, GameNotResolved } from "src/libraries/bridge/Errors.sol";
import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { GameStatus, GameTypes, Hash } from "src/libraries/bridge/Types.sol";
import { Claim, Timestamp } from "src/libraries/bridge/LibUDT.sol";

import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { BlockCadence } from "src/L1/proofs/BlockCadence.sol";
import { L1OriginVerifier } from "src/L1/proofs/L1OriginVerifier.sol";
import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";

import { LibClone } from "lib/solady/src/utils/LibClone.sol";
import { ReentrancyGuard } from "lib/solady/src/utils/ReentrancyGuard.sol";

import { BaseTest } from "./BaseTest.t.sol";

/// @notice Bond recipient mock that can reject ETH transfers or attempt reentrant `claimCredit()` on payout.
contract BondRecipientMock {
    bool public rejectEth;
    bool public reenterOnReceive;
    bool public reentered;
    bool public reentrancySucceeded;
    bytes4 public reentrancyRevertSelector;
    AggregateVerifier private _activeGame;

    function setRejectEth(bool _reject) external {
        rejectEth = _reject;
    }

    function armReentry(AggregateVerifier _game) external {
        _activeGame = _game;
        reenterOnReceive = true;
    }

    receive() external payable {
        if (rejectEth) revert("BondRecipientMock: rejected");
        if (reenterOnReceive) {
            reenterOnReceive = false;
            reentered = true;
            try _activeGame.claimCredit() {
                reentrancySucceeded = true;
            } catch (bytes memory reason) {
                if (reason.length >= 4) reentrancyRevertSelector = bytes4(reason);
            }
        }
    }
}

contract AggregateVerifierTest is BaseTest {
    using LibClone for address;

    event ProofRefuted(AggregateVerifier.ProofType indexed proofType);

    AggregateVerifier private aggregateVerifierImpl;

    function setUp() public override {
        super.setUp();
        aggregateVerifierImpl = AggregateVerifier(address(factory.gameImpls(GameTypes.AGGREGATE_VERIFIER)));
    }

    function testInitializeWithTEEProof() public {
        _createAndAssertInitializedGame(
            "tee-proof", AggregateVerifier.ProofType.TEE, TEE_PROVER, TEE_PROVER, address(0)
        );
    }

    function testInitializeWithZKProof() public {
        _createAndAssertInitializedGame("zk-proof", AggregateVerifier.ProofType.ZK, ZK_PROVER, address(0), ZK_PROVER);
    }

    /// @notice Initialization pins the upgrades active at the claimed L2 block, independently of
    ///         the L1 game-creation timestamp, and later schedule changes cannot alter the pin.
    function test_initialize_pinsScheduleId_succeeds() public {
        uint64 firstGameTimestamp = _l2Timestamp(SLOW_BLOCK_INTERVAL);
        uint64 secondActivationTimestamp = _l2Timestamp(SLOW_BLOCK_INTERVAL + SLOW_BLOCK_INTERVAL / 2);

        // The first upgrade is active at the first game's L2 timestamp; the second is not.
        uint64[] memory schedule = new uint64[](2);
        schedule[0] = firstGameTimestamp;
        schedule[1] = secondActivationTimestamp;
        _importProtocolVersionsSchedule(schedule);

        bytes32 pinned = protocolVersions.activatedScheduleId(firstGameTimestamp);
        assertTrue(pinned != bytes32(0));
        assertNotEq(protocolVersions.scheduleId(), pinned);

        // Even though the L1 clock has passed the second activation, the game's schedule is
        // selected by its claimed L2 block timestamp.
        vm.warp(secondActivationTimestamp);

        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("tee-proof", AggregateVerifier.ProofType.TEE);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        assertEq(game.scheduleId(), pinned);

        // Move the live schedule after creation; the game's snapshot remains pinned. A fresh
        // registration now has to clear MIN_NOTICE, which is what keeps it clear of the L2
        // timestamps the sequencer has already reached.
        protocolVersions.registerUpgrade(uint64(block.timestamp) + protocolVersions.MIN_NOTICE(), 3);
        assertNotEq(protocolVersions.scheduleId(), pinned);
        assertEq(game.scheduleId(), pinned);
    }

    /// @notice Consecutive games on opposite sides of an L2 activation boundary pin different
    ///         schedule commitments.
    function test_initialize_scheduleChangesAtL2ActivationBoundary_succeeds() public {
        uint64 activationTimestamp = _l2Timestamp(SLOW_BLOCK_INTERVAL + SLOW_BLOCK_INTERVAL / 2);
        uint64[] memory schedule = new uint64[](1);
        schedule[0] = activationTimestamp;
        _importProtocolVersionsSchedule(schedule);

        Claim firstClaim = _advanceL2BlockAndClaim();
        AggregateVerifier firstGame = _createAggregateVerifierGame(
            TEE_PROVER,
            firstClaim,
            currentL2BlockNumber,
            address(anchorStateRegistry),
            _generateProof("first", AggregateVerifier.ProofType.TEE)
        );
        assertEq(firstGame.scheduleId(), bytes32(0));

        Claim secondClaim = _advanceL2BlockAndClaim();
        AggregateVerifier secondGame = _createAggregateVerifierGame(
            TEE_PROVER,
            secondClaim,
            currentL2BlockNumber,
            address(firstGame),
            _generateProof("second", AggregateVerifier.ProofType.TEE)
        );
        assertEq(secondGame.scheduleId(), protocolVersions.activatedScheduleId(_l2Timestamp(currentL2BlockNumber)));
    }

    function test_initialize_fastBlockTimestamps_succeeds() public {
        uint64 fastActivationTimestamp = L2_GENESIS_TIMESTAMP + 1;
        uint64 firstFastBlockTimestamp = L2_GENESIS_TIMESTAMP + L2_BLOCK_TIME;
        uint64[] memory schedule = new uint64[](FAST_BLOCK_UPGRADE_INDEX + 2);
        for (uint256 i; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            schedule[i] = L2_GENESIS_TIMESTAMP;
        }
        schedule[FAST_BLOCK_UPGRADE_INDEX] = fastActivationTimestamp;
        schedule[FAST_BLOCK_UPGRADE_INDEX + 1] = firstFastBlockTimestamp + 1;
        _importProtocolVersionsSchedule(schedule);

        _setSingleBlockAggregateVerifier(L2_GENESIS_TIMESTAMP);

        bytes32 speedupScheduleId = protocolVersions.scheduleId(FAST_BLOCK_UPGRADE_INDEX);
        bytes32 postSpeedupScheduleId = protocolVersions.scheduleId(FAST_BLOCK_UPGRADE_INDEX + 1);
        address parent = address(anchorStateRegistry);

        for (uint256 l2BlockNumber = 1; l2BlockNumber <= FAST_BLOCKS_PER_SECOND + 1; l2BlockNumber++) {
            vm.warp(firstFastBlockTimestamp + (l2BlockNumber - 1) / FAST_BLOCKS_PER_SECOND);
            AggregateVerifier game = _createSingleBlockGame(l2BlockNumber, parent);
            assertEq(
                game.scheduleId(), l2BlockNumber <= FAST_BLOCKS_PER_SECOND ? speedupScheduleId : postSpeedupScheduleId
            );
            parent = address(game);
        }
    }

    function test_initialize_unscheduledSpeedupUsesSlowTimestamp_succeeds() public {
        uint64[] memory schedule = new uint64[](FAST_BLOCK_UPGRADE_INDEX + 1);
        for (uint256 i; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            schedule[i] = L2_GENESIS_TIMESTAMP;
        }
        _importProtocolVersionsSchedule(schedule);
        _setSingleBlockAggregateVerifier(L2_GENESIS_TIMESTAMP);

        uint64 legacyBlockTimestamp = L2_GENESIS_TIMESTAMP + L2_BLOCK_TIME;
        vm.warp(legacyBlockTimestamp - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                AggregateVerifier.L2TimestampInFuture.selector, legacyBlockTimestamp, legacyBlockTimestamp - 1
            )
        );
        _createSingleBlockGame(1, address(anchorStateRegistry));

        vm.warp(legacyBlockTimestamp);
        AggregateVerifier game = _createSingleBlockGame(1, address(anchorStateRegistry));
        assertEq(game.scheduleId(), protocolVersions.scheduleId(FAST_BLOCK_UPGRADE_INDEX - 1));
    }

    /// @notice Intervals are selected on the game's starting block relative to the first fast block,
    ///         so the chain of games stays contiguous across the fork.
    function test_intervalsForStartingBlock_selectsOnFirstFastBlock_succeeds() public {
        // divUp(86500 - L2_GENESIS_TIMESTAMP, L2_BLOCK_TIME) == 50.
        _importSpeedupSchedule(L2_GENESIS_TIMESTAMP + 100);
        uint256 firstFastBlock = 50;

        _assertIntervals(firstFastBlock - 1, SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
        _assertIntervals(firstFastBlock, FAST_BLOCK_INTERVAL, FAST_INTERMEDIATE_BLOCK_INTERVAL);
        _assertIntervals(firstFastBlock + 1, FAST_BLOCK_INTERVAL, FAST_INTERMEDIATE_BLOCK_INTERVAL);
    }

    function test_intervalsForStartingBlock_speedupUnscheduled_succeeds() public view {
        _assertIntervals(0, SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
        _assertIntervals(type(uint64).max, SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
    }

    /// @notice A game starting at or after the first fast block must span FAST_BLOCK_INTERVAL.
    function test_initialize_fastIntervals_succeeds() public {
        // The activation timestamp equals genesis, so every block including the anchor is fast.
        _importSpeedupSchedule(L2_GENESIS_TIMESTAMP);
        _assertIntervals(0, FAST_BLOCK_INTERVAL, FAST_INTERMEDIATE_BLOCK_INTERVAL);

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregateVerifier.UnexpectedBlockNumber.selector, FAST_BLOCK_INTERVAL, SLOW_BLOCK_INTERVAL
            )
        );
        _createGameEndingAt(SLOW_BLOCK_INTERVAL);

        AggregateVerifier game = _createGameEndingAt(FAST_BLOCK_INTERVAL);
        assertEq(game.l2SequenceNumber(), FAST_BLOCK_INTERVAL);
    }

    /// @notice The one game whose range contains the activation block starts before it, so it is
    ///         proven under the slow-block interval.
    function test_initialize_straddlingGame_usesSlowInterval_succeeds() public {
        // Activation block 50 falls inside the first game's [0, 100) range.
        _importSpeedupSchedule(L2_GENESIS_TIMESTAMP + 100);
        _assertIntervals(0, SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregateVerifier.UnexpectedBlockNumber.selector, SLOW_BLOCK_INTERVAL, FAST_BLOCK_INTERVAL
            )
        );
        _createGameEndingAt(FAST_BLOCK_INTERVAL);

        AggregateVerifier game = _createGameEndingAt(SLOW_BLOCK_INTERVAL);
        assertEq(game.l2SequenceNumber(), SLOW_BLOCK_INTERVAL);
    }

    /// @notice `challenge` derives the intermediate sub-range from the interval the game's starting
    ///         block selects. This is the second fork-sensitive call site, and unlike the block
    ///         number check its output goes into the journal the prover signs, so a stale interval
    ///         here makes a valid challenge unconstructable rather than reverting loudly.
    function test_challenge_fastIntermediateInterval_succeeds() public {
        _importSpeedupSchedule(L2_GENESIS_TIMESTAMP);
        _assertChallengeIntermediateRange(FAST_BLOCK_INTERVAL, FAST_INTERMEDIATE_BLOCK_INTERVAL);
    }

    /// @notice The straddling game's sub-ranges stay slow-block sized, matching the interval its own
    ///         starting block selects.
    function test_challenge_straddlingGameUsesSlowIntermediateInterval_succeeds() public {
        // Activation block 50 falls inside the first game's [0, 100) range.
        _importSpeedupSchedule(L2_GENESIS_TIMESTAMP + 100);
        _assertChallengeIntermediateRange(SLOW_BLOCK_INTERVAL, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
    }

    function test_constructor_mismatchedIntermediateRootCount_reverts() public {
        // 100 / 10 == 10 intermediate roots, but 1000 / 200 == 5.
        vm.expectRevert(abi.encodeWithSelector(BlockCadence.MismatchedIntermediateRootCount.selector, 10, 5));
        _deployAggregateVerifier(
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: SLOW_BLOCK_INTERVAL,
                slowIntermediateBlockInterval: SLOW_INTERMEDIATE_BLOCK_INTERVAL,
                fastBlockInterval: FAST_BLOCK_INTERVAL,
                fastIntermediateBlockInterval: 200
            }),
            _defaultScheduleConfig()
        );
    }

    function test_constructor_invalidFastBlockIntervals_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(BlockCadence.InvalidBlockInterval.selector, 1000, 0));
        _deployAggregateVerifier(
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: SLOW_BLOCK_INTERVAL,
                slowIntermediateBlockInterval: SLOW_INTERMEDIATE_BLOCK_INTERVAL,
                fastBlockInterval: FAST_BLOCK_INTERVAL,
                fastIntermediateBlockInterval: 0
            }),
            _defaultScheduleConfig()
        );
    }

    /// @notice A claim whose L2 timestamp L1 has not yet reached cannot open a game, so a game can
    ///         never pin an activation that the owner is still able to clear or delay.
    function test_initialize_l2TimestampInFuture_reverts() public {
        // Scheduling the upgrade at the first game's deterministic L2 timestamp and leaving the L1
        // clock short of it is the window the finding exploits.
        uint64 activationTimestamp = _l2Timestamp(SLOW_BLOCK_INTERVAL);
        uint64[] memory schedule = new uint64[](1);
        schedule[0] = activationTimestamp;
        _importProtocolVersionsSchedule(schedule);
        assertLt(block.timestamp, activationTimestamp);

        // Created straight through the factory, since the shared helper advances L1 to the claim.
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("future-l2", AggregateVerifier.ProofType.TEE);
        bytes memory extraData =
            _aggregateVerifierExtraData(rootClaim, currentL2BlockNumber, address(anchorStateRegistry));

        vm.deal(TEE_PROVER, INIT_BOND);
        vm.prank(TEE_PROVER);
        vm.expectRevert(
            abi.encodeWithSelector(AggregateVerifier.L2TimestampInFuture.selector, activationTimestamp, block.timestamp)
        );
        factory.createWithInitData{ value: INIT_BOND }(GameTypes.AGGREGATE_VERIFIER, rootClaim, extraData, proof);

        // Once L1 reaches the activation, the schedule is frozen and the game becomes creatable.
        vm.warp(activationTimestamp);
        vm.expectRevert(
            abi.encodeWithSelector(
                IProtocolVersions.ProtocolVersions_ActivationAlreadyPassed.selector, 0, activationTimestamp
            )
        );
        protocolVersions.setTimestamp(0, 0);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );
        assertEq(game.scheduleId(), protocolVersions.activatedScheduleId(activationTimestamp));
    }

    function test_constructor_zeroL2BlockTime_reverts() public {
        AggregateVerifier.ScheduleConfig memory scheduleConfig = AggregateVerifier.ScheduleConfig({
            protocolVersions: IProtocolVersions(address(protocolVersions)),
            genesisBlockNumber: 0,
            genesisTimestamp: 0,
            blockTime: 0,
            fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
            fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
        });

        vm.expectRevert(BlockCadence.InvalidL2BlockTime.selector);
        _deployAggregateVerifierWithScheduleConfig(scheduleConfig);
    }

    function test_initialize_l2BlockBeforeGenesis_reverts() public {
        AggregateVerifier.ScheduleConfig memory scheduleConfig = AggregateVerifier.ScheduleConfig({
            protocolVersions: IProtocolVersions(address(protocolVersions)),
            genesisBlockNumber: SLOW_BLOCK_INTERVAL + 1,
            genesisTimestamp: 0,
            blockTime: L2_BLOCK_TIME,
            fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
            fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
        });
        AggregateVerifier implementation = _deployAggregateVerifierWithScheduleConfig(scheduleConfig);
        factory.setImplementation(GameTypes.AGGREGATE_VERIFIER, IDisputeGame(address(implementation)));

        Claim rootClaim = _advanceL2BlockAndClaim();
        vm.expectRevert(
            abi.encodeWithSelector(
                BlockCadence.L2BlockBeforeGenesis.selector, currentL2BlockNumber, SLOW_BLOCK_INTERVAL + 1
            )
        );
        _createAggregateVerifierGame(
            TEE_PROVER,
            rootClaim,
            currentL2BlockNumber,
            address(anchorStateRegistry),
            _generateProof("before-genesis", AggregateVerifier.ProofType.TEE)
        );
    }

    function test_initialize_l2TimestampOverflow_reverts() public {
        AggregateVerifier.ScheduleConfig memory scheduleConfig = AggregateVerifier.ScheduleConfig({
            protocolVersions: IProtocolVersions(address(protocolVersions)),
            genesisBlockNumber: 0,
            genesisTimestamp: type(uint64).max,
            blockTime: L2_BLOCK_TIME,
            fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
            fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
        });
        AggregateVerifier implementation = _deployAggregateVerifierWithScheduleConfig(scheduleConfig);
        factory.setImplementation(GameTypes.AGGREGATE_VERIFIER, IDisputeGame(address(implementation)));

        Claim rootClaim = _advanceL2BlockAndClaim();
        vm.expectRevert(abi.encodeWithSelector(BlockCadence.L2TimestampOverflow.selector, currentL2BlockNumber));
        _createAggregateVerifierGame(
            TEE_PROVER,
            rootClaim,
            currentL2BlockNumber,
            address(anchorStateRegistry),
            _generateProof("timestamp-overflow", AggregateVerifier.ProofType.TEE)
        );
    }

    function test_initialize_fastTimestampOverflow_reverts() public {
        uint64 genesisTimestamp = type(uint64).max - L2_BLOCK_TIME;
        uint64[] memory schedule = new uint64[](FAST_BLOCK_UPGRADE_INDEX + 1);
        for (uint256 i; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            schedule[i] = genesisTimestamp;
        }
        schedule[FAST_BLOCK_UPGRADE_INDEX] = genesisTimestamp + 1;
        _importProtocolVersionsSchedule(schedule);
        _setSingleBlockAggregateVerifier(genesisTimestamp);

        vm.warp(uint256(type(uint64).max) + 3);
        address parent = address(anchorStateRegistry);
        for (uint256 l2BlockNumber = 1; l2BlockNumber <= FAST_BLOCKS_PER_SECOND; l2BlockNumber++) {
            parent = address(_createSingleBlockGame(l2BlockNumber, parent));
        }

        uint256 overflowingBlock = FAST_BLOCKS_PER_SECOND + 1;
        vm.expectRevert(abi.encodeWithSelector(BlockCadence.L2TimestampOverflow.selector, overflowingBlock));
        _createSingleBlockGame(overflowingBlock, parent);
    }

    function testInitializeFailsIfInvalidCallDataSize() public {
        Claim rootClaim = _advanceL2BlockAndClaim();

        vm.deal(TEE_PROVER, INIT_BOND);
        bytes memory extraData = "";
        bytes memory initData = "";

        vm.prank(TEE_PROVER);
        vm.expectRevert(BadExtraData.selector);
        factory.createWithInitData{ value: INIT_BOND }(GameTypes.AGGREGATE_VERIFIER, rootClaim, extraData, initData);
    }

    function testUpdatingAnchorStateRegistryWithTEEProof() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("tee-proof", AggregateVerifier.ProofType.TEE);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        vm.expectRevert(GameNotResolved.selector);
        game.claimCredit();

        vm.warp(block.timestamp + aggregateVerifierImpl.SLOW_FINALIZATION_DELAY());
        game.resolve();
        _assertStatus(game, GameStatus.DEFENDER_WINS);

        _claimCreditAfterDelay(game);

        vm.warp(block.timestamp + 1);
        game.closeGame();
        _assertAnchorRoot(rootClaim);
    }

    function testUpdatingAnchorStateRegistryWithZKProof() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("zk-proof", AggregateVerifier.ProofType.ZK);

        AggregateVerifier game = _createAggregateVerifierGame(
            ZK_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        vm.warp(block.timestamp + aggregateVerifierImpl.SLOW_FINALIZATION_DELAY());
        game.resolve();
        _assertStatus(game, GameStatus.DEFENDER_WINS);

        _claimCreditAfterDelay(game);

        vm.warp(block.timestamp + 1);
        game.closeGame();
        _assertAnchorRoot(rootClaim);
    }

    function testUpdatingAnchorStateRegistryWithBothProofs() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("tee-proof", AggregateVerifier.ProofType.TEE);
        bytes memory zkProof = _generateProof("zk-proof", AggregateVerifier.ProofType.ZK);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );

        _provideProof(game, ZK_PROVER, zkProof);
        assertEq(game.proofCount(), 2);

        vm.warp(block.timestamp + aggregateVerifierImpl.FAST_FINALIZATION_DELAY());
        game.resolve();
        _assertStatus(game, GameStatus.DEFENDER_WINS);

        vm.warp(block.timestamp + 1);
        game.closeGame();
        _assertAnchorRoot(rootClaim);

        _claimCreditAfterDelay(game);
    }

    function testProofCannotIncreaseExpectedResolution() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("tee-proof", AggregateVerifier.ProofType.TEE);
        bytes memory zkProof = _generateProof("zk-proof", AggregateVerifier.ProofType.ZK);
        uint256 slowDelay = aggregateVerifierImpl.SLOW_FINALIZATION_DELAY();

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );

        Timestamp originalExpectedResolution = game.expectedResolution();
        assertEq(originalExpectedResolution.raw(), block.timestamp + slowDelay);

        vm.warp(block.timestamp + slowDelay - 1);
        vm.expectRevert(AggregateVerifier.GameNotOver.selector);
        game.resolve();

        _provideProof(game, ZK_PROVER, zkProof);
        assertEq(game.expectedResolution().raw(), originalExpectedResolution.raw());

        vm.warp(block.timestamp + 1);
        game.resolve();
        _assertStatus(game, GameStatus.DEFENDER_WINS);
    }

    function testCannotCreateSameProposal() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("tee-proof", AggregateVerifier.ProofType.TEE);
        bytes memory zkProof = _generateProof("zk-proof", AggregateVerifier.ProofType.ZK);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );

        Hash gameId = factory.getGameUUID(GameTypes.AGGREGATE_VERIFIER, rootClaim, game.extraData());
        vm.expectRevert(abi.encodeWithSelector(IDisputeGameFactory.GameAlreadyExists.selector, gameId));
        _createAggregateVerifierGame(ZK_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), zkProof);
    }

    /// @notice Reverts when the parent is not factory-registered: `_isValidGame` requires
    ///         `AnchorStateRegistry.isGameRegistered`, which checks `DisputeGameFactory.games(...) == parent`.
    /// @dev Parent is a real `AggregateVerifier` clone initialized like a factory game, but deployed without
    ///      `_finalizeGameCreation`, so the factory UUID mapping has no entry.
    function testInitializeFailsIfParentGameNotFactoryRegistered() public {
        currentL2BlockNumber += SLOW_BLOCK_INTERVAL;

        Claim parentRootClaim = Claim.wrap(keccak256(abi.encode(currentL2BlockNumber, "parent")));
        AggregateVerifier unregisteredParent = _deployAggregateVerifierCloneWithoutFactoryRegistration(
            TEE_PROVER,
            parentRootClaim,
            currentL2BlockNumber,
            address(anchorStateRegistry),
            _generateProof("parent-tee", AggregateVerifier.ProofType.TEE)
        );

        currentL2BlockNumber += SLOW_BLOCK_INTERVAL;
        Claim childRootClaim = Claim.wrap(keccak256(abi.encode(currentL2BlockNumber, "child")));

        vm.expectRevert(AggregateVerifier.InvalidParentGame.selector);
        _createAggregateVerifierGame(
            TEE_PROVER,
            childRootClaim,
            currentL2BlockNumber,
            address(unregisteredParent),
            _generateProof("child-tee", AggregateVerifier.ProofType.TEE)
        );
    }

    function testVerifyFailsWithL1OriginInFuture() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        uint256 l1OriginNumber = block.number + 1;
        bytes32 l1OriginHash = bytes32(uint256(1));

        bytes memory proofBytes = _teeProof(l1OriginHash, l1OriginNumber, rootClaim);

        _expectCreateGameRevertsForTeeProof(
            rootClaim,
            proofBytes,
            abi.encodeWithSelector(L1OriginVerifier.L1OriginInFuture.selector, l1OriginNumber, block.number)
        );
    }

    function testVerifyFailsWithL1OriginTooOld() public {
        Claim rootClaim = _advanceL2BlockAndClaim();

        vm.roll(block.number + 300);

        uint256 l1OriginNumber = 1;
        bytes32 l1OriginHash = bytes32(uint256(1));

        bytes memory proofBytes = _teeProof(l1OriginHash, l1OriginNumber, rootClaim);

        _expectCreateGameRevertsForTeeProof(
            rootClaim,
            proofBytes,
            abi.encodeWithSelector(L1OriginVerifier.L1OriginTooOld.selector, l1OriginNumber, block.number)
        );
    }

    function testVerifyFailsWithL1OriginHashMismatch() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        uint256 l1OriginNumber = block.number - 1;
        bytes32 wrongHash = bytes32(uint256(0xdeadbeef));

        bytes memory proofBytes = _teeProof(wrongHash, l1OriginNumber, rootClaim);

        bytes32 actualHash = blockhash(l1OriginNumber);
        _expectCreateGameRevertsForTeeProof(
            rootClaim,
            proofBytes,
            abi.encodeWithSelector(L1OriginVerifier.L1OriginHashMismatch.selector, wrongHash, actualHash)
        );
    }

    function testVerifyWithBlockhashWindow() public {
        Claim rootClaim = _advanceL2BlockAndClaim();

        vm.roll(block.number + 100);

        uint256 l1OriginNumber = block.number - 50;
        bytes32 l1OriginHash = blockhash(l1OriginNumber);

        bytes memory proofBytes = _teeProof(l1OriginHash, l1OriginNumber, rootClaim);

        _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proofBytes
        );
    }

    function testVerifyWithEIP2935Window() public {
        Claim rootClaim = _advanceL2BlockAndClaim();

        vm.roll(block.number + 300);

        uint256 l1OriginNumber = block.number - 260;
        bytes32 expectedHash = keccak256(abi.encodePacked("mock-blockhash", l1OriginNumber));

        vm.mockCall(aggregateVerifierImpl.EIP2935_CONTRACT(), abi.encode(l1OriginNumber), abi.encode(expectedHash));

        bytes memory proofBytes = _teeProof(expectedHash, l1OriginNumber, rootClaim);

        _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proofBytes
        );
    }

    function testDeployWithInvalidBlockIntervals() public {
        _expectDeployWithInvalidBlockIntervalsReverts(0, SLOW_INTERMEDIATE_BLOCK_INTERVAL);
        _expectDeployWithInvalidBlockIntervalsReverts(SLOW_BLOCK_INTERVAL, 0);
        _expectDeployWithInvalidBlockIntervalsReverts(3, 2);
    }

    function test_claimCredit_transferFailureRollsBack_succeeds() public {
        BondRecipientMock recipient = new BondRecipientMock();
        recipient.setRejectEth(true);

        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("tee-proof-reject", AggregateVerifier.ProofType.TEE);
        AggregateVerifier game = _createAggregateVerifierGame(
            address(recipient), rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        vm.warp(block.timestamp + aggregateVerifierImpl.SLOW_FINALIZATION_DELAY());
        game.resolve();
        game.claimCredit();
        vm.warp(block.timestamp + DELAYED_WETH_DELAY);

        vm.expectRevert(BondTransferFailed.selector);
        game.claimCredit();
        assertFalse(game.bondClaimed());
        assertEq(delayedWETH.balanceOf(address(game)), INIT_BOND);
        assertEq(address(recipient).balance, 0);

        recipient.setRejectEth(false);
        game.claimCredit();
        assertTrue(game.bondClaimed());
        assertEq(delayedWETH.balanceOf(address(game)), 0);
        assertEq(address(recipient).balance, INIT_BOND);
    }

    function test_claimCredit_reentrancy_reverts() public {
        BondRecipientMock recipient = new BondRecipientMock();

        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof("tee-proof-reenter", AggregateVerifier.ProofType.TEE);
        AggregateVerifier game = _createAggregateVerifierGame(
            address(recipient), rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        vm.warp(block.timestamp + aggregateVerifierImpl.SLOW_FINALIZATION_DELAY());
        game.resolve();
        game.claimCredit();
        vm.warp(block.timestamp + DELAYED_WETH_DELAY);

        recipient.armReentry(game);
        game.claimCredit();

        assertTrue(recipient.reentered());
        assertFalse(recipient.reentrancySucceeded());
        assertEq(recipient.reentrancyRevertSelector(), ReentrancyGuard.Reentrancy.selector);
        assertTrue(game.bondClaimed());
        assertEq(delayedWETH.balanceOf(address(game)), 0);
        assertEq(address(recipient).balance, INIT_BOND);
    }

    function test_constructor_zeroFastBlocksPerSecond_reverts() public {
        AggregateVerifier.ScheduleConfig memory scheduleConfig = _defaultScheduleConfig();
        scheduleConfig.fastBlocksPerSecond = 0;

        vm.expectRevert(BlockCadence.InvalidFastBlocksPerSecond.selector);
        _deployAggregateVerifierWithScheduleConfig(scheduleConfig);
    }

    function test_initialize_customFastBlockScheduleConfig_succeeds() public {
        uint256 customUpgradeIndex = 2;
        uint256 customFastBlocksPerSecond = 4;
        uint64 fastActivationTimestamp = L2_GENESIS_TIMESTAMP + 1;
        uint64 firstFastBlockTimestamp = L2_GENESIS_TIMESTAMP + L2_BLOCK_TIME;

        uint64[] memory schedule = new uint64[](customUpgradeIndex + 2);
        for (uint256 i; i < customUpgradeIndex; i++) {
            schedule[i] = L2_GENESIS_TIMESTAMP;
        }
        schedule[customUpgradeIndex] = fastActivationTimestamp;
        schedule[customUpgradeIndex + 1] = firstFastBlockTimestamp + 1;
        _importProtocolVersionsSchedule(schedule);

        AggregateVerifier implementation = _deployAggregateVerifier(
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: 1,
                slowIntermediateBlockInterval: 1,
                fastBlockInterval: 1,
                fastIntermediateBlockInterval: 1
            }),
            AggregateVerifier.ScheduleConfig({
                protocolVersions: IProtocolVersions(address(protocolVersions)),
                genesisBlockNumber: L2_GENESIS_BLOCK_NUMBER,
                genesisTimestamp: L2_GENESIS_TIMESTAMP,
                blockTime: L2_BLOCK_TIME,
                fastBlockUpgradeIndex: customUpgradeIndex,
                fastBlocksPerSecond: customFastBlocksPerSecond
            })
        );
        assertEq(implementation.FAST_BLOCK_UPGRADE_INDEX(), customUpgradeIndex);
        assertEq(implementation.FAST_BLOCKS_PER_SECOND(), customFastBlocksPerSecond);
        factory.setImplementation(GameTypes.AGGREGATE_VERIFIER, IDisputeGame(address(implementation)));

        bytes32 speedupScheduleId = protocolVersions.scheduleId(customUpgradeIndex);
        bytes32 postSpeedupScheduleId = protocolVersions.scheduleId(customUpgradeIndex + 1);
        address parent = address(anchorStateRegistry);

        for (uint256 l2BlockNumber = 1; l2BlockNumber <= customFastBlocksPerSecond + 1; l2BlockNumber++) {
            vm.warp(firstFastBlockTimestamp + (l2BlockNumber - 1) / customFastBlocksPerSecond);
            AggregateVerifier game = _createSingleBlockGame(l2BlockNumber, parent);
            assertEq(
                game.scheduleId(),
                l2BlockNumber <= customFastBlocksPerSecond ? speedupScheduleId : postSpeedupScheduleId
            );
            parent = address(game);
        }
    }

    function test_initialize_shortProof_reverts() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        uint256[5] memory lengths = [uint256(0), 1, 32, 64, 65];
        for (uint256 i; i < lengths.length; i++) {
            bytes memory shortProof = new bytes(lengths[i]);
            _expectCreateGameRevertsForTeeProof(
                rootClaim, shortProof, abi.encodeWithSelector(AggregateVerifier.InvalidProof.selector)
            );
        }
    }

    function test_emptyProofBytes_reverts() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("empty-proof-check", AggregateVerifier.ProofType.TEE);
        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );

        vm.expectRevert(AggregateVerifier.InvalidProof.selector);
        game.verifyProposalProof("");

        vm.expectRevert(AggregateVerifier.InvalidProof.selector);
        game.challenge("", 0, keccak256("counter"));

        vm.expectRevert(AggregateVerifier.InvalidProof.selector);
        game.nullify("", 0, keccak256("counter"));
    }

    function test_resolve_dualNullification_refutesBothInOneCall_succeeds() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("dual-nullify-tee", AggregateVerifier.ProofType.TEE);
        bytes memory zkProof = _generateProof("dual-nullify-zk", AggregateVerifier.ProofType.ZK);

        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );
        _provideProof(game, ZK_PROVER, zkProof);
        assertEq(game.proofCount(), 2);

        // Nullify both verifiers (as if via other games).
        vm.prank(address(game));
        teeVerifier.nullify();
        vm.prank(address(game));
        zkVerifier.nullify();

        vm.expectEmit(true, false, false, false, address(game));
        emit ProofRefuted(AggregateVerifier.ProofType.TEE);
        vm.expectEmit(true, false, false, false, address(game));
        emit ProofRefuted(AggregateVerifier.ProofType.ZK);
        GameStatus statusAfterResolve = game.resolve();

        assertEq(uint8(statusAfterResolve), uint8(GameStatus.IN_PROGRESS));
        assertEq(uint8(game.status()), uint8(GameStatus.IN_PROGRESS));
        assertEq(game.proofCount(), 0);
        assertEq(game.teeProver(), address(0));
        assertEq(game.zkProver(), address(0));
        assertEq(game.expectedResolution().raw(), type(uint64).max);
    }

    function test_resolve_dualNullificationAfterChallenge_clearsChallenge_succeeds() public {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory teeProof = _generateProof("dual-nullify-challenged-tee", AggregateVerifier.ProofType.TEE);
        AggregateVerifier game = _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), teeProof
        );

        bytes memory zkChallengeProof = abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0));
        vm.prank(ZK_PROVER);
        game.challenge(zkChallengeProof, 0, keccak256("counter-root"));
        assertEq(game.counteredByIntermediateRootIndexPlusOne(), 1);
        assertEq(game.proofCount(), 2);

        vm.prank(address(game));
        teeVerifier.nullify();
        vm.prank(address(game));
        zkVerifier.nullify();

        vm.expectEmit(true, false, false, false, address(game));
        emit ProofRefuted(AggregateVerifier.ProofType.TEE);
        vm.expectEmit(true, false, false, false, address(game));
        emit ProofRefuted(AggregateVerifier.ProofType.ZK);
        GameStatus statusAfterResolve = game.resolve();

        assertEq(uint8(statusAfterResolve), uint8(GameStatus.IN_PROGRESS));
        assertEq(game.proofCount(), 0);
        assertEq(game.teeProver(), address(0));
        assertEq(game.zkProver(), address(0));
        assertEq(game.counteredByIntermediateRootIndexPlusOne(), 0);
        assertEq(game.expectedResolution().raw(), type(uint64).max);
    }

    function _advanceL2BlockAndClaim() private returns (Claim rootClaim) {
        currentL2BlockNumber += SLOW_BLOCK_INTERVAL;
        return Claim.wrap(keccak256(abi.encode(currentL2BlockNumber)));
    }

    function _createSingleBlockGame(uint256 l2BlockNumber, address parent) private returns (AggregateVerifier) {
        Claim rootClaim = Claim.wrap(keccak256(abi.encode(l2BlockNumber)));
        bytes memory extraData = abi.encodePacked(l2BlockNumber, parent, rootClaim.raw());
        bytes memory proof = _generateProof(abi.encode(l2BlockNumber), AggregateVerifier.ProofType.TEE);

        vm.deal(TEE_PROVER, INIT_BOND);
        vm.prank(TEE_PROVER);
        return AggregateVerifier(
            address(
                factory.createWithInitData{ value: INIT_BOND }(
                    GameTypes.AGGREGATE_VERIFIER, rootClaim, extraData, proof
                )
            )
        );
    }

    function _setSingleBlockAggregateVerifier(uint64 genesisTimestamp) private {
        AggregateVerifier implementation = _deployAggregateVerifier(
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: 1,
                slowIntermediateBlockInterval: 1,
                fastBlockInterval: 1,
                fastIntermediateBlockInterval: 1
            }),
            AggregateVerifier.ScheduleConfig({
                protocolVersions: IProtocolVersions(address(protocolVersions)),
                genesisBlockNumber: L2_GENESIS_BLOCK_NUMBER,
                genesisTimestamp: genesisTimestamp,
                blockTime: L2_BLOCK_TIME,
                fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
                fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
            })
        );
        factory.setImplementation(GameTypes.AGGREGATE_VERIFIER, IDisputeGame(address(implementation)));
    }

    function _createAndAssertInitializedGame(
        bytes memory proofSalt,
        AggregateVerifier.ProofType proofType,
        address prover,
        address expectedTeeProver,
        address expectedZkProver
    )
        private
    {
        Claim rootClaim = _advanceL2BlockAndClaim();
        bytes memory proof = _generateProof(proofSalt, proofType);

        AggregateVerifier game = _createAggregateVerifierGame(
            prover, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proof
        );

        _assertInitializedGame(game, rootClaim, prover, expectedTeeProver, expectedZkProver);
    }

    function _assertInitializedGame(
        AggregateVerifier game,
        Claim rootClaim,
        address expectedCreator,
        address expectedTeeProver,
        address expectedZkProver
    )
        private
        view
    {
        assertTrue(game.wasRespectedGameTypeWhenCreated());
        assertEq(game.teeProver(), expectedTeeProver);
        assertEq(game.zkProver(), expectedZkProver);
        _assertStatus(game, GameStatus.IN_PROGRESS);
        assertEq(game.l2SequenceNumber(), currentL2BlockNumber);
        assertEq(game.rootClaim().raw(), rootClaim.raw());
        assertEq(game.parentAddress(), address(anchorStateRegistry));
        assertEq(game.gameType().raw(), GameTypes.AGGREGATE_VERIFIER.raw());
        assertEq(game.gameCreator(), expectedCreator);
        bytes memory intermediateOutputRoots = game.intermediateOutputRoots();
        assertEq(
            game.extraData(),
            abi.encodePacked(currentL2BlockNumber, address(anchorStateRegistry), intermediateOutputRoots)
        );
        assertEq(game.bondRecipient(), expectedCreator);
        assertTrue(anchorStateRegistry.isGameProper(IDisputeGame(address(game))));
        assertEq(delayedWETH.balanceOf(address(game)), INIT_BOND);
        assertEq(game.proofCount(), 1);
    }

    function _assertStatus(AggregateVerifier game, GameStatus expectedStatus) private view {
        assertEq(uint8(game.status()), uint8(expectedStatus));
    }

    function _assertAnchorRoot(Claim rootClaim) private view {
        (Hash root, uint256 l2SequenceNumber) = anchorStateRegistry.getAnchorRoot();
        assertEq(root.raw(), rootClaim.raw());
        assertEq(l2SequenceNumber, currentL2BlockNumber);
    }

    function _claimCreditAfterDelay(AggregateVerifier game) private {
        uint256 balanceBefore = game.gameCreator().balance;
        game.claimCredit();
        vm.warp(block.timestamp + DELAYED_WETH_DELAY);
        game.claimCredit();
        assertEq(game.gameCreator().balance, balanceBefore + INIT_BOND);
        assertEq(delayedWETH.balanceOf(address(game)), 0);
    }

    function _expectCreateGameRevertsForTeeProof(
        Claim rootClaim,
        bytes memory proofBytes,
        bytes memory revertData
    )
        private
    {
        vm.expectRevert(revertData);
        _createAggregateVerifierGame(
            TEE_PROVER, rootClaim, currentL2BlockNumber, address(anchorStateRegistry), proofBytes
        );
    }

    function _teeProof(
        bytes32 l1OriginHash,
        uint256 l1OriginNumber,
        Claim rootClaim
    )
        private
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(AggregateVerifier.ProofType.TEE), l1OriginHash, l1OriginNumber, rootClaim.raw());
    }

    function _expectDeployWithInvalidBlockIntervalsReverts(
        uint256 slowBlockInterval,
        uint256 slowIntermediateBlockInterval
    )
        private
    {
        vm.expectRevert(
            abi.encodeWithSelector(
                BlockCadence.InvalidBlockInterval.selector, slowBlockInterval, slowIntermediateBlockInterval
            )
        );
        _deployAggregateVerifierWithIntervals(slowBlockInterval, slowIntermediateBlockInterval);
    }

    /// @notice Clones the implementation like the factory, but skips `_finalizeGameCreation`.
    function _deployAggregateVerifierCloneWithoutFactoryRegistration(
        address creator,
        Claim rootClaim,
        uint256 l2BlockNumber,
        address parentAddress,
        bytes memory proof
    )
        private
        returns (AggregateVerifier)
    {
        IDisputeGame impl = factory.gameImpls(GameTypes.AGGREGATE_VERIFIER);
        bytes memory extraData = _aggregateVerifierExtraData(rootClaim, l2BlockNumber, parentAddress);
        bytes32 l1Head = blockhash(block.number - 1);
        address clone = address(impl).clone(abi.encodePacked(creator, rootClaim, l1Head, extraData));

        _warpToL2Timestamp(l2BlockNumber);

        vm.deal(creator, INIT_BOND);
        vm.prank(creator);
        AggregateVerifier(payable(clone)).initializeWithInitData{ value: INIT_BOND }(proof);

        return AggregateVerifier(payable(clone));
    }

    function _deployAggregateVerifierWithIntervals(
        uint256 slowBlockInterval,
        uint256 slowIntermediateBlockInterval
    )
        private
        returns (AggregateVerifier)
    {
        return _deployAggregateVerifier(
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: slowBlockInterval,
                slowIntermediateBlockInterval: slowIntermediateBlockInterval,
                fastBlockInterval: slowBlockInterval,
                fastIntermediateBlockInterval: slowIntermediateBlockInterval
            }),
            AggregateVerifier.ScheduleConfig({
                protocolVersions: IProtocolVersions(address(protocolVersions)),
                genesisBlockNumber: L2_GENESIS_BLOCK_NUMBER,
                genesisTimestamp: L2_GENESIS_TIMESTAMP,
                blockTime: L2_BLOCK_TIME,
                fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
                fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
            })
        );
    }

    function _deployAggregateVerifierWithScheduleConfig(AggregateVerifier.ScheduleConfig memory scheduleConfig)
        private
        returns (AggregateVerifier)
    {
        return _deployAggregateVerifier(_defaultIntervalConfig(), scheduleConfig);
    }

    /// @dev Registers a schedule whose only meaningful entry is the speedup activation, and rebinds
    ///      the implementation to it.
    function _importSpeedupSchedule(uint64 fastActivationTimestamp) private {
        uint64[] memory schedule = new uint64[](FAST_BLOCK_UPGRADE_INDEX + 1);
        for (uint256 i; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            schedule[i] = L2_GENESIS_TIMESTAMP;
        }
        schedule[FAST_BLOCK_UPGRADE_INDEX] = fastActivationTimestamp;
        _importProtocolVersionsSchedule(schedule);
        aggregateVerifierImpl = AggregateVerifier(address(factory.gameImpls(GameTypes.AGGREGATE_VERIFIER)));
    }

    function _assertIntervals(
        uint256 startingBlock,
        uint256 expectedBlockInterval,
        uint256 expectedIntermediateBlockInterval
    )
        private
        view
    {
        (uint256 slowBlockInterval, uint256 slowIntermediateBlockInterval) =
            aggregateVerifierImpl.intervalsForStartingBlock(startingBlock);
        assertEq(slowBlockInterval, expectedBlockInterval);
        assertEq(slowIntermediateBlockInterval, expectedIntermediateBlockInterval);
    }

    /// @dev Challenges intermediate root 0 of a game ending at `endingBlock` and asserts the range
    ///      handed to the ZK verifier is `[0, expectedIntermediateBlockInterval)`. The mock verifier
    ///      accepts anything, so the journal is checked by matching the call rather than by reverting.
    function _assertChallengeIntermediateRange(uint256 endingBlock, uint256 expectedIntermediateBlockInterval) private {
        AggregateVerifier game = _createGameEndingAt(endingBlock);
        (Hash startingRoot,) = game.startingOutputRoot();

        bytes32 counterRoot = keccak256("counter");
        bytes memory zkProof = abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0));

        bytes32 expectedJournal = keccak256(
            abi.encodePacked(
                ZK_PROVER,
                game.l1Head().raw(),
                startingRoot.raw(),
                uint64(0),
                counterRoot,
                uint64(expectedIntermediateBlockInterval),
                abi.encodePacked(counterRoot),
                CONFIG_HASH,
                ZK_RANGE_HASH,
                game.scheduleId()
            )
        );

        // `zkProof[1:]` is the single trailing zero byte.
        vm.expectCall(
            address(zkVerifier), abi.encodeCall(IVerifier.verify, (hex"00", ZK_AGGREGATE_HASH, expectedJournal))
        );
        vm.prank(ZK_PROVER);
        game.challenge(zkProof, 0, counterRoot);
    }

    /// @dev Creates a game off the anchor root. Intermediate root values are unchecked by the mock
    ///      verifiers, so only their count has to match the implementation.
    function _createGameEndingAt(uint256 endingBlock) private returns (AggregateVerifier) {
        Claim rootClaim = Claim.wrap(keccak256(abi.encode(endingBlock)));
        // Both interval pairs are constructor-checked to yield the same count, so the slow-block ratio
        // is the count on either side. Reading it off the implementation instead would put a
        // staticcall between a caller's `vm.expectRevert` and the call it is meant to apply to.
        uint256 count = SLOW_BLOCK_INTERVAL / SLOW_INTERMEDIATE_BLOCK_INTERVAL;
        bytes32[] memory intermediateRoots = new bytes32[](count);
        for (uint256 i; i < count - 1; i++) {
            intermediateRoots[i] = keccak256(abi.encode(endingBlock, i));
        }
        intermediateRoots[count - 1] = rootClaim.raw();

        bytes memory extraData =
            abi.encodePacked(endingBlock, address(anchorStateRegistry), abi.encodePacked(intermediateRoots));
        bytes memory proof = _generateProof(abi.encode(endingBlock), AggregateVerifier.ProofType.TEE);

        _warpToL2Timestamp(endingBlock);
        vm.deal(TEE_PROVER, INIT_BOND);
        vm.prank(TEE_PROVER);
        return AggregateVerifier(
            address(
                factory.createWithInitData{ value: INIT_BOND }(
                    GameTypes.AGGREGATE_VERIFIER, rootClaim, extraData, proof
                )
            )
        );
    }

    function _defaultScheduleConfig() private view returns (AggregateVerifier.ScheduleConfig memory) {
        return AggregateVerifier.ScheduleConfig({
            protocolVersions: IProtocolVersions(address(protocolVersions)),
            genesisBlockNumber: L2_GENESIS_BLOCK_NUMBER,
            genesisTimestamp: L2_GENESIS_TIMESTAMP,
            blockTime: L2_BLOCK_TIME,
            fastBlockUpgradeIndex: FAST_BLOCK_UPGRADE_INDEX,
            fastBlocksPerSecond: FAST_BLOCKS_PER_SECOND
        });
    }

    function _defaultIntervalConfig() private pure returns (AggregateVerifier.IntervalConfig memory) {
        return AggregateVerifier.IntervalConfig({
            slowBlockInterval: SLOW_BLOCK_INTERVAL,
            slowIntermediateBlockInterval: SLOW_INTERMEDIATE_BLOCK_INTERVAL,
            fastBlockInterval: FAST_BLOCK_INTERVAL,
            fastIntermediateBlockInterval: FAST_INTERMEDIATE_BLOCK_INTERVAL
        });
    }

    function _deployAggregateVerifier(
        AggregateVerifier.IntervalConfig memory intervalConfig,
        AggregateVerifier.ScheduleConfig memory scheduleConfig
    )
        private
        returns (AggregateVerifier)
    {
        return new AggregateVerifier(
            GameTypes.AGGREGATE_VERIFIER,
            IAnchorStateRegistry(address(anchorStateRegistry)),
            IDelayedWETH(payable(address(delayedWETH))),
            IVerifier(address(teeVerifier)),
            IVerifier(address(zkVerifier)),
            TEE_IMAGE_HASH,
            AggregateVerifier.ZkHashes(ZK_RANGE_HASH, ZK_AGGREGATE_HASH),
            CONFIG_HASH,
            L2_CHAIN_ID,
            intervalConfig,
            scheduleConfig
        );
    }
}
