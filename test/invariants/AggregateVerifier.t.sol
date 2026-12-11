// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";

import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { Verifier } from "src/L1/proofs/Verifier.sol";
import {
    ClaimAlreadyResolved,
    GameNotFinalized,
    GameNotInProgress,
    GameNotResolved,
    GamePaused,
    NoCreditToClaim
} from "src/libraries/bridge/Errors.sol";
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
///         shared-verifier nullification, Guardian invalidation/pause/extend/respected-type toggles, exact-boundary
///         warps, resolution, variable-bond claims, and anchor updates).
/// @dev Designed for `fail-on-revert = true`: every transition check reverts immediately via `require`.
///      EIP-2935 L1-origin history lookup, cryptographic SP1/Nitro proof verification, and `claimCredit`
///      reentrancy/transfer-failure rollback are covered by unit tests.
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
        address[2] creators;
        address[2] teeProvers;
        address[2] zkProvers;
    }

    struct GameModel {
        address parent;
        address creator;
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
        uint256 recipientPaid;
        uint256 otherPaid;
    }

    uint256 private constant MAX_GAMES = 12;
    uint256 private constant MAX_BLACKLISTED = 2;
    uint256 private constant MAX_UNRESPECTED_TOGGLES = 2;
    uint256 private constant MAX_EXTRA_UPGRADES = 2;
    uint256 private constant PROOFLESS_CLAIM_DELAY = 14 days;
    uint256 private constant FAST_BLOCK_UPGRADE_INDEX = 13;
    uint256 private constant FAST_BLOCKS_PER_SECOND = 5;
    GameType private constant UNRESPECTED_GAME_TYPE = GameType.wrap(type(uint32).max);

    uint256 private constant FAULT_GAME_NOT_IN_PROGRESS = 1 << 0;
    uint256 private constant FAULT_CLAIM_ALREADY_RESOLVED = 1 << 1;
    uint256 private constant FAULT_GAME_OVER = 1 << 2;
    uint256 private constant FAULT_GAME_NOT_OVER = 1 << 3;
    uint256 private constant FAULT_ALREADY_PROVEN = 1 << 4;
    uint256 private constant FAULT_MISSING_PROOF = 1 << 5;
    uint256 private constant FAULT_INVALID_GAME = 1 << 6;
    uint256 private constant FAULT_INVALID_PARENT = 1 << 7;
    uint256 private constant FAULT_PARENT_NOT_RESOLVED = 1 << 8;
    uint256 private constant FAULT_NOT_ENOUGH_PROOFS = 1 << 9;
    uint256 private constant FAULT_INVALID_PROOF_TYPE = 1 << 10;
    uint256 private constant FAULT_NULLIFIED = 1 << 11;
    uint256 private constant FAULT_NOT_PROPER_GAME = 1 << 12;
    uint256 private constant FAULT_GAME_NOT_RESOLVED = 1 << 13;
    uint256 private constant FAULT_GAME_NOT_FINALIZED = 1 << 14;
    uint256 private constant FAULT_GAME_PAUSED = 1 << 15;
    uint256 private constant FAULT_WETH_PAUSED = 1 << 16;
    uint256 private constant FAULT_WETH_DELAY = 1 << 17;

    bytes32 private constant ERR_WETH_PAUSED =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: contract is paused"));
    bytes32 private constant ERR_WETH_DELAY =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: withdrawal delay not met"));

    uint256 public immutable INITIAL_DELAYED_WETH_BALANCE;

    address private immutable _creator0;
    address private immutable _creator1;
    address private immutable _teeProver0;
    address private immutable _teeProver1;
    address private immutable _zkProver0;
    address private immutable _zkProver1;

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
    bytes32 public expectedScheduleId;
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
        _creator0 = _cfg.creators[0];
        _creator1 = _cfg.creators[1];
        _teeProver0 = _cfg.teeProvers[0];
        _teeProver1 = _cfg.teeProvers[1];
        _zkProver0 = _cfg.zkProvers[0];
        _zkProver1 = _cfg.zkProvers[1];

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
        expectedScheduleId = _expectedScheduleId();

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
        _createGame(0, false, false);
        _createGame(1, true, true);
    }

    function createGame(uint256 _seed, bool _child, bool _zk) external {
        _createGame(_seed, _child, _zk);
    }

    function prove(uint256 _seed, bool _zk) external {
        bool probedInvalid;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            address prover = _zk ? _zkProver(_seed) : _teeProver(_seed);
            bytes memory proofBytes = _proof(_zk);

            uint256 faultMask;
            if (model.status != GameStatus.IN_PROGRESS) faultMask |= FAULT_GAME_NOT_IN_PROGRESS;
            if (block.timestamp >= model.deadline) faultMask |= FAULT_GAME_OVER;
            if ((_zk ? model.zkProver : model.teeProver) != address(0)) faultMask |= FAULT_ALREADY_PROVEN;
            if (_zk ? zkNullified : teeNullified) faultMask |= FAULT_NULLIFIED;
            if (faultMask != 0) {
                if (!probedInvalid) {
                    _vm.prank(prover);
                    try game.verifyProposalProof(proofBytes) {
                        revert("prove: ineligible proof succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "prove: unexpected revert reason");
                    }
                    probedInvalid = true;
                }
                continue;
            }

            bytes memory interRoots = _encodedIntermediateRoots(
                model.startingBlock, model.intermediateBlockInterval, Claim.wrap(model.rootClaim)
            );
            _armVerifier(_zk, _proposalJournal(_zk, prover, model, model.l1Head, interRoots), prover);
            _vm.prank(prover);
            game.verifyProposalProof(proofBytes);
            _clearVerifier(_zk);

            if (_zk) model.zkProver = prover;
            else model.teeProver = prover;

            uint256 candidate = block.timestamp + _delay(model);
            if (candidate < model.deadline) model.deadline = candidate;
            return;
        }
    }

    function challenge(uint256 _seed, uint256 _rootSeed) external {
        bool probedInvalid;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            address challenger = _zkProver(_seed);
            uint256 index = _rootSeed % _intermediateRootsCount;
            bytes32 counterRoot = _intermediateRootAt(model, index) ^ bytes32(uint256(1));

            uint256 faultMask;
            if (model.status != GameStatus.IN_PROGRESS) faultMask |= FAULT_CLAIM_ALREADY_RESOLVED;
            if (!_isValidGame(model)) faultMask |= FAULT_INVALID_GAME;
            if (_parentStatus(model) == GameStatus.CHALLENGER_WINS) faultMask |= FAULT_INVALID_PARENT;
            if (model.teeProver == address(0)) faultMask |= FAULT_MISSING_PROOF;
            if (model.zkProver != address(0)) faultMask |= FAULT_ALREADY_PROVEN;
            if (zkNullified) faultMask |= FAULT_NULLIFIED;
            if (faultMask != 0) {
                if (!probedInvalid) {
                    _vm.prank(challenger);
                    try game.challenge(_proof(true), index, counterRoot) {
                        revert("challenge: ineligible challenge succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "challenge: unexpected revert reason");
                    }
                    probedInvalid = true;
                }
                continue;
            }

            _armVerifier(true, _singleIntervalJournal(true, model, challenger, index, counterRoot), challenger);
            _vm.prank(challenger);
            game.challenge(_proof(true), index, counterRoot);
            _clearVerifier(true);

            model.zkProver = challenger;
            model.challengedIndexPlusOne = index + 1;
            model.deadline = block.timestamp + _slowFinalizationDelay;
            return;
        }
    }

    function nullify(uint256 _seed, uint256 _rootSeed, bool _zk) external {
        // Leave room for normal proof and dispute lifecycles before disabling a shared verifier globally.
        if (games.length < 4 || (_rootSeed & 1) != 0) return;

        bool probedInvalid;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            uint256 counter = model.challengedIndexPlusOne;
            uint256 index = counter == 0 ? (_rootSeed >> 2) % _intermediateRootsCount : counter - 1;
            bytes32 root = _intermediateRootAt(model, index);
            bytes32 claimRoot = counter == 0 ? root ^ bytes32(uint256(1)) : root;

            uint256 faultMask;
            if (model.status != GameStatus.IN_PROGRESS) faultMask |= FAULT_CLAIM_ALREADY_RESOLVED;
            if ((_zk ? model.zkProver : model.teeProver) == address(0)) faultMask |= FAULT_MISSING_PROOF;
            if (counter != 0 && !_zk) faultMask |= FAULT_INVALID_PROOF_TYPE;
            if (_zk ? zkNullified : teeNullified) faultMask |= FAULT_NULLIFIED;
            if (faultMask != 0) {
                if (!model.respected || !_isUninvalidated(model)) faultMask |= FAULT_NOT_PROPER_GAME;
                if (!probedInvalid) {
                    try game.nullify(_proof(_zk), index, claimRoot) {
                        revert("nullify: ineligible nullify succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "nullify: unexpected revert reason");
                    }
                    probedInvalid = true;
                }
                continue;
            }

            if (counter != 0) {
                if (_intermediateRootsCount > 1) {
                    _vm.expectRevert(AggregateVerifier.InvalidIntermediateRootIndex.selector);
                    game.nullify(_proof(true), counter % _intermediateRootsCount, claimRoot);
                }
                bytes32 wrongRoot = claimRoot ^ bytes32(uint256(1));
                _vm.expectRevert(
                    abi.encodeWithSelector(AggregateVerifier.IntermediateRootMismatch.selector, wrongRoot, claimRoot)
                );
                game.nullify(_proof(true), index, wrongRoot);
            }

            bytes32 journal = _singleIntervalJournal(_zk, model, address(this), index, claimRoot);
            if (!model.respected || !_isUninvalidated(model)) {
                (_zk ? _zkVerifier : _teeVerifier).expectNext(journal, address(this));
                _vm.expectRevert(Verifier.NotProperGame.selector);
                game.nullify(_proof(_zk), index, claimRoot);
                _clearVerifier(_zk);
                continue;
            }

            _armVerifier(_zk, journal, address(this));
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
        uint8 op = _kind % 6;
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

        if (op == 1 && _pauseTimestamp != 0) {
            _vm.prank(guardian);
            _systemConfig.extend();
            _pauseTimestamp = block.timestamp;
            return;
        }

        if (op == 2 && games.length >= 4 && _blacklistedCount < MAX_BLACKLISTED) {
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

        if (op == 3 && games.length >= 6 && !_retiredOnce) {
            _vm.prank(guardian);
            _registry.updateRetirementTimestamp();
            retirementTimestamp = uint64(block.timestamp);
            _retiredOnce = true;
            return;
        }

        if (op == 4 && currentlyRespected && _unrespectedToggles < MAX_UNRESPECTED_TOGGLES) {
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
                initTs = _minScheduleTimestamp(_schedule.length) + uint64((_seed >> 1) % 3 days);
            }
            _vm.prank(owner);
            _protocolVersions.registerUpgrade(initTs, 0);
            _schedule.push(initTs);
            _syncAndAssertScheduleInvariance();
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
            _syncAndAssertScheduleInvariance();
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
            uint64 horizon = id == FAST_BLOCK_UPGRADE_INDEX ? 2 days : 3 days;
            newTs = minTs + uint64(_seed % horizon);
            if (newTs == current) newTs++;
        }

        _vm.prank(owner);
        _protocolVersions.setTimestamp(id, newTs);
        _schedule[id] = newTs;
        _syncAndAssertScheduleInvariance();
    }

    function advanceTime(uint256 _seed, uint8 _mode, bool _pastBoundary) external {
        uint256 target = _nextWarpTimestamp(_seed, _mode % 6, _pastBoundary);
        if (target > block.timestamp) {
            _vm.warp(target);
            _vm.roll(block.number + 1 + (_seed % 8));
        }
    }

    function resolve(uint256 _seed) external {
        bool probedInvalid;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) {
                if (!probedInvalid) {
                    _vm.expectRevert(ClaimAlreadyResolved.selector);
                    game.resolve();
                    probedInvalid = true;
                }
                continue;
            }

            GameStatus parent = _parentStatus(model);
            bool refutesTee = model.teeProver != address(0) && teeNullified;
            bool refutesZk = model.zkProver != address(0) && zkNullified;
            bool deadlineReached = block.timestamp >= model.deadline;
            if (parent == GameStatus.DEFENDER_WINS && !refutesTee && !refutesZk) {
                require(game.gameOver() == deadlineReached, "resolve: gameOver disagrees with deadline");
            }

            uint256 faultMask;
            if (parent == GameStatus.IN_PROGRESS) faultMask |= FAULT_PARENT_NOT_RESOLVED;
            if (parent == GameStatus.DEFENDER_WINS && !refutesTee && !refutesZk && !deadlineReached) {
                faultMask |= FAULT_GAME_NOT_OVER;
                if (model.teeProver == address(0) && model.zkProver == address(0)) {
                    faultMask |= FAULT_NOT_ENOUGH_PROOFS;
                }
            }
            if (faultMask != 0) {
                if (!probedInvalid) {
                    try game.resolve() {
                        revert("resolve: ineligible resolve succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "resolve: unexpected revert reason");
                    }
                    probedInvalid = true;
                }
                continue;
            }

            // A parent loss (including blacklist/retirement) bypasses both proof cleanup and challenge rewards.
            if (parent == GameStatus.DEFENDER_WINS && (refutesTee || refutesZk)) {
                GameStatus midStatus = game.resolve();
                require(midStatus == GameStatus.IN_PROGRESS, "resolve: refutation must keep game IN_PROGRESS");
                if (refutesTee && refutesZk) {
                    // When both verifiers are nullified, accept refuting either (or both) without coupling to branch
                    // order inside `_updateProofCount`.
                    bool clearedTee = game.teeProver() == address(0);
                    bool clearedZk = game.zkProver() == address(0);
                    require(clearedTee || clearedZk, "resolve: refutation cleared neither nullified proof");
                    if (clearedTee) model.teeProver = address(0);
                    if (clearedZk) {
                        model.zkProver = address(0);
                        model.challengedIndexPlusOne = 0;
                    }
                } else if (refutesTee) {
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

            GameStatus actual = game.resolve();
            require(actual == expected, "resolve: unexpected terminal status");
            model.status = expected;
            model.resolvedAt = block.timestamp;
            return;
        }
    }

    function claimCredit(uint256 _seed) external {
        bool probedInvalid;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];

            if (model.claimed) {
                if (!probedInvalid) {
                    _vm.expectRevert(NoCreditToClaim.selector);
                    game.claimCredit();
                    probedInvalid = true;
                }
                continue;
            }

            uint256 faultMask;
            if (model.deadline == type(uint64).max) {
                if (block.timestamp < model.createdAt + PROOFLESS_CLAIM_DELAY) faultMask |= FAULT_GAME_NOT_OVER;
            } else if (model.status == GameStatus.IN_PROGRESS) {
                faultMask |= FAULT_GAME_NOT_RESOLVED;
            }
            if (model.unlockedAt != 0) {
                if (expectedPaused()) faultMask |= FAULT_WETH_PAUSED;
                if (block.timestamp < model.unlockedAt + _wethDelay) faultMask |= FAULT_WETH_DELAY;
            }

            if (faultMask != 0) {
                if (!probedInvalid) {
                    try game.claimCredit() {
                        revert("claimCredit: ineligible claim succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "claimCredit: unexpected revert reason");
                    }
                    require(game.bondUnlocked() == (model.unlockedAt != 0), "claimCredit: failed claim mutated unlock");
                    require(game.bondClaimed() == model.claimed, "claimCredit: failed claim mutated claimed");
                    probedInvalid = true;
                }
                continue;
            }

            if (model.unlockedAt != 0) {
                _claim(game, model, true);
                require(game.bondClaimed(), "claimCredit: matured claim did not mark claimed");
                model.claimed = true;
                totalClaimedBonds += model.bondAmount;
                return;
            }

            _claim(game, model, false);
            require(game.bondUnlocked(), "claimCredit: first claim did not unlock bond");
            require(!game.bondClaimed(), "claimCredit: first claim paid bond immediately");
            model.unlockedAt = block.timestamp;
            return;
        }
    }

    function closeGame(uint256 _seed) external {
        bool probedInvalid;
        AggregateVerifier repeatCandidate;

        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];

            uint256 faultMask;
            if (expectedPaused()) faultMask |= FAULT_GAME_PAUSED;
            if (model.resolvedAt == 0) {
                faultMask |= FAULT_GAME_NOT_RESOLVED | FAULT_GAME_NOT_FINALIZED;
            } else if (block.timestamp <= model.resolvedAt + _finalityDelay) {
                faultMask |= FAULT_GAME_NOT_FINALIZED;
            }
            if (faultMask != 0) {
                if (!probedInvalid) {
                    try game.closeGame() {
                        revert("closeGame: ineligible close succeeded");
                    } catch (bytes memory reason) {
                        require(_matchesFaultMask(reason, faultMask), "closeGame: unexpected revert reason");
                    }
                    probedInvalid = true;
                }
                continue;
            }

            if (model.closed) {
                if (address(repeatCandidate) == address(0)) repeatCandidate = game;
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

        // Exercise idempotent repeat `closeGame()` on an already-closed finalized game when no unclosed game is ready.
        if (address(repeatCandidate) != address(0)) {
            repeatCandidate.closeGame();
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

    function _createGame(uint256 _seed, bool _child, bool _zk) private {
        if (games.length == MAX_GAMES) return;

        GameModel memory draft;
        draft.creator = _creator(_seed);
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
                    _expectCreateInvalidParent(candidate, candidateModel.l2BlockNumber, draft.creator, _zk);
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

        // Advance L1 time to the claim's L2 timestamp when behind so chains reach Denim and post-Denim upgrades at
        // depth 64; time-dependent model views (`expectedPaused`, `_isUpgradeMutable`) evaluate against
        // `block.timestamp`.
        if (block.timestamp < draft.claimTimestamp) {
            if (games.length >= 2 && !(_zk ? zkNullified : teeNullified)) {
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

    function _expectCreateRevert(GameModel memory _draft, bool _zk, bytes memory _revertData) private {
        Claim rootClaim = Claim.wrap(_draft.rootClaim);
        bytes memory extraData = _extraData(
            rootClaim, _draft.startingBlock, _draft.l2BlockNumber, _draft.intermediateBlockInterval, _draft.parent
        );
        uint256 bond = currentInitBond;
        if (_draft.creator.balance < bond) _vm.deal(_draft.creator, bond);
        _vm.expectRevert(_revertData);
        _vm.prank(_draft.creator);
        _factory.createWithInitData{ value: bond }(_gameType, rootClaim, extraData, _initProof(_zk, block.number - 2));
    }

    function _deployAndRecordGame(GameModel memory _draft, bool _zk, uint256 _seed) private {
        Claim rootClaim = Claim.wrap(_draft.rootClaim);
        bytes memory interRoots =
            _encodedIntermediateRoots(_draft.startingBlock, _draft.intermediateBlockInterval, rootClaim);
        bytes memory extraData = abi.encodePacked(_draft.l2BlockNumber, _draft.parent, interRoots);

        uint256 l1OriginNumber = block.number - 2 - (_seed % 8);
        bytes32 initL1Origin = blockhash(l1OriginNumber);
        require(initL1Origin != bytes32(0) && initL1Origin != _draft.l1Head, "createGame: indistinct L1 origin");

        _armVerifier(_zk, _proposalJournal(_zk, _draft.creator, _draft, initL1Origin, interRoots), _draft.creator);
        _vm.deal(_draft.creator, _draft.creator.balance + _draft.bondAmount);
        _vm.prank(_draft.creator);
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
        model.creator = _draft.creator;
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
        model.recipient = _draft.creator;
        if (_zk) model.zkProver = _draft.creator;
        else model.teeProver = _draft.creator;

        require(game.scheduleId() == _draft.scheduleId, "createGame: scheduleId mismatch");
        require(
            _protocolVersions.activatedScheduleId(_draft.claimTimestamp) == _draft.scheduleId,
            "createGame: activatedScheduleId mismatch"
        );
        (uint256 blockInterval, uint256 interInterval) = game.intervalsForStartingBlock(_draft.startingBlock);
        require(blockInterval == _draft.blockInterval, "createGame: block interval mismatch");
        require(interInterval == _draft.intermediateBlockInterval, "createGame: intermediate interval mismatch");
    }

    function _syncAndAssertScheduleInvariance() private {
        expectedScheduleId = _expectedScheduleId();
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

    function _expectCreateInvalidParent(
        AggregateVerifier _parent,
        uint256 _parentBlock,
        address _creatorAddr,
        bool _zk
    )
        private
    {
        (uint256 blockInterval, uint256 interInterval) = _intervalsFor(_parentBlock);
        uint256 l2BlockNumber = _parentBlock + blockInterval;
        Claim rootClaim = Claim.wrap(keccak256(abi.encode("invalid-parent", games.length, _parent)));
        bytes memory extraData = _extraData(rootClaim, _parentBlock, l2BlockNumber, interInterval, address(_parent));
        bytes memory proof = _initProof(_zk, block.number - 2);

        uint256 bond = currentInitBond;
        if (_creatorAddr.balance < bond) _vm.deal(_creatorAddr, bond);
        _vm.expectRevert(AggregateVerifier.InvalidParentGame.selector);
        _vm.prank(_creatorAddr);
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

    function _claim(AggregateVerifier _game, GameModel storage _model, bool _isPayout) private {
        address[6] memory actors = [_creator0, _creator1, _teeProver0, _teeProver1, _zkProver0, _zkProver1];
        uint256[6] memory beforeBalances;
        for (uint256 i; i < 6; i++) {
            beforeBalances[i] = actors[i].balance;
        }
        _game.claimCredit();

        uint256 totalDelta;
        uint256 recipientDelta;
        for (uint256 i; i < 6; i++) {
            uint256 delta = actors[i].balance - beforeBalances[i];
            totalDelta += delta;
            if (actors[i] == _model.recipient) recipientDelta += delta;
        }

        if (!_isPayout) {
            require(totalDelta == 0, "claimCredit: unlock transferred ETH");
            return;
        }

        PayoutModel storage payout = _payouts[_game];
        payout.payouts++;
        payout.recipientPaid += recipientDelta;
        payout.otherPaid += totalDelta - recipientDelta;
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

    function _expectedScheduleId() private view returns (bytes32) {
        bytes32 link;
        for (uint256 i; i < _schedule.length; i++) {
            link = keccak256(abi.encode(link, i, _schedule[i]));
        }
        return link;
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

    function _creator(uint256 _seed) private view returns (address) {
        return (_seed & 4) == 0 ? _creator0 : _creator1;
    }

    function _teeProver(uint256 _seed) private view returns (address) {
        return (_seed & 4) == 0 ? _teeProver0 : _teeProver1;
    }

    function _zkProver(uint256 _seed) private view returns (address) {
        return (_seed & 4) == 0 ? _zkProver0 : _zkProver1;
    }

    function _bondForSeed(uint256 _seed) private pure returns (uint256) {
        uint256 bucket = (_seed >> 8) % 4;
        if (bucket == 0) return 0;
        if (bucket == 1) return 0.5 ether;
        if (bucket == 2) return 1 ether;
        return 2 ether;
    }

    function _matchesFaultMask(bytes memory _reason, uint256 _mask) private pure returns (bool) {
        if (_reason.length < 4) return false;
        bytes4 sel = bytes4(_reason);
        uint256 bit;
        if (sel == bytes4(0x08c379a0)) {
            bytes32 reasonHash = keccak256(_reason);
            if (reasonHash == ERR_WETH_PAUSED) bit = FAULT_WETH_PAUSED;
            else if (reasonHash == ERR_WETH_DELAY) bit = FAULT_WETH_DELAY;
        } else if (sel == GameNotInProgress.selector) {
            bit = FAULT_GAME_NOT_IN_PROGRESS;
        } else if (sel == ClaimAlreadyResolved.selector) {
            bit = FAULT_CLAIM_ALREADY_RESOLVED;
        } else if (sel == AggregateVerifier.GameOver.selector) {
            bit = FAULT_GAME_OVER;
        } else if (sel == AggregateVerifier.GameNotOver.selector) {
            bit = FAULT_GAME_NOT_OVER;
        } else if (sel == AggregateVerifier.AlreadyProven.selector) {
            bit = FAULT_ALREADY_PROVEN;
        } else if (sel == AggregateVerifier.MissingProof.selector) {
            bit = FAULT_MISSING_PROOF;
        } else if (sel == AggregateVerifier.InvalidGame.selector) {
            bit = FAULT_INVALID_GAME;
        } else if (sel == AggregateVerifier.InvalidParentGame.selector) {
            bit = FAULT_INVALID_PARENT;
        } else if (sel == AggregateVerifier.ParentGameNotResolved.selector) {
            bit = FAULT_PARENT_NOT_RESOLVED;
        } else if (sel == AggregateVerifier.NotEnoughProofs.selector) {
            bit = FAULT_NOT_ENOUGH_PROOFS;
        } else if (sel == AggregateVerifier.InvalidProofType.selector) {
            bit = FAULT_INVALID_PROOF_TYPE;
        } else if (sel == Verifier.Nullified.selector) {
            bit = FAULT_NULLIFIED;
        } else if (sel == Verifier.NotProperGame.selector) {
            bit = FAULT_NOT_PROPER_GAME;
        } else if (sel == GameNotResolved.selector) {
            bit = FAULT_GAME_NOT_RESOLVED;
        } else if (sel == GameNotFinalized.selector) {
            bit = FAULT_GAME_NOT_FINALIZED;
        } else if (sel == GamePaused.selector) {
            bit = FAULT_GAME_PAUSED;
        }
        return bit != 0 && (_mask & bit) != 0;
    }
}

/// @title AggregateVerifier_Invariant_Test
/// @notice Stateful invariant suite for `AggregateVerifier` against deploy-script proxies.
contract AggregateVerifier_Invariant_Test is CommonTest {
    uint256 private constant INIT_BOND = 1 ether;
    uint256 private constant MIN_GAME_SPAN = 2 days;
    uint256 private constant FAST_BLOCK_UPGRADE_INDEX = 13;
    bytes32 private constant TEE_IMAGE_HASH = bytes32(uint256(1));
    bytes32 private constant ZK_RANGE_HASH = bytes32(uint256(2));
    bytes32 private constant ZK_AGGREGATE_HASH = bytes32(uint256(3));
    bytes32 private constant CONFIG_HASH = bytes32(uint256(4));

    AggregateVerifier_Invariant_Harness private _handler;
    CheckingVerifier private _teeVerifier;
    CheckingVerifier private _zkVerifier;

    function setUp() public override {
        skipIfForkTest("AggregateVerifier invariant requires a local deployment");
        super.setUp();

        GameType gameType = anchorStateRegistry.respectedGameType();
        assertEq(GameType.unwrap(gameType), GameType.unwrap(GameTypes.AGGREGATE_VERIFIER), "unexpected game type");
        assertGt(anchorStateRegistry.disputeGameFinalityDelaySeconds(), 0, "finality delay is zero");
        assertGt(delayedWeth.delay(), 0, "delayed WETH delay is zero");

        uint64 blockTime = deploy.cfg().l2BlockTime() == 0 ? 2 : uint64(deploy.cfg().l2BlockTime());
        AggregateVerifier.IntervalConfig memory intervals = _scaledIntervals(blockTime);

        if (block.number < 16) vm.roll(16);
        uint64 genesisTimestamp = _seedInitialSchedule(intervals.slowBlockInterval, blockTime);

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
                creators: [makeAddr("creator-0"), makeAddr("creator-1")],
                teeProvers: [makeAddr("tee-prover-0"), makeAddr("tee-prover-1")],
                zkProvers: [makeAddr("zk-prover-0"), makeAddr("zk-prover-1")]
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

    // Depth 64 with boundary-targeted warps completes challenge/nullify, delay, and cadence lifecycles;
    // capping default and ciheavy avoids spinning hundreds of calls after MAX_GAMES saturates.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: default.invariant.depth = 64
    /// forge-config: ci.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.depth = 64
    /// forge-config: cicoverage.invariant.fail-on-revert = true
    /// forge-config: cicoverage.invariant.depth = 1
    /// forge-config: ciheavy.invariant.fail-on-revert = true
    /// forge-config: ciheavy.invariant.depth = 128
    /// forge-config: lite.invariant.fail-on-revert = true
    /// forge-config: lite.invariant.depth = 8
    /// @custom:invariant Proof slots, challenge index, deadlines, schedule pinning, cadence intervals, statuses,
    ///                   withdrawal claim validity, bond payouts, DelayedWETH solvency, and AnchorStateRegistry
    ///                   progression all agree with the independent state model.
    function invariant_aggregateVerifier() external view {
        assertEq(_teeVerifier.nullified(), _handler.teeNullified(), "TEE verifier nullification mismatch");
        assertEq(_zkVerifier.nullified(), _handler.zkNullified(), "ZK verifier nullification mismatch");
        assertEq(protocolVersions.scheduleId(), _handler.expectedScheduleId(), "scheduleId disagrees with model");

        bool paused = _handler.expectedPaused();
        uint64 retirementTs = _handler.retirementTimestamp();
        uint256 finalityDelay = anchorStateRegistry.disputeGameFinalityDelaySeconds();
        uint256 count = _handler.gameCount();
        for (uint256 i; i < count; i++) {
            AggregateVerifier game = _handler.games(i);
            AggregateVerifier_Invariant_Harness.GameModel memory model = _handler.modelFor(game);
            AggregateVerifier_Invariant_Harness.PayoutModel memory payout = _handler.payoutsFor(game);
            _assertGameProofsAndDeadlines(game, model);
            _assertGameResolutionAndSchedule(game, model, paused, retirementTs, finalityDelay);
            _assertGameBonds(game, model, payout);
        }

        assertEq(
            address(delayedWeth).balance,
            _handler.INITIAL_DELAYED_WETH_BALANCE() + _handler.totalFundedBonds() - _handler.totalClaimedBonds(),
            "DelayedWETH ETH balance disagrees with active bonds"
        );
        _assertAnchorAndRegistry(paused, retirementTs);
    }

    function _seedInitialSchedule(uint256 _slowBlockInterval, uint64 _blockTime) private returns (uint64) {
        // Schedule historical pre-Denim upgrades (0..12) and Denim (index 13) 3/4 into the 3rd slow game.
        // With 2-day game spans, Denim remains ~1.5 days outside FREEZE_WINDOW after seeding games 0-1, and a
        // 12-game chain spans 24 days so post-Denim upgrades registered even after multi-day warps activate mid-chain.
        vm.warp(anchorStateRegistry.retirementTimestamp() + 1);
        uint64[] memory initialSchedule = protocolVersions.getSchedule();
        assertLe(initialSchedule.length, FAST_BLOCK_UPGRADE_INDEX, "schedule already past Denim index");

        uint64 genesisTimestamp = uint64(block.timestamp) + protocolVersions.MIN_NOTICE();
        for (uint256 i; i < initialSchedule.length; i++) {
            if (initialSchedule[i] > genesisTimestamp) genesisTimestamp = initialSchedule[i];
        }

        vm.startPrank(protocolVersions.proxyAdminOwner());
        for (uint256 i = initialSchedule.length; i < FAST_BLOCK_UPGRADE_INDEX; i++) {
            protocolVersions.registerUpgrade(genesisTimestamp, 0);
        }
        protocolVersions.registerUpgrade(_initialDenimTimestamp(genesisTimestamp, _slowBlockInterval, _blockTime), 0);
        vm.stopPrank();
        assertEq(protocolVersions.getSchedule().length, FAST_BLOCK_UPGRADE_INDEX + 1, "Denim upgrade index mismatch");

        // Start strictly past retirementTimestamp and pre-Denim upgrades so initial seeded games are live and slow.
        vm.warp(genesisTimestamp + 1);
        return genesisTimestamp;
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

    function _assertGameResolutionAndSchedule(
        AggregateVerifier _game,
        AggregateVerifier_Invariant_Harness.GameModel memory _model,
        bool _paused,
        uint64 _retirementTs,
        uint256 _finalityDelay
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
        assertEq(_game.gameCreator(), _model.creator, "gameCreator disagrees with model");
        assertEq(_game.l1Head().raw(), _model.l1Head, "l1Head disagrees with model");
        assertEq(_game.scheduleId(), _model.scheduleId, "pinned scheduleId drifted");

        if (status == GameStatus.DEFENDER_WINS) {
            assertEq(_game.counteredByIntermediateRootIndexPlusOne(), 0, "defender won an active challenge");
            address parent = _game.parentAddress();
            if (parent != address(anchorStateRegistry)) {
                assertEq(uint8(AggregateVerifier(parent).status()), uint8(GameStatus.DEFENDER_WINS), "invalid parent");
            }
        }

        bool expectedClaimValid = !_paused && _model.respected && !_model.blacklisted
            && _model.createdAt > _retirementTs && _model.status == GameStatus.DEFENDER_WINS && _model.resolvedAt != 0
            && block.timestamp > _model.resolvedAt + _finalityDelay;
        assertEq(
            anchorStateRegistry.isGameClaimValid(IDisputeGame(address(_game))),
            expectedClaimValid,
            "isGameClaimValid disagrees with model"
        );
    }

    function _assertGameBonds(
        AggregateVerifier _game,
        AggregateVerifier_Invariant_Harness.GameModel memory _model,
        AggregateVerifier_Invariant_Harness.PayoutModel memory _payout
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
        (uint256 pendingAmount, uint256 unlockedAt) = delayedWeth.withdrawals(address(_game), _model.recipient);
        assertEq(
            pendingAmount,
            _model.unlockedAt != 0 && !_model.claimed ? _model.bondAmount : 0,
            "incorrect pending withdrawal amount"
        );
        assertEq(unlockedAt, _model.unlockedAt, "incorrect pending withdrawal timestamp");

        assertEq(_payout.recipientPaid, _model.claimed ? _model.bondAmount : 0, "incorrect recipient payout");
        assertEq(_payout.otherPaid, 0, "unexpected payout to non-recipient");
    }

    function _assertAnchorAndRegistry(bool _paused, uint64 _retirementTs) private view {
        assertEq(anchorStateRegistry.paused(), _paused, "pause state disagrees with model");
        assertEq(
            GameType.unwrap(anchorStateRegistry.respectedGameType()),
            GameType.unwrap(_handler.expectedRespectedGameType()),
            "respected game type disagrees with model"
        );
        assertEq(anchorStateRegistry.retirementTimestamp(), _retirementTs, "retirement timestamp disagrees with model");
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
        // Scale deploy-config intervals so each game spans >= MIN_GAME_SPAN (preserving intermediate root count and
        // fast/slow ratio), keeping Denim well outside FREEZE_WINDOW and letting post-Denim upgrades activate
        // mid-chain.
        uint256 baseSlow = deploy.cfg().multiproofSlowBlockInterval();
        uint256 minSlowBlocks = (MIN_GAME_SPAN + _blockTime - 1) / _blockTime;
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
