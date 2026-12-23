// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";
import { Clone } from "lib/solady/src/utils/Clone.sol";
import { LibClone } from "lib/solady/src/utils/LibClone.sol";

import { Claim, Timestamp } from "src/libraries/bridge/LibUDT.sol";
import { GameStatus, GameType, Hash } from "src/libraries/bridge/Types.sol";

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";

import { CommonTest } from "test/setup/CommonTest.sol";

/// @title MockInvariantDisputeGame
/// @notice Lightweight `IDisputeGame` clone compatible with `DisputeGameFactory` CWIA layout that holds bonds in
///         `DelayedWETH` and snapshots `AnchorStateRegistry.respectedGameType()` on initialization.
contract MockInvariantDisputeGame is Clone {
    GameType private immutable _GAME_TYPE;
    IAnchorStateRegistry private immutable _ANCHOR_STATE_REGISTRY;
    IDelayedWETH private immutable _DELAYED_WETH;

    Timestamp public createdAt;
    Timestamp public resolvedAt;
    GameStatus public status;
    bool public wasRespectedGameTypeWhenCreated;
    uint256 public bondAmount;
    bool public bondClaimed;
    bool private _initialized;

    constructor(GameType _gameType, IAnchorStateRegistry _registry, IDelayedWETH _weth) {
        _GAME_TYPE = _gameType;
        _ANCHOR_STATE_REGISTRY = _registry;
        _DELAYED_WETH = _weth;
    }

    receive() external payable { }

    function initialize() external payable {
        require(!_initialized, "MockInvariantDisputeGame: already initialized");
        _initialized = true;
        createdAt = Timestamp.wrap(uint64(block.timestamp));
        status = GameStatus.IN_PROGRESS;
        wasRespectedGameTypeWhenCreated =
            GameType.unwrap(_GAME_TYPE) == GameType.unwrap(_ANCHOR_STATE_REGISTRY.respectedGameType());

        if (msg.value > 0) {
            bondAmount = msg.value;
            _DELAYED_WETH.deposit{ value: msg.value }();
        }
    }

    function resolveAs(GameStatus _status) external {
        require(status == GameStatus.IN_PROGRESS, "MockInvariantDisputeGame: already resolved");
        require(
            _status == GameStatus.DEFENDER_WINS || _status == GameStatus.CHALLENGER_WINS,
            "MockInvariantDisputeGame: invalid status"
        );
        resolvedAt = Timestamp.wrap(uint64(block.timestamp));
        status = _status;
        if (bondAmount > 0) {
            _DELAYED_WETH.unlock(address(this), bondAmount);
        }
    }

    function claimBond(address payable _recipient) external {
        require(resolvedAt.raw() != 0, "MockInvariantDisputeGame: not resolved");
        require(!bondClaimed && bondAmount > 0, "MockInvariantDisputeGame: no bond to claim");
        bondClaimed = true;
        _DELAYED_WETH.withdraw(address(this), bondAmount);
        (bool ok,) = _recipient.call{ value: bondAmount }(hex"");
        require(ok, "MockInvariantDisputeGame: transfer failed");
    }

    function gameType() external view returns (GameType) {
        return _GAME_TYPE;
    }

    function gameCreator() external pure returns (address) {
        return _getArgAddress(0x00);
    }

    function rootClaim() public pure returns (Claim) {
        return Claim.wrap(_getArgBytes32(0x14));
    }

    function l1Head() external pure returns (Hash) {
        return Hash.wrap(_getArgBytes32(0x34));
    }

    function l2SequenceNumber() external pure returns (uint256) {
        return _getArgUint256(0x54);
    }

    function extraData() public pure returns (bytes memory) {
        return _getArgBytes(0x54, 32);
    }

    function gameData() external view returns (GameType, Claim, bytes memory) {
        return (_GAME_TYPE, rootClaim(), extraData());
    }

    function anchorStateRegistry() external view returns (IAnchorStateRegistry) {
        return _ANCHOR_STATE_REGISTRY;
    }
}

