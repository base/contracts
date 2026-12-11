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
import { GameStatus, GameType, GameTypes, Proposal } from "src/libraries/bridge/Types.sol";

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";

import { MockVerifier } from "test/mocks/MockVerifier.sol";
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

/// @title AggregateVerifier_Invariant_Harness
/// @notice Stateful handler driving `AggregateVerifier` game lifecycles (creation, proofs, challenges,
///         shared-verifier nullification, Guardian invalidation/pause/respected-type toggles, resolution,
///         reentrant/rejecting bond claims across variable bond amounts, and anchor updates).
/// @dev Designed for `fail-on-revert = true`: every transition check reverts immediately via `require`.
///      Proof-journal binding (`MockVerifier` ignores payloads/journals), fast-block cadence cutover,
///      schedule pinning, and EIP-2935 L1-origin lookup are covered by unit tests.
contract AggregateVerifier_Invariant_Harness {
    struct HarnessConfig {
        Vm cheatcodes;
        IAnchorStateRegistry registry;
        IDisputeGameFactory factory;
        IDelayedWETH weth;
        ISystemConfig systemConfig;
        GameType gameType;
        MockVerifier teeVerifier;
        MockVerifier zkVerifier;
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
    uint256 private constant PROOFLESS_CLAIM_DELAY = 14 days;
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
    MockVerifier private immutable _teeVerifier;
    MockVerifier private immutable _zkVerifier;
    GameType private immutable _gameType;
    uint256 private immutable _finalityDelay;
    uint256 private immutable _wethDelay;
    uint256 private immutable _pauseExpiry;
    uint256 private immutable _slowBlockInterval;
    uint256 private immutable _slowIntermediateBlockInterval;
    uint256 private immutable _intermediateRootsCount;
    uint256 private immutable _l2GenesisBlockNumber;
    uint64 private immutable _l2GenesisTimestamp;
    uint64 private immutable _l2BlockTime;
    uint64 private immutable _slowFinalizationDelay;
    uint64 private immutable _fastFinalizationDelay;
    bytes32 private immutable _startingAnchorRoot;
    uint256 private immutable _startingAnchorBlock;

    AggregateVerifier[] public games;
    mapping(AggregateVerifier => GameModel) private _models;
    mapping(AggregateVerifier => PayoutModel) private _payouts;
    bool public teeNullified;
    bool public zkNullified;
    uint64 public retirementTimestamp;
    GameType public expectedRespectedGameType;
    uint256 public currentInitBond;
    IDisputeGame public expectedAnchor;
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
        _slowBlockInterval = _cfg.impl.SLOW_BLOCK_INTERVAL();
        _slowIntermediateBlockInterval = _cfg.impl.SLOW_INTERMEDIATE_BLOCK_INTERVAL();
        _intermediateRootsCount = _cfg.impl.intermediateOutputRootsCount();
        _l2GenesisBlockNumber = _cfg.impl.L2_GENESIS_BLOCK_NUMBER();
        _l2GenesisTimestamp = _cfg.impl.L2_GENESIS_TIMESTAMP();
        _l2BlockTime = _cfg.impl.L2_BLOCK_TIME();
        _slowFinalizationDelay = _cfg.impl.SLOW_FINALIZATION_DELAY();
        _fastFinalizationDelay = _cfg.impl.FAST_FINALIZATION_DELAY();

        Proposal memory startRoot = _cfg.registry.getStartingAnchorRoot();
        _startingAnchorRoot = startRoot.root.raw();
        _startingAnchorBlock = startRoot.l2SequenceNumber;

        retirementTimestamp = _cfg.registry.retirementTimestamp();
        expectedAnchor = _cfg.registry.anchorGame();
        (, expectedAnchorBlock) = _cfg.registry.getAnchorRoot();
        INITIAL_DELAYED_WETH_BALANCE = address(_cfg.weth).balance;

        // Seed a root TEE game and a child ZK game so multi-level chains exist from step 0.
        createGame(0, false, false);
        createGame(0, true, true);
    }

    function createGame(uint256 _seed, bool _child, bool _zk) public {
        if (games.length == MAX_GAMES || (teeNullified && zkNullified)) return;
        if (_zk ? zkNullified : teeNullified) _zk = !_zk;

        address parent = address(_registry);
        uint256 start = _startingAnchorBlock;
        bytes32 expectedStartRoot = _startingAnchorRoot;
        if (_child && games.length != 0) {
            AggregateVerifier candidate = games[_seed % games.length];
            GameModel storage candidateModel = _models[candidate];
            if (!_isValidGame(candidateModel)) {
                _expectCreateInvalidParent(candidate, candidateModel.l2BlockNumber, _zk);
                return;
            }
            parent = address(candidate);
            start = candidateModel.l2BlockNumber;
            expectedStartRoot = candidateModel.rootClaim;
        }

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

        uint256 l2BlockNumber = start + _slowBlockInterval;
        Claim rootClaim = Claim.wrap(keccak256(abi.encode("game", games.length)));
        bytes memory extraData = _extraData(rootClaim, l2BlockNumber, parent);
        bytes memory proof = _initProof(_zk);

        _warpToL2Timestamp(l2BlockNumber);
        _vm.deal(CREATOR, CREATOR.balance + bond);
        _vm.prank(CREATOR);
        AggregateVerifier game = AggregateVerifier(
            address(_factory.createWithInitData{ value: bond }(_gameType, rootClaim, extraData, proof))
        );

        uint256 createdAt = _vm.getBlockTimestamp();
        games.push(game);
        totalFundedBonds += bond;

        GameModel storage model = _models[game];
        model.parent = parent;
        model.startingBlock = start;
        model.startingRoot = expectedStartRoot;
        model.l2BlockNumber = l2BlockNumber;
        model.rootClaim = rootClaim.raw();
        model.bondAmount = bond;
        model.respected = GameType.unwrap(expectedRespectedGameType) == GameType.unwrap(_gameType);
        model.createdAt = createdAt;
        model.deadline = createdAt + _slowFinalizationDelay;
        model.recipient = CREATOR;
        if (_zk) model.zkProver = CREATOR;
        else model.teeProver = CREATOR;

        require(game.startingRootHash().raw() == expectedStartRoot, "createGame: starting root mismatch");
        require(game.startingBlockNumber() == start, "createGame: starting block mismatch");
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

            _vm.prank(prover);
            game.verifyProposalProof(proofBytes);
            if (_zk) model.zkProver = ZK_PROVER;
            else model.teeProver = TEE_PROVER;

            uint256 candidate = block.timestamp + _delay(model);
            if (candidate < model.deadline) model.deadline = candidate;
            return;
        }
    }

    function challenge(uint256 _seed, uint256 _rootSeed) external {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;
            if (model.teeProver == address(0) || model.zkProver != address(0)) continue;

            uint256 index = _rootSeed % _intermediateRootsCount;
            bytes32 counterRoot = game.intermediateOutputRoot(index) ^ bytes32(uint256(1));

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

            _vm.prank(ZK_PROVER);
            game.challenge(_proof(true), index, counterRoot);
            model.zkProver = ZK_PROVER;
            model.challengedIndexPlusOne = index + 1;
            model.deadline = block.timestamp + _slowFinalizationDelay;
            return;
        }
    }

    function nullify(uint256 _seed, uint256 _rootSeed, bool _zk) external {
        // Leave room for normal proof and dispute lifecycles before disabling a shared verifier globally.
        if (games.length < 4 || _rootSeed % 4 != 0 || (_zk ? zkNullified : teeNullified)) return;

        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;
            if ((_zk ? model.zkProver : model.teeProver) == address(0)) continue;

            uint256 counter = model.challengedIndexPlusOne;
            if (counter != 0 && !_zk) continue;

            uint256 index = counter == 0 ? (_rootSeed / 4) % _intermediateRootsCount : counter - 1;
            bytes32 root = game.intermediateOutputRoot(index);
            bytes32 claimRoot = counter == 0 ? root ^ bytes32(uint256(1)) : root;

            if (!model.respected || !_isProper(model)) {
                _vm.expectRevert(Verifier.NotProperGame.selector);
                game.nullify(_proof(_zk), index, claimRoot);
                continue;
            }

            game.nullify(_proof(_zk), index, claimRoot);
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

        if (op == 0 || (op == 1 && _pauseTimestamp != 0)) {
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
            return;
        }

        if (op == 3 && games.length >= 8 && !_retiredOnce) {
            _vm.prank(guardian);
            _registry.updateRetirementTimestamp();
            retirementTimestamp = uint64(block.timestamp);
            _retiredOnce = true;
            return;
        }

        bool currentlyRespected = GameType.unwrap(expectedRespectedGameType) == GameType.unwrap(_gameType);
        if (op == 4 && currentlyRespected && games.length >= 3 && _unrespectedToggles < MAX_UNRESPECTED_TOGGLES) {
            _vm.prank(guardian);
            _registry.setRespectedGameType(UNRESPECTED_GAME_TYPE);
            expectedRespectedGameType = UNRESPECTED_GAME_TYPE;
            _unrespectedToggles++;
            return;
        }

        if ((op == 4 || op == 5) && !currentlyRespected) {
            _vm.prank(guardian);
            _registry.setRespectedGameType(_gameType);
            expectedRespectedGameType = _gameType;
        }
    }

    function advanceTime(uint256 _delta) external {
        // Alternate short/medium hops (1d/3.5d/5d/14d windows), with occasional hops past pause expiry.
        uint256 step;
        if ((_delta & 15) == 15 && _pauseTimestamp != 0) {
            step = _pauseExpiry + 1;
        } else if ((_delta & 1) == 0) {
            step = 1 + (_delta >> 1) % 2 days;
        } else {
            step = 3 days + (_delta >> 1) % 8 days;
        }
        _vm.warp(block.timestamp + step);
    }

    function resolve(uint256 _seed) external {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;

            GameStatus parent = _parentStatus(model);
            if (parent == GameStatus.IN_PROGRESS) {
                _vm.expectRevert(AggregateVerifier.ParentGameNotResolved.selector);
                game.resolve();
                continue;
            }

            bool refutesTee = model.teeProver != address(0) && teeNullified;
            bool refutesZk = model.zkProver != address(0) && zkNullified;
            if (parent == GameStatus.DEFENDER_WINS && !refutesTee && !refutesZk) {
                bool deadlineReached = block.timestamp >= model.deadline;
                require(game.gameOver() == deadlineReached, "resolve: gameOver disagrees with deadline");
                if (!deadlineReached) {
                    _vm.expectRevert(AggregateVerifier.GameNotOver.selector);
                    game.resolve();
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
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(_seed, i);
            GameModel storage model = _models[game];
            if (model.claimed) continue;

            if (model.deadline == type(uint64).max) {
                if (block.timestamp < model.createdAt + PROOFLESS_CLAIM_DELAY) {
                    _vm.expectRevert(AggregateVerifier.GameNotOver.selector);
                    game.claimCredit();
                    require(!game.bondUnlocked(), "claimCredit: early proofless claim unlocked bond");
                    continue;
                }
            } else if (model.status == GameStatus.IN_PROGRESS) {
                _vm.expectRevert(GameNotResolved.selector);
                game.claimCredit();
                require(
                    game.bondUnlocked() == (model.unlockedAt != 0), "claimCredit: unresolved claim mutated bondUnlocked"
                );
                continue;
            }

            if (model.unlockedAt != 0) {
                (, uint256 unlockedAt) = _weth.withdrawals(address(game), model.recipient);
                require(unlockedAt == model.unlockedAt, "claimCredit: unlock timestamp drifted");
                if (expectedPaused()) {
                    _vm.expectRevert(bytes("DelayedWETH: contract is paused"));
                    game.claimCredit();
                    continue;
                }
                if (block.timestamp < model.unlockedAt + _wethDelay) {
                    _vm.expectRevert(bytes("DelayedWETH: withdrawal delay not met"));
                    game.claimCredit();
                    continue;
                }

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
                _vm.expectRevert(GameNotFinalized.selector);
                game.closeGame();
                continue;
            }

            IDisputeGame candidate = IDisputeGame(address(game));
            require(_registry.isGameFinalized(candidate), "closeGame: modeled finalized game not finalized");

            if (
                model.respected && _isProper(model) && model.status == GameStatus.DEFENDER_WINS
                    && model.l2BlockNumber > expectedAnchorBlock
            ) {
                expectedAnchor = candidate;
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

    function _expectCreateInvalidParent(AggregateVerifier _parent, uint256 _parentBlock, bool _zk) private {
        uint256 l2BlockNumber = _parentBlock + _slowBlockInterval;
        Claim rootClaim = Claim.wrap(keccak256(abi.encode("invalid-parent", games.length, _parent)));
        bytes memory extraData = _extraData(rootClaim, l2BlockNumber, address(_parent));
        bytes memory proof = _initProof(_zk);

        uint256 bond = currentInitBond;
        if (CREATOR.balance < bond) _vm.deal(CREATOR, bond);
        _vm.expectRevert(AggregateVerifier.InvalidParentGame.selector);
        _vm.prank(CREATOR);
        _factory.createWithInitData{ value: bond }(_gameType, rootClaim, extraData, proof);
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

    function _warpToL2Timestamp(uint256 _l2BlockNumber) private {
        uint64 claimTimestamp = _l2GenesisTimestamp + uint64((_l2BlockNumber - _l2GenesisBlockNumber) * _l2BlockTime);
        if (block.timestamp < claimTimestamp) _vm.warp(claimTimestamp);
    }

    function _resetDeadline(GameModel storage _model) private {
        uint256 delay = _delay(_model);
        _model.deadline = delay == type(uint64).max ? delay : block.timestamp + delay;
    }

    function _delay(GameModel storage _model) private view returns (uint256) {
        if (_model.teeProver != address(0) && _model.zkProver != address(0)) return _fastFinalizationDelay;
        if (_model.teeProver != address(0) || _model.zkProver != address(0)) return _slowFinalizationDelay;
        return type(uint64).max;
    }

    function _isRetired(GameModel storage _model) private view returns (bool) {
        return _model.createdAt <= retirementTimestamp;
    }

    function _isProper(GameModel storage _model) private view returns (bool) {
        return !_model.blacklisted && !_isRetired(_model);
    }

    function _isValidGame(GameModel storage _model) private view returns (bool) {
        return _model.respected && _isProper(_model) && _model.status != GameStatus.CHALLENGER_WINS;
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

    function _initProof(bool _zk) private view returns (bytes memory) {
        uint256 l1OriginNumber = block.number - 1;
        return abi.encodePacked(uint8(_proofType(_zk)), blockhash(l1OriginNumber), l1OriginNumber, bytes1(0x01));
    }

    function _extraData(Claim _rootClaim, uint256 _l2BlockNumber, address _parent) private view returns (bytes memory) {
        bytes32[] memory roots = new bytes32[](_intermediateRootsCount);
        uint256 startingBlock = _l2BlockNumber - _slowBlockInterval;
        for (uint256 i = 1; i < _intermediateRootsCount; i++) {
            roots[i - 1] = keccak256(abi.encode(startingBlock + _slowIntermediateBlockInterval * i));
        }
        roots[_intermediateRootsCount - 1] = _rootClaim.raw();
        return abi.encodePacked(_l2BlockNumber, _parent, roots);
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

    AggregateVerifier_Invariant_Harness private _handler;
    MockVerifier private _teeVerifier;
    MockVerifier private _zkVerifier;
    BondRecipientMock private _creatorMock;
    BondRecipientMock private _zkProverMock;

    function setUp() public override {
        skipIfForkTest("AggregateVerifier invariant requires a local deployment");
        super.setUp();

        GameType gameType = anchorStateRegistry.respectedGameType();
        assertEq(GameType.unwrap(gameType), GameType.unwrap(GameTypes.AGGREGATE_VERIFIER), "unexpected game type");
        assertGt(anchorStateRegistry.disputeGameFinalityDelaySeconds(), 0, "finality delay is zero");
        assertGt(delayedWeth.delay(), 0, "delayed WETH delay is zero");

        _teeVerifier = new MockVerifier(anchorStateRegistry);
        _zkVerifier = new MockVerifier(anchorStateRegistry);
        AggregateVerifier impl = new AggregateVerifier(
            gameType,
            anchorStateRegistry,
            delayedWeth,
            IVerifier(address(_teeVerifier)),
            IVerifier(address(_zkVerifier)),
            bytes32(uint256(1)),
            AggregateVerifier.ZkHashes(bytes32(uint256(2)), bytes32(uint256(3))),
            bytes32(uint256(4)),
            deploy.cfg().l2ChainId(),
            AggregateVerifier.IntervalConfig({
                slowBlockInterval: 100,
                slowIntermediateBlockInterval: 10,
                fastBlockInterval: 1000,
                fastIntermediateBlockInterval: 100
            }),
            AggregateVerifier.ScheduleConfig({
                protocolVersions: protocolVersions, genesisBlockNumber: 0, genesisTimestamp: 1, blockTime: 2
            })
        );

        vm.startPrank(disputeGameFactory.owner());
        disputeGameFactory.setImplementation(gameType, IDisputeGame(address(impl)));
        disputeGameFactory.setInitBond(gameType, INIT_BOND);
        vm.stopPrank();

        // Start strictly past retirementTimestamp so initial seeded games are not retired at creation.
        vm.warp(anchorStateRegistry.retirementTimestamp() + 1);

        _creatorMock = new BondRecipientMock();
        _zkProverMock = new BondRecipientMock();
        _handler = new AggregateVerifier_Invariant_Harness(
            AggregateVerifier_Invariant_Harness.HarnessConfig({
                cheatcodes: vm,
                registry: anchorStateRegistry,
                factory: disputeGameFactory,
                weth: delayedWeth,
                systemConfig: systemConfig,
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

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = _handler.createGame.selector;
        selectors[1] = _handler.prove.selector;
        selectors[2] = _handler.challenge.selector;
        selectors[3] = _handler.nullify.selector;
        selectors[4] = _handler.guardianAction.selector;
        selectors[5] = _handler.advanceTime.selector;
        selectors[6] = _handler.resolve.selector;
        selectors[7] = _handler.claimCredit.selector;
        selectors[8] = _handler.closeGame.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    // Depth 128 in CI lets multi-step lifecycles (challenge/nullify, 3.5d delays, 14d proofless claims) complete.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.depth = 128
    /// forge-config: ciheavy.invariant.fail-on-revert = true
    /// forge-config: lite.invariant.fail-on-revert = true
    /// @custom:invariant Proof slots, challenge index, deadlines, statuses, bond payouts, DelayedWETH solvency, and
    ///                   AnchorStateRegistry anchor progression all agree with the independent state model.
    function invariant_aggregateVerifier() external view {
        _assertProofsAndDeadlines();
        _assertResolutionAndAncestry();
        _assertBondsAndSolvency();
        _assertAnchorAndRegistry();
    }

    function _assertProofsAndDeadlines() private view {
        assertEq(_teeVerifier.nullified(), _handler.teeNullified(), "TEE verifier nullification mismatch");
        assertEq(_zkVerifier.nullified(), _handler.zkNullified(), "ZK verifier nullification mismatch");

        for (uint256 i; i < _handler.gameCount(); i++) {
            AggregateVerifier game = _handler.games(i);
            AggregateVerifier_Invariant_Harness.GameModel memory model = _handler.modelFor(game);
            assertEq(game.teeProver(), model.teeProver, "incorrect TEE prover");
            assertEq(game.zkProver(), model.zkProver, "incorrect ZK prover");
            assertEq(
                game.counteredByIntermediateRootIndexPlusOne(),
                model.challengedIndexPlusOne,
                "incorrect challenge index"
            );
            uint256 count = (model.teeProver == address(0) ? 0 : 1) + (model.zkProver == address(0) ? 0 : 1);
            assertEq(game.proofCount(), count, "proof count must match occupied prover slots");
            assertEq(game.expectedResolution().raw(), model.deadline, "incorrect resolution deadline");
            assertEq(game.gameOver(), block.timestamp >= model.deadline, "gameOver disagrees with deadline");
        }
    }

    function _assertResolutionAndAncestry() private view {
        for (uint256 i; i < _handler.gameCount(); i++) {
            AggregateVerifier game = _handler.games(i);
            AggregateVerifier_Invariant_Harness.GameModel memory model = _handler.modelFor(game);
            GameStatus status = game.status();
            assertEq(uint8(status), uint8(model.status), "status disagrees with model");
            assertEq(game.resolvedAt().raw(), model.resolvedAt, "resolution timestamp disagrees with model");
            assertEq(game.createdAt().raw(), model.createdAt, "creation timestamp disagrees with model");
            assertEq(game.startingBlockNumber(), model.startingBlock, "starting block disagrees with model");
            assertEq(game.startingRootHash().raw(), model.startingRoot, "starting root disagrees with model");
            assertEq(game.wasRespectedGameTypeWhenCreated(), model.respected, "respected flag disagrees with model");

            if (status == GameStatus.DEFENDER_WINS) {
                assertEq(game.counteredByIntermediateRootIndexPlusOne(), 0, "defender won an active challenge");
                address parent = game.parentAddress();
                if (parent != address(anchorStateRegistry)) {
                    assertEq(
                        uint8(AggregateVerifier(parent).status()), uint8(GameStatus.DEFENDER_WINS), "invalid parent"
                    );
                }
            }
        }
    }

    function _assertBondsAndSolvency() private view {
        assertFalse(_creatorMock.reentrancySucceeded(), "creator reentrant claimCredit succeeded");
        assertFalse(_creatorMock.unexpectedReentrancyRevert(), "creator reentrancy reverted with wrong selector");
        assertFalse(_zkProverMock.reentrancySucceeded(), "challenger reentrant claimCredit succeeded");
        assertFalse(_zkProverMock.unexpectedReentrancyRevert(), "challenger reentrancy reverted with wrong selector");

        for (uint256 i; i < _handler.gameCount(); i++) {
            AggregateVerifier game = _handler.games(i);
            AggregateVerifier_Invariant_Harness.GameModel memory model = _handler.modelFor(game);
            AggregateVerifier_Invariant_Harness.PayoutModel memory payout = _handler.payoutsFor(game);
            assertEq(game.bondAmount(), model.bondAmount, "incorrect bond amount");
            assertEq(game.bondRecipient(), model.recipient, "incorrect bond recipient");
            assertFalse(game.bondClaimed() && !game.bondUnlocked(), "claim must follow unlock");
            assertEq(game.bondUnlocked(), model.unlockedAt != 0, "incorrect bond unlock flag");
            assertEq(game.bondClaimed(), model.claimed, "incorrect bond claimed flag");
            assertEq(payout.payouts, model.claimed ? 1 : 0, "bond must pay exactly once when claimed");
            assertEq(
                delayedWeth.balanceOf(address(game)),
                model.claimed ? 0 : model.bondAmount,
                "incorrect game WETH balance"
            );

            uint256 paid = model.claimed ? model.bondAmount : 0;
            bool creatorRecipient = model.recipient == game.gameCreator();
            assertEq(payout.creatorPaid, creatorRecipient ? paid : 0, "incorrect creator payout");
            assertEq(payout.zkPaid, creatorRecipient ? 0 : paid, "incorrect challenger payout");
            assertEq(payout.teePaid, 0, "unexpected TEE payout");
        }

        assertEq(
            address(delayedWeth).balance,
            _handler.INITIAL_DELAYED_WETH_BALANCE() + _handler.totalFundedBonds() - _handler.totalClaimedBonds(),
            "DelayedWETH ETH balance disagrees with active bonds"
        );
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
        (, uint256 anchorBlock) = anchorStateRegistry.getAnchorRoot();
        assertEq(anchorBlock, _handler.expectedAnchorBlock(), "anchor L2 block disagrees with model");
    }
}
