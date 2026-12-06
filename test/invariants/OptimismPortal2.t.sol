// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { IAggregateVerifier } from "interfaces/L1/proofs/IAggregateVerifier.sol";
import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { Constants } from "src/libraries/Constants.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Types } from "src/libraries/Types.sol";
import { GameStatus, GameType } from "src/libraries/bridge/Types.sol";
import { Claim } from "src/libraries/bridge/LibUDT.sol";
import { OptimismPortal2_TestInit } from "test/L1/OptimismPortal2.t.sol";

/// @notice Withdrawal target that verifies `l2Sender` and attempts to reenter `OptimismPortal2` during finalization.
contract ReentrantWithdrawalTarget {
    IOptimismPortal2 private immutable _portal;
    address private immutable _expectedSender;
    Types.WithdrawalTransaction private _reenterTx;
    address private _proofSubmitter;
    bool private _reenterTxSet;

    bool public badL2Sender;
    bool public reentrancySucceeded;
    bool public unexpectedReentrancyRevert;

    constructor(IOptimismPortal2 _portalProxy, address _l2Sender) {
        _portal = _portalProxy;
        _expectedSender = _l2Sender;
    }

    function setReenterTx(Types.WithdrawalTransaction calldata _tx, address _submitter) external {
        _reenterTx = _tx;
        _proofSubmitter = _submitter;
        _reenterTxSet = true;
    }

    receive() external payable {
        _onCallback();
    }

    fallback() external payable {
        _onCallback();
    }

    function _onCallback() private {
        if (_portal.l2Sender() != _expectedSender) badL2Sender = true;
        if (_reenterTxSet) {
            try _portal.finalizeWithdrawalTransactionExternalProof(_reenterTx, _proofSubmitter) {
                reentrancySucceeded = true;
            } catch (bytes memory reason) {
                if (reason.length < 4 || bytes4(reason) != IOptimismPortal2.OptimismPortal_NoReentrancy.selector) {
                    unexpectedReentrancyRevert = true;
                }
            }
        }
    }
}