/// @title AnchorStateRegistry_Invariant_Harness
/// @notice Stateful handler driving `AnchorStateRegistry` game registration, resolution, finality airgap boundaries,
///         anchor sequence-number progression, respected game type toggles, retirement timestamp updates, game
///         blacklisting, `SystemConfig` pause/expiry transitions, and `DelayedWETH` bond lifecycle interactions.
/// @dev Designed for `fail-on-revert = true`: every transition assertion reverts immediately via `require`.
contract AnchorStateRegistry_Invariant_Harness {
    struct GameModel {
        GameType gameType;
        bytes32 rootClaim;
        uint256 l2SequenceNumber;
        uint64 createdAt;
        uint64 resolvedAt;
        GameStatus status;
        bool registered;
        bool wasRespectedWhenCreated;
        bool blacklisted;
        uint256 bondAmount;
        uint256 unlockedAt;
        bool bondClaimed;
    }

    struct HarnessConfig {
        Vm cheatcodes;
        IAnchorStateRegistry registry;
        IDisputeGameFactory factory;
        IDelayedWETH weth;
        ISystemConfig systemConfig;
        address proxyAdmin;
        GameType primaryGameType;
        GameType altGameType;
        GameType foreignAsrGameType;
        MockInvariantDisputeGame primaryImpl;
        address bondRecipient;
    }

    uint256 private constant MAX_GAMES = 16;
    uint256 private constant MAX_BLACKLISTED = 4;
    address private constant UNAUTHORIZED = address(0xBAD);
    GameType private constant UNUSED_GAME_TYPE = GameType.wrap(101);

    bytes32 private constant ERR_WETH_PAUSED =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: contract is paused"));
    bytes32 private constant ERR_WETH_DELAY =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: withdrawal delay not met"));

    uint256 public immutable FINALITY_DELAY;
    uint256 public immutable WETH_DELAY;
    uint256 public immutable PAUSE_EXPIRY;
    uint256 public immutable STARTING_ANCHOR_SEQ_NUM;
    uint64 public immutable INITIAL_RETIREMENT_TIMESTAMP;
    uint256 public immutable INITIAL_WETH_BALANCE;
    GameType public immutable PRIMARY_GAME_TYPE;
    GameType public immutable ALT_GAME_TYPE;
    GameType public immutable FOREIGN_ASR_GAME_TYPE;

    Vm private immutable _vm;
    IAnchorStateRegistry private immutable _registry;
    IDisputeGameFactory private immutable _factory;
    IDelayedWETH private immutable _weth;
    ISystemConfig private immutable _systemConfig;
    address private immutable _proxyAdmin;
    address private immutable _guardian;
    address private immutable _incidentResponder;
    MockInvariantDisputeGame private immutable _primaryImpl;
    address payable private immutable _bondRecipient;

    MockInvariantDisputeGame[] public games;
    mapping(MockInvariantDisputeGame => GameModel) private _models;

    GameType public expectedRespectedGameType;
    uint64 public expectedRetirementTimestamp;
    IDisputeGame public expectedAnchorGame;
    bytes32 public expectedAnchorRoot;
    uint256 public expectedAnchorSeqNum;
    uint256 public pauseTimestamp;
    uint256 public totalBondsDeposited;
    uint256 public totalBondsWithdrawn;
    uint256 private _blacklistedCount;
    uint256 private _nonce;

    constructor(HarnessConfig memory _cfg) {
        _vm = _cfg.cheatcodes;
        _registry = _cfg.registry;
        _factory = _cfg.factory;
        _weth = _cfg.weth;
        _systemConfig = _cfg.systemConfig;
        _proxyAdmin = _cfg.proxyAdmin;
        _guardian = _cfg.systemConfig.guardian();
        _incidentResponder = _cfg.systemConfig.incidentResponder();
        PRIMARY_GAME_TYPE = _cfg.primaryGameType;
        ALT_GAME_TYPE = _cfg.altGameType;
        FOREIGN_ASR_GAME_TYPE = _cfg.foreignAsrGameType;
        _primaryImpl = _cfg.primaryImpl;
        _bondRecipient = payable(_cfg.bondRecipient);

        FINALITY_DELAY = _cfg.registry.disputeGameFinalityDelaySeconds();
        WETH_DELAY = _cfg.weth.delay();
        PAUSE_EXPIRY = _cfg.systemConfig.pauseExpiry();
        INITIAL_WETH_BALANCE = address(_cfg.weth).balance;
        pauseTimestamp = _cfg.systemConfig.pauseTimestamp();

        expectedRespectedGameType = _cfg.registry.respectedGameType();
        INITIAL_RETIREMENT_TIMESTAMP = _cfg.registry.retirementTimestamp();
        expectedRetirementTimestamp = INITIAL_RETIREMENT_TIMESTAMP;
        expectedAnchorGame = _cfg.registry.anchorGame();

        (Hash anchorRoot, uint256 anchorSeq) = _cfg.registry.getAnchorRoot();
        expectedAnchorRoot = anchorRoot.raw();
        expectedAnchorSeqNum = anchorSeq;
        STARTING_ANCHOR_SEQ_NUM = anchorSeq;
    }

    function createGame(uint8 _typeChoice, uint256 _seqSeed, uint8 _seqMode) external {
        if (games.length >= MAX_GAMES) return;

        uint256 seqNum = _selectSequenceNumber(_seqSeed, _seqMode);
        bytes32 root = keccak256(abi.encode("root", ++_nonce, seqNum, block.timestamp));
        bytes memory extra = abi.encode(seqNum);

        uint8 kind = _typeChoice % 10;
        if (kind == 9) {
            // Unregistered clone: points at `_registry` but is not registered in `_factory`.
            address cloneAddr = LibClone.clone(
                address(_primaryImpl), abi.encodePacked(address(this), root, blockhash(block.number - 1), extra)
            );
            MockInvariantDisputeGame unregistered = MockInvariantDisputeGame(payable(cloneAddr));
            unregistered.initialize();
            _recordGame(unregistered, PRIMARY_GAME_TYPE, root, seqNum, false, 0);
            return;
        }

        GameType gt = kind < 6 ? PRIMARY_GAME_TYPE : (kind < 9 ? ALT_GAME_TYPE : FOREIGN_ASR_GAME_TYPE);
        uint256 bond = _factory.initBonds(gt);
        _vm.deal(address(this), address(this).balance + bond);

        IDisputeGame created = _factory.create{ value: bond }(gt, Claim.wrap(root), extra);
        MockInvariantDisputeGame game = MockInvariantDisputeGame(payable(address(created)));

        bool registered = GameType.unwrap(gt) != GameType.unwrap(FOREIGN_ASR_GAME_TYPE);
        totalBondsDeposited += bond;
        _recordGame(game, gt, root, seqNum, registered, bond);
    }

    function resolveGame(uint256 _seed, bool _defenderWins) external {
        uint256 count = games.length;
        if (count == 0) return;

        uint256 offset = _seed % count;
        for (uint256 i; i < count; i++) {
            MockInvariantDisputeGame game = games[(offset + i) % count];
            GameModel storage model = _models[game];
            if (model.status != GameStatus.IN_PROGRESS) continue;

            GameStatus nextStatus = _defenderWins ? GameStatus.DEFENDER_WINS : GameStatus.CHALLENGER_WINS;
            game.resolveAs(nextStatus);
            model.status = nextStatus;
            model.resolvedAt = uint64(block.timestamp);
            if (model.bondAmount > 0) {
                model.unlockedAt = block.timestamp;
            }
            return;
        }
    }

    function claimBond(uint256 _seed) external {
        uint256 count = games.length;
        if (count == 0) return;

        uint256 offset = _seed % count;
        for (uint256 i; i < count; i++) {
            MockInvariantDisputeGame game = games[(offset + i) % count];
            GameModel storage model = _models[game];
            if (model.resolvedAt == 0 || model.bondClaimed || model.bondAmount == 0) continue;

            bool paused = expectedPaused();
            bool delayMet = block.timestamp >= model.unlockedAt + WETH_DELAY;
            bool shouldSucceed = !paused && delayMet;

            uint256 recipientBefore = _bondRecipient.balance;
            uint256 wethBefore = address(_weth).balance;

            try game.claimBond(_bondRecipient) {
                require(shouldSucceed, "claimBond: ineligible claim succeeded");
                require(
                    _bondRecipient.balance == recipientBefore + model.bondAmount, "claimBond: recipient ETH mismatch"
                );
                require(address(_weth).balance == wethBefore - model.bondAmount, "claimBond: WETH ETH mismatch");
                model.bondClaimed = true;
                totalBondsWithdrawn += model.bondAmount;
            } catch (bytes memory reason) {
                require(!shouldSucceed, "claimBond: valid claim reverted");
                bytes32 expectedErr = paused ? ERR_WETH_PAUSED : ERR_WETH_DELAY;
                require(keccak256(reason) == expectedErr, "claimBond: unexpected revert reason");
            }
            return;
        }
    }

    function setAnchorState(uint256 _seed, address _caller) external {
        uint256 count = games.length;
        if (count == 0) return;

        address caller =
            (_caller == _proxyAdmin || _caller == address(_vm) || _caller == address(0)) ? UNAUTHORIZED : _caller;

        MockInvariantDisputeGame game = games[_seed % count];
        GameModel storage model = _models[game];
        bool shouldSucceed = isExpectedClaimValid(model) && model.l2SequenceNumber > expectedAnchorSeqNum;

        _vm.prank(caller);
        try _registry.setAnchorState(IDisputeGame(address(game))) {
            require(shouldSucceed, "setAnchorState: invalid anchor game succeeded");
            require(model.l2SequenceNumber > expectedAnchorSeqNum, "setAnchorState: sequence number did not increase");
            expectedAnchorGame = IDisputeGame(address(game));
            expectedAnchorRoot = model.rootClaim;
            expectedAnchorSeqNum = model.l2SequenceNumber;
        } catch (bytes memory reason) {
            require(!shouldSucceed, "setAnchorState: valid anchor game reverted");
            require(
                bytes4(reason) == IAnchorStateRegistry.AnchorStateRegistry_InvalidAnchorGame.selector,
                "setAnchorState: unexpected revert selector"
            );
        }
    }

    function setRespectedGameType(uint8 _choice, uint8 _fault) external {
        GameType nextType = _choice % 3 == 0 ? PRIMARY_GAME_TYPE : (_choice % 3 == 1 ? ALT_GAME_TYPE : UNUSED_GAME_TYPE);

        if (_fault % 4 == 0) {
            _vm.prank(UNAUTHORIZED);
            try _registry.setRespectedGameType(nextType) {
                revert("setRespectedGameType: unauthorized succeeded");
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "setRespectedGameType: unexpected revert selector"
                );
            }
            return;
        }

        _vm.prank(_guardian);
        _registry.setRespectedGameType(nextType);
        expectedRespectedGameType = nextType;
    }

    function updateRetirementTimestamp(uint8 _fault) external {
        if (_fault % 4 == 0) {
            _vm.prank(UNAUTHORIZED);
            try _registry.updateRetirementTimestamp() {
                revert("updateRetirementTimestamp: unauthorized succeeded");
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "updateRetirementTimestamp: unexpected revert selector"
                );
            }
            return;
        }

        // Throttle retirement updates so games can still reach finality and advance the anchor state.
        if (_fault % 8 != 1) return;

        _vm.prank(_guardian);
        _registry.updateRetirementTimestamp();

        uint64 updated = uint64(block.timestamp);
        require(updated >= expectedRetirementTimestamp, "updateRetirementTimestamp: timestamp decreased");
        expectedRetirementTimestamp = updated;
    }

    function blacklistGame(uint256 _seed, uint8 _fault) external {
        if (games.length == 0) return;

        MockInvariantDisputeGame target = games[_seed % games.length];
        if (_fault % 4 == 0) {
            _vm.prank(UNAUTHORIZED);
            try _registry.blacklistDisputeGame(IDisputeGame(address(target))) {
                revert("blacklistDisputeGame: unauthorized succeeded");
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == IAnchorStateRegistry.AnchorStateRegistry_Unauthorized.selector,
                    "blacklistDisputeGame: unexpected revert selector"
                );
            }
            return;
        }

        if (_blacklistedCount >= MAX_BLACKLISTED) return;
        GameModel storage model = _models[target];

        _vm.prank(_guardian);
        _registry.blacklistDisputeGame(IDisputeGame(address(target)));
        if (!model.blacklisted) {
            model.blacklisted = true;
            _blacklistedCount++;
        }
    }

    function pauseAction(uint8 _kind, uint8 _fault) external {
        uint8 op = _kind % 3;

        if (op == 0) {
            bool authorized = _fault % 4 != 0;
            address caller = authorized ? (_fault % 2 == 0 ? _guardian : _incidentResponder) : UNAUTHORIZED;
            bool shouldSucceed = authorized && pauseTimestamp == 0;

            _vm.prank(caller);
            try _systemConfig.pause() {
                require(shouldSucceed, "pause: invalid pause succeeded");
                pauseTimestamp = block.timestamp;
            } catch (bytes memory reason) {
                require(!shouldSucceed, "pause: valid pause reverted");
                bytes4 expectedSel = !authorized
                    ? ISystemConfig.SystemConfig_OnlyGuardianOrIncidentResponder.selector
                    : ISystemConfig.SystemConfig_AlreadyPaused.selector;
                require(bytes4(reason) == expectedSel, "pause: unexpected revert selector");
            }
            return;
        }

        if (op == 1) {
            bool authorized = _fault % 4 != 0;
            address caller = authorized ? _guardian : (_fault % 2 == 0 ? _incidentResponder : UNAUTHORIZED);

            _vm.prank(caller);
            try _systemConfig.unpause() {
                require(authorized, "unpause: unauthorized succeeded");
                pauseTimestamp = 0;
            } catch (bytes memory reason) {
                require(!authorized, "unpause: valid unpause reverted");
                require(bytes4(reason) == ISystemConfig.SystemConfig_OnlyGuardian.selector, "unpause: unexpected error");
            }
            return;
        }

        bool extAuthorized = _fault % 4 != 0;
        address extCaller = extAuthorized ? _guardian : (_fault % 2 == 0 ? _incidentResponder : UNAUTHORIZED);
        bool extShouldSucceed = extAuthorized && pauseTimestamp != 0;

        _vm.prank(extCaller);
        try _systemConfig.extend() {
            require(extShouldSucceed, "extend: invalid extend succeeded");
            pauseTimestamp = block.timestamp;
        } catch (bytes memory reason) {
            require(!extShouldSucceed, "extend: valid extend reverted");
            bytes4 expectedSel = !extAuthorized
                ? ISystemConfig.SystemConfig_OnlyGuardian.selector
                : ISystemConfig.SystemConfig_NotAlreadyPaused.selector;
            require(bytes4(reason) == expectedSel, "extend: unexpected revert selector");
        }
    }

    function advanceTime(uint256 _seed, uint8 _mode) external {
        uint8 kind = _mode % 7;
        uint256 count = games.length;

        if ((kind == 0 || kind == 1) && count > 0) {
            uint256 offset = _seed % count;
            for (uint256 i; i < count; i++) {
                GameModel storage model = _models[games[(offset + i) % count]];
                if (model.resolvedAt == 0) continue;
                uint256 target = kind == 0
                    ? uint256(model.resolvedAt) + FINALITY_DELAY
                    : uint256(model.resolvedAt) + FINALITY_DELAY + 1;
                if (target > block.timestamp) {
                    _vm.warp(target);
                    return;
                }
            }
        }

        if ((kind == 2 || kind == 3) && count > 0) {
            uint256 offset = _seed % count;
            for (uint256 i; i < count; i++) {
                GameModel storage model = _models[games[(offset + i) % count]];
                if (model.unlockedAt == 0 || model.bondClaimed) continue;
                uint256 target = kind == 2 ? model.unlockedAt + WETH_DELAY - 1 : model.unlockedAt + WETH_DELAY;
                if (target > block.timestamp) {
                    _vm.warp(target);
                    return;
                }
            }
        }

        if ((kind == 4 || kind == 5) && pauseTimestamp != 0) {
            uint256 target = kind == 4 ? pauseTimestamp + PAUSE_EXPIRY - 1 : pauseTimestamp + PAUSE_EXPIRY;
            if (target > block.timestamp) {
                _vm.warp(target);
                return;
            }
        }

        _vm.warp(block.timestamp + 1 + (_seed % 1 days));
    }

    function gameCount() external view returns (uint256) {
        return games.length;
    }

    function modelFor(MockInvariantDisputeGame _game) external view returns (GameModel memory) {
        return _models[_game];
    }

    function expectedPaused() public view returns (bool) {
        return pauseTimestamp != 0 && block.timestamp < pauseTimestamp + PAUSE_EXPIRY;
    }

    function isExpectedClaimValid(GameModel memory _model) public view returns (bool) {
        bool retired = _model.createdAt <= expectedRetirementTimestamp;
        bool proper = _model.registered && !_model.blacklisted && !retired && !expectedPaused();
        bool resolved = _model.resolvedAt != 0
            && (_model.status == GameStatus.DEFENDER_WINS || _model.status == GameStatus.CHALLENGER_WINS);
        bool finalized = resolved && block.timestamp - _model.resolvedAt > FINALITY_DELAY;
        return proper && _model.wasRespectedWhenCreated && finalized && _model.status == GameStatus.DEFENDER_WINS;
    }

    function _selectSequenceNumber(uint256 _seqSeed, uint8 _seqMode) private view returns (uint256) {
        uint8 mode = _seqMode % 4;
        if (mode == 0) return expectedAnchorSeqNum;
        if (mode == 1 && expectedAnchorSeqNum > 0) return expectedAnchorSeqNum - 1;
        return expectedAnchorSeqNum + 1 + (_seqSeed % 1000);
    }

    function _recordGame(
        MockInvariantDisputeGame _game,
        GameType _gt,
        bytes32 _root,
        uint256 _seqNum,
        bool _registered,
        uint256 _bond
    )
        private
    {
        bool respected = GameType.unwrap(_gt) == GameType.unwrap(expectedRespectedGameType);
        if (_registered) {
            require(
                _game.wasRespectedGameTypeWhenCreated() == respected,
                "createGame: wasRespectedGameTypeWhenCreated mismatch"
            );
        }

        games.push(_game);
        _models[_game] = GameModel({
            gameType: _gt,
            rootClaim: _root,
            l2SequenceNumber: _seqNum,
            createdAt: uint64(block.timestamp),
            resolvedAt: 0,
            status: GameStatus.IN_PROGRESS,
            registered: _registered,
            wasRespectedWhenCreated: _game.wasRespectedGameTypeWhenCreated(),
            blacklisted: false,
            bondAmount: _bond,
            unlockedAt: 0,
            bondClaimed: false
        });
    }
}

