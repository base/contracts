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

/// @notice Withdrawal target that rejects every call so finalization records `success = false` and keeps ETH in portal.
contract RejectingWithdrawalTarget {
    fallback() external payable {
        revert();
    }
}

/// @notice Withdrawal target that verifies `l2Sender` and attempts cross-withdrawal and self-reentrancy on callback.
contract ReentrantWithdrawalTarget {
    IOptimismPortal2 private immutable _portal;
    address private immutable _expectedSender;
    Types.WithdrawalTransaction private _crossTx;
    Types.WithdrawalTransaction private _selfTx;
    address private _proofSubmitter;
    bool private _reenterConfigured;

    bool public badL2Sender;
    bool public reentrancySucceeded;
    bool public unexpectedReentrancyRevert;

    constructor(IOptimismPortal2 _portalProxy, address _l2Sender) {
        _portal = _portalProxy;
        _expectedSender = _l2Sender;
    }

    function setReenterTxs(
        Types.WithdrawalTransaction calldata _crossWithdrawal,
        Types.WithdrawalTransaction calldata _selfWithdrawal,
        address _submitter
    )
        external
    {
        _crossTx = _crossWithdrawal;
        _selfTx = _selfWithdrawal;
        _proofSubmitter = _submitter;
        _reenterConfigured = true;
    }

    receive() external payable {
        if (_portal.l2Sender() != _expectedSender) badL2Sender = true;
        if (_reenterConfigured) {
            _tryReenter(_crossTx);
            _tryReenter(_selfTx);
        }
    }

    function _tryReenter(Types.WithdrawalTransaction storage _tx) private {
        try _portal.finalizeWithdrawalTransactionExternalProof(_tx, _proofSubmitter) {
            reentrancySucceeded = true;
        } catch (bytes memory reason) {
            if (reason.length < 4 || bytes4(reason) != IOptimismPortal2.OptimismPortal_NoReentrancy.selector) {
                unexpectedReentrancyRevert = true;
            }
        }
    }
}