contract OptimismPortal2_Invariant_Harness {
    struct Withdrawal {
        Types.WithdrawalTransaction transaction;
        Types.OutputRootProof outputRootProof;
        bytes[] withdrawalProof;
        bytes32 hash;
        bytes32 outputRoot;
        bool expectsEthTransfer;
    }

    struct GameRef {
        IAggregateVerifier game;
        uint256 index;
    }

    struct GhostProof {
        IDisputeGame game;
        uint64 timestamp;
    }

    uint256 private constant MAX_GAMES = 24;
    uint256 private constant RETIREMENT_GAME_HEADROOM = 4;
    address private constant UNAUTHORIZED = address(0xBAD);
    address public constant ALT_SUBMITTER = address(0x50B1);

    Vm private immutable _vm;
    IOptimismPortal2 private immutable _portal;
    ISystemConfig private immutable _config;
    IAnchorStateRegistry private immutable _registry;
    IDisputeGameFactory private immutable _factory;
    GameType private immutable _respectedGameType;
    uint256 private immutable _proposedBlockNumber;
    uint256 private immutable _proofMaturityDelay;
    uint256 private immutable _finalityDelay;
    uint256 private immutable _pauseExpiry;
    uint32 private immutable _maxResourceLimit;

    Withdrawal[] private _withdrawals;
    mapping(uint256 => GameRef[]) private _games;
    uint256 private _totalGames;
    uint256 private _gameSalt;
    uint256 private _trackedPauseTimestamp;
    mapping(IDisputeGame => bool) private _blacklisted;
    mapping(IDisputeGame => bool) private _respectedGame;
    mapping(bytes32 => mapping(address => GhostProof)) private _ghostProven;

    mapping(bytes32 => uint256) public finalizeCount;
    mapping(bytes32 => uint256) public ghostSubmitterCount;
    uint64 public trackedRetirementTimestamp;
    uint256 public deposited;
    uint256 public withdrawn;
    string public failureReason;

    constructor(
        Vm _cheatcodes,
        IOptimismPortal2 _portalProxy,
        ISystemConfig _systemConfig,
        IAnchorStateRegistry _asr,
        IDisputeGameFactory _dgf,
        GameType _gameType,
        uint256 _blockNumber,
        uint256 _maturityDelay,
        uint256 _gameFinalityDelay
    ) {
        _vm = _cheatcodes;
        _portal = _portalProxy;
        _config = _systemConfig;
        _registry = _asr;
        _factory = _dgf;
        _respectedGameType = _gameType;
        _proposedBlockNumber = _blockNumber;
        _proofMaturityDelay = _maturityDelay;
        _finalityDelay = _gameFinalityDelay;
        _pauseExpiry = _systemConfig.pauseExpiry();
        _maxResourceLimit = _systemConfig.resourceConfig().maxResourceLimit;
        _trackedPauseTimestamp = _systemConfig.pauseTimestamp();
        trackedRetirementTimestamp = _asr.retirementTimestamp();
        _gameSalt = 100;
    }

    function addWithdrawal(Withdrawal calldata _withdrawal, IAggregateVerifier _game, uint256 _gameIndex) external {
        uint256 index = _withdrawals.length;
        _withdrawals.push(_withdrawal);
        _games[index].push(GameRef(_game, _gameIndex));
        ++_totalGames;
        _respectedGame[_game] = true;
        if (!_registry.isGameRespected(_game)) _fail("addWithdrawal: fixture game not respected");
    }

    function deposit(uint64 _amount, uint8 _mode) external {
        uint256 amount = uint256(_amount) % 1 ether;
        if (address(this).balance < amount) _vm.deal(address(this), amount);
        if (_mode % 3 == 0) {
            _ensureDepositGasHeadroom(21_000);
            try _portal.depositTransaction{ value: amount }(address(0xBEEF), amount, 21_000, false, "") {
                deposited += amount;
            } catch {
                _fail("deposit: depositTransaction unexpectedly reverted");
            }
        } else if (_mode % 3 == 1) {
            _ensureDepositGasHeadroom(100_000);
            (bool ok,) = address(_portal).call{ value: amount }("");
            if (ok) deposited += amount;
            else _fail("deposit: receive unexpectedly reverted");
        } else {
            try _portal.donateETH{ value: amount }() {
                deposited += amount;
            } catch {
                _fail("deposit: donateETH unexpectedly reverted");
            }
        }
    }

    function createGame(uint256 _withdrawalIdx, uint8 _mode) external {
        if (_totalGames >= MAX_GAMES) return;
        uint256 wIdx = _withdrawalIdx % _withdrawals.length;

        // Ensure the new game is created strictly after any retirement timestamp so the run can recover from retire().
        if (block.timestamp <= trackedRetirementTimestamp) {
            _vm.warp(uint256(trackedRetirementTimestamp) + 1);
            _vm.roll(block.number + 1);
            if (_portal.paused() != expectedPaused()) _fail("createGame: pause state disagrees after warp");
        }

        Claim rootClaim = Claim.wrap(_withdrawals[wIdx].outputRoot);
        AggregateVerifier gameImpl = AggregateVerifier(address(_factory.gameImpls(_respectedGameType)));
        uint256 intermediateCount = gameImpl.intermediateOutputRootsCount();
        bytes32[] memory intermediateRoots = new bytes32[](intermediateCount);
        uint256 salt = ++_gameSalt;
        for (uint256 i = 1; i < intermediateCount; i++) {
            intermediateRoots[i - 1] = keccak256(abi.encode(_proposedBlockNumber, i, salt));
        }
        intermediateRoots[intermediateCount - 1] = rootClaim.raw();

        bytes memory extraData =
            abi.encodePacked(_proposedBlockNumber, address(_registry), abi.encodePacked(intermediateRoots));
        bytes memory proof = abi.encodePacked(
            uint8(AggregateVerifier.ProofType.TEE), blockhash(block.number - 1), block.number - 1, bytes32(0)
        );
        bool nonRespected = _mode % 4 == 1;
        if (nonRespected) {
            _vm.prank(_config.guardian());
            try _registry.setRespectedGameType(GameType.wrap(GameType.unwrap(_respectedGameType) + 1)) { }
            catch {
                _fail("createGame: guardian setRespectedGameType reverted");
                return;
            }
        }
        IAggregateVerifier newGame;
        try _factory.createWithInitData{ value: _factory.initBonds(_respectedGameType) }(
            _respectedGameType, rootClaim, extraData, proof
        ) returns (
            IDisputeGame created
        ) {
            newGame = IAggregateVerifier(payable(address(created)));
        } catch {
            if (nonRespected) {
                _vm.prank(_config.guardian());
                try _registry.setRespectedGameType(_respectedGameType) { } catch { }
            }
            _fail("createGame: createWithInitData unexpectedly reverted");
            return;
        }
        if (nonRespected) {
            _vm.prank(_config.guardian());
            try _registry.setRespectedGameType(_respectedGameType) { }
            catch {
                _fail("createGame: guardian restore setRespectedGameType reverted");
            }
        }
        _respectedGame[newGame] = !nonRespected;
        if (_registry.isGameRespected(newGame) != !nonRespected) {
            _fail("createGame: isGameRespected disagrees with model");
        }
        if (_mode % 4 == 0 && !expectedPaused()) {
            try newGame.challenge(
                abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0)), intermediateCount - 1, bytes32(0)
            ) { }
            catch {
                _fail("createGame: challenge unexpectedly reverted");
            }
        }
        _games[wIdx].push(GameRef(newGame, _factory.gameCount() - 1));
        ++_totalGames;
    }

    function prove(uint256 _withdrawalIdx, uint256 _gameIdx, bool _useAltSubmitter, uint8 _probeMode) external {
        uint256 wIdx = _withdrawalIdx % _withdrawals.length;
        Withdrawal storage withdrawal = _withdrawals[wIdx];

        bool mismatchGame = _probeMode % 8 == 6 && _withdrawals.length > 1;
        bool unsafeTarget = _probeMode % 8 == 7;
        uint256 gameOwnerIdx = mismatchGame ? (wIdx + 1) % _withdrawals.length : wIdx;
        GameRef[] storage gameList = _games[gameOwnerIdx];
        GameRef storage gameRef = gameList[_gameIdx % gameList.length];

        Types.WithdrawalTransaction memory txToProve = withdrawal.transaction;
        if (unsafeTarget) txToProve.target = address(_portal);

        bytes4 expectedRevert = _expectedProveRevert(gameRef.game, unsafeTarget, mismatchGame);

        address submitter = _useAltSubmitter ? ALT_SUBMITTER : address(this);
        if (_useAltSubmitter) _vm.prank(ALT_SUBMITTER);
        try _portal.proveWithdrawalTransaction(
            txToProve, gameRef.index, withdrawal.outputRootProof, withdrawal.withdrawalProof
        ) {
            if (expectedRevert != bytes4(0)) {
                _fail("prove: ineligible proof succeeded");
                return;
            }
            _ghostProven[withdrawal.hash][submitter] = GhostProof(gameRef.game, uint64(block.timestamp));
            ++ghostSubmitterCount[withdrawal.hash];
            (IDisputeGame actualGame, uint64 actualTs) = _portal.provenWithdrawals(withdrawal.hash, submitter);
            if (actualGame != gameRef.game || actualTs != uint64(block.timestamp)) {
                _fail("prove: provenWithdrawals disagrees with ghost state");
            }
            if (_portal.numProofSubmitters(withdrawal.hash) != ghostSubmitterCount[withdrawal.hash]) {
                _fail("prove: numProofSubmitters disagrees with ghost state");
            }
        } catch (bytes memory reason) {
            if (expectedRevert == bytes4(0)) {
                _fail("prove: eligible proof unexpectedly reverted");
            } else {
                _assertRevertSelector(reason, expectedRevert, "prove: unexpected revert selector");
            }
        }
    }

    function finalize(uint256 _withdrawalIdx, uint8 _mode) external {
        (uint256 wIdx, bool useAltSubmitter) = _selectFinalizationTarget(_withdrawalIdx, _mode);
        Withdrawal storage withdrawal = _withdrawals[wIdx];
        bytes32 hash = withdrawal.hash;
        address submitter = useAltSubmitter ? ALT_SUBMITTER : address(this);
        bool unsafeTarget = _mode % 16 == 15;

        GhostProof memory ghost = _ghostProven[hash][submitter];
        (IDisputeGame actualGame, uint64 actualTs) = _portal.provenWithdrawals(hash, submitter);
        if (actualGame != ghost.game || actualTs != ghost.timestamp) {
            _fail("finalize: provenWithdrawals disagrees with ghost state");
        }

        bytes4 expectedRevert = _expectedFinalizeRevert(hash, ghost, unsafeTarget);

        Types.WithdrawalTransaction memory txToFinalize = withdrawal.transaction;
        if (unsafeTarget) txToFinalize.target = address(_portal);

        uint256 recipientBalance = txToFinalize.target.balance;
        if (useAltSubmitter) {
            try _portal.finalizeWithdrawalTransactionExternalProof(txToFinalize, ALT_SUBMITTER) {
                _recordFinalization(withdrawal, hash, expectedRevert != bytes4(0), recipientBalance);
            } catch (bytes memory reason) {
                _handleFinalizeRevert(reason, expectedRevert, "finalize: eligible external-proof finalization reverted");
            }
        } else {
            try _portal.finalizeWithdrawalTransaction(txToFinalize) {
                _recordFinalization(withdrawal, hash, expectedRevert != bytes4(0), recipientBalance);
            } catch (bytes memory reason) {
                _handleFinalizeRevert(reason, expectedRevert, "finalize: eligible direct finalization reverted");
            }
        }
    }

    function changePause(uint256 _action) external {
        uint256 action = _action % 4;
        if (action == 3) {
            _expectRevertPause(UNAUTHORIZED, ISystemConfig.SystemConfig_OnlyGuardianOrIncidentResponder.selector);
            _expectRevertExtend(UNAUTHORIZED, ISystemConfig.SystemConfig_OnlyGuardian.selector);
            _expectRevertUnpause(UNAUTHORIZED, ISystemConfig.SystemConfig_OnlyGuardian.selector);
            return;
        }

        bool pausable = _trackedPauseTimestamp == 0;
        if (_config.pausable() != pausable) _fail("changePause: pausable disagrees with model");
        address guardian = _config.guardian();

        if (pausable) {
            if (action == 1) {
                _expectRevertExtend(guardian, ISystemConfig.SystemConfig_NotAlreadyPaused.selector);
            } else {
                _vm.prank(guardian);
                try _config.pause() {
                    _trackedPauseTimestamp = block.timestamp;
                } catch {
                    _fail("changePause: guardian pause unexpectedly reverted");
                }
            }
        } else {
            if (action == 0) {
                _expectRevertPause(guardian, ISystemConfig.SystemConfig_AlreadyPaused.selector);
            } else if (action == 1) {
                _vm.prank(guardian);
                try _config.extend() {
                    _trackedPauseTimestamp = block.timestamp;
                } catch {
                    _fail("changePause: guardian extend unexpectedly reverted");
                }
            } else {
                _vm.prank(guardian);
                try _config.unpause() {
                    _trackedPauseTimestamp = 0;
                } catch {
                    _fail("changePause: guardian unpause unexpectedly reverted");
                }
            }
        }
        if (_config.pauseTimestamp() != _trackedPauseTimestamp) {
            _fail("changePause: pauseTimestamp disagrees with model");
        }
    }

    function invalidateGame(uint256 _withdrawalIdx, uint256 _gameIdx, uint8 _action) external {
        uint256 wIdx = _withdrawalIdx % _withdrawals.length;
        GameRef[] storage gameList = _games[wIdx];
        IAggregateVerifier game = gameList[_gameIdx % gameList.length].game;
        uint256 action = _action % 4;
        if (action == 0) {
            _vm.prank(_config.guardian());
            try _registry.blacklistDisputeGame(game) {
                _blacklisted[game] = true;
                if (!_registry.disputeGameBlacklist(game)) {
                    _fail("invalidateGame: disputeGameBlacklist disagrees with model");
                }
            } catch {
                _fail("invalidateGame: guardian blacklistDisputeGame reverted");
            }
        } else if (action == 1) {
            // Preserve headroom so retirement can always be followed by fresh post-retirement games.
            if (_totalGames + RETIREMENT_GAME_HEADROOM > MAX_GAMES) return;
            _vm.prank(_config.guardian());
            try _registry.updateRetirementTimestamp() {
                trackedRetirementTimestamp = uint64(block.timestamp);
                if (_registry.retirementTimestamp() != trackedRetirementTimestamp) {
                    _fail("invalidateGame: retirementTimestamp disagrees with model");
                }
            } catch {
                _fail("invalidateGame: guardian updateRetirementTimestamp reverted");
            }
        } else if (action == 2) {
            _vm.prank(UNAUTHORIZED);
            try _registry.blacklistDisputeGame(game) {
                _fail("invalidateGame: unauthorized blacklistDisputeGame succeeded");
            } catch (bytes memory reason) {
                _assertRevertSelector(
                    reason,
                    IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "invalidateGame: unexpected blacklist revert"
                );
            }
        } else {
            _vm.prank(UNAUTHORIZED);
            try _registry.updateRetirementTimestamp() {
                _fail("invalidateGame: unauthorized updateRetirementTimestamp succeeded");
            } catch (bytes memory reason) {
                _assertRevertSelector(
                    reason,
                    IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "invalidateGame: unexpected retirement revert"
                );
            }
            _vm.prank(UNAUTHORIZED);
            try _registry.setRespectedGameType(GameType.wrap(GameType.unwrap(_respectedGameType) + 1)) {
                _fail("invalidateGame: unauthorized setRespectedGameType succeeded");
            } catch (bytes memory reason) {
                _assertRevertSelector(
                    reason,
                    IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "invalidateGame: unexpected setRespectedGameType revert"
                );
            }
        }
    }

    function resolve(uint256 _withdrawalIdx, uint256 _gameIdx) external {
        uint256 wIdx = _withdrawalIdx % _withdrawals.length;
        GameRef[] storage gameList = _games[wIdx];
        IAggregateVerifier game = gameList[_gameIdx % gameList.length].game;
        try game.resolve() { } catch { }
    }

    function warp(uint256 _withdrawalIdx, uint256 _gameIdx, uint8 _mode, uint32 _delta) external {
        uint256 nextTime = _nextWarpTimestamp(block.timestamp, _withdrawalIdx, _gameIdx, _mode, _delta);
        _vm.warp(nextTime);
        _vm.roll(block.number + 1);
        if (_portal.paused() != expectedPaused()) _fail("warp: pause state disagrees with model");
    }

    function ghostProven(bytes32 _hash, address _submitter) external view returns (IDisputeGame, uint64) {
        GhostProof storage proof = _ghostProven[_hash][_submitter];
        return (proof.game, proof.timestamp);
    }

    function expectedPaused() public view returns (bool) {
        return _trackedPauseTimestamp != 0 && block.timestamp < _trackedPauseTimestamp + _pauseExpiry;
    }

    function _fail(string memory _reason) private {
        if (bytes(failureReason).length == 0) failureReason = _reason;
    }

    function _assertRevertSelector(bytes memory _reason, bytes4 _expected, string memory _msg) private {
        if (_reason.length < 4 || bytes4(_reason) != _expected) _fail(_msg);
    }

    function _ensureDepositGasHeadroom(uint64 _gasLimit) private {
        (, uint64 prevBoughtGas, uint64 prevBlockNum) = _portal.params();
        if (prevBlockNum == block.number && uint256(prevBoughtGas) + _gasLimit > _maxResourceLimit) {
            _vm.roll(block.number + 1);
        }
    }

    function _handleFinalizeRevert(bytes memory _reason, bytes4 _expectedRevert, string memory _unexpectedMsg) private {
        if (_expectedRevert == bytes4(0)) {
            _fail(_unexpectedMsg);
        } else {
            _assertRevertSelector(_reason, _expectedRevert, "finalize: unexpected revert selector");
        }
    }

    function _expectedProveRevert(
        IDisputeGame _game,
        bool _unsafeTarget,
        bool _mismatchGame
    )
        private
        view
        returns (bytes4)
    {
        if (expectedPaused()) return IOptimismPortal2.OptimismPortal_CallPaused.selector;
        if (_unsafeTarget) return IOptimismPortal2.OptimismPortal_BadTarget.selector;
        if (_blacklisted[_game] || _game.createdAt().raw() <= trackedRetirementTimestamp) {
            return IOptimismPortal2.OptimismPortal_ImproperDisputeGame.selector;
        }
        if (!_respectedGame[_game] || _game.status() == GameStatus.CHALLENGER_WINS) {
            return IOptimismPortal2.OptimismPortal_InvalidDisputeGame.selector;
        }
        if (block.timestamp <= _game.createdAt().raw()) {
            return IOptimismPortal2.OptimismPortal_InvalidProofTimestamp.selector;
        }
        if (_mismatchGame) return IOptimismPortal2.OptimismPortal_InvalidOutputRootProof.selector;
        return bytes4(0);
    }

    function _expectedFinalizeRevert(
        bytes32 _hash,
        GhostProof memory _ghost,
        bool _unsafeTarget
    )
        private
        view
        returns (bytes4)
    {
        if (expectedPaused()) return IOptimismPortal2.OptimismPortal_CallPaused.selector;
        if (_unsafeTarget) return IOptimismPortal2.OptimismPortal_BadTarget.selector;
        if (finalizeCount[_hash] > 0) return IOptimismPortal2.OptimismPortal_AlreadyFinalized.selector;
        if (_ghost.timestamp == 0) return IOptimismPortal2.OptimismPortal_Unproven.selector;
        if (_ghost.timestamp <= _ghost.game.createdAt().raw()) {
            return IOptimismPortal2.OptimismPortal_InvalidProofTimestamp.selector;
        }
        if (block.timestamp <= uint256(_ghost.timestamp) + _proofMaturityDelay) {
            return IOptimismPortal2.OptimismPortal_ProofNotOldEnough.selector;
        }
        if (
            _blacklisted[_ghost.game] || _ghost.game.createdAt().raw() <= trackedRetirementTimestamp
                || !_respectedGame[_ghost.game] || _ghost.game.resolvedAt().raw() == 0
                || _ghost.game.status() != GameStatus.DEFENDER_WINS
                || block.timestamp - _ghost.game.resolvedAt().raw() <= _finalityDelay
        ) {
            return IOptimismPortal2.OptimismPortal_InvalidRootClaim.selector;
        }
        return bytes4(0);
    }

    function _expectRevertPause(address _caller, bytes4 _selector) private {
        _vm.prank(_caller);
        try _config.pause() {
            _fail("changePause: invalid pause succeeded");
        } catch (bytes memory reason) {
            _assertRevertSelector(reason, _selector, "changePause: unexpected pause revert");
        }
    }

    function _expectRevertExtend(address _caller, bytes4 _selector) private {
        _vm.prank(_caller);
        try _config.extend() {
            _fail("changePause: invalid extend succeeded");
        } catch (bytes memory reason) {
            _assertRevertSelector(reason, _selector, "changePause: unexpected extend revert");
        }
    }

    function _expectRevertUnpause(address _caller, bytes4 _selector) private {
        _vm.prank(_caller);
        try _config.unpause() {
            _fail("changePause: invalid unpause succeeded");
        } catch (bytes memory reason) {
            _assertRevertSelector(reason, _selector, "changePause: unexpected unpause revert");
        }
    }

    function _recordFinalization(
        Withdrawal storage _withdrawal,
        bytes32 _hash,
        bool _forbidden,
        uint256 _recipientBalanceBefore
    )
        private
    {
        ++finalizeCount[_hash];
        if (_forbidden) {
            _fail("finalize: ineligible withdrawal finalized");
            return;
        }
        uint256 expectedDelta = _withdrawal.expectsEthTransfer ? _withdrawal.transaction.value : 0;
        if (
            _withdrawal.transaction.target.balance < _recipientBalanceBefore
                || _withdrawal.transaction.target.balance - _recipientBalanceBefore != expectedDelta
        ) {
            _fail("finalize: recipient received unexpected ETH amount");
        }
        withdrawn += expectedDelta;
    }

    function _selectFinalizationTarget(uint256 _withdrawalIdx, uint8 _mode) private view returns (uint256, bool) {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;
        uint256 mode = _mode % 4;

        if (mode == 0) return (start, true);
        if (mode == 1) {
            // If the current timestamp sits on an exact maturity or finality-delay boundary, probe that withdrawal.
            for (uint256 i; i < count; i++) {
                uint256 idx = (start + i) % count;
                bytes32 hash = _withdrawals[idx].hash;
                if (finalizeCount[hash] > 0) continue;
                for (uint256 s; s < 2; s++) {
                    address submitter = s == 0 ? address(this) : ALT_SUBMITTER;
                    GhostProof storage proof = _ghostProven[hash][submitter];
                    if (proof.timestamp == 0) continue;
                    uint64 resolvedAt = proof.game.resolvedAt().raw();
                    if (
                        uint256(proof.timestamp) + _proofMaturityDelay == block.timestamp
                            || (resolvedAt != 0 && uint256(resolvedAt) + _finalityDelay == block.timestamp)
                    ) {
                        return (idx, s == 1);
                    }
                }
            }
        }
        if (mode == 2) {
            if (_ghostProven[_withdrawals[start].hash][ALT_SUBMITTER].timestamp != 0) return (start, true);
        }
        return (start, false);
    }

    function _nextWarpTimestamp(
        uint256 _now,
        uint256 _withdrawalIdx,
        uint256 _gameIdx,
        uint8 _mode,
        uint32 _delta
    )
        private
        view
        returns (uint256)
    {
        uint256 mode = _mode % 8;
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;

        if (mode == 0 || mode == 1) {
            address firstSubmitter = (_delta >> 1) % 2 == 0 ? address(this) : ALT_SUBMITTER;
            address secondSubmitter = firstSubmitter == address(this) ? ALT_SUBMITTER : address(this);
            for (uint256 i; i < count; i++) {
                bytes32 hash = _withdrawals[(start + i) % count].hash;
                uint64 proofTs = _ghostProven[hash][firstSubmitter].timestamp;
                if (proofTs == 0) proofTs = _ghostProven[hash][secondSubmitter].timestamp;
                if (proofTs != 0) {
                    uint256 boundary = uint256(proofTs) + _proofMaturityDelay + (_delta % 4 == 0 ? 1 : 0);
                    if (boundary > _now) return boundary;
                }
            }
        } else if (mode == 2 || mode == 3) {
            for (uint256 i; i < count; i++) {
                GameRef[] storage gameList = _games[(start + i) % count];
                uint256 gameStart = _gameIdx % gameList.length;
                for (uint256 j; j < gameList.length; j++) {
                    uint64 resolvedAt = gameList[(gameStart + j) % gameList.length].game.resolvedAt().raw();
                    if (resolvedAt != 0) {
                        uint256 boundary = uint256(resolvedAt) + _finalityDelay + (_delta % 4 == 0 ? 1 : 0);
                        if (boundary > _now) return boundary;
                    }
                }
            }
        } else if (mode == 4) {
            for (uint256 i; i < count; i++) {
                GameRef[] storage gameList = _games[(start + i) % count];
                uint256 gameStart = _gameIdx % gameList.length;
                for (uint256 j; j < gameList.length; j++) {
                    uint64 expectedRes = gameList[(gameStart + j) % gameList.length].game.expectedResolution().raw();
                    if (expectedRes != type(uint64).max && uint256(expectedRes) + 1 > _now) {
                        return uint256(expectedRes) + 1;
                    }
                }
            }
        } else if (mode == 5) {
            if (_trackedPauseTimestamp != 0) {
                uint256 expiry = _trackedPauseTimestamp + _pauseExpiry;
                uint256 boundary = _delta % 3 == 0 ? expiry - 1 : expiry;
                if (boundary > _now) return boundary;
            }
        } else if (mode == 6) {
            return _now + 1 + (_delta % 2 hours);
        }

        return _now + 1 + (_delta % 10 days);
    }
}

