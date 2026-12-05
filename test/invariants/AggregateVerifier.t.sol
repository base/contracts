// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Test } from "lib/forge-std/src/Test.sol";

import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { BaseTest } from "test/L1/proofs/BaseTest.t.sol";
import {
    ClaimAlreadyResolved,
    GameNotFinalized,
    GameNotResolved,
    NoCreditToClaim
} from "src/libraries/bridge/Errors.sol";
import { Claim } from "src/libraries/bridge/LibUDT.sol";
import { GameStatus } from "src/libraries/bridge/Types.sol";

import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";

contract AggregateVerifier_Handler is BaseTest {
    struct GameModel {
        uint256 createdAt;
        uint256 deadline;
        address teeProver;
        address zkProver;
        uint256 challengedIndexPlusOne;
        GameStatus terminalStatus;
        uint256 resolvedAt;
        address recipient;
        uint256 unlockedAt;
        uint256 payouts;
        uint256 creatorPaid;
        uint256 zkPaid;
        uint256 teePaid;
        bool closed;
    }

    uint256 public constant FUNDED_BOND = INIT_BOND;

    address internal immutable CREATOR = makeAddr("creator");
    AggregateVerifier[] public games;
    mapping(AggregateVerifier => GameModel) private _models;
    bool private _teeNullified;
    bool private _zkNullified;
    IDisputeGame public expectedAnchor;

    constructor() {
        super.setUp();
        expectedAnchor = anchorStateRegistry.anchorGame();
        createGame(0, false, false);
        createGame(0, true, true);
    }

    function createGame(uint256 seed, bool child, bool zk) public {
        if (games.length == 12 || (_teeNullified && _zkNullified)) return;
        if (zk ? _zkNullified : _teeNullified) zk = !zk;

        address parent = address(anchorStateRegistry);
        uint256 start = currentL2BlockNumber;
        if (child && games.length != 0) {
            AggregateVerifier candidate = games[seed % games.length];
            if (candidate.status() != GameStatus.CHALLENGER_WINS) {
                parent = address(candidate);
                start = candidate.l2SequenceNumber();
            }
        }
        AggregateVerifier game = _createAggregateVerifierGame(
            CREATOR,
            Claim.wrap(keccak256(abi.encode("game", games.length))),
            start + SLOW_BLOCK_INTERVAL,
            parent,
            _generateProof(hex"01", _proofType(zk))
        );
        games.push(game);
        GameModel storage model = _models[game];
        model.createdAt = vm.getBlockTimestamp();
        model.deadline = model.createdAt + game.SLOW_FINALIZATION_DELAY();
        model.recipient = CREATOR;
        if (zk) model.zkProver = CREATOR;
        else model.teeProver = CREATOR;
        if (parent != address(anchorStateRegistry)) {
            assertEq(game.startingRootHash().raw(), AggregateVerifier(parent).rootClaim().raw(), "child root mismatch");
            assertEq(game.startingBlockNumber(), start, "child sequence number mismatch");
        }
    }

    function prove(uint256 seed, bool zk) external {
        if (zk ? _zkNullified : _teeNullified) return;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            if (game.status() != GameStatus.IN_PROGRESS) continue;
            GameModel storage model = _models[game];
            if ((zk ? model.zkProver : model.teeProver) != address(0)) continue;
            if (block.timestamp >= model.deadline) {
                vm.expectRevert(AggregateVerifier.GameOver.selector);
                _provideProof(game, zk ? ZK_PROVER : TEE_PROVER, _proof(zk));
                return;
            }
            _provideProof(game, zk ? ZK_PROVER : TEE_PROVER, _proof(zk));
            if (zk) model.zkProver = ZK_PROVER;
            else model.teeProver = TEE_PROVER;
            uint256 candidate = block.timestamp + _delay(game, model);
            if (candidate < model.deadline) model.deadline = candidate;
            return;
        }
    }

    function challenge(uint256 seed, uint256 rootSeed) external {
        if (_zkNullified) return;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            if (game.status() != GameStatus.IN_PROGRESS || _parentStatus(game) == GameStatus.CHALLENGER_WINS) continue;
            if (game.teeProver() == address(0) || game.zkProver() != address(0)) continue;
            uint256 index = rootSeed % game.intermediateOutputRootsCount();
            bytes32 counterRoot = game.intermediateOutputRoot(index) ^ bytes32(uint256(1));
            vm.prank(ZK_PROVER);
            game.challenge(_proof(true), index, counterRoot);
            GameModel storage model = _models[game];
            model.zkProver = ZK_PROVER;
            model.challengedIndexPlusOne = index + 1;
            model.deadline = block.timestamp + game.SLOW_FINALIZATION_DELAY();
            return;
        }
    }

    function nullify(uint256 seed, uint256 rootSeed, bool zk) external {
        // Nullification disables that verifier for all games. Leave room for normal proof and dispute sequences.
        if (games.length < 4 || rootSeed % 4 != 0 || (zk ? _zkNullified : _teeNullified)) return;
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            if (game.status() != GameStatus.IN_PROGRESS) continue;
            if ((zk ? game.zkProver() : game.teeProver()) == address(0)) continue;
            GameModel storage model = _models[game];
            uint256 counter = model.challengedIndexPlusOne;
            if (counter != 0 && !zk) continue;
            uint256 index = counter == 0 ? (rootSeed / 4) % game.intermediateOutputRootsCount() : counter - 1;
            bytes32 root = game.intermediateOutputRoot(index);
            game.nullify(_proof(zk), index, counter == 0 ? root ^ bytes32(uint256(1)) : root);
            if (zk) {
                _zkNullified = true;
                model.zkProver = address(0);
                model.challengedIndexPlusOne = 0;
            } else {
                _teeNullified = true;
                model.teeProver = address(0);
            }
            assertEq(teeVerifier.nullified(), _teeNullified, "incorrect TEE verifier nullification");
            assertEq(zkVerifier.nullified(), _zkNullified, "incorrect ZK verifier nullification");
            _resetDeadline(game);
            return;
        }
    }

    function advanceTime(uint256 delta) external {
        vm.warp(block.timestamp + bound(delta, 1, 6 days));
    }

    function resolve(uint256 seed) external {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            if (game.status() != GameStatus.IN_PROGRESS) continue;
            GameStatus parent = _parentStatus(game);
            GameModel storage model = _models[game];
            if (parent == GameStatus.IN_PROGRESS) {
                if (block.timestamp < model.deadline) continue;
                vm.expectRevert(AggregateVerifier.ParentGameNotResolved.selector);
                game.resolve();
                return;
            }
            bool refutesTee = model.teeProver != address(0) && _teeNullified;
            bool refutesZk = model.zkProver != address(0) && _zkNullified;
            if (parent == GameStatus.DEFENDER_WINS && !refutesTee && !refutesZk) {
                bool deadlineReached = block.timestamp >= model.deadline;
                assertEq(game.gameOver(), deadlineReached, "game over does not match modeled deadline");
                if (!deadlineReached) continue;
            }

            // A parent loss bypasses both proof cleanup and challenge rewards.
            if (parent == GameStatus.DEFENDER_WINS && (refutesTee || refutesZk)) {
                game.resolve();
                if (refutesTee) {
                    model.teeProver = address(0);
                } else {
                    model.zkProver = address(0);
                    model.challengedIndexPlusOne = 0;
                }
                _resetDeadline(game);
            } else {
                bool challenged = parent == GameStatus.DEFENDER_WINS && model.challengedIndexPlusOne != 0;
                GameStatus expected = challenged || parent == GameStatus.CHALLENGER_WINS
                    ? GameStatus.CHALLENGER_WINS
                    : GameStatus.DEFENDER_WINS;
                if (challenged) model.recipient = model.zkProver;
                vm.expectRevert(GameNotResolved.selector);
                game.closeGame();
                game.resolve();
                assertEq(uint8(game.status()), uint8(expected), "eligible game resolved to wrong status");
                model.terminalStatus = expected;
                model.resolvedAt = block.timestamp;
                vm.expectRevert(ClaimAlreadyResolved.selector);
                game.resolve();
                vm.expectRevert(GameNotFinalized.selector);
                game.closeGame();
            }
            return;
        }
    }

    function claimCredit(uint256 seed) external {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            if (game.bondClaimed()) continue;
            GameModel storage model = _models[game];
            if (model.deadline == type(uint64).max) {
                if (block.timestamp < model.createdAt + 14 days) {
                    vm.expectRevert(AggregateVerifier.GameNotOver.selector);
                    game.claimCredit();
                    assertFalse(game.bondUnlocked(), "early proofless claim must not unlock the bond");
                    continue;
                }
            } else if (game.status() == GameStatus.IN_PROGRESS) {
                continue;
            }
            if (game.bondUnlocked()) {
                (, uint256 unlockedAt) = delayedWETH.withdrawals(address(game), model.recipient);
                assertEq(unlockedAt, model.unlockedAt, "withdrawal timestamp changed while pending");
                if (block.timestamp < model.unlockedAt + DELAYED_WETH_DELAY) continue;
                _claim(game, model);
                assertTrue(game.bondClaimed(), "matured claim must pay the bond");
                vm.expectRevert(NoCreditToClaim.selector);
                game.claimCredit();
            } else {
                _claim(game, model);
                assertTrue(game.bondUnlocked(), "first claim must unlock the bond");
                assertFalse(game.bondClaimed(), "first claim must not pay the bond");
                (uint256 amount, uint256 unlockedAt) = delayedWETH.withdrawals(address(game), model.recipient);
                assertEq(amount, FUNDED_BOND, "incorrect withdrawal amount for modeled recipient");
                assertEq(unlockedAt, block.timestamp, "incorrect withdrawal timestamp for modeled recipient");
                model.unlockedAt = unlockedAt;
            }
            return;
        }
    }

    function closeGame(uint256 seed) external {
        for (uint256 i; i < games.length; i++) {
            AggregateVerifier game = _pick(seed, i);
            IDisputeGame candidate = IDisputeGame(address(game));
            GameModel storage model = _models[game];
            if (model.closed || model.resolvedAt == 0 || block.timestamp <= model.resolvedAt + FINALITY_DELAY) {
                continue;
            }

            assertTrue(anchorStateRegistry.isGameFinalized(candidate), "modeled finalized game is not finalized");
            (, uint256 anchorL2BlockNumber) = anchorStateRegistry.getAnchorRoot();
            if (anchorStateRegistry.isGameClaimValid(candidate) && game.l2SequenceNumber() > anchorL2BlockNumber) {
                expectedAnchor = candidate;
            }

            game.closeGame();
            model.closed = true;
            return;
        }
    }

    function gameCount() external view returns (uint256) {
        return games.length;
    }

    function modelFor(AggregateVerifier game) external view returns (GameModel memory) {
        return _models[game];
    }

    function _claim(AggregateVerifier game, GameModel storage model) private {
        uint256 creatorBefore = CREATOR.balance;
        uint256 zkBefore = ZK_PROVER.balance;
        uint256 teeBefore = TEE_PROVER.balance;
        game.claimCredit();
        if (CREATOR.balance != creatorBefore || ZK_PROVER.balance != zkBefore || TEE_PROVER.balance != teeBefore) {
            model.payouts++;
            model.creatorPaid += CREATOR.balance - creatorBefore;
            model.zkPaid += ZK_PROVER.balance - zkBefore;
            model.teePaid += TEE_PROVER.balance - teeBefore;
        }
    }

    function _resetDeadline(AggregateVerifier game) private {
        GameModel storage model = _models[game];
        uint256 delay = _delay(game, model);
        model.deadline = delay == type(uint64).max ? delay : block.timestamp + delay;
    }

    function _delay(AggregateVerifier game, GameModel storage model) private view returns (uint256) {
        if (model.teeProver != address(0) && model.zkProver != address(0)) return game.FAST_FINALIZATION_DELAY();
        if (model.teeProver != address(0) || model.zkProver != address(0)) return game.SLOW_FINALIZATION_DELAY();
        return type(uint64).max;
    }

    function _pick(uint256 seed, uint256 offset) private view returns (AggregateVerifier) {
        return games[(seed % games.length + offset) % games.length];
    }

    function _parentStatus(AggregateVerifier game) private view returns (GameStatus) {
        address parent = game.parentAddress();
        return parent == address(anchorStateRegistry) ? GameStatus.DEFENDER_WINS : AggregateVerifier(parent).status();
    }

    function _proof(bool zk) private pure returns (bytes memory) {
        return abi.encodePacked(uint8(_proofType(zk)), hex"01");
    }

    function _proofType(bool zk) private pure returns (AggregateVerifier.ProofType) {
        return zk ? AggregateVerifier.ProofType.ZK : AggregateVerifier.ProofType.TEE;
    }
}

