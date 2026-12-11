// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";

import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { Verifier } from "src/L1/proofs/Verifier.sol";
import {
    BondTransferFailed,
    ClaimAlreadyResolved,
    GameNotFinalized,
    GameNotInProgress,
    GameNotResolved,
    GamePaused,
    NoCreditToClaim
} from "src/libraries/bridge/Errors.sol";
import { ReentrancyGuard } from "lib/solady/src/utils/ReentrancyGuard.sol";
import { Claim } from "src/libraries/bridge/LibUDT.sol";
import { GameStatus, GameType, GameTypes, Hash, Proposal } from "src/libraries/bridge/Types.sol";

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";

import { CommonTest } from "test/setup/CommonTest.sol";

/// @notice Bond recipient mock that can reject ETH transfers or attempt reentrant `claimCredit()` on payout.
contract BondRecipientMock {
    bool public rejectEth;
    bool public reenterOnReceive;
    bool public reentrancySucceeded;
    bool public unexpectedReentrancyRevert;
    AggregateVerifier private _activeGame;

    function setRejectEth(bool _reject) external {
        rejectEth = _reject;
    }

    function armReentry(AggregateVerifier _game) external {
        _activeGame = _game;
        reenterOnReceive = true;
    }

    function disarmReentry() external {
        reenterOnReceive = false;
        _activeGame = AggregateVerifier(address(0));
    }

    receive() external payable {
        if (rejectEth) revert("BondRecipientMock: rejected");
        if (reenterOnReceive) {
            reenterOnReceive = false;
            try _activeGame.claimCredit() {
                reentrancySucceeded = true;
            } catch (bytes memory reason) {
                if (reason.length < 4 || bytes4(reason) != ReentrancyGuard.Reentrancy.selector) {
                    unexpectedReentrancyRevert = true;
                }
            }
        }
    }
}

/// @notice Verifier mock that enforces `notNullified`, `NotProperGame`, `imageId`, proposer prefix, and exact journal.
contract CheckingVerifier is Verifier {
    bytes32 public immutable EXPECTED_IMAGE_ID;
    bool public immutable EXPECT_PROPOSER_PREFIX;

    bytes32 private _expectedJournal;
    address private _expectedProposer;
    bool private _strictCheck;

    constructor(
        IAnchorStateRegistry _anchorStateRegistry,
        bytes32 _expectedImageId,
        bool _expectProposerPrefix
    )
        Verifier(_anchorStateRegistry)
    {
        EXPECTED_IMAGE_ID = _expectedImageId;
        EXPECT_PROPOSER_PREFIX = _expectProposerPrefix;
    }

    function expectNext(bytes32 _journal, address _proposer) external {
        _expectedJournal = _journal;
        _expectedProposer = _proposer;
        _strictCheck = true;
    }

    function clearExpectation() external {
        _strictCheck = false;
    }

    function verify(
        bytes calldata _proofBytes,
        bytes32 _imageId,
        bytes32 _journal
    )
        external
        view
        override
        notNullified
        returns (bool)
    {
        if (_imageId != EXPECTED_IMAGE_ID) revert("CheckingVerifier: imageId mismatch");
        if (_strictCheck) {
            if (_journal != _expectedJournal) revert("CheckingVerifier: journal mismatch");
            if (EXPECT_PROPOSER_PREFIX) {
                if (
                    _proofBytes.length != 21 || address(bytes20(_proofBytes[:20])) != _expectedProposer
                        || _proofBytes[20] != 0x01
                ) {
                    revert("CheckingVerifier: TEE proof mismatch");
                }
            } else if (_proofBytes.length != 1 || _proofBytes[0] != 0x01) {
                revert("CheckingVerifier: ZK proof mismatch");
            }
        }
        return true;
    }
}