/// @title AnchorStateRegistry_Invariant_Test
/// @notice Stateful invariant suite for `AnchorStateRegistry` and its `DelayedWETH`/`SystemConfig` interactions
///         against deploy-script proxies.
contract AnchorStateRegistry_Invariant_Test is CommonTest {
    GameType private constant ALT_GAME_TYPE = GameType.wrap(99);
    GameType private constant FOREIGN_ASR_GAME_TYPE = GameType.wrap(100);
    uint256 private constant PRIMARY_BOND = 0.5 ether;
    uint256 private constant ALT_BOND = 0.25 ether;

    AnchorStateRegistry_Invariant_Harness private _handler;
    GameType private _primaryGameType;

    function setUp() public override {
        super.setUp();

        _primaryGameType = anchorStateRegistry.respectedGameType();
        assertGt(anchorStateRegistry.disputeGameFinalityDelaySeconds(), 0, "finality delay is zero");
        assertGt(delayedWeth.delay(), 0, "delayed WETH delay is zero");

        // Advance strictly past initial retirementTimestamp so newly created games are not immediately retired.
        vm.warp(anchorStateRegistry.retirementTimestamp() + 1);
        if (block.number < 2) vm.roll(2);

        MockInvariantDisputeGame primaryImpl =
            new MockInvariantDisputeGame(_primaryGameType, anchorStateRegistry, delayedWeth);
        MockInvariantDisputeGame altImpl = new MockInvariantDisputeGame(ALT_GAME_TYPE, anchorStateRegistry, delayedWeth);
        // Point foreignAsrImpl at a distinct registry address to exercise the ASR equality check in isGameRegistered.
        MockInvariantDisputeGame foreignAsrImpl = new MockInvariantDisputeGame(
            FOREIGN_ASR_GAME_TYPE, IAnchorStateRegistry(address(0xF02E164)), delayedWeth
        );
        // Mock respectedGameType() on the foreign registry address so initialize() succeeds during factory.create().
        vm.mockCall(
            address(0xF02E164),
            abi.encodeCall(IAnchorStateRegistry.respectedGameType, ()),
            abi.encode(FOREIGN_ASR_GAME_TYPE)
        );

        vm.startPrank(disputeGameFactory.owner());
        disputeGameFactory.setImplementation(_primaryGameType, IDisputeGame(address(primaryImpl)));
        disputeGameFactory.setInitBond(_primaryGameType, PRIMARY_BOND);
        disputeGameFactory.setImplementation(ALT_GAME_TYPE, IDisputeGame(address(altImpl)));
        disputeGameFactory.setInitBond(ALT_GAME_TYPE, ALT_BOND);
        disputeGameFactory.setImplementation(FOREIGN_ASR_GAME_TYPE, IDisputeGame(address(foreignAsrImpl)));
        disputeGameFactory.setInitBond(FOREIGN_ASR_GAME_TYPE, 0);
        vm.stopPrank();

        _handler = new AnchorStateRegistry_Invariant_Harness(
            AnchorStateRegistry_Invariant_Harness.HarnessConfig({
                cheatcodes: vm,
                registry: anchorStateRegistry,
                factory: disputeGameFactory,
                weth: delayedWeth,
                systemConfig: systemConfig,
                proxyAdmin: address(proxyAdmin),
                primaryGameType: _primaryGameType,
                altGameType: ALT_GAME_TYPE,
                foreignAsrGameType: FOREIGN_ASR_GAME_TYPE,
                primaryImpl: primaryImpl,
                bondRecipient: makeAddr("bond-recipient")
            })
        );

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = _handler.createGame.selector;
        selectors[1] = _handler.resolveGame.selector;
        selectors[2] = _handler.claimBond.selector;
        selectors[3] = _handler.setAnchorState.selector;
        selectors[4] = _handler.setRespectedGameType.selector;
        selectors[5] = _handler.updateRetirementTimestamp.selector;
        selectors[6] = _handler.blacklistGame.selector;
        selectors[7] = _handler.pauseAction.selector;
        selectors[8] = _handler.advanceTime.selector;

        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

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
    /// @custom:invariant Anchor sequence numbers only increase monotonically, legacy `anchors()` mirrors
    ///                   `getAnchorRoot()`, retirement timestamps never decrease, blacklisting is permanent,
    ///                   pause state synchronizes with `SystemConfig`, every game validity predicate matches the
    ///                   independent state model, and `DelayedWETH` stays solvent across all game bonds.
    function invariant_anchorStateRegistry() external view {
        bool paused = _handler.expectedPaused();
        uint64 retirementTs = _handler.expectedRetirementTimestamp();
        uint256 finalityDelay = _handler.FINALITY_DELAY();

        assertEq(anchorStateRegistry.paused(), paused, "AnchorStateRegistry: paused mismatch");
        assertEq(systemConfig.paused(), paused, "SystemConfig: paused mismatch");
        assertEq(
            GameType.unwrap(anchorStateRegistry.respectedGameType()),
            GameType.unwrap(_handler.expectedRespectedGameType()),
            "AnchorStateRegistry: respectedGameType mismatch"
        );
        assertEq(
            anchorStateRegistry.retirementTimestamp(), retirementTs, "AnchorStateRegistry: retirementTimestamp mismatch"
        );
        assertGe(
            retirementTs,
            _handler.INITIAL_RETIREMENT_TIMESTAMP(),
            "AnchorStateRegistry: retirementTimestamp regressed below initial"
        );

        assertEq(
            address(anchorStateRegistry.anchorGame()),
            address(_handler.expectedAnchorGame()),
            "AnchorStateRegistry: anchorGame mismatch"
        );
        (Hash anchorRoot, uint256 anchorSeq) = anchorStateRegistry.getAnchorRoot();
        assertEq(anchorRoot.raw(), _handler.expectedAnchorRoot(), "AnchorStateRegistry: anchor root mismatch");
        assertEq(anchorSeq, _handler.expectedAnchorSeqNum(), "AnchorStateRegistry: anchor sequence number mismatch");
        assertGe(
            anchorSeq,
            _handler.STARTING_ANCHOR_SEQ_NUM(),
            "AnchorStateRegistry: anchor sequence number below starting root"
        );

        (Hash legacyPrimaryRoot, uint256 legacyPrimarySeq) = anchorStateRegistry.anchors(_primaryGameType);
        (Hash legacyAltRoot, uint256 legacyAltSeq) = anchorStateRegistry.anchors(ALT_GAME_TYPE);
        assertEq(legacyPrimaryRoot.raw(), anchorRoot.raw(), "anchors(primary): root mismatch");
        assertEq(legacyPrimarySeq, anchorSeq, "anchors(primary): sequence number mismatch");
        assertEq(legacyAltRoot.raw(), anchorRoot.raw(), "anchors(alt): root mismatch");
        assertEq(legacyAltSeq, anchorSeq, "anchors(alt): sequence number mismatch");

        uint256 count = _handler.gameCount();
        for (uint256 i; i < count; i++) {
            _assertGamePredicates(_handler.games(i), paused, retirementTs, finalityDelay);
        }

        uint256 wethBalance = address(delayedWeth).balance;
        assertGe(wethBalance, delayedWeth.totalSupply(), "DelayedWETH: ETH balance below totalSupply");
        assertEq(
            wethBalance,
            _handler.INITIAL_WETH_BALANCE() + _handler.totalBondsDeposited() - _handler.totalBondsWithdrawn(),
            "DelayedWETH: bond solvency mismatch"
        );
    }

    function _assertGamePredicates(
        MockInvariantDisputeGame _game,
        bool _paused,
        uint64 _retirementTs,
        uint256 _finalityDelay
    )
        private
        view
    {
        AnchorStateRegistry_Invariant_Harness.GameModel memory model = _handler.modelFor(_game);
        IDisputeGame iGame = IDisputeGame(address(_game));

        bool retired = model.createdAt <= _retirementTs;
        bool resolved = model.resolvedAt != 0
            && (model.status == GameStatus.DEFENDER_WINS || model.status == GameStatus.CHALLENGER_WINS);
        bool proper = model.registered && !model.blacklisted && !retired && !_paused;
        bool finalized = resolved && block.timestamp - model.resolvedAt > _finalityDelay;
        bool claimValid =
            proper && model.wasRespectedWhenCreated && finalized && model.status == GameStatus.DEFENDER_WINS;

        assertEq(anchorStateRegistry.isGameRegistered(iGame), model.registered, "isGameRegistered mismatch");
        assertEq(anchorStateRegistry.isGameRespected(iGame), model.wasRespectedWhenCreated, "isGameRespected mismatch");
        assertEq(anchorStateRegistry.isGameBlacklisted(iGame), model.blacklisted, "isGameBlacklisted mismatch");
        assertEq(anchorStateRegistry.isGameRetired(iGame), retired, "isGameRetired mismatch");
        assertEq(anchorStateRegistry.isGameResolved(iGame), resolved, "isGameResolved mismatch");
        assertEq(anchorStateRegistry.isGameProper(iGame), proper, "isGameProper mismatch");
        assertEq(anchorStateRegistry.isGameFinalized(iGame), finalized, "isGameFinalized mismatch");
        assertEq(anchorStateRegistry.isGameClaimValid(iGame), claimValid, "isGameClaimValid mismatch");
    }
}