/// forge-config: default.invariant.fail-on-revert = true
/// forge-config: ci.invariant.fail-on-revert = true
/// forge-config: lite.invariant.fail-on-revert = true
contract AggregateVerifier_Invariants is Test {
    AggregateVerifier_Handler internal handler;

    function setUp() public {
        handler = new AggregateVerifier_Handler();

        uint256 snapshot = vm.snapshotState();
        vm.warp(handler.modelFor(handler.games(1)).deadline + 1);
        handler.resolve(1);
        assertTrue(vm.revertToStateAndDelete(snapshot));

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.createGame.selector;
        selectors[1] = handler.prove.selector;
        selectors[2] = handler.challenge.selector;
        selectors[3] = handler.nullify.selector;
        selectors[4] = handler.advanceTime.selector;
        selectors[5] = handler.resolve.selector;
        selectors[6] = handler.claimCredit.selector;
        selectors[7] = handler.closeGame.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_proofCount_matchesProvers() public view {
        for (uint256 i; i < handler.gameCount(); i++) {
            AggregateVerifier game = handler.games(i);
            AggregateVerifier_Handler.GameModel memory model = handler.modelFor(game);
            assertEq(game.teeProver(), model.teeProver, "incorrect TEE prover");
            assertEq(game.zkProver(), model.zkProver, "incorrect ZK prover");
            assertEq(
                game.counteredByIntermediateRootIndexPlusOne(),
                model.challengedIndexPlusOne,
                "incorrect challenge index"
            );
            uint256 count = (model.teeProver == address(0) ? 0 : 1) + (model.zkProver == address(0) ? 0 : 1);
            assertEq(game.proofCount(), count, "proof count must match occupied prover slots");
        }
    }

    function invariant_status_staysResolved() public view {
        for (uint256 i; i < handler.gameCount(); i++) {
            AggregateVerifier game = handler.games(i);
            GameStatus status = game.status();
            GameStatus terminalStatus = handler.modelFor(game).terminalStatus;
            assertEq(uint8(status), uint8(terminalStatus), "terminal status must not change");
            assertEq(game.resolvedAt().raw(), handler.modelFor(game).resolvedAt, "resolution timestamp changed");
        }
    }

    function invariant_bond_paysOnceToRecipient() public view {
        for (uint256 i; i < handler.gameCount(); i++) {
            AggregateVerifier game = handler.games(i);
            AggregateVerifier_Handler.GameModel memory model = handler.modelFor(game);
            assertEq(game.bondRecipient(), model.recipient, "incorrect bond recipient");
            assertFalse(game.bondClaimed() && !game.bondUnlocked(), "claim must follow unlock");
            assertEq(game.bondUnlocked(), model.unlockedAt != 0, "incorrect bond unlock flag");
            assertEq(model.payouts, game.bondClaimed() ? 1 : 0, "bond must pay exactly once when claimed");
            uint256 paid = game.bondClaimed() ? handler.FUNDED_BOND() : 0;
            bool creatorRecipient = model.recipient == game.gameCreator();
            assertEq(model.creatorPaid, creatorRecipient ? paid : 0, "incorrect creator payout");
            assertEq(model.zkPaid, creatorRecipient ? 0 : paid, "incorrect challenger payout");
            assertEq(model.teePaid, 0, "unexpected TEE payout");
        }
    }

    function invariant_defenderWins_hasNoCounterOrLosingParent() public view {
        for (uint256 i; i < handler.gameCount(); i++) {
            AggregateVerifier game = handler.games(i);
            if (game.status() != GameStatus.DEFENDER_WINS) continue;
            assertEq(game.counteredByIntermediateRootIndexPlusOne(), 0, "defender won an active challenge");
            address parent = game.parentAddress();
            if (parent != address(game.anchorStateRegistry())) {
                assertEq(uint8(AggregateVerifier(parent).status()), uint8(GameStatus.DEFENDER_WINS), "invalid parent");
            }
        }
    }

    function invariant_anchor_changesOnlyOnEligibleClose() public view {
        IDisputeGame anchor = handler.games(0).anchorStateRegistry().anchorGame();
        assertEq(address(anchor), address(handler.expectedAnchor()), "anchor changed outside an eligible close");
    }

    function invariant_expectedResolution_matchesDeadlineModel() public view {
        for (uint256 i; i < handler.gameCount(); i++) {
            AggregateVerifier game = handler.games(i);
            assertEq(game.expectedResolution().raw(), handler.modelFor(game).deadline, "incorrect resolution deadline");
        }
    }
}