/// @title AggregateVerifier_Invariant_Harness
/// @notice Stateful handler driving `AggregateVerifier` game lifecycles (creation across slow/straddling/fast Denim
///         cadences, live `ProtocolVersions` schedule mutations, proof journal verification, challenges,
///         shared-verifier nullification, Guardian invalidation/pause/respected-type toggles, exact-boundary warps,
///         resolution, reentrant/rejecting bond claims across variable bond amounts, and anchor updates).
/// @dev Designed for `fail-on-revert = true`: every transition check reverts immediately via `require`.
///      EIP-2935 L1-origin history lookup and cryptographic SP1/Nitro proof verification are covered by unit tests.
contract AggregateVerifier_Invariant_Harness {
    struct HarnessConfig {
        Vm cheatcodes;
        IAnchorStateRegistry registry;
        IDisputeGameFactory factory;
        IDelayedWETH weth;
        ISystemConfig systemConfig;
        IProtocolVersions protocolVersions;
        GameType gameType;
        CheckingVerifier teeVerifier;
        CheckingVerifier zkVerifier;
        AggregateVerifier impl;
        uint256 initBond;
        BondRecipientMock creator;
        address teeProver;
        BondRecipientMock zkProver;
    }

    struct GameModel {
        address parent;
        uint256 startingBlock;
        bytes32 startingRoot;
        uint256 l2BlockNumber;
        bytes32 rootClaim;
        uint256 blockInterval;
        uint256 intermediateBlockInterval;
        uint64 claimTimestamp;
        bytes32 scheduleId;
        bytes32 l1Head;
        uint256 bondAmount;
        bool respected;
        uint256 createdAt;
        uint256 deadline;
        address teeProver;
        address zkProver;
        uint256 challengedIndexPlusOne;
        GameStatus status;
        uint256 resolvedAt;
        address recipient;
        uint256 unlockedAt;
        bool claimed;
        bool blacklisted;
        bool closed;
    }

    struct PayoutModel {
        uint256 payouts;
        uint256 creatorPaid;
        uint256 zkPaid;
        uint256 teePaid;
    }

    uint256 private constant MAX_GAMES = 12;
    uint256 private constant MAX_BLACKLISTED = 2;
    uint256 private constant MAX_UNRESPECTED_TOGGLES = 2;
    uint256 private constant MAX_EXTRA_UPGRADES = 2;
    uint256 private constant PROOFLESS_CLAIM_DELAY = 14 days;
    uint256 private constant FAST_BLOCK_UPGRADE_INDEX = 13;
    uint256 private constant FAST_BLOCKS_PER_SECOND = 5;
    GameType private constant UNRESPECTED_GAME_TYPE = GameType.wrap(type(uint32).max);

    address public immutable CREATOR;
    address public immutable TEE_PROVER;
    address public immutable ZK_PROVER;
    uint256 public immutable INITIAL_DELAYED_WETH_BALANCE;

    BondRecipientMock private immutable _creatorMock;
    BondRecipientMock private immutable _zkProverMock;

    Vm private immutable _vm;
    IAnchorStateRegistry private immutable _registry;
    IDisputeGameFactory private immutable _factory;
    IDelayedWETH private immutable _weth;
    ISystemConfig private immutable _systemConfig;
    IProtocolVersions private immutable _protocolVersions;
    CheckingVerifier private immutable _teeVerifier;
    CheckingVerifier private immutable _zkVerifier;
    GameType private immutable _gameType;
    uint256 private immutable _finalityDelay;
    uint256 private immutable _wethDelay;
    uint256 private immutable _pauseExpiry;
    uint64 private immutable _minNotice;
    uint64 private immutable _freezeWindow;
    uint256 private immutable _slowBlockInterval;
    uint256 private immutable _slowIntermediateBlockInterval;
    uint256 private immutable _fastBlockInterval;
    uint256 private immutable _fastIntermediateBlockInterval;
    uint256 private immutable _intermediateRootsCount;
    uint256 private immutable _l2GenesisBlockNumber;
    uint64 private immutable _l2GenesisTimestamp;
    uint64 private immutable _l2BlockTime;
    uint64 private immutable _slowFinalizationDelay;
    uint64 private immutable _fastFinalizationDelay;
    bytes32 private immutable _configHash;
    bytes32 private immutable _teeImageHash;
    bytes32 private immutable _zkRangeHash;
    bytes32 private immutable _startingAnchorRoot;
    uint256 private immutable _startingAnchorBlock;

    AggregateVerifier[] public games;
    mapping(AggregateVerifier => GameModel) private _models;
    mapping(AggregateVerifier => PayoutModel) private _payouts;
    uint64[] private _schedule;
    bool public teeNullified;
    bool public zkNullified;
    uint64 public retirementTimestamp;
    GameType public expectedRespectedGameType;
    uint256 public currentInitBond;
    IDisputeGame public expectedAnchor;
    bytes32 public expectedAnchorRoot;
    uint256 public expectedAnchorBlock;
    uint256 public totalFundedBonds;
    uint256 public totalClaimedBonds;
    uint256 private _pauseTimestamp;
    uint256 private _blacklistedCount;
    uint256 private _unrespectedToggles;
    bool private _retiredOnce;

    constructor(HarnessConfig memory _cfg) {
        _vm = _cfg.cheatcodes;
        _registry = _cfg.registry;
        _factory = _cfg.factory;
        _weth = _cfg.weth;
        _systemConfig = _cfg.systemConfig;
        _protocolVersions = _cfg.protocolVersions;
        _gameType = _cfg.gameType;
        _teeVerifier = _cfg.teeVerifier;
        _zkVerifier = _cfg.zkVerifier;
        currentInitBond = _cfg.initBond;
        expectedRespectedGameType = _cfg.gameType;
        _creatorMock = _cfg.creator;
        _zkProverMock = _cfg.zkProver;
        CREATOR = address(_cfg.creator);
        TEE_PROVER = _cfg.teeProver;
        ZK_PROVER = address(_cfg.zkProver);

        _finalityDelay = _cfg.registry.disputeGameFinalityDelaySeconds();
        _wethDelay = _cfg.weth.delay();
        _pauseExpiry = _cfg.systemConfig.pauseExpiry();
        _minNotice = _cfg.protocolVersions.MIN_NOTICE();
        _freezeWindow = _cfg.protocolVersions.FREEZE_WINDOW();
        _slowBlockInterval = _cfg.impl.SLOW_BLOCK_INTERVAL();
        _slowIntermediateBlockInterval = _cfg.impl.SLOW_INTERMEDIATE_BLOCK_INTERVAL();
        _fastBlockInterval = _cfg.impl.FAST_BLOCK_INTERVAL();
        _fastIntermediateBlockInterval = _cfg.impl.FAST_INTERMEDIATE_BLOCK_INTERVAL();
        _intermediateRootsCount = _cfg.impl.intermediateOutputRootsCount();
        _l2GenesisBlockNumber = _cfg.impl.L2_GENESIS_BLOCK_NUMBER();
        _l2GenesisTimestamp = _cfg.impl.L2_GENESIS_TIMESTAMP();
        _l2BlockTime = _cfg.impl.L2_BLOCK_TIME();
        _slowFinalizationDelay = _cfg.impl.SLOW_FINALIZATION_DELAY();
        _fastFinalizationDelay = _cfg.impl.FAST_FINALIZATION_DELAY();
        _configHash = _cfg.impl.CONFIG_HASH();
        _teeImageHash = _cfg.impl.TEE_IMAGE_HASH();
        _zkRangeHash = _cfg.impl.ZK_RANGE_HASH();

        uint64[] memory initialSchedule = _cfg.protocolVersions.getSchedule();
        for (uint256 i; i < initialSchedule.length; i++) {
            _schedule.push(initialSchedule[i]);
        }

        Proposal memory startRoot = _cfg.registry.getStartingAnchorRoot();
        _startingAnchorRoot = startRoot.root.raw();
        _startingAnchorBlock = startRoot.l2SequenceNumber;

        retirementTimestamp = _cfg.registry.retirementTimestamp();
        expectedAnchor = _cfg.registry.anchorGame();
        Hash anchorRoot;
        (anchorRoot, expectedAnchorBlock) = _cfg.registry.getAnchorRoot();
        expectedAnchorRoot = anchorRoot.raw();
        INITIAL_DELAYED_WETH_BALANCE = address(_cfg.weth).balance;

        // Seed a root TEE game and a child ZK game so multi-level chains exist from step 0.
        createGame(0, false, false);
        createGame(0, true, true);
    }

    function createGame(uint256 _seed, bool _child, bool _zk) public {
        if (games.length == MAX_GAMES) return;

        GameModel memory draft;
        draft.parent = address(_registry);
        draft.startingBlock = _startingAnchorBlock;
        draft.startingRoot = _startingAnchorRoot;
        // Extend an existing game ~75% of the time, biasing half of child creations toward the deepest valid frontier
        // so chains reliably cross slow -> straddling -> fast cadence and post-Denim schedule upgrades, while still
        // probing root games, branches, and invalid parents.
        if (games.length != 0 && (_child || (_seed & 1) == 0)) {
            AggregateVerifier candidate = (_seed & 2) == 0 ? _deepestValidGame() : games[_seed % games.length];
            if (address(candidate) != address(0)) {
                GameModel storage candidateModel = _models[candidate];
                if (!_isValidGame(candidateModel)) {
                    _expectCreateInvalidParent(candidate, candidateModel.l2BlockNumber, _zk);
                    return;
                }
                draft.parent = address(candidate);
                draft.startingBlock = candidateModel.l2BlockNumber;
                draft.startingRoot = candidateModel.rootClaim;
            }
        }

        (draft.blockInterval, draft.intermediateBlockInterval) = _intervalsFor(draft.startingBlock);
        draft.l2BlockNumber = draft.startingBlock + draft.blockInterval;
        draft.claimTimestamp = _l2Timestamp(draft.l2BlockNumber);
        draft.rootClaim = keccak256(abi.encode("game", games.length));

        if (block.timestamp < draft.claimTimestamp) {
            if (games.length >= 2) {
                _vm.warp(draft.claimTimestamp - 1);
                _expectCreateRevert(
                    draft,
                    _zk,
                    abi.encodeWithSelector(
                        AggregateVerifier.L2TimestampInFuture.selector, draft.claimTimestamp, draft.claimTimestamp - 1
                    )
                );
            }
            _vm.warp(draft.claimTimestamp);
        }
        _vm.roll(block.number + 1);

        if (_zk ? zkNullified : teeNullified) {
            _expectCreateRevert(draft, _zk, abi.encodeWithSelector(Verifier.Nullified.selector));
            if (teeNullified && zkNullified) return;
            _zk = !_zk;
        }

        draft.bondAmount = _syncBond(_seed);
        draft.l1Head = blockhash(block.number - 1);
        draft.scheduleId = _expectedActivatedScheduleId(draft.claimTimestamp);
        _deployAndRecordGame(draft, _zk, _seed);
    }

    function prove(uint256 _seed, bool _zk) external {
        bool probedGameOver;
        bool probedAlreadyProven;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;

            address prover = _zk ? ZK_PROVER : TEE_PROVER;
            bytes memory proofBytes = _proof(_zk);
            if (block.timestamp >= model.deadline) {
                if (!probedGameOver) {
                    _vm.expectRevert(AggregateVerifier.GameOver.selector);
                    _vm.prank(prover);
                    game.verifyProposalProof(proofBytes);
                    probedGameOver = true;
                }
                continue;
            }
            if ((_zk ? model.zkProver : model.teeProver) != address(0)) {
                if (!probedAlreadyProven) {
                    _vm.expectRevert(abi.encodeWithSelector(AggregateVerifier.AlreadyProven.selector, _proofType(_zk)));
                    _vm.prank(prover);
                    game.verifyProposalProof(proofBytes);
                    probedAlreadyProven = true;
                }
                continue;
            }
            if (_zk ? zkNullified : teeNullified) {
                _vm.expectRevert(Verifier.Nullified.selector);
                _vm.prank(prover);
                game.verifyProposalProof(proofBytes);
                return;
            }

            bytes memory interRoots = _encodedIntermediateRoots(
                model.startingBlock, model.intermediateBlockInterval, Claim.wrap(model.rootClaim)
            );
            _armVerifier(_zk, _proposalJournal(_zk, prover, model, model.l1Head, interRoots), prover);
            _vm.prank(prover);
            game.verifyProposalProof(proofBytes);
            _clearVerifier(_zk);

            if (_zk) model.zkProver = ZK_PROVER;
            else model.teeProver = TEE_PROVER;

            uint256 candidate = block.timestamp + _delay(model);
            if (candidate < model.deadline) model.deadline = candidate;
            return;
        }
    }

    function challenge(uint256 _seed, uint256 _rootSeed) external {
        bool probedResolved;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            uint256 index = _rootSeed % _intermediateRootsCount;
            bytes32 counterRoot = _intermediateRootAt(model, index) ^ bytes32(uint256(1));

            if (model.status != GameStatus.IN_PROGRESS) {
                if (!probedResolved) {
                    _vm.expectRevert(ClaimAlreadyResolved.selector);
                    _vm.prank(ZK_PROVER);
                    game.challenge(_proof(true), index, counterRoot);
                    probedResolved = true;
                }
                continue;
            }
            if (model.teeProver == address(0) || model.zkProver != address(0)) continue;

            if (!_isValidGame(model)) {
                _vm.expectRevert(AggregateVerifier.InvalidGame.selector);
                _vm.prank(ZK_PROVER);
                game.challenge(_proof(true), index, counterRoot);
                continue;
            }
            if (_parentStatus(model) == GameStatus.CHALLENGER_WINS) {
                _vm.expectRevert(AggregateVerifier.InvalidParentGame.selector);
                _vm.prank(ZK_PROVER);
                game.challenge(_proof(true), index, counterRoot);
                continue;
            }
            if (zkNullified) {
                _vm.expectRevert(Verifier.Nullified.selector);
                _vm.prank(ZK_PROVER);
                game.challenge(_proof(true), index, counterRoot);
                return;
            }

            _armVerifier(true, _singleIntervalJournal(true, model, ZK_PROVER, index, counterRoot), ZK_PROVER);
            _vm.prank(ZK_PROVER);
            game.challenge(_proof(true), index, counterRoot);
            _clearVerifier(true);

            model.zkProver = ZK_PROVER;
            model.challengedIndexPlusOne = index + 1;
            model.deadline = block.timestamp + _slowFinalizationDelay;
            return;
        }
    }

    function nullify(uint256 _seed, uint256 _rootSeed, bool _zk) external {
        // Leave room for normal proof and dispute lifecycles before disabling a shared verifier globally.
        if (games.length < 4 || (_rootSeed & 1) != 0) return;

        bool probedResolved;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            uint256 counter = model.challengedIndexPlusOne;
            uint256 index = counter == 0 ? (_rootSeed >> 2) % _intermediateRootsCount : counter - 1;
            bytes32 root = _intermediateRootAt(model, index);
            bytes32 claimRoot = counter == 0 ? root ^ bytes32(uint256(1)) : root;

            if (model.status != GameStatus.IN_PROGRESS) {
                if (!probedResolved) {
                    _vm.expectRevert(ClaimAlreadyResolved.selector);
                    game.nullify(_proof(_zk), index, claimRoot);
                    probedResolved = true;
                }
                continue;
            }
            if ((_zk ? model.zkProver : model.teeProver) == address(0)) continue;
            if (counter != 0 && !_zk) continue;
            if (_zk ? zkNullified : teeNullified) {
                _vm.expectRevert(Verifier.Nullified.selector);
                game.nullify(_proof(_zk), index, claimRoot);
                return;
            }

            _armVerifier(_zk, _singleIntervalJournal(_zk, model, address(this), index, claimRoot), address(this));
            if (!model.respected || !_isUninvalidated(model)) {
                _vm.expectRevert(Verifier.NotProperGame.selector);
                game.nullify(_proof(_zk), index, claimRoot);
                _clearVerifier(_zk);
                continue;
            }

            game.nullify(_proof(_zk), index, claimRoot);
            _clearVerifier(_zk);

            if (_zk) {
                zkNullified = true;
                model.zkProver = address(0);
                model.challengedIndexPlusOne = 0;
            } else {
                teeNullified = true;
                model.teeProver = address(0);
            }
            require(_teeVerifier.nullified() == teeNullified, "nullify: TEE verifier flag mismatch");
            require(_zkVerifier.nullified() == zkNullified, "nullify: ZK verifier flag mismatch");
            _resetDeadline(model);
            return;
        }
    }

    function guardianAction(uint256 _seed, uint8 _kind) external {
        if (games.length < 3) return;
        address guardian = _systemConfig.guardian();
        uint8 op = _kind % 5;
        bool currentlyRespected = GameType.unwrap(expectedRespectedGameType) == GameType.unwrap(_gameType);

        if (op == 0) {
            _vm.prank(guardian);
            if (_pauseTimestamp == 0) {
                _systemConfig.pause();
                _pauseTimestamp = block.timestamp;
            } else {
                _systemConfig.unpause();
                _pauseTimestamp = 0;
            }
            return;
        }

        if (op == 1 && games.length >= 4 && _blacklistedCount < MAX_BLACKLISTED) {
            for (uint256 i; i < games.length; i++) {
                AggregateVerifier game = _pick(_seed, i);
                GameModel storage model = _models[game];
                if (model.blacklisted) continue;
                _vm.prank(guardian);
                _registry.blacklistDisputeGame(IDisputeGame(address(game)));
                model.blacklisted = true;
                _blacklistedCount++;
                return;
            }
        }

        if (op == 2 && games.length >= 6 && !_retiredOnce) {
            _vm.prank(guardian);
            _registry.updateRetirementTimestamp();
            retirementTimestamp = uint64(block.timestamp);
            _retiredOnce = true;
            return;
        }

        if (op == 3 && currentlyRespected && _unrespectedToggles < MAX_UNRESPECTED_TOGGLES) {
            _vm.prank(guardian);
            _registry.setRespectedGameType(UNRESPECTED_GAME_TYPE);
            expectedRespectedGameType = UNRESPECTED_GAME_TYPE;
            _unrespectedToggles++;
            return;
        }

        // Fall back to restoring respected game type or unpausing rather than wasting calls on no-ops.
        if (!currentlyRespected) {
            _vm.prank(guardian);
            _registry.setRespectedGameType(_gameType);
            expectedRespectedGameType = _gameType;
            return;
        }
        if (_pauseTimestamp != 0) {
            _vm.prank(guardian);
            _systemConfig.unpause();
            _pauseTimestamp = 0;
        }
    }

    function mutateSchedule(uint256 _seed, uint8 _op) external {
        address owner = _protocolVersions.proxyAdminOwner();
        uint8 op = _op % 3;

        bool canRegister = _schedule.length < FAST_BLOCK_UPGRADE_INDEX + 1 + MAX_EXTRA_UPGRADES;
        bool denimMutable = _isUpgradeMutable(FAST_BLOCK_UPGRADE_INDEX);
        if (canRegister && (op == 0 || (!denimMutable && _schedule.length == FAST_BLOCK_UPGRADE_INDEX + 1))) {
            uint64 initTs;
            if ((_seed & 1) != 0) {
                initTs = _minScheduleTimestamp(_schedule.length) + uint64((_seed >> 1) % 4 hours);
            }
            _vm.prank(owner);
            _protocolVersions.registerUpgrade(initTs, 0);
            _schedule.push(initTs);
            _assertScheduleInvariance();
            return;
        }

        uint256 id;
        if (denimMutable && (_schedule.length == FAST_BLOCK_UPGRADE_INDEX + 1 || (_seed & 1) == 0)) {
            id = FAST_BLOCK_UPGRADE_INDEX;
        } else if (_schedule.length > FAST_BLOCK_UPGRADE_INDEX + 1) {
            uint256 extraCount = _schedule.length - FAST_BLOCK_UPGRADE_INDEX - 1;
            id = FAST_BLOCK_UPGRADE_INDEX + 1 + ((_seed >> 1) % extraCount);
            if (!_isUpgradeMutable(id)) id = _schedule.length - 1;
        } else {
            return;
        }

        uint64 current = _schedule[id];
        if (!_isUpgradeMutable(id)) return;
        uint64 nextTs = _nextScheduledTimestamp(id);

        if (op == 2 && current != 0 && nextTs == 0 && (id != FAST_BLOCK_UPGRADE_INDEX || (_seed & 7) == 0)) {
            _vm.prank(owner);
            _protocolVersions.setTimestamp(id, 0);
            _schedule[id] = 0;
            _assertScheduleInvariance();
            return;
        }

        if (current == 0 && nextTs != 0) return;

        uint64 minTs = _minScheduleTimestamp(id);
        uint64 newTs;
        if (nextTs != 0) {
            if (minTs > nextTs) return;
            uint64 span = nextTs - minTs;
            newTs = minTs + (span == 0 ? 0 : uint64(_seed % (uint256(span) + 1)));
            if (newTs == current) {
                if (newTs < nextTs) newTs++;
                else if (newTs > minTs) newTs--;
                else return;
            }
        } else {
            uint64 horizon = id == FAST_BLOCK_UPGRADE_INDEX ? 2 hours : 6 hours;
            newTs = minTs + uint64(_seed % horizon);
            if (newTs == current) newTs++;
        }

        _vm.prank(owner);
        _protocolVersions.setTimestamp(id, newTs);
        _schedule[id] = newTs;
        _assertScheduleInvariance();
    }

    function advanceTime(uint256 _seed, uint8 _mode, bool _pastBoundary) external {
        uint256 target = _nextWarpTimestamp(_seed, _mode % 6, _pastBoundary);
        if (target > block.timestamp) {
            _vm.warp(target);
            _vm.roll(block.number + 1 + (_seed % 8));
        }
    }

    function resolve(uint256 _seed) external {
        bool probedParentNotResolved;
        bool probedGameNotOver;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;

            GameStatus parent = _parentStatus(model);
            if (parent == GameStatus.IN_PROGRESS) {
                if (!probedParentNotResolved) {
                    _vm.expectRevert(AggregateVerifier.ParentGameNotResolved.selector);
                    game.resolve();
                    probedParentNotResolved = true;
                }
                continue;
            }

            bool refutesTee = model.teeProver != address(0) && teeNullified;
            bool refutesZk = model.zkProver != address(0) && zkNullified;
            if (parent == GameStatus.DEFENDER_WINS && !refutesTee && !refutesZk) {
                bool deadlineReached = block.timestamp >= model.deadline;
                require(game.gameOver() == deadlineReached, "resolve: gameOver disagrees with deadline");
                if (!deadlineReached) {
                    if (!probedGameNotOver) {
                        _vm.expectRevert(AggregateVerifier.GameNotOver.selector);
                        game.resolve();
                        probedGameNotOver = true;
                    }
                    continue;
                }
            }

            // A parent loss (including blacklist/retirement) bypasses both proof cleanup and challenge rewards.
            if (parent == GameStatus.DEFENDER_WINS && (refutesTee || refutesZk)) {
                GameStatus midStatus = game.resolve();
                require(midStatus == GameStatus.IN_PROGRESS, "resolve: refutation must keep game IN_PROGRESS");
                if (refutesTee) {
                    model.teeProver = address(0);
                } else {
                    model.zkProver = address(0);
                    model.challengedIndexPlusOne = 0;
                }
                _resetDeadline(model);
                return;
            }

            bool challenged = parent == GameStatus.DEFENDER_WINS && model.challengedIndexPlusOne != 0;
            GameStatus expected = challenged || parent == GameStatus.CHALLENGER_WINS
                ? GameStatus.CHALLENGER_WINS
                : GameStatus.DEFENDER_WINS;
            if (challenged) model.recipient = model.zkProver;

            _vm.expectRevert(expectedPaused() ? GamePaused.selector : GameNotResolved.selector);
            game.closeGame();

            GameStatus actual = game.resolve();
            require(actual == expected, "resolve: unexpected terminal status");
            model.status = expected;
            model.resolvedAt = block.timestamp;

            _vm.expectRevert(ClaimAlreadyResolved.selector);
            game.resolve();

            _vm.expectRevert(GameNotInProgress.selector);
            game.verifyProposalProof(_proof(false));

            _vm.expectRevert(expectedPaused() ? GamePaused.selector : GameNotFinalized.selector);
            game.closeGame();
            return;
        }
    }

    function claimCredit(uint256 _seed) external {
        bool probedNotOver;
        bool probedNotResolved;
        bool probedPaused;
        bool probedDelayNotMet;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.claimed) continue;

            if (model.deadline == type(uint64).max) {
                if (block.timestamp < model.createdAt + PROOFLESS_CLAIM_DELAY) {
                    if (!probedNotOver) {
                        _vm.expectRevert(AggregateVerifier.GameNotOver.selector);
                        game.claimCredit();
                        require(!game.bondUnlocked(), "claimCredit: early proofless claim unlocked bond");
                        probedNotOver = true;
                    }
                    continue;
                }
            } else if (model.status == GameStatus.IN_PROGRESS) {
                if (!probedNotResolved) {
                    _vm.expectRevert(GameNotResolved.selector);
                    game.claimCredit();
                    require(
                        game.bondUnlocked() == (model.unlockedAt != 0),
                        "claimCredit: unresolved claim mutated bondUnlocked"
                    );
                    probedNotResolved = true;
                }
                continue;
            }

            if (model.unlockedAt != 0) {
                if (expectedPaused()) {
                    if (!probedPaused) {
                        _vm.expectRevert(bytes("DelayedWETH: contract is paused"));
                        game.claimCredit();
                        probedPaused = true;
                    }
                    continue;
                }
                if (block.timestamp < model.unlockedAt + _wethDelay) {
                    if (!probedDelayNotMet) {
                        _vm.expectRevert(bytes("DelayedWETH: withdrawal delay not met"));
                        game.claimCredit();
                        probedDelayNotMet = true;
                    }
                    continue;
                }
                (, uint256 unlockedAt) = _weth.withdrawals(address(game), model.recipient);
                require(unlockedAt == model.unlockedAt, "claimCredit: unlock timestamp drifted");

                BondRecipientMock recipient = _recipientMock(model.recipient);
                if ((_seed & 3) == 0) {
                    recipient.setRejectEth(true);
                    _vm.expectRevert(BondTransferFailed.selector);
                    game.claimCredit();
                    recipient.setRejectEth(false);
                    require(!game.bondClaimed(), "claimCredit: failed transfer marked claimed");
                    require(_weth.balanceOf(address(game)) == model.bondAmount, "claimCredit: failed transfer drained");
                }

                recipient.armReentry(game);
                _claim(game);
                recipient.disarmReentry();
                require(game.bondClaimed(), "claimCredit: matured claim did not mark claimed");
                model.claimed = true;
                totalClaimedBonds += model.bondAmount;

                _vm.expectRevert(NoCreditToClaim.selector);
                game.claimCredit();
                return;
            }

            _claim(game);
            require(game.bondUnlocked(), "claimCredit: first claim did not unlock bond");
            require(!game.bondClaimed(), "claimCredit: first claim paid bond immediately");
            (uint256 amount, uint256 unlockedAt_) = _weth.withdrawals(address(game), model.recipient);
            require(amount == model.bondAmount, "claimCredit: unexpected withdrawal amount");
            require(unlockedAt_ == block.timestamp, "claimCredit: unexpected unlock timestamp");
            model.unlockedAt = unlockedAt_;
            return;
        }
    }

    function closeGame(uint256 _seed) external {
        bool probedNotFinalized;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.closed || model.resolvedAt == 0) continue;

            if (expectedPaused()) {
                _vm.expectRevert(GamePaused.selector);
                game.closeGame();
                return;
            }
            if (block.timestamp <= model.resolvedAt + _finalityDelay) {
                if (!probedNotFinalized) {
                    _vm.expectRevert(GameNotFinalized.selector);
                    game.closeGame();
                    probedNotFinalized = true;
                }
                continue;
            }

            IDisputeGame candidate = IDisputeGame(address(game));
            require(_registry.isGameFinalized(candidate), "closeGame: modeled finalized game not finalized");

            if (
                model.respected && _isUninvalidated(model) && model.status == GameStatus.DEFENDER_WINS
                    && model.l2BlockNumber > expectedAnchorBlock
            ) {
                expectedAnchor = candidate;
                expectedAnchorRoot = model.rootClaim;
                expectedAnchorBlock = model.l2BlockNumber;
            }

            game.closeGame();
            model.closed = true;
            return;
        }
    }

    function gameCount() external view returns (uint256) {
        return games.length;
    }

    function modelFor(AggregateVerifier _game) external view returns (GameModel memory) {
        return _models[_game];
    }

    function payoutsFor(AggregateVerifier _game) external view returns (PayoutModel memory) {
        return _payouts[_game];
    }

    function expectedPaused() public view returns (bool) {
        return _pauseTimestamp != 0 && block.timestamp < _pauseTimestamp + _pauseExpiry;
    }

    function _expectCreateRevert(GameModel memory _draft, bool _zk, bytes memory _revertData) private {
        Claim rootClaim = Claim.wrap(_draft.rootClaim);
        bytes memory extraData = _extraData(
            rootClaim, _draft.startingBlock, _draft.l2BlockNumber, _draft.intermediateBlockInterval, _draft.parent
        );
        uint256 bond = currentInitBond;
        if (CREATOR.balance < bond) _vm.deal(CREATOR, bond);
        _vm.expectRevert(_revertData);
        _vm.prank(CREATOR);
        _factory.createWithInitData{ value: bond }(_gameType, rootClaim, extraData, _initProof(_zk, block.number - 2));
    }

    function _assertScheduleInvariance() private view {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = games[i];
            GameModel storage model = _models[game];
            require(game.scheduleId() == model.scheduleId, "schedule: pinned scheduleId drifted");
            require(
                _protocolVersions.activatedScheduleId(model.claimTimestamp) == model.scheduleId,
                "schedule: activatedScheduleId disagrees with pinned scheduleId"
            );
            (uint256 blockInterval, uint256 interInterval) = game.intervalsForStartingBlock(model.startingBlock);
            require(blockInterval == model.blockInterval, "schedule: block interval drifted");
            require(interInterval == model.intermediateBlockInterval, "schedule: intermediate interval drifted");
        }
    }

    function _deployAndRecordGame(GameModel memory _draft, bool _zk, uint256 _seed) private {
        Claim rootClaim = Claim.wrap(_draft.rootClaim);
        bytes memory interRoots =
            _encodedIntermediateRoots(_draft.startingBlock, _draft.intermediateBlockInterval, rootClaim);
        bytes memory extraData = abi.encodePacked(_draft.l2BlockNumber, _draft.parent, interRoots);

        uint256 l1OriginNumber = block.number - 2 - (_seed % 8);
        bytes32 initL1Origin = blockhash(l1OriginNumber);
        require(initL1Origin != bytes32(0) && initL1Origin != _draft.l1Head, "createGame: indistinct L1 origin");

        _armVerifier(_zk, _proposalJournal(_zk, CREATOR, _draft, initL1Origin, interRoots), CREATOR);
        _vm.deal(CREATOR, CREATOR.balance + _draft.bondAmount);
        _vm.prank(CREATOR);
        AggregateVerifier game = AggregateVerifier(
            address(
                _factory.createWithInitData{ value: _draft.bondAmount }(
                    _gameType, rootClaim, extraData, _initProof(_zk, l1OriginNumber)
                )
            )
        );
        _clearVerifier(_zk);

        uint256 createdAt = _vm.getBlockTimestamp();
        games.push(game);
        totalFundedBonds += _draft.bondAmount;

        GameModel storage model = _models[game];
        model.parent = _draft.parent;
        model.startingBlock = _draft.startingBlock;
        model.startingRoot = _draft.startingRoot;
        model.l2BlockNumber = _draft.l2BlockNumber;
        model.rootClaim = _draft.rootClaim;
        model.blockInterval = _draft.blockInterval;
        model.intermediateBlockInterval = _draft.intermediateBlockInterval;
        model.claimTimestamp = _draft.claimTimestamp;
        model.scheduleId = _draft.scheduleId;
        model.l1Head = _draft.l1Head;
        model.bondAmount = _draft.bondAmount;
        model.respected = GameType.unwrap(expectedRespectedGameType) == GameType.unwrap(_gameType);
        model.createdAt = createdAt;
        model.deadline = createdAt + _slowFinalizationDelay;
        model.recipient = CREATOR;
        if (_zk) model.zkProver = CREATOR;
        else model.teeProver = CREATOR;

        require(game.startingRootHash().raw() == _draft.startingRoot, "createGame: starting root mismatch");
        require(game.startingBlockNumber() == _draft.startingBlock, "createGame: starting block mismatch");
        require(game.scheduleId() == _draft.scheduleId, "createGame: scheduleId mismatch");
        require(
            _protocolVersions.activatedScheduleId(_draft.claimTimestamp) == _draft.scheduleId,
            "createGame: activatedScheduleId mismatch"
        );
        (uint256 blockInterval, uint256 interInterval) = game.intervalsForStartingBlock(_draft.startingBlock);
        require(blockInterval == _draft.blockInterval, "createGame: block interval mismatch");
        require(interInterval == _draft.intermediateBlockInterval, "createGame: intermediate interval mismatch");
    }

    function _syncBond(uint256 _seed) private returns (uint256) {
        uint256 bond = currentInitBond;
        if (games.length >= 2) {
            uint256 nextBond = _bondForSeed(_seed);
            if (nextBond != bond) {
                _vm.prank(_factory.owner());
                _factory.setInitBond(_gameType, nextBond);
                currentInitBond = nextBond;
                bond = nextBond;
            }
        }
        return bond;
    }

    function _expectCreateInvalidParent(AggregateVerifier _parent, uint256 _parentBlock, bool _zk) private {
        (uint256 blockInterval, uint256 interInterval) = _intervalsFor(_parentBlock);
        uint256 l2BlockNumber = _parentBlock + blockInterval;
        Claim rootClaim = Claim.wrap(keccak256(abi.encode("invalid-parent", games.length, _parent)));
        bytes memory extraData = _extraData(rootClaim, _parentBlock, l2BlockNumber, interInterval, address(_parent));
        bytes memory proof = _initProof(_zk, block.number - 2);

        uint256 bond = currentInitBond;
        if (CREATOR.balance < bond) _vm.deal(CREATOR, bond);
        _vm.expectRevert(AggregateVerifier.InvalidParentGame.selector);
        _vm.prank(CREATOR);
        _factory.createWithInitData{ value: bond }(_gameType, rootClaim, extraData, proof);
    }

    function _armVerifier(bool _zk, bytes32 _journal, address _proposer) private {
        CheckingVerifier verifier = _zk ? _zkVerifier : _teeVerifier;
        verifier.expectNext(_journal, _proposer);
        _vm.expectCall(address(verifier), abi.encodeWithSelector(IVerifier.verify.selector));
    }

    function _clearVerifier(bool _zk) private {
        (_zk ? _zkVerifier : _teeVerifier).clearExpectation();
    }

    function _claim(AggregateVerifier _game) private {
        uint256 creatorBefore = CREATOR.balance;
        uint256 zkBefore = ZK_PROVER.balance;
        uint256 teeBefore = TEE_PROVER.balance;
        _game.claimCredit();
        if (CREATOR.balance != creatorBefore || ZK_PROVER.balance != zkBefore || TEE_PROVER.balance != teeBefore) {
            PayoutModel storage payout = _payouts[_game];
            payout.payouts++;
            payout.creatorPaid += CREATOR.balance - creatorBefore;
            payout.zkPaid += ZK_PROVER.balance - zkBefore;
            payout.teePaid += TEE_PROVER.balance - teeBefore;
        }
    }

    function _resetDeadline(GameModel storage _model) private {
        uint256 delay = _delay(_model);
        _model.deadline = delay == type(uint64).max ? delay : block.timestamp + delay;
    }

    function _nextWarpTimestamp(uint256 _seed, uint8 _mode, bool _pastBoundary) private view returns (uint256) {
        if (_mode == 0) {
            for (uint256 i; i < games.length; i++) {
                GameModel storage model = _models[_pick(_seed, i)];
                if (model.status != GameStatus.IN_PROGRESS || model.deadline == type(uint64).max) continue;
                uint256 target = _pastBoundary ? model.deadline : model.deadline - 1;
                if (target > block.timestamp) return target;
            }
        } else if (_mode == 1) {
            for (uint256 i; i < games.length; i++) {
                GameModel storage model = _models[_pick(_seed, i)];
                if (model.claimed || model.unlockedAt != 0 || model.deadline != type(uint64).max) continue;
                uint256 boundary = model.createdAt + PROOFLESS_CLAIM_DELAY;
                uint256 target = _pastBoundary ? boundary : boundary - 1;
                if (target > block.timestamp) return target;
            }
        } else if (_mode == 2) {
            for (uint256 i; i < games.length; i++) {
                GameModel storage model = _models[_pick(_seed, i)];
                if (model.claimed || model.unlockedAt == 0) continue;
                uint256 boundary = model.unlockedAt + _wethDelay;
                uint256 target = _pastBoundary ? boundary : boundary - 1;
                if (target > block.timestamp) return target;
            }
        } else if (_mode == 3) {
            for (uint256 i; i < games.length; i++) {
                GameModel storage model = _models[_pick(_seed, i)];
                if (model.closed || model.resolvedAt == 0) continue;
                uint256 boundary = model.resolvedAt + _finalityDelay;
                uint256 target = _pastBoundary ? boundary + 1 : boundary;
                if (target > block.timestamp) return target;
            }
        } else if (_mode == 4 && _pauseTimestamp != 0) {
            uint256 boundary = _pauseTimestamp + _pauseExpiry;
            uint256 target = _pastBoundary ? boundary : boundary - 1;
            if (target > block.timestamp) return target;
        }

        if (_mode != 5) {
            uint256 nextReady = _nextReadyTimestamp(_seed);
            if (nextReady > block.timestamp) return nextReady;
        }

        uint256 step = (_seed & 1) == 0 ? 1 + (_seed >> 1) % 2 days : 3 days + (_seed >> 1) % 6 days;
        return block.timestamp + step;
    }

    function _nextReadyTimestamp(uint256 _seed) private view returns (uint256) {
        for (uint256 i; i < games.length; i++) {
            GameModel storage model = _models[_pick(_seed, i)];
            if (model.status == GameStatus.IN_PROGRESS && model.deadline != type(uint64).max) {
                if (model.deadline > block.timestamp) return model.deadline;
            }
            if (!model.claimed && model.unlockedAt != 0) {
                uint256 withdrawAt = model.unlockedAt + _wethDelay;
                if (withdrawAt > block.timestamp) return withdrawAt;
            }
            if (!model.closed && model.resolvedAt != 0) {
                uint256 finalizeAt = model.resolvedAt + _finalityDelay + 1;
                if (finalizeAt > block.timestamp) return finalizeAt;
            }
            if (!model.claimed && model.unlockedAt == 0 && model.deadline == type(uint64).max) {
                uint256 unlockAt = model.createdAt + PROOFLESS_CLAIM_DELAY;
                if (unlockAt > block.timestamp) return unlockAt;
            }
        }
        return 0;
    }

    function _delay(GameModel storage _model) private view returns (uint256) {
        if (_model.teeProver != address(0) && _model.zkProver != address(0)) return _fastFinalizationDelay;
        if (_model.teeProver != address(0) || _model.zkProver != address(0)) return _slowFinalizationDelay;
        return type(uint64).max;
    }

    function _isRetired(GameModel storage _model) private view returns (bool) {
        return _model.createdAt <= retirementTimestamp;
    }

    function _isUninvalidated(GameModel storage _model) private view returns (bool) {
        return !_model.blacklisted && !_isRetired(_model);
    }

    function _isValidGame(GameModel storage _model) private view returns (bool) {
        return _model.respected && _isUninvalidated(_model) && _model.status != GameStatus.CHALLENGER_WINS;
    }

    function _recipientMock(address _recipient) private view returns (BondRecipientMock) {
        return _recipient == CREATOR ? _creatorMock : _zkProverMock;
    }

    function _parentStatus(GameModel storage _model) private view returns (GameStatus) {
        if (_model.parent == address(_registry)) return GameStatus.DEFENDER_WINS;
        GameModel storage parentModel = _models[AggregateVerifier(_model.parent)];
        if (parentModel.blacklisted || _isRetired(parentModel)) return GameStatus.CHALLENGER_WINS;
        return parentModel.status;
    }

    function _pick(uint256 _seed, uint256 _offset) private view returns (AggregateVerifier) {
        return games[(_seed % games.length + _offset) % games.length];
    }

    function _deepestValidGame() private view returns (AggregateVerifier) {
        AggregateVerifier best;
        uint256 bestBlock;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier candidate = games[i];
            GameModel storage model = _models[candidate];
            if (_isValidGame(model) && model.l2BlockNumber > bestBlock) {
                best = candidate;
                bestBlock = model.l2BlockNumber;
            }
        }
        return best;
    }

    function _firstFastBlock() private view returns (uint256) {
        if (_schedule.length <= FAST_BLOCK_UPGRADE_INDEX) return type(uint256).max;
        uint64 fastTs = _schedule[FAST_BLOCK_UPGRADE_INDEX];
        if (fastTs == 0) return type(uint256).max;
        if (fastTs <= _l2GenesisTimestamp) return _l2GenesisBlockNumber;
        uint256 delta = uint256(fastTs - _l2GenesisTimestamp);
        return _l2GenesisBlockNumber + (delta + _l2BlockTime - 1) / _l2BlockTime;
    }

    function _intervalsFor(uint256 _startingBlock) private view returns (uint256, uint256) {
        if (_startingBlock < _firstFastBlock()) {
            return (_slowBlockInterval, _slowIntermediateBlockInterval);
        }
        return (_fastBlockInterval, _fastIntermediateBlockInterval);
    }

    function _l2Timestamp(uint256 _claimBlock) private view returns (uint64) {
        uint256 firstFast = _firstFastBlock();
        if (_claimBlock < firstFast) {
            return _l2GenesisTimestamp + uint64((_claimBlock - _l2GenesisBlockNumber) * _l2BlockTime);
        }
        uint64 firstFastTs = _l2GenesisTimestamp + uint64((firstFast - _l2GenesisBlockNumber) * _l2BlockTime);
        return firstFastTs + uint64((_claimBlock - firstFast) / FAST_BLOCKS_PER_SECOND);
    }

    function _expectedActivatedScheduleId(uint64 _cutoff) private view returns (bytes32) {
        bytes32 link;
        bytes32 active;
        for (uint256 i; i < _schedule.length; i++) {
            uint64 ts = _schedule[i];
            link = keccak256(abi.encode(link, i, ts));
            if (ts != 0 && ts <= _cutoff) active = link;
        }
        return active;
    }

    function _prevScheduledTimestamp(uint256 _id) private view returns (uint64) {
        for (uint256 i = _id; i > 0; i--) {
            uint64 ts = _schedule[i - 1];
            if (ts != 0) return ts;
        }
        return 0;
    }

    function _isUpgradeMutable(uint256 _id) private view returns (bool) {
        uint64 current = _schedule[_id];
        return current == 0 || uint256(current) > block.timestamp + _freezeWindow;
    }

    function _minScheduleTimestamp(uint256 _id) private view returns (uint64) {
        uint64 minTs = uint64(block.timestamp) + _minNotice;
        uint64 prevTs = _prevScheduledTimestamp(_id);
        return prevTs > minTs ? prevTs : minTs;
    }

    function _nextScheduledTimestamp(uint256 _id) private view returns (uint64) {
        for (uint256 i = _id + 1; i < _schedule.length; i++) {
            uint64 ts = _schedule[i];
            if (ts != 0) return ts;
        }
        return 0;
    }

    function _intermediateRootAt(GameModel storage _model, uint256 _index) private view returns (bytes32) {
        if (_index == _intermediateRootsCount - 1) return _model.rootClaim;
        return keccak256(abi.encode(_model.startingBlock + _model.intermediateBlockInterval * (_index + 1)));
    }

    function _encodedIntermediateRoots(
        uint256 _startingBlock,
        uint256 _interInterval,
        Claim _rootClaim
    )
        private
        view
        returns (bytes memory)
    {
        bytes32[] memory roots = new bytes32[](_intermediateRootsCount);
        for (uint256 i = 1; i < _intermediateRootsCount; i++) {
            roots[i - 1] = keccak256(abi.encode(_startingBlock + _interInterval * i));
        }
        roots[_intermediateRootsCount - 1] = _rootClaim.raw();
        return abi.encodePacked(roots);
    }

    function _proposalJournal(
        bool _zk,
        address _proposer,
        GameModel memory _model,
        bytes32 _l1OriginHash,
        bytes memory _intermediateRoots
    )
        private
        view
        returns (bytes32)
    {
        bytes memory prefix = abi.encodePacked(
            _proposer,
            _l1OriginHash,
            _model.startingRoot,
            uint64(_model.startingBlock),
            _model.rootClaim,
            uint64(_model.l2BlockNumber)
        );
        return keccak256(
            abi.encodePacked(
                prefix, _intermediateRoots, _configHash, _zk ? _zkRangeHash : _teeImageHash, _model.scheduleId
            )
        );
    }

    function _singleIntervalJournal(
        bool _zk,
        GameModel storage _model,
        address _proposer,
        uint256 _index,
        bytes32 _targetRoot
    )
        private
        view
        returns (bytes32)
    {
        bytes32 startingRoot = _index == 0 ? _model.startingRoot : _intermediateRootAt(_model, _index - 1);
        uint256 startingBlock = _model.startingBlock + _index * _model.intermediateBlockInterval;
        uint256 endingBlock = startingBlock + _model.intermediateBlockInterval;
        bytes memory prefix = abi.encodePacked(
            _proposer, _model.l1Head, startingRoot, uint64(startingBlock), _targetRoot, uint64(endingBlock)
        );
        return keccak256(
            abi.encodePacked(prefix, _targetRoot, _configHash, _zk ? _zkRangeHash : _teeImageHash, _model.scheduleId)
        );
    }

    function _initProof(bool _zk, uint256 _l1OriginNumber) private view returns (bytes memory) {
        return abi.encodePacked(uint8(_proofType(_zk)), blockhash(_l1OriginNumber), _l1OriginNumber, bytes1(0x01));
    }

    function _extraData(
        Claim _rootClaim,
        uint256 _startingBlock,
        uint256 _l2BlockNumber,
        uint256 _interInterval,
        address _parent
    )
        private
        view
        returns (bytes memory)
    {
        return abi.encodePacked(
            _l2BlockNumber, _parent, _encodedIntermediateRoots(_startingBlock, _interInterval, _rootClaim)
        );
    }

    function _proof(bool _zk) private pure returns (bytes memory) {
        return abi.encodePacked(uint8(_proofType(_zk)), bytes1(0x01));
    }

    function _proofType(bool _zk) private pure returns (AggregateVerifier.ProofType) {
        return _zk ? AggregateVerifier.ProofType.ZK : AggregateVerifier.ProofType.TEE;
    }

    function _bondForSeed(uint256 _seed) private pure returns (uint256) {
        uint256 bucket = (_seed >> 8) % 3;
        if (bucket == 0) return 0.5 ether;
        if (bucket == 1) return 1 ether;
        return 2 ether;
    }
}