/// @title OptimismPortal2_Withdrawal_Harness
/// @notice Stateful handler driving `OptimismPortal2`, `SystemConfig`, `AnchorStateRegistry`, and `DisputeGameFactory`.
/// @dev Designed for `fail-on-revert = true`: every transition assertion reverts immediately via `require`.
contract OptimismPortal2_Withdrawal_Harness {
    enum GuardianOp {
        Pause,
        Extend,
        Unpause,
        Blacklist,
        Retire,
        ToggleRespectedGameType
    }

    enum DelegationState {
        Rejecting,
        Accepting,
        Cleared
    }

    struct Withdrawal {
        Types.WithdrawalTransaction transaction;
        Types.OutputRootProof outputRootProof;
        bytes[] withdrawalProof;
        bytes32 hash;
        bytes32 outputRoot;
        bool expectsEthTransfer;
        bool isDelegatedTarget;
    }

    struct GameRef {
        IAggregateVerifier game;
        uint256 index;
    }

    struct GhostProof {
        IDisputeGame game;
        uint64 timestamp;
    }

    uint256 private constant MAX_GAMES_PER_WITHDRAWAL = 8;
    bytes32 private constant WITHDRAWAL_PROVEN_TOPIC = keccak256("WithdrawalProven(bytes32,address,address)");
    bytes32 private constant WITHDRAWAL_PROVEN_EXT1_TOPIC = keccak256("WithdrawalProvenExtension1(bytes32,address)");
    bytes32 private constant WITHDRAWAL_FINALIZED_TOPIC = keccak256("WithdrawalFinalized(bytes32,bool)");

    address public constant ALT_SUBMITTER = address(0x50B1);
    address private constant REJECTING_DELEGATE = address(0xD77021);
    address private constant ACCEPTING_DELEGATE = address(0xD77022);

    uint256 private constant FAULT_PAUSED = 1 << 0;
    uint256 private constant FAULT_IMPROPER_GAME = 1 << 1;
    uint256 private constant FAULT_INVALID_GAME = 1 << 2;
    uint256 private constant FAULT_INVALID_PROOF_TS = 1 << 3;
    uint256 private constant FAULT_ALREADY_FINALIZED = 1 << 4;
    uint256 private constant FAULT_UNPROVEN = 1 << 5;
    uint256 private constant FAULT_PROOF_NOT_OLD_ENOUGH = 1 << 6;
    uint256 private constant FAULT_INVALID_ROOT_CLAIM = 1 << 7;
    uint256 private constant FAULT_DELEGATED_CALL_FAILED = 1 << 8;

    Vm private immutable _vm;
    IOptimismPortal2 private immutable _portal;
    ISystemConfig private immutable _config;
    IAnchorStateRegistry private immutable _registry;
    IDisputeGameFactory private immutable _factory;
    GameType private immutable _baseGameType;
    uint256 private immutable _proposedBlockNumber;
    uint256 private immutable _proofMaturityDelay;
    uint256 private immutable _finalityDelay;
    uint256 private immutable _pauseExpiry;
    uint32 private immutable _maxResourceLimit;
    address private immutable _delegatedTarget;

    Withdrawal[] private _withdrawals;
    mapping(uint256 => GameRef[]) private _games;
    uint256 private _gameSalt;
    uint256 private _trackedPauseTimestamp;
    DelegationState private _delegationState;
    mapping(IDisputeGame => bool) private _blacklisted;
    mapping(IDisputeGame => bool) private _respectedGame;
    mapping(bytes32 => mapping(address => GhostProof)) private _ghostProven;

    mapping(bytes32 => uint256) public finalizeCount;
    mapping(bytes32 => uint256) public ghostSubmitterCount;
    GameType public trackedRespectedGameType;
    uint64 public trackedRetirementTimestamp;
    uint256 public deposited;
    uint256 public withdrawn;

    constructor(
        Vm _cheatcodes,
        IOptimismPortal2 _portalProxy,
        ISystemConfig _systemConfig,
        IAnchorStateRegistry _asr,
        IDisputeGameFactory _dgf,
        GameType _gameType,
        uint256 _blockNumber,
        uint256 _maturityDelay,
        uint256 _gameFinalityDelay,
        address _delegatedEoa
    ) {
        _vm = _cheatcodes;
        _portal = _portalProxy;
        _config = _systemConfig;
        _registry = _asr;
        _factory = _dgf;
        _baseGameType = _gameType;
        _proposedBlockNumber = _blockNumber;
        _proofMaturityDelay = _maturityDelay;
        _finalityDelay = _gameFinalityDelay;
        _pauseExpiry = _systemConfig.pauseExpiry();
        _maxResourceLimit = _systemConfig.resourceConfig().maxResourceLimit;
        _delegatedTarget = _delegatedEoa;

        _trackedPauseTimestamp = _systemConfig.pauseTimestamp();
        trackedRespectedGameType = _asr.respectedGameType();
        trackedRetirementTimestamp = _asr.retirementTimestamp();
        _gameSalt = 100;

        // Minimal EIP-7702 delegate bytecodes: INVALID (reject) and STOP (accept).
        _vm.etch(REJECTING_DELEGATE, hex"fe");
        _vm.etch(ACCEPTING_DELEGATE, hex"00");
        _applyDelegation(DelegationState.Rejecting);
    }

    function addWithdrawal(Withdrawal calldata _withdrawal, IAggregateVerifier _game, uint256 _gameIndex) external {
        uint256 index = _withdrawals.length;
        _withdrawals.push(_withdrawal);
        _games[index].push(GameRef({ game: _game, index: _gameIndex }));
        _respectedGame[_game] = true;
        require(_registry.isGameRespected(_game), "addWithdrawal: fixture game not respected");
    }

    function fundPortal(uint64 _amount, bool _viaDeposit) external {
        // Cap per-call funding below W5 (0.3 ETH) and W1 (1 ETH) so early calls exercise underfunded finalizations
        // while cumulative inflows still fund full ETH transfers later in the sequence.
        uint256 amount = uint256(_amount) % 0.25 ether;
        if (address(this).balance < amount) _vm.deal(address(this), amount);

        (, uint64 boughtGas, uint64 blockNum) = _portal.params();
        bool canDeposit = _viaDeposit && (blockNum < block.number || uint256(boughtGas) + 21_000 <= _maxResourceLimit);
        if (canDeposit) {
            _vm.fee(1_000_000 gwei);
            _portal.depositTransaction{ value: amount }(address(0xBEEF), amount, 21_000, false, "");
        } else {
            _vm.recordLogs();
            _portal.donateETH{ value: amount }();
            require(_vm.getRecordedLogs().length == 0, "fundPortal: donateETH emitted unexpected log");
        }
        deposited += amount;
    }

    function createGame(uint256 _withdrawalIdx, bool _challenge) external {
        // Allow occasional same-block creation at retirementTimestamp to probe the `<=` boundary.
        if (block.timestamp <= trackedRetirementTimestamp && (_withdrawalIdx & 3) != 0) return;

        uint256 wIdx = _selectCreateGameWithdrawal(_withdrawalIdx);
        GameRef[] storage gameList = _games[wIdx];
        uint256 slot = _findGameSlot(gameList);
        if (slot == type(uint256).max) return;

        Claim rootClaim = Claim.wrap(_withdrawals[wIdx].outputRoot);
        AggregateVerifier gameImpl = AggregateVerifier(address(_factory.gameImpls(_baseGameType)));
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
        IAggregateVerifier newGame = IAggregateVerifier(
            payable(address(
                    _factory.createWithInitData{ value: _factory.initBonds(_baseGameType) }(
                        _baseGameType, rootClaim, extraData, proof
                    )
                ))
        );

        bool respected = GameType.unwrap(trackedRespectedGameType) == GameType.unwrap(_baseGameType);
        _respectedGame[newGame] = respected;
        require(_registry.isGameRespected(newGame) == respected, "createGame: isGameRespected disagrees with model");

        if (_challenge && respected && block.timestamp > trackedRetirementTimestamp) {
            newGame.challenge(
                abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0)), intermediateCount - 1, bytes32(0)
            );
        }

        GameRef memory entry = GameRef({ game: newGame, index: _factory.gameCount() - 1 });
        if (slot == gameList.length) {
            gameList.push(entry);
        } else {
            gameList[slot] = entry;
        }
    }

    function prove(uint256 _withdrawalIdx, uint256 _gameIdx, bool _useAltSubmitter) external {
        (uint256 wIdx, uint256 gIdx) = _selectProveTarget(_withdrawalIdx, _gameIdx);
        _prove(wIdx, gIdx, _useAltSubmitter);
    }

    function proveDirect(uint256 _withdrawalIdx, uint256 _gameIdx, bool _useAltSubmitter) external {
        _prove(_withdrawalIdx, _gameIdx, _useAltSubmitter);
    }

    function resolve(uint256 _withdrawalIdx, uint256 _gameIdx) external {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;
        for (uint256 i; i < count; i++) {
            GameRef[] storage gameList = _games[(start + i) % count];
            uint256 gameStart = _gameIdx % gameList.length;
            for (uint256 j; j < gameList.length; j++) {
                IAggregateVerifier game = gameList[(gameStart + j) % gameList.length].game;
                if (game.status() == GameStatus.IN_PROGRESS && game.gameOver()) {
                    game.resolve();
                    return;
                }
            }
        }
    }

    function finalize(uint256 _withdrawalIdx, bool _useAltSubmitter) external {
        (uint256 wIdx, bool useAltSubmitter) = _selectFinalizationTarget(_withdrawalIdx, _useAltSubmitter);
        Withdrawal storage withdrawal = _withdrawals[wIdx];
        bytes32 hash = withdrawal.hash;
        address submitter = useAltSubmitter ? ALT_SUBMITTER : address(this);

        GhostProof memory ghost = _ghostProven[hash][submitter];
        (IDisputeGame actualGame, uint64 actualTs) = _portal.provenWithdrawals(hash, submitter);
        require(
            address(actualGame) == address(ghost.game) && actualTs == ghost.timestamp,
            "finalize: provenWithdrawals disagrees with model"
        );

        bool hasBalance = address(_portal).balance >= withdrawal.transaction.value;
        uint256 faultMask = _finalizeFaultMask(withdrawal, ghost, hasBalance);
        uint256 recipientBalance = withdrawal.transaction.target.balance;

        _vm.recordLogs();
        if (useAltSubmitter) {
            try _portal.finalizeWithdrawalTransactionExternalProof(withdrawal.transaction, ALT_SUBMITTER) {
                _recordFinalization(withdrawal, hash, faultMask, hasBalance, recipientBalance);
            } catch (bytes memory reason) {
                _handleFinalizeRevert(reason, faultMask);
            }
        } else {
            try _portal.finalizeWithdrawalTransaction(withdrawal.transaction) {
                _recordFinalization(withdrawal, hash, faultMask, hasBalance, recipientBalance);
            } catch (bytes memory reason) {
                _handleFinalizeRevert(reason, faultMask);
            }
        }
    }

    function warp(uint256 _withdrawalIdx, uint256 _gameIdx, uint8 _mode, uint32 _delta, bool _pastBoundary) external {
        _vm.warp(_nextWarpTimestamp(_withdrawalIdx, _gameIdx, _mode % 6, _delta, _pastBoundary));
        _vm.roll(block.number + 1);
        require(_portal.paused() == expectedPaused(), "warp: pause state disagrees with model");
    }

    function guardianAction(uint256 _withdrawalIdx, uint256 _gameIdx, uint8 _op) external {
        GuardianOp op = GuardianOp(_op % 6);
        if (op == GuardianOp.Pause) {
            _togglePause(_trackedPauseTimestamp == 0 ? GuardianOp.Pause : GuardianOp.Unpause);
        } else if (op == GuardianOp.Extend) {
            _togglePause(_trackedPauseTimestamp == 0 ? GuardianOp.Pause : GuardianOp.Extend);
        } else if (op == GuardianOp.Unpause) {
            if (_trackedPauseTimestamp != 0) {
                _togglePause(GuardianOp.Unpause);
            } else if (GameType.unwrap(trackedRespectedGameType) != GameType.unwrap(_baseGameType)) {
                _setRespectedGameType(_baseGameType);
            }
        } else if (op == GuardianOp.Blacklist) {
            _blacklistGame(_withdrawalIdx, _gameIdx);
        } else if (op == GuardianOp.Retire) {
            _vm.prank(_config.guardian());
            _registry.updateRetirementTimestamp();
            trackedRetirementTimestamp = uint64(block.timestamp);
            require(
                _registry.retirementTimestamp() == trackedRetirementTimestamp, "guardianAction: retirement disagrees"
            );
        } else {
            GameType nextType = GameType.unwrap(trackedRespectedGameType) == GameType.unwrap(_baseGameType)
                ? GameType.wrap(GameType.unwrap(_baseGameType) + 1)
                : _baseGameType;
            _setRespectedGameType(nextType);
        }
    }

    function setDelegation(uint8 _state) external {
        _applyDelegation(DelegationState(_state % 3));
    }

    function ghostProven(bytes32 _hash, address _submitter) external view returns (IDisputeGame, uint64) {
        GhostProof storage proof = _ghostProven[_hash][_submitter];
        return (proof.game, proof.timestamp);
    }

    function checkWithdrawalFaultMask(bytes32 _hash, address _submitter) external view returns (uint256) {
        return _checkWithdrawalFaultMask(_hash, _ghostProven[_hash][_submitter], true);
    }

    function expectedPaused() public view returns (bool) {
        return _trackedPauseTimestamp != 0 && block.timestamp < _trackedPauseTimestamp + _pauseExpiry;
    }

    function matchesFaultMask(bytes memory _reason, uint256 _mask) public pure returns (bool) {
        if (_reason.length < 4) return false;
        bytes4 sel = bytes4(_reason);
        uint256 bit;
        if (sel == IOptimismPortal2.OptimismPortal_CallPaused.selector) {
            bit = FAULT_PAUSED;
        } else if (sel == IOptimismPortal2.OptimismPortal_ImproperDisputeGame.selector) {
            bit = FAULT_IMPROPER_GAME;
        } else if (sel == IOptimismPortal2.OptimismPortal_InvalidDisputeGame.selector) {
            bit = FAULT_INVALID_GAME;
        } else if (sel == IOptimismPortal2.OptimismPortal_InvalidProofTimestamp.selector) {
            bit = FAULT_INVALID_PROOF_TS;
        } else if (sel == IOptimismPortal2.OptimismPortal_AlreadyFinalized.selector) {
            bit = FAULT_ALREADY_FINALIZED;
        } else if (sel == IOptimismPortal2.OptimismPortal_Unproven.selector) {
            bit = FAULT_UNPROVEN;
        } else if (sel == IOptimismPortal2.OptimismPortal_ProofNotOldEnough.selector) {
            bit = FAULT_PROOF_NOT_OLD_ENOUGH;
        } else if (sel == IOptimismPortal2.OptimismPortal_InvalidRootClaim.selector) {
            bit = FAULT_INVALID_ROOT_CLAIM;
        } else if (sel == IOptimismPortal2.OptimismPortal_DelegatedTargetCallFailed.selector) {
            bit = FAULT_DELEGATED_CALL_FAILED;
        }
        return bit != 0 && (_mask & bit) != 0;
    }

    function _togglePause(GuardianOp _op) private {
        require(_config.pausable() == (_trackedPauseTimestamp == 0), "guardianAction: pausable disagrees with model");
        _vm.prank(_config.guardian());
        if (_op == GuardianOp.Pause) {
            _config.pause();
            _trackedPauseTimestamp = block.timestamp;
        } else if (_op == GuardianOp.Extend) {
            _config.extend();
            _trackedPauseTimestamp = block.timestamp;
        } else {
            _config.unpause();
            _trackedPauseTimestamp = 0;
        }
        require(
            _config.pauseTimestamp() == _trackedPauseTimestamp, "guardianAction: pauseTimestamp disagrees with model"
        );
    }

    function _setRespectedGameType(GameType _nextType) private {
        _vm.prank(_config.guardian());
        _registry.setRespectedGameType(_nextType);
        trackedRespectedGameType = _nextType;
        require(
            GameType.unwrap(_registry.respectedGameType()) == GameType.unwrap(_nextType),
            "guardianAction: respectedGameType disagrees with model"
        );
    }

    function _blacklistGame(uint256 _withdrawalIdx, uint256 _gameIdx) private {
        GameRef[] storage gameList = _games[_withdrawalIdx % _withdrawals.length];
        IAggregateVerifier game = gameList[_gameIdx % gameList.length].game;
        _vm.prank(_config.guardian());
        _registry.blacklistDisputeGame(game);
        _blacklisted[game] = true;
        require(_registry.disputeGameBlacklist(game), "guardianAction: blacklist disagrees with model");
        require(_portal.disputeGameBlacklist(game), "guardianAction: portal blacklist disagrees with model");
    }

    function _applyDelegation(DelegationState _state) private {
        _delegationState = _state;
        if (_state == DelegationState.Rejecting) {
            _vm.etch(_delegatedTarget, abi.encodePacked(hex"EF0100", REJECTING_DELEGATE));
        } else if (_state == DelegationState.Accepting) {
            _vm.etch(_delegatedTarget, abi.encodePacked(hex"EF0100", ACCEPTING_DELEGATE));
        } else {
            _vm.etch(_delegatedTarget, hex"");
        }
    }

    function _recordFinalization(
        Withdrawal storage _withdrawal,
        bytes32 _hash,
        uint256 _faultMask,
        bool _hasBalance,
        uint256 _recipientBalanceBefore
    )
        private
    {
        ++finalizeCount[_hash];
        require(_faultMask == 0, "finalize: ineligible withdrawal finalized");
        bool callSucceeds = _withdrawal.expectsEthTransfer && _hasBalance;
        uint256 expectedDelta = callSucceeds ? _withdrawal.transaction.value : 0;
        require(
            _withdrawal.transaction.target.balance == _recipientBalanceBefore + expectedDelta,
            "finalize: recipient received unexpected ETH amount"
        );
        withdrawn += expectedDelta;
        _verifyFinalizedLog(_vm.getRecordedLogs(), _hash, callSucceeds);
    }

    function _handleFinalizeRevert(bytes memory _reason, uint256 _faultMask) private {
        _vm.getRecordedLogs();
        require(_faultMask != 0, "finalize: eligible withdrawal unexpectedly reverted");
        require(matchesFaultMask(_reason, _faultMask), "finalize: revert selector not in active fault set");
    }

    function _prove(uint256 _wIdx, uint256 _gIdx, bool _useAltSubmitter) private {
        Withdrawal storage withdrawal = _withdrawals[_wIdx];
        GameRef storage gameRef = _games[_wIdx][_gIdx];

        uint256 faultMask = _proveFaultMask(gameRef.game);
        address submitter = _useAltSubmitter ? ALT_SUBMITTER : address(this);
        _vm.recordLogs();
        if (_useAltSubmitter) _vm.prank(ALT_SUBMITTER);
        try _portal.proveWithdrawalTransaction(
            withdrawal.transaction, gameRef.index, withdrawal.outputRootProof, withdrawal.withdrawalProof
        ) {
            require(faultMask == 0, "prove: ineligible proof succeeded");
            _ghostProven[withdrawal.hash][submitter] =
                GhostProof({ game: gameRef.game, timestamp: uint64(block.timestamp) });
            ++ghostSubmitterCount[withdrawal.hash];
            _verifyProvenLogs(_vm.getRecordedLogs(), withdrawal, submitter);

            (IDisputeGame actualGame, uint64 actualTs) = _portal.provenWithdrawals(withdrawal.hash, submitter);
            require(
                address(actualGame) == address(gameRef.game) && actualTs == uint64(block.timestamp),
                "prove: provenWithdrawals disagrees with model"
            );
            require(
                _portal.numProofSubmitters(withdrawal.hash) == ghostSubmitterCount[withdrawal.hash],
                "prove: numProofSubmitters disagrees with model"
            );
            require(
                _portal.proofSubmitters(withdrawal.hash, ghostSubmitterCount[withdrawal.hash] - 1) == submitter,
                "prove: proofSubmitters entry disagrees with model"
            );
        } catch (bytes memory reason) {
            _vm.getRecordedLogs();
            require(faultMask != 0, "prove: eligible proof unexpectedly reverted");
            require(matchesFaultMask(reason, faultMask), "prove: revert selector not in active fault set");
        }
    }

    function _verifyProvenLogs(Vm.Log[] memory _logs, Withdrawal storage _withdrawal, address _submitter) private view {
        uint256 provenMatches;
        uint256 ext1Matches;
        for (uint256 i; i < _logs.length; i++) {
            Vm.Log memory entry = _logs[i];
            if (entry.emitter != address(_portal)) continue;
            if (entry.topics.length == 4 && entry.topics[0] == WITHDRAWAL_PROVEN_TOPIC) {
                ++provenMatches;
                require(
                    entry.topics[1] == _withdrawal.hash
                        && entry.topics[2] == bytes32(uint256(uint160(_withdrawal.transaction.sender)))
                        && entry.topics[3] == bytes32(uint256(uint160(_withdrawal.transaction.target)))
                        && entry.data.length == 0,
                    "prove: WithdrawalProven event disagrees with model"
                );
            } else if (entry.topics.length == 3 && entry.topics[0] == WITHDRAWAL_PROVEN_EXT1_TOPIC) {
                ++ext1Matches;
                require(
                    entry.topics[1] == _withdrawal.hash && entry.topics[2] == bytes32(uint256(uint160(_submitter)))
                        && entry.data.length == 0,
                    "prove: WithdrawalProvenExtension1 event disagrees with model"
                );
            }
        }
        require(provenMatches == 1 && ext1Matches == 1, "prove: missing WithdrawalProven events");
    }

    function _verifyFinalizedLog(Vm.Log[] memory _logs, bytes32 _hash, bool _expectedSuccess) private view {
        uint256 matches;
        for (uint256 i; i < _logs.length; i++) {
            Vm.Log memory entry = _logs[i];
            if (entry.emitter != address(_portal) || entry.topics.length != 2) continue;
            if (entry.topics[0] != WITHDRAWAL_FINALIZED_TOPIC) continue;
            ++matches;
            require(
                entry.topics[1] == _hash && keccak256(entry.data) == keccak256(abi.encode(_expectedSuccess)),
                "finalize: WithdrawalFinalized event disagrees with model"
            );
        }
        require(matches == 1, "finalize: missing WithdrawalFinalized event");
    }

    function _proveFaultMask(IDisputeGame _game) private view returns (uint256) {
        uint256 mask;
        // Pin `_assertNotPaused()` precedence over `isGameProper()`'s pause check, matching `_finalizeFaultMask`.
        if (expectedPaused()) mask |= FAULT_PAUSED;
        if (_blacklisted[_game] || _game.createdAt().raw() <= trackedRetirementTimestamp) {
            mask |= FAULT_IMPROPER_GAME;
        }
        if (!_respectedGame[_game] || _game.status() == GameStatus.CHALLENGER_WINS) mask |= FAULT_INVALID_GAME;
        if (block.timestamp <= _game.createdAt().raw()) mask |= FAULT_INVALID_PROOF_TS;
        return mask;
    }

    function _checkWithdrawalFaultMask(
        bytes32 _hash,
        GhostProof memory _ghost,
        bool _pauseInvalidatesClaim
    )
        private
        view
        returns (uint256)
    {
        uint256 mask;
        if (finalizeCount[_hash] > 0) mask |= FAULT_ALREADY_FINALIZED;
        if (_ghost.timestamp == 0) {
            mask |= FAULT_UNPROVEN;
        } else {
            if (block.timestamp <= uint256(_ghost.timestamp) + _proofMaturityDelay) mask |= FAULT_PROOF_NOT_OLD_ENOUGH;
            if (
                (_pauseInvalidatesClaim && expectedPaused()) || _blacklisted[_ghost.game]
                    || _ghost.game.createdAt().raw() <= trackedRetirementTimestamp || !_respectedGame[_ghost.game]
                    || _ghost.game.resolvedAt().raw() == 0 || _ghost.game.status() != GameStatus.DEFENDER_WINS
                    || block.timestamp - _ghost.game.resolvedAt().raw() <= _finalityDelay
            ) {
                mask |= FAULT_INVALID_ROOT_CLAIM;
            }
        }
        return mask;
    }

    function _finalizeFaultMask(
        Withdrawal storage _withdrawal,
        GhostProof memory _ghost,
        bool _hasBalance
    )
        private
        view
        returns (uint256)
    {
        uint256 mask = _checkWithdrawalFaultMask(_withdrawal.hash, _ghost, false);
        if (expectedPaused()) mask |= FAULT_PAUSED;
        if (
            mask == 0 && _withdrawal.isDelegatedTarget && _delegationState != DelegationState.Cleared
                && (_delegationState == DelegationState.Rejecting || !_hasBalance)
        ) {
            mask |= FAULT_DELEGATED_CALL_FAILED;
        }
        return mask;
    }

    function _isGameViable(IAggregateVerifier _game) private view returns (bool) {
        return !_blacklisted[_game] && _game.createdAt().raw() > trackedRetirementTimestamp && _respectedGame[_game]
            && _game.status() != GameStatus.CHALLENGER_WINS && _game.counteredByIntermediateRootIndexPlusOne() == 0;
    }

    function _findGameSlot(GameRef[] storage _gameList) private view returns (uint256) {
        if (_gameList.length < MAX_GAMES_PER_WITHDRAWAL) return _gameList.length;
        for (uint256 i; i < _gameList.length; i++) {
            if (!_isGameViable(_gameList[i].game)) return i;
        }
        return type(uint256).max;
    }

    function _hasViableGame(uint256 _wIdx) private view returns (bool) {
        GameRef[] storage gameList = _games[_wIdx];
        for (uint256 j; j < gameList.length; j++) {
            if (_isGameViable(gameList[j].game)) return true;
        }
        return false;
    }

    function _submitterAt(uint256 _idx) private view returns (address) {
        return _idx == 0 ? address(this) : ALT_SUBMITTER;
    }

    function _selectCreateGameWithdrawal(uint256 _withdrawalIdx) private view returns (uint256) {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;
        if ((_withdrawalIdx & 1) == 0) {
            for (uint256 i; i < count; i++) {
                uint256 idx = (start + i) % count;
                if (finalizeCount[_withdrawals[idx].hash] == 0 && !_hasViableGame(idx)) return idx;
            }
        }
        return start;
    }

    function _selectProveTarget(uint256 _withdrawalIdx, uint256 _gameIdx) private view returns (uint256, uint256) {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;
        if ((_withdrawalIdx & 1) == 0) {
            for (uint256 i; i < count; i++) {
                uint256 idx = (start + i) % count;
                bytes32 hash = _withdrawals[idx].hash;
                if (finalizeCount[hash] > 0) continue;
                IDisputeGame g0 = _ghostProven[hash][address(this)].game;
                IDisputeGame g1 = _ghostProven[hash][ALT_SUBMITTER].game;
                if (
                    (address(g0) != address(0) && _isGameViable(IAggregateVerifier(address(g0))))
                        || (address(g1) != address(0) && _isGameViable(IAggregateVerifier(address(g1))))
                ) continue;
                GameRef[] storage gameList = _games[idx];
                for (uint256 j = gameList.length; j > 0; j--) {
                    IAggregateVerifier candidate = gameList[j - 1].game;
                    if (_isGameViable(candidate) && block.timestamp > candidate.createdAt().raw()) {
                        return (idx, j - 1);
                    }
                }
            }
        }
        return (start, _gameIdx % _games[start].length);
    }

    function _selectFinalizationTarget(
        uint256 _withdrawalIdx,
        bool _useAltSubmitter
    )
        private
        view
        returns (uint256, bool)
    {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;

        // Priority 1: probe exact proof-maturity or finality-delay boundaries whenever block.timestamp lands on one.
        for (uint256 i; i < count; i++) {
            uint256 idx = (start + i) % count;
            bytes32 hash = _withdrawals[idx].hash;
            if (finalizeCount[hash] > 0) continue;
            for (uint256 s; s < 2; s++) {
                GhostProof storage proof = _ghostProven[hash][_submitterAt(s)];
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

        // Priority 2: half the time, pick an unfinalized withdrawal whose proof is ready (or delegated-rejecting).
        if ((_withdrawalIdx & 1) == 0 && !expectedPaused()) {
            for (uint256 i; i < count; i++) {
                uint256 idx = (start + i) % count;
                Withdrawal storage w = _withdrawals[idx];
                if (finalizeCount[w.hash] > 0) continue;
                bool hasBalance = address(_portal).balance >= w.transaction.value;
                for (uint256 s; s < 2; s++) {
                    uint256 mask = _finalizeFaultMask(w, _ghostProven[w.hash][_submitterAt(s)], hasBalance);
                    if (mask == 0 || mask == FAULT_DELEGATED_CALL_FAILED) return (idx, s == 1);
                }
            }
        }
        return (start, _useAltSubmitter);
    }

    function _nextWarpTimestamp(
        uint256 _withdrawalIdx,
        uint256 _gameIdx,
        uint256 _mode,
        uint32 _delta,
        bool _pastBoundary
    )
        private
        view
        returns (uint256)
    {
        uint256 count = _withdrawals.length;
        uint256 start = _withdrawalIdx % count;

        if (_mode == 0) {
            for (uint256 i; i < count; i++) {
                GameRef[] storage gameList = _games[(start + i) % count];
                uint256 gameStart = _gameIdx % gameList.length;
                for (uint256 j; j < gameList.length; j++) {
                    IAggregateVerifier game = gameList[(gameStart + j) % gameList.length].game;
                    if (game.status() != GameStatus.IN_PROGRESS) continue;
                    uint64 expectedRes = game.expectedResolution().raw();
                    if (expectedRes != type(uint64).max && uint256(expectedRes) + 1 > block.timestamp) {
                        return uint256(expectedRes) + 1;
                    }
                }
            }
        } else if (_mode == 1) {
            uint256 offset = _pastBoundary ? 1 : 0;
            for (uint256 i; i < count; i++) {
                bytes32 hash = _withdrawals[(start + i) % count].hash;
                if (finalizeCount[hash] > 0) continue;
                for (uint256 s; s < 2; s++) {
                    uint64 proofTs = _ghostProven[hash][_submitterAt(s)].timestamp;
                    if (proofTs != 0 && uint256(proofTs) + _proofMaturityDelay + offset > block.timestamp) {
                        return uint256(proofTs) + _proofMaturityDelay + offset;
                    }
                }
            }
        } else if (_mode == 2) {
            uint256 offset = _pastBoundary ? 1 : 0;
            for (uint256 i; i < count; i++) {
                GameRef[] storage gameList = _games[(start + i) % count];
                uint256 gameStart = _gameIdx % gameList.length;
                for (uint256 j; j < gameList.length; j++) {
                    uint64 resolvedAt = gameList[(gameStart + j) % gameList.length].game.resolvedAt().raw();
                    if (resolvedAt != 0 && uint256(resolvedAt) + _finalityDelay + offset > block.timestamp) {
                        return uint256(resolvedAt) + _finalityDelay + offset;
                    }
                }
            }
        } else if (_mode == 3) {
            if (_trackedPauseTimestamp != 0) {
                uint256 boundary = _trackedPauseTimestamp + _pauseExpiry - (_pastBoundary ? 0 : 1);
                if (boundary > block.timestamp) return boundary;
            }
            return _nextReadyTimestamp(start, _delta);
        } else if (_mode == 4) {
            return block.timestamp + 1 + (_delta % 2 hours);
        }
        return block.timestamp + 1 + (_delta % 10 days);
    }

    function _nextReadyTimestamp(uint256 _start, uint32 _delta) private view returns (uint256) {
        uint256 count = _withdrawals.length;
        for (uint256 i; i < count; i++) {
            bytes32 hash = _withdrawals[(_start + i) % count].hash;
            if (finalizeCount[hash] > 0) continue;
            for (uint256 s; s < 2; s++) {
                GhostProof storage proof = _ghostProven[hash][_submitterAt(s)];
                if (proof.timestamp == 0) continue;
                uint64 resolvedAt = proof.game.resolvedAt().raw();
                if (resolvedAt == 0 || proof.game.status() != GameStatus.DEFENDER_WINS) continue;
                uint256 m = uint256(proof.timestamp) + _proofMaturityDelay + 1;
                uint256 f = uint256(resolvedAt) + _finalityDelay + 1;
                uint256 target = m > f ? m : f;
                if (target > block.timestamp) return target;
            }
        }
        return block.timestamp + 1 + (_delta % 10 days);
    }
}

/// @title OptimismPortal2_Withdrawals_Invariant_Test
/// @notice Stateful invariant suite for `OptimismPortal2` withdrawals, dispute games, pause/retirement, 7702, and
///         reentrancy against deploy-script proxies and `AggregateVerifier` games.
contract OptimismPortal2_Withdrawals_Invariant_Test is OptimismPortal2_TestInit {
    OptimismPortal2_Withdrawal_Harness private _handler;
    ReentrantWithdrawalTarget private _reentrantTarget;
    RejectingWithdrawalTarget private _rejectingTarget;
    bytes32[] private _withdrawalHashes;
    uint256 private _initialBalance;

    // Depth 64 in CI lets 5-step challenged-game and post-retirement recovery lifecycles complete across CI runs.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.depth = 64
    /// @custom:invariant Withdrawals never replay, `prove`/`finalize`/`checkWithdrawal` satisfy safety and liveness
    ///                   against ghost state, `l2Sender` and reentrancy are isolated, portal/ASR/SystemConfig admin
    ///                   views agree, and ETH balances reconcile exactly.
    function invariant_optimismPortal2Withdrawals() external view {
        _assertAdminState();
        _assertIsolationAndBalances();
        _assertWithdrawals();
    }

    function setUp() public override {
        skipIfForkTest("OptimismPortal2 withdrawal invariant requires a local deployment");
        super.setUp();
        // Start with 0.8 ETH so W1 (1 ETH) begins underfunded and exercises low-balance finalization before donations.
        vm.deal(address(optimismPortal2), 0.8 ether);
        uint256 proofMaturityDelay = deploy.cfg().proofMaturityDelaySeconds();
        uint256 finalityDelay = deploy.cfg().disputeGameFinalityDelaySeconds();
        assertGt(proofMaturityDelay, 0, "proof maturity delay is zero");
        assertGt(finalityDelay, 0, "dispute game finality delay is zero");
        assertGt(systemConfig.pauseExpiry(), 0, "pause expiry is zero");

        address delegatedTarget = makeAddr("delegated-target");
        _handler = new OptimismPortal2_Withdrawal_Harness(
            vm,
            optimismPortal2,
            systemConfig,
            anchorStateRegistry,
            disputeGameFactory,
            respectedGameType,
            _proposedBlockNumber,
            proofMaturityDelay,
            finalityDelay,
            delegatedTarget
        );
        vm.deal(address(_handler), 1_000 ether);
        _initialBalance = address(optimismPortal2).balance;

        // 0: Ready-to-finalize EOA withdrawal (proven & mature against a resolved DEFENDER_WINS game).
        _addWithdrawal(
            OptimismPortal2_Withdrawal_Harness.Withdrawal(
                _defaultTx,
                _outputRootProof,
                _withdrawalProof,
                Hashing.hashWithdrawal(_defaultTx),
                _outputRoot,
                true,
                false
            ),
            game,
            _proposedGameIndex,
            true
        );

        // 1: Unproven withdrawal (1 ETH) against a resolved, airgap-cleared game; also starts above initial portal ETH.
        IAggregateVerifier unprovenGame = _addWithdrawalWithNewGame(
            _buildWithdrawalTx(bob, 1, 1 ether, 100_000, _defaultTx.data), true, false, false
        );

        // 2: Reentering target verifying l2Sender and attempting both cross-withdrawal and self-reentrancy.
        _reentrantTarget = new ReentrantWithdrawalTarget(optimismPortal2, _defaultTx.sender);
        Types.WithdrawalTransaction memory reentrantTx =
            _buildWithdrawalTx(address(_reentrantTarget), 2, 0.5 ether, 250_000, "");
        IAggregateVerifier reentrantGame = _addWithdrawalWithNewGame(reentrantTx, true, false, true);
        _reentrantTarget.setReenterTxs(_defaultTx, reentrantTx, address(_handler));

        // 3: Rejecting target (0.25 ETH, proven & mature) whose game resolves at t_start to isolate the finality delay.
        _rejectingTarget = new RejectingWithdrawalTarget();
        IAggregateVerifier rejectingTargetGame = _addWithdrawalWithNewGame(
            _buildWithdrawalTx(address(_rejectingTarget), 3, 0.25 ether, 100_000, _defaultTx.data), false, false, true
        );

        // 4: Challenged game that resolves to CHALLENGER_WINS; recovers via createGame -> prove -> resolve -> finalize.
        IAggregateVerifier challengedGame = _addWithdrawalWithNewGame(
            _buildWithdrawalTx(bob, 4, 0.1 ether, 100_000, _defaultTx.data), true, false, true
        );
        challengedGame.challenge(
            abi.encodePacked(uint8(AggregateVerifier.ProofType.ZK), bytes1(0)),
            challengedGame.intermediateOutputRootsCount() - 1,
            bytes32(0)
        );

        // 5: EIP-7702 delegated EOA (0.3 ETH, proven via ALT_SUBMITTER & mature), initially rejecting so
        // DelegatedTargetCallFailed keeps it unfinalized until delegation accepts or clears.
        IAggregateVerifier delegatedGame = _addWithdrawalWithNewGame(
            _buildWithdrawalTx(delegatedTarget, 5, 0.3 ether, 100_000, _defaultTx.data), true, true, false
        );
        vm.warp(block.timestamp + 1);
        _handler.proveDirect(_withdrawalHashes.length - 1, 0, true);
        (IDisputeGame delegatedProvenGame,) =
            optimismPortal2.provenWithdrawals(_withdrawalHashes[_withdrawalHashes.length - 1], _handler.ALT_SUBMITTER());
        assertEq(address(delegatedProvenGame), address(delegatedGame), "delegated fixture was not proven");

        // Resolve W0, W1, W2, and W5 before the maturity+airgap warp, then resolve W3 right at t_start so W3 starts
        // inside its finality-delay airgap while W4 stays unresolved to exercise CHALLENGER_WINS resolution.
        vm.warp(delegatedGame.expectedResolution().raw() + 1);
        assertEq(uint256(game.resolve()), uint256(GameStatus.DEFENDER_WINS));
        assertEq(uint256(unprovenGame.resolve()), uint256(GameStatus.DEFENDER_WINS));
        assertEq(uint256(reentrantGame.resolve()), uint256(GameStatus.DEFENDER_WINS));
        assertEq(uint256(delegatedGame.resolve()), uint256(GameStatus.DEFENDER_WINS));
        vm.warp(
            block.timestamp + optimismPortal2.proofMaturityDelaySeconds()
                + optimismPortal2.disputeGameFinalityDelaySeconds() + 1
        );
        assertEq(uint256(rejectingTargetGame.resolve()), uint256(GameStatus.DEFENDER_WINS));

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = _handler.fundPortal.selector;
        selectors[1] = _handler.createGame.selector;
        selectors[2] = _handler.prove.selector;
        selectors[3] = _handler.resolve.selector;
        selectors[4] = _handler.finalize.selector;
        selectors[5] = _handler.warp.selector;
        selectors[6] = _handler.guardianAction.selector;
        selectors[7] = _handler.setDelegation.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    function _buildWithdrawalTx(
        address _target,
        uint256 _nonce,
        uint256 _value,
        uint256 _gasLimit,
        bytes memory _data
    )
        private
        view
        returns (Types.WithdrawalTransaction memory)
    {
        Types.WithdrawalTransaction memory transaction = _defaultTx;
        transaction.nonce = _nonce;
        transaction.target = _target;
        transaction.value = _value;
        transaction.gasLimit = _gasLimit;
        transaction.data = _data;
        return transaction;
    }

    function _addWithdrawalWithNewGame(
        Types.WithdrawalTransaction memory _tx,
        bool _expectsEthTransfer,
        bool _isDelegatedTarget,
        bool _proveNow
    )
        private
        returns (IAggregateVerifier)
    {
        (bytes32 stateRoot, bytes32 storageRoot, bytes32 outputRoot,, bytes[] memory proof) =
            ffi.getProveWithdrawalTransactionInputs(_tx);
        IAggregateVerifier disputeGame = _createDisputeGame(Claim.wrap(outputRoot), _tx.nonce);
        _addWithdrawal(
            OptimismPortal2_Withdrawal_Harness.Withdrawal(
                _tx,
                Types.OutputRootProof({
                    version: bytes32(0),
                    stateRoot: stateRoot,
                    messagePasserStorageRoot: storageRoot,
                    latestBlockhash: bytes32(0)
                }),
                proof,
                Hashing.hashWithdrawal(_tx),
                outputRoot,
                _expectsEthTransfer,
                _isDelegatedTarget
            ),
            disputeGame,
            disputeGameFactory.gameCount() - 1,
            _proveNow
        );
        return disputeGame;
    }

    function _addWithdrawal(
        OptimismPortal2_Withdrawal_Harness.Withdrawal memory _withdrawal,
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
            _handler.proveDirect(_withdrawalHashes.length - 1, 0, false);
            (IDisputeGame provenGame,) = optimismPortal2.provenWithdrawals(_withdrawal.hash, address(_handler));
            assertEq(address(provenGame), address(_game), "fixture withdrawal was not proven");
        }
    }

    function _assertAdminState() private view {
        assertEq(optimismPortal2.paused(), _handler.expectedPaused(), "portal pause state disagrees with model");
        assertEq(optimismPortal2.guardian(), systemConfig.guardian(), "portal guardian disagrees with SystemConfig");
        assertEq(
            address(optimismPortal2.disputeGameFactory()),
            address(disputeGameFactory),
            "portal disputeGameFactory disagrees with registry"
        );
        assertEq(
            GameType.unwrap(optimismPortal2.respectedGameType()),
            GameType.unwrap(_handler.trackedRespectedGameType()),
            "portal respected game type disagrees with model"
        );
        assertEq(
            GameType.unwrap(anchorStateRegistry.respectedGameType()),
            GameType.unwrap(_handler.trackedRespectedGameType()),
            "respected game type disagrees with model"
        );
        assertEq(
            optimismPortal2.respectedGameTypeUpdatedAt(),
            _handler.trackedRetirementTimestamp(),
            "portal retirement timestamp disagrees with model"
        );
        assertEq(
            anchorStateRegistry.retirementTimestamp(),
            _handler.trackedRetirementTimestamp(),
            "retirement timestamp disagrees with model"
        );
        assertEq(
            optimismPortal2.disputeGameFinalityDelaySeconds(),
            anchorStateRegistry.disputeGameFinalityDelaySeconds(),
            "portal finality delay disagrees with ASR"
        );
    }

    function _assertIsolationAndBalances() private view {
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
    }

    function _assertWithdrawals() private view {
        address altSubmitter = _handler.ALT_SUBMITTER();
        for (uint256 i; i < _withdrawalHashes.length; i++) {
            bytes32 hash = _withdrawalHashes[i];
            uint256 count = _handler.finalizeCount(hash);
            assertLe(count, 1, "withdrawal finalized more than once");
            assertEq(optimismPortal2.finalizedWithdrawals(hash), count == 1, "finalized flag disagrees with handler");
            assertEq(
                optimismPortal2.numProofSubmitters(hash),
                _handler.ghostSubmitterCount(hash),
                "numProofSubmitters disagrees with model"
            );
            _assertProofAndCheckWithdrawal(hash, address(_handler));
            _assertProofAndCheckWithdrawal(hash, altSubmitter);
        }
    }

    function _assertProofAndCheckWithdrawal(bytes32 _hash, address _submitter) private view {
        (IDisputeGame actualGame, uint64 actualTs) = optimismPortal2.provenWithdrawals(_hash, _submitter);
        (IDisputeGame ghostGame, uint64 ghostTs) = _handler.ghostProven(_hash, _submitter);
        assertEq(address(actualGame), address(ghostGame), "proven game disagrees with model");
        assertEq(actualTs, ghostTs, "proof timestamp disagrees with model");

        uint256 faultMask = _handler.checkWithdrawalFaultMask(_hash, _submitter);
        try optimismPortal2.checkWithdrawal(_hash, _submitter) {
            assertEq(faultMask, 0, "checkWithdrawal: ineligible withdrawal passed");
        } catch (bytes memory reason) {
            assertTrue(faultMask != 0, "checkWithdrawal: eligible withdrawal reverted");
            assertTrue(
                _handler.matchesFaultMask(reason, faultMask), "checkWithdrawal: revert selector not in active fault set"
            );
        }
    }
}