contract OptimismPortal2_Invariant_Test is OptimismPortal2_TestInit {
    OptimismPortal2_Invariant_Harness private _handler;
    ReentrantWithdrawalTarget private _reentrantTarget;
    bytes32[] private _withdrawalHashes;
    uint256 private _initialBalance;
    uint256 private _expectedProofMaturityDelay;
    uint256 private _expectedFinalityDelay;

    function setUp() public override {
        skipIfForkTest("OptimismPortal2 invariant requires a local deployment");
        super.setUp();
        vm.deal(address(optimismPortal2), 100 ether);
        _expectedProofMaturityDelay = deploy.cfg().proofMaturityDelaySeconds();
        _expectedFinalityDelay = deploy.cfg().disputeGameFinalityDelaySeconds();
        assertGt(_expectedProofMaturityDelay, 0, "proof maturity delay is zero");
        assertGt(_expectedFinalityDelay, 0, "dispute game finality delay is zero");
        assertGt(systemConfig.pauseExpiry(), 0, "pause expiry is zero");
        _handler = new OptimismPortal2_Invariant_Harness(
            vm,
            optimismPortal2,
            systemConfig,
            anchorStateRegistry,
            disputeGameFactory,
            respectedGameType,
            _proposedBlockNumber,
            _expectedProofMaturityDelay,
            _expectedFinalityDelay
        );
        vm.deal(address(_handler), 1_000 ether);
        _initialBalance = address(optimismPortal2).balance;

        // 0: Ready-to-finalize EOA withdrawal (proven & mature against a resolved DEFENDER_WINS game).
        _addWithdrawal(
            OptimismPortal2_Invariant_Harness.Withdrawal(
                _defaultTx, _outputRootProof, _withdrawalProof, Hashing.hashWithdrawal(_defaultTx), _outputRoot, true
            ),
            game,
            _proposedGameIndex,
            true
        );

        // 1: Unproven withdrawal (1 ETH) against a resolved, airgap-cleared game so unproven finalization and the
        // proof-maturity delay boundary are isolated once proven.
        IAggregateVerifier unprovenGame = _addWithdrawalWithNewGame(bob, 1, 1 ether, 100_000, true, false);

        // 2: Reentering target that asserts l2Sender and attempts cross-withdrawal reentrancy against withdrawal 0.
        _reentrantTarget = new ReentrantWithdrawalTarget(optimismPortal2, _defaultTx.sender);
        _reentrantTarget.setReenterTx(_defaultTx, address(_handler));
        IAggregateVerifier reentrantGame =
            _addWithdrawalWithNewGame(address(_reentrantTarget), 2, 0.5 ether, 200_000, true, true);

        // 3: Rejecting target (0.25 ETH, proven & mature) whose game resolves at t_start to isolate the finality delay.
        IAggregateVerifier rejectingTargetGame =
            _addWithdrawalWithNewGame(address(_handler), 3, 0.25 ether, 100_000, false, true);

        // 4: Challenged game that resolves to CHALLENGER_WINS; can still recover via createGame + re-prove.
        IAggregateVerifier challengedGame = _addWithdrawalWithNewGame(bob, 4, 0.1 ether, 100_000, true, true);
        challengedGame.challenge(
            abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0)),
            challengedGame.intermediateOutputRootsCount() - 1,
            bytes32(0)
        );

        // Resolve W0, W1, and W2 before the maturity+airgap warp, then resolve W3 right at t_start so W3 starts
        // inside its finality-delay airgap while W4 stays unresolved to exercise CHALLENGER_WINS resolution.
        vm.warp(rejectingTargetGame.expectedResolution().raw() + 1);
        assertEq(uint256(game.resolve()), uint256(GameStatus.DEFENDER_WINS));
        assertEq(uint256(unprovenGame.resolve()), uint256(GameStatus.DEFENDER_WINS));
        assertEq(uint256(reentrantGame.resolve()), uint256(GameStatus.DEFENDER_WINS));
        vm.warp(
            block.timestamp + optimismPortal2.proofMaturityDelaySeconds()
                + optimismPortal2.disputeGameFinalityDelaySeconds() + 1
        );
        assertEq(uint256(rejectingTargetGame.resolve()), uint256(GameStatus.DEFENDER_WINS));

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = _handler.deposit.selector;
        selectors[1] = _handler.createGame.selector;
        selectors[2] = _handler.prove.selector;
        selectors[3] = _handler.finalize.selector;
        selectors[4] = _handler.changePause.selector;
        selectors[5] = _handler.invalidateGame.selector;
        selectors[6] = _handler.resolve.selector;
        selectors[7] = _handler.warp.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    /// @custom:invariant Withdrawals never replay, proofs and finalizations enforce eligibility against independent
    ///                   ghost state, `l2Sender` and reentrancy are protected, and ETH balances reconcile exactly.
    function invariant_optimismPortal2() external view {
        string memory failure = _handler.failureReason();
        assertTrue(bytes(failure).length == 0, failure);

        assertEq(
            optimismPortal2.proofMaturityDelaySeconds(), _expectedProofMaturityDelay, "proof maturity delay changed"
        );
        assertEq(optimismPortal2.disputeGameFinalityDelaySeconds(), _expectedFinalityDelay, "finality delay changed");
        assertEq(optimismPortal2.paused(), _handler.expectedPaused(), "portal pause state disagrees with model");
        assertEq(
            anchorStateRegistry.retirementTimestamp(),
            _handler.trackedRetirementTimestamp(),
            "retirement timestamp disagrees with model"
        );

        assertEq(optimismPortal2.l2Sender(), Constants.DEFAULT_L2_SENDER, "L2 sender not reset");
        assertFalse(_reentrantTarget.badL2Sender(), "L2 sender mismatch during withdrawal callback");
        assertFalse(_reentrantTarget.reentrancySucceeded(), "reentrant finalization succeeded");
        assertFalse(
            _reentrantTarget.unexpectedReentrancyRevert(), "reentrant finalization reverted with wrong error selector"
        );

        assertEq(
            address(optimismPortal2).balance,
            _initialBalance + _handler.deposited() - _handler.withdrawn(),
            "portal balance disagrees with transfers"
        );

        for (uint256 i; i < _withdrawalHashes.length; i++) {
            bytes32 hash = _withdrawalHashes[i];
            uint256 count = _handler.finalizeCount(hash);
            assertLe(count, 1, "withdrawal finalized more than once");
            assertEq(optimismPortal2.finalizedWithdrawals(hash), count == 1, "finalized flag disagrees with handler");
        }
    }

    function afterInvariant() external view {
        address altSubmitter = _handler.ALT_SUBMITTER();
        for (uint256 i; i < _withdrawalHashes.length; i++) {
            bytes32 hash = _withdrawalHashes[i];
            assertEq(
                optimismPortal2.numProofSubmitters(hash),
                _handler.ghostSubmitterCount(hash),
                "numProofSubmitters disagrees with model"
            );
            _assertGhostProof(hash, address(_handler));
            _assertGhostProof(hash, altSubmitter);
        }
    }

    function _assertGhostProof(bytes32 _hash, address _submitter) private view {
        (IDisputeGame actualGame, uint64 actualTs) = optimismPortal2.provenWithdrawals(_hash, _submitter);
        (IDisputeGame ghostGame, uint64 ghostTs) = _handler.ghostProven(_hash, _submitter);
        assertEq(address(actualGame), address(ghostGame), "proven game disagrees with model");
        assertEq(actualTs, ghostTs, "proof timestamp disagrees with model");
    }

    function _addWithdrawalWithNewGame(
        address _target,
        uint256 _nonce,
        uint256 _value,
        uint256 _gasLimit,
        bool _expectsEthTransfer,
        bool _proveNow
    )
        private
        returns (IAggregateVerifier)
    {
        Types.WithdrawalTransaction memory transaction = _defaultTx;
        transaction.nonce = _nonce;
        transaction.target = _target;
        transaction.value = _value;
        transaction.gasLimit = _gasLimit;
        (bytes32 stateRoot, bytes32 storageRoot, bytes32 outputRoot,, bytes[] memory proof) =
            ffi.getProveWithdrawalTransactionInputs(transaction);
        IAggregateVerifier disputeGame = _createDisputeGame(Claim.wrap(outputRoot), _nonce);
        _addWithdrawal(
            OptimismPortal2_Invariant_Harness.Withdrawal(
                transaction,
                Types.OutputRootProof({
                    version: bytes32(0),
                    stateRoot: stateRoot,
                    messagePasserStorageRoot: storageRoot,
                    latestBlockhash: bytes32(0)
                }),
                proof,
                Hashing.hashWithdrawal(transaction),
                outputRoot,
                _expectsEthTransfer
            ),
            disputeGame,
            disputeGameFactory.gameCount() - 1,
            _proveNow
        );
        return disputeGame;
    }

    function _addWithdrawal(
        OptimismPortal2_Invariant_Harness.Withdrawal memory _withdrawal,
        IAggregateVerifier _game,
        uint256 _gameIndex,
        bool _proveNow
    )
        private
    {
        _handler.addWithdrawal(_withdrawal, _game, _gameIndex);
        _withdrawalHashes.push(_withdrawal.hash);
        if (_proveNow) {
            vm.warp(block.timestamp + 1);
            _handler.prove(_withdrawalHashes.length - 1, 0, false, 0);
            (IDisputeGame provenGame,) = optimismPortal2.provenWithdrawals(_withdrawal.hash, address(_handler));
            assertEq(address(provenGame), address(_game), "fixture withdrawal was not proven");
        }
    }
}