/// @title AggregateVerifier_Invariant_Test
/// @notice Stateful invariant suite for `AggregateVerifier` against deploy-script proxies.
contract AggregateVerifier_Invariant_Test is CommonTest {
    uint256 private constant INIT_BOND = 1 ether;
    uint256 private constant FAST_BLOCK_UPGRADE_INDEX = 13;
    bytes32 private constant TEE_IMAGE_HASH = bytes32(uint256(1));
    bytes32 private constant ZK_RANGE_HASH = bytes32(uint256(2));
    bytes32 private constant ZK_AGGREGATE_HASH = bytes32(uint256(3));
    bytes32 private constant CONFIG_HASH = bytes32(uint256(4));

    AggregateVerifier_Invariant_Harness private _handler;
    CheckingVerifier private _teeVerifier;
    CheckingVerifier private _zkVerifier;
    BondRecipientMock private _creatorMock;
    BondRecipientMock private _zkProverMock;

    function setUp() public override {
        skipIfForkTest("AggregateVerifier invariant requires a local deployment");
        super.setUp();

        GameType gameType = anchorStateRegistry.respectedGameType();
        assertEq(GameType.unwrap(gameType), GameType.unwrap(GameTypes.AGGREGATE_VERIFIER), "unexpected game type");
        assertGt(anchorStateRegistry.disputeGameFinalityDelaySeconds(), 0, "finality delay is zero");
        assertGt(delayedWeth.delay(), 0, "delayed WETH delay is zero");

        uint64 blockTime = deploy.cfg().l2BlockTime() == 0 ? 2 : uint64(deploy.cfg().l2BlockTime());
        AggregateVerifier.IntervalConfig memory intervals = _scaledIntervals(blockTime);

        // Schedule historical pre-Denim upgrades (0..12) and Denim (index 13) 3/4 into the 3rd slow game so Denim is
        // still outside FREEZE_WINDOW after seeding the first two games, allowing pre-freeze Denim mutations alongside
        // slow -> straddling -> fast cadence cutover and live post-Denim upgrade activations.
        if (block.number < 16) vm.roll(16);
        vm.warp(anchorStateRegistry.retirementTimestamp() + 1);
        uint64 genesisTimestamp = uint64(block.timestamp) + protocolVersions.MIN_NOTICE();

        assertEq(protocolVersions.getSchedule().length, 0, "expected empty initial schedule");
        vm.startPrank(protocolVersions.proxyAdminOwner());
        for (uint256 i; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            protocolVersions.registerUpgrade(genesisTimestamp, 0);
        }
        protocolVersions.registerUpgrade(
            _initialDenimTimestamp(genesisTimestamp, intervals.slowBlockInterval, blockTime), 0
        );
        vm.stopPrank();
        assertEq(protocolVersions.getSchedule().length, FAST_BLOCK_UPGRADE_INDEX + 1, "Denim upgrade index mismatch");

        // Start strictly past retirementTimestamp and pre-Denim upgrades so initial seeded games are live and slow.
        vm.warp(genesisTimestamp + 1);

        _teeVerifier = new CheckingVerifier(anchorStateRegistry, TEE_IMAGE_HASH, true);
        _zkVerifier = new CheckingVerifier(anchorStateRegistry, ZK_AGGREGATE_HASH, false);
        AggregateVerifier impl = new AggregateVerifier(
            gameType,
            anchorStateRegistry,
            delayedWeth,
            IVerifier(address(_teeVerifier)),
            IVerifier(address(_zkVerifier)),
            TEE_IMAGE_HASH,
            AggregateVerifier.ZkHashes(ZK_RANGE_HASH, ZK_AGGREGATE_HASH),
            CONFIG_HASH,
            deploy.cfg().l2ChainId(),
            intervals,
            AggregateVerifier.ScheduleConfig({
                protocolVersions: protocolVersions,
                genesisBlockNumber: deploy.cfg().l2GenesisBlockNumber(),
                genesisTimestamp: genesisTimestamp,
                blockTime: blockTime
            })
        );

        vm.startPrank(disputeGameFactory.owner());
        disputeGameFactory.setImplementation(gameType, IDisputeGame(address(impl)));
        disputeGameFactory.setInitBond(gameType, INIT_BOND);
        vm.stopPrank();

        _creatorMock = new BondRecipientMock();
        _zkProverMock = new BondRecipientMock();
        _handler = new AggregateVerifier_Invariant_Harness(
            AggregateVerifier_Invariant_Harness.HarnessConfig({
                cheatcodes: vm,
                registry: anchorStateRegistry,
                factory: disputeGameFactory,
                weth: delayedWeth,
                systemConfig: systemConfig,
                protocolVersions: protocolVersions,
                gameType: gameType,
                teeVerifier: _teeVerifier,
                zkVerifier: _zkVerifier,
                impl: impl,
                initBond: INIT_BOND,
                creator: _creatorMock,
                teeProver: makeAddr("tee-prover"),
                zkProver: _zkProverMock
            })
        );

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = _handler.createGame.selector;
        selectors[1] = _handler.prove.selector;
        selectors[2] = _handler.challenge.selector;
        selectors[3] = _handler.nullify.selector;
        selectors[4] = _handler.guardianAction.selector;
        selectors[5] = _handler.mutateSchedule.selector;
        selectors[6] = _handler.advanceTime.selector;
        selectors[7] = _handler.resolve.selector;
        selectors[8] = _handler.claimCredit.selector;
        selectors[9] = _handler.closeGame.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    // Depth 64 with boundary-targeted warps completes challenge/nullify, delay, and cadence lifecycles.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.depth = 64
    /// forge-config: ciheavy.invariant.fail-on-revert = true
    /// forge-config: lite.invariant.fail-on-revert = true
    /// @custom:invariant Proof slots, challenge index, deadlines, schedule pinning, cadence intervals, statuses, bond
    ///                   payouts, DelayedWETH solvency, and AnchorStateRegistry anchor progression all agree with the
    ///                   independent state model.
    function invariant_aggregateVerifier() external view {
        assertEq(_teeVerifier.nullified(), _handler.teeNullified(), "TEE verifier nullification mismatch");
        assertEq(_zkVerifier.nullified(), _handler.zkNullified(), "ZK verifier nullification mismatch");
        assertFalse(_creatorMock.reentrancySucceeded(), "creator reentrant claimCredit succeeded");
        assertFalse(_creatorMock.unexpectedReentrancyRevert(), "creator reentrancy reverted with wrong selector");
        assertFalse(_zkProverMock.reentrancySucceeded(), "challenger reentrant claimCredit succeeded");
        assertFalse(_zkProverMock.unexpectedReentrancyRevert(), "challenger reentrancy reverted with wrong selector");

        address creator = _handler.CREATOR();
        uint256 count = _handler.gameCount();
        for (uint256 i; i < count; i++) {
            AggregateVerifier game = _handler.games(i);
            AggregateVerifier_Invariant_Harness.GameModel memory model = _handler.modelFor(game);
            AggregateVerifier_Invariant_Harness.PayoutModel memory payout = _handler.payoutsFor(game);
            _assertGameProofsAndDeadlines(game, model);
            _assertGameResolutionAndAncestry(game, model, creator);
            _assertGameBonds(game, model, payout, creator);
        }

        assertEq(
            address(delayedWeth).balance,
            _handler.INITIAL_DELAYED_WETH_BALANCE() + _handler.totalFundedBonds() - _handler.totalClaimedBonds(),
            "DelayedWETH ETH balance disagrees with active bonds"
        );
        _assertAnchorAndRegistry();
    }

    function _assertGameProofsAndDeadlines(
        AggregateVerifier _game,
        AggregateVerifier_Invariant_Harness.GameModel memory _model
    )
        private
        view
    {
        assertEq(_game.teeProver(), _model.teeProver, "incorrect TEE prover");
        assertEq(_game.zkProver(), _model.zkProver, "incorrect ZK prover");
        assertEq(
            _game.counteredByIntermediateRootIndexPlusOne(), _model.challengedIndexPlusOne, "incorrect challenge index"
        );
        uint256 count = (_model.teeProver == address(0) ? 0 : 1) + (_model.zkProver == address(0) ? 0 : 1);
        assertEq(_game.proofCount(), count, "proof count must match occupied prover slots");
        assertEq(_game.expectedResolution().raw(), _model.deadline, "incorrect resolution deadline");
        assertEq(_game.gameOver(), block.timestamp >= _model.deadline, "gameOver disagrees with deadline");
    }

    function _assertGameResolutionAndAncestry(
        AggregateVerifier _game,
        AggregateVerifier_Invariant_Harness.GameModel memory _model,
        address _creator
    )
        private
        view
    {
        GameStatus status = _game.status();
        assertEq(uint8(status), uint8(_model.status), "status disagrees with model");
        assertEq(_game.resolvedAt().raw(), _model.resolvedAt, "resolution timestamp disagrees with model");
        assertEq(_game.createdAt().raw(), _model.createdAt, "creation timestamp disagrees with model");
        assertEq(_game.startingBlockNumber(), _model.startingBlock, "starting block disagrees with model");
        assertEq(_game.startingRootHash().raw(), _model.startingRoot, "starting root disagrees with model");
        assertEq(_game.wasRespectedGameTypeWhenCreated(), _model.respected, "respected flag disagrees with model");
        assertEq(_game.gameCreator(), _creator, "gameCreator disagrees with model");
        assertEq(_game.l1Head().raw(), _model.l1Head, "l1Head disagrees with model");
        assertEq(_game.scheduleId(), _model.scheduleId, "pinned scheduleId drifted");

        if (status == GameStatus.DEFENDER_WINS) {
            assertEq(_game.counteredByIntermediateRootIndexPlusOne(), 0, "defender won an active challenge");
            address parent = _game.parentAddress();
            if (parent != address(anchorStateRegistry)) {
                assertEq(uint8(AggregateVerifier(parent).status()), uint8(GameStatus.DEFENDER_WINS), "invalid parent");
            }
        }
    }

    function _assertGameBonds(
        AggregateVerifier _game,
        AggregateVerifier_Invariant_Harness.GameModel memory _model,
        AggregateVerifier_Invariant_Harness.PayoutModel memory _payout,
        address _creator
    )
        private
        view
    {
        assertEq(_game.bondAmount(), _model.bondAmount, "incorrect bond amount");
        assertEq(_game.bondRecipient(), _model.recipient, "incorrect bond recipient");
        assertFalse(_game.bondClaimed() && !_game.bondUnlocked(), "claim must follow unlock");
        assertEq(_game.bondUnlocked(), _model.unlockedAt != 0, "incorrect bond unlock flag");
        assertEq(_game.bondClaimed(), _model.claimed, "incorrect bond claimed flag");
        assertEq(_payout.payouts, _model.claimed ? 1 : 0, "bond must pay exactly once when claimed");
        assertEq(
            delayedWeth.balanceOf(address(_game)), _model.claimed ? 0 : _model.bondAmount, "incorrect game WETH balance"
        );

        uint256 paid = _model.claimed ? _model.bondAmount : 0;
        bool creatorRecipient = _model.recipient == _creator;
        assertEq(_payout.creatorPaid, creatorRecipient ? paid : 0, "incorrect creator payout");
        assertEq(_payout.zkPaid, creatorRecipient ? 0 : paid, "incorrect challenger payout");
        assertEq(_payout.teePaid, 0, "unexpected TEE payout");
    }

    function _assertAnchorAndRegistry() private view {
        assertEq(anchorStateRegistry.paused(), _handler.expectedPaused(), "pause state disagrees with model");
        assertEq(
            GameType.unwrap(anchorStateRegistry.respectedGameType()),
            GameType.unwrap(_handler.expectedRespectedGameType()),
            "respected game type disagrees with model"
        );
        assertEq(
            anchorStateRegistry.retirementTimestamp(),
            _handler.retirementTimestamp(),
            "retirement timestamp disagrees with model"
        );
        IDisputeGame anchorGame = anchorStateRegistry.anchorGame();
        assertEq(address(anchorGame), address(_handler.expectedAnchor()), "anchor changed outside an eligible close");
        if (address(anchorGame) != address(0)) {
            assertEq(uint8(anchorGame.status()), uint8(GameStatus.DEFENDER_WINS), "anchor game not DEFENDER_WINS");
            assertTrue(anchorGame.wasRespectedGameTypeWhenCreated(), "anchor game was not respected at creation");
        }
        (Hash anchorRoot, uint256 anchorBlock) = anchorStateRegistry.getAnchorRoot();
        assertEq(anchorRoot.raw(), _handler.expectedAnchorRoot(), "anchor root disagrees with model");
        assertEq(anchorBlock, _handler.expectedAnchorBlock(), "anchor L2 block disagrees with model");
    }

    function _scaledIntervals(uint64 _blockTime) private view returns (AggregateVerifier.IntervalConfig memory) {
        // Scale deploy-config intervals so each game spans >= 2 * MIN_NOTICE (preserving intermediate root count and
        // fast/slow ratio), ensuring Denim starts outside FREEZE_WINDOW and post-Denim upgrades activate mid-chain.
        uint256 baseSlow = deploy.cfg().multiproofSlowBlockInterval();
        uint256 minSlowBlocks = (2 * uint256(protocolVersions.MIN_NOTICE()) + _blockTime - 1) / _blockTime;
        uint256 scale = baseSlow < minSlowBlocks ? (minSlowBlocks + baseSlow - 1) / baseSlow : 1;
        return AggregateVerifier.IntervalConfig({
            slowBlockInterval: baseSlow * scale,
            slowIntermediateBlockInterval: deploy.cfg().multiproofSlowIntermediateBlockInterval() * scale,
            fastBlockInterval: deploy.cfg().multiproofFastBlockInterval() * scale,
            fastIntermediateBlockInterval: deploy.cfg().multiproofFastIntermediateBlockInterval() * scale
        });
    }

    function _initialDenimTimestamp(
        uint64 _genesisTimestamp,
        uint256 _slowBlockInterval,
        uint64 _blockTime
    )
        private
        view
        returns (uint64)
    {
        uint256 startOffsetBlocks =
            anchorStateRegistry.getStartingAnchorRoot().l2SequenceNumber - deploy.cfg().l2GenesisBlockNumber();
        uint256 denimBlocks = startOffsetBlocks + 2 * _slowBlockInterval + (_slowBlockInterval * 3) / 4;
        return _genesisTimestamp + uint64(denimBlocks * uint256(_blockTime));
    }
}
