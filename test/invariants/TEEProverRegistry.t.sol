// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { CborElement, LibCborElement } from "lib/nitro-validator/src/CborDecode.sol";
import { Vm } from "lib/forge-std/src/Vm.sol";

import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { INitroValidator } from "interfaces/L1/proofs/tee/INitroValidator.sol";
import { GameType, GameTypes } from "src/libraries/bridge/Types.sol";
import { TEEProverRegistry } from "src/L1/proofs/tee/TEEProverRegistry.sol";
import { Proxy } from "src/universal/Proxy.sol";
import { CommonTest } from "test/setup/CommonTest.sol";

/// @notice Lightweight `INitroValidator` stub etched at the registry's immutable validator address.
contract StubNitroValidator {
    INitroValidator.Ptrs private _nextPtrs;
    bool private _shouldRevert;

    function setNext(INitroValidator.Ptrs memory _ptrs, bool _revert) external {
        _nextPtrs = _ptrs;
        _shouldRevert = _revert;
    }

    function validateAttestationWithHints(
        bytes calldata,
        bytes calldata,
        bytes calldata
    )
        external
        view
        returns (INitroValidator.Ptrs memory)
    {
        require(!_shouldRevert, "StubNitroValidator: forced revert");
        return _nextPtrs;
    }
}

/// @notice Minimal verifier stub exposing `TEE_IMAGE_HASH()` for `DisputeGameFactory.gameImpls`.
contract StubImageHashVerifier {
    bytes32 public immutable TEE_IMAGE_HASH;

    constructor(bytes32 _imageHash) {
        TEE_IMAGE_HASH = _imageHash;
    }
}

/// @title TEEProverRegistry_Invariant_Harness
/// @notice Stateful handler driving `TEEProverRegistry` across signer registrations, deregistrations,
///         image-hash and game-type rotations, proposer toggles, role transfers, time warps, and fault probes.
contract TEEProverRegistry_Invariant_Harness {
    uint256 private constant NUM_SIGNERS = 8;
    uint256 private constant NUM_PCR0S = 4;
    uint256 private constant NUM_VALID_GAME_TYPES = 3;
    uint256 private constant MS_PER_SECOND = 1000;
    bytes32 private constant DEBUG_MODE_PCR0_HASH = 0xc980e59163ce244bb4bb6211f48c7b46f88a4f40943e84eb99bdc41e129bd293;

    address private constant UNAUTHORIZED = address(0xBAD);
    address private constant ALT_UNAUTHORIZED = address(0xBAD2);
    address private constant ROLE_ACTOR_A = address(0xA11CE);
    address private constant ROLE_ACTOR_B = address(0xB0B);
    address private constant ROLE_ACTOR_C = address(0xCA5E);

    GameType private constant ALT_GAME_TYPE_1 = GameType.wrap(7001);
    GameType private constant ALT_GAME_TYPE_2 = GameType.wrap(7002);
    GameType private constant ZERO_HASH_GAME_TYPE = GameType.wrap(9001);
    GameType private constant UNSET_GAME_TYPE = GameType.wrap(9002);

    TEEProverRegistry private immutable _registry;
    StubNitroValidator private immutable _validator;
    IDisputeGameFactory private immutable _factory;
    Vm private immutable _vm;
    address private immutable _factoryOwner;
    address private immutable _proxyAdmin;
    uint256 private immutable _maxAge;

    address[NUM_SIGNERS] private _signers;
    bytes[NUM_SIGNERS] private _pubKeys;
    bytes[NUM_PCR0S] private _pcr0s;
    bytes32[NUM_PCR0S] private _pcr0Hashes;
    address[NUM_PCR0S] private _verifiers;
    GameType[NUM_VALID_GAME_TYPES] private _validGameTypes;
    address[] private _proposers;

    mapping(uint32 => bytes32) private _ghostGameTypeImageHash;
    mapping(address => bool) public ghostIsRegistered;
    mapping(address => bytes32) public ghostSignerImageHash;
    uint256 public ghostRegisteredCount;
    mapping(address => bool) public ghostIsValidProposer;
    GameType public ghostGameType;
    address public ghostOwner;
    address public ghostManager;
    // Invariant handlers ignore target-call reverts, so transition failures persist for the invariant to assert.
    string public transitionViolation;

    constructor(
        TEEProverRegistry _teeProverRegistry,
        StubNitroValidator _nitroValidator,
        IDisputeGameFactory _disputeGameFactory,
        Vm _cheatcodes,
        address _disputeGameFactoryOwner,
        address _admin,
        address[] memory _initialProposers
    ) {
        _registry = _teeProverRegistry;
        _validator = _nitroValidator;
        _factory = _disputeGameFactory;
        _vm = _cheatcodes;
        _factoryOwner = _disputeGameFactoryOwner;
        _proxyAdmin = _admin;
        _maxAge = _teeProverRegistry.MAX_AGE();

        if (block.timestamp <= _maxAge + 10) {
            _vm.warp(_maxAge + 100);
        }

        for (uint256 i; i < NUM_SIGNERS; i++) {
            bytes32 x = keccak256(abi.encode("tee-signer-x", i));
            bytes32 y = keccak256(abi.encode("tee-signer-y", i));
            _pubKeys[i] = abi.encodePacked(uint8(0x04), x, y);
            _signers[i] = address(uint160(uint256(keccak256(abi.encodePacked(x, y)))));
        }

        for (uint256 i; i < NUM_PCR0S; i++) {
            bytes memory pcr0 = abi.encodePacked(
                keccak256(abi.encode("tee-pcr0-head", i)), bytes16(keccak256(abi.encode("tee-pcr0-tail", i)))
            );
            _pcr0s[i] = pcr0;
            _pcr0Hashes[i] = keccak256(pcr0);
            _verifiers[i] = address(new StubImageHashVerifier(_pcr0Hashes[i]));
        }

        ghostOwner = _registry.owner();
        ghostManager = _registry.manager();
        ghostGameType = _registry.gameType();
        _ghostGameTypeImageHash[GameType.unwrap(ghostGameType)] = _registry.getExpectedImageHash();

        _validGameTypes[0] = ghostGameType;
        _validGameTypes[1] = ALT_GAME_TYPE_1;
        _validGameTypes[2] = ALT_GAME_TYPE_2;

        address zeroHashVerifier = address(new StubImageHashVerifier(bytes32(0)));
        _vm.startPrank(_factoryOwner);
        _factory.setImplementation(ALT_GAME_TYPE_1, IDisputeGame(_verifiers[0]));
        _factory.setImplementation(ALT_GAME_TYPE_2, IDisputeGame(_verifiers[1]));
        _factory.setImplementation(ZERO_HASH_GAME_TYPE, IDisputeGame(zeroHashVerifier));
        _vm.stopPrank();

        _ghostGameTypeImageHash[GameType.unwrap(ALT_GAME_TYPE_1)] = _pcr0Hashes[0];
        _ghostGameTypeImageHash[GameType.unwrap(ALT_GAME_TYPE_2)] = _pcr0Hashes[1];
        _ghostGameTypeImageHash[GameType.unwrap(ZERO_HASH_GAME_TYPE)] = bytes32(0);

        for (uint256 i; i < _initialProposers.length; i++) {
            _trackProposer(_initialProposers[i]);
        }
        _trackProposer(address(0));
        for (uint256 i; i < 4; i++) {
            _trackProposer(address(uint160(uint256(keccak256(abi.encode("tee-proposer", i))))));
        }
    }

    function registerSigner(
        uint8 _signerIdx,
        uint8 _pcr0Idx,
        uint64 _ageSeed,
        uint8 _callerMode,
        uint8 _fault
    )
        external
    {
        uint8 fault = _fault % 16;
        uint256 signerIdx = _signerIdx % NUM_SIGNERS;
        uint256 pcr0Idx = _pcr0Idx % NUM_PCR0S;
        bytes memory tbs = _prepareAttestation(signerIdx, pcr0Idx, _ageSeed, fault);
        bool shouldSucceed = fault == 0 || fault > 9;

        _vm.prank(fault != 1 ? _ownerOrManager(_callerMode) : _unauthorizedForOwnerOrManager());
        try _registry.registerSigner(tbs, hex"0102", hex"0304") {
            if (!shouldSucceed) {
                _recordViolation("registerSigner: invalid call succeeded");
                return;
            }
            address signer = _signers[signerIdx];
            if (!ghostIsRegistered[signer]) {
                ghostIsRegistered[signer] = true;
                ghostRegisteredCount++;
            }
            ghostSignerImageHash[signer] = _pcr0Hashes[pcr0Idx];
        } catch {
            if (shouldSucceed) _recordViolation("registerSigner: valid call reverted");
        }
    }

    function deregisterSigner(uint8 _signerIdx, uint8 _callerMode, uint8 _fault) external {
        address signer = _signers[_signerIdx % NUM_SIGNERS];
        bool authorized = _fault % 8 != 0;
        address caller = authorized ? _ownerOrManager(_callerMode) : _unauthorizedForOwnerOrManager();

        _vm.prank(caller);
        try _registry.deregisterSigner(signer) {
            if (!authorized) {
                _recordViolation("deregisterSigner: unauthorized call succeeded");
                return;
            }
            if (ghostIsRegistered[signer]) {
                ghostIsRegistered[signer] = false;
                ghostSignerImageHash[signer] = bytes32(0);
                ghostRegisteredCount--;
            }
        } catch {
            if (authorized) _recordViolation("deregisterSigner: authorized call reverted");
        }
    }

    function setProposer(uint8 _proposerIdx, bool _isValid, uint8 _fault) external {
        address proposer = _proposers[_proposerIdx % _proposers.length];
        bool authorized = _fault % 8 != 0;
        address caller = authorized ? ghostOwner : _unauthorizedForOwner((_fault & 8) == 0);

        _vm.prank(caller);
        try _registry.setProposer(proposer, _isValid) {
            if (!authorized) {
                _recordViolation("setProposer: unauthorized call succeeded");
                return;
            }
            ghostIsValidProposer[proposer] = _isValid;
        } catch {
            if (authorized) _recordViolation("setProposer: authorized call reverted");
        }
    }

    function setGameType(uint8 _gameTypeIdx, uint8 _fault) external {
        uint8 fault = _fault % 16;
        bool authorized = fault != 1;
        GameType target;
        if (fault == 2) {
            target = ZERO_HASH_GAME_TYPE;
        } else if (fault == 3) {
            target = UNSET_GAME_TYPE;
        } else {
            target = _validGameTypes[_gameTypeIdx % NUM_VALID_GAME_TYPES];
        }

        bool shouldSucceed = authorized && _ghostGameTypeImageHash[GameType.unwrap(target)] != bytes32(0);
        address caller = authorized ? ghostOwner : _unauthorizedForOwner((_fault & 16) == 0);

        _vm.prank(caller);
        try _registry.setGameType(target) {
            if (!shouldSucceed) {
                _recordViolation("setGameType: invalid call succeeded");
                return;
            }
            ghostGameType = target;
        } catch {
            if (shouldSucceed) _recordViolation("setGameType: valid call reverted");
        }
    }

    function rotateVerifierImageHash(uint8 _gameTypeIdx, uint8 _pcr0Idx) external {
        GameType target = _validGameTypes[_gameTypeIdx % NUM_VALID_GAME_TYPES];
        uint256 pcr0Idx = _pcr0Idx % NUM_PCR0S;

        _vm.prank(_factoryOwner);
        _factory.setImplementation(target, IDisputeGame(_verifiers[pcr0Idx]));
        _ghostGameTypeImageHash[GameType.unwrap(target)] = _pcr0Hashes[pcr0Idx];
    }

    function transferManagement(uint8 _actorIdx, uint8 _callerMode, uint8 _fault) external {
        uint8 fault = _fault % 16;
        bool authorized = fault != 1;
        address newManager = fault == 2 ? address(0) : _roleCandidate(_actorIdx);
        bool shouldSucceed = authorized && newManager != address(0);
        address caller = authorized ? _ownerOrManager(_callerMode) : _unauthorizedForOwnerOrManager();

        _vm.prank(caller);
        try _registry.transferManagement(newManager) {
            if (!shouldSucceed) {
                _recordViolation("transferManagement: invalid call succeeded");
                return;
            }
            ghostManager = newManager;
        } catch {
            if (shouldSucceed) _recordViolation("transferManagement: valid call reverted");
        }
    }

    function renounceManagement(uint8 _callerMode, uint8 _fault) external {
        bool authorized = _fault % 8 != 0;
        address caller = authorized ? _ownerOrManager(_callerMode) : _unauthorizedForOwnerOrManager();

        _vm.prank(caller);
        try _registry.renounceManagement() {
            if (!authorized) {
                _recordViolation("renounceManagement: unauthorized call succeeded");
                return;
            }
            ghostManager = address(0);
        } catch {
            if (authorized) _recordViolation("renounceManagement: authorized call reverted");
        }
    }

    function transferOwnership(uint8 _actorIdx, uint8 _fault) external {
        uint8 fault = _fault % 16;
        bool authorized = fault != 1;
        address newOwner = fault == 2 ? address(0) : _roleCandidate(_actorIdx);
        bool shouldSucceed = authorized && newOwner != address(0);
        address caller = authorized ? ghostOwner : _unauthorizedForOwner((_fault & 16) == 0);

        _vm.prank(caller);
        try _registry.transferOwnership(newOwner) {
            if (!shouldSucceed) {
                _recordViolation("transferOwnership: invalid call succeeded");
                return;
            }
            ghostOwner = newOwner;
        } catch {
            if (shouldSucceed) _recordViolation("transferOwnership: valid call reverted");
        }
    }

    function warp(uint64 _seconds) external {
        uint256 delta = 1 + (uint256(_seconds) % (2 * _maxAge));
        _vm.warp(block.timestamp + delta);
    }

    function signers() external view returns (address[] memory) {
        address[] memory out = new address[](NUM_SIGNERS);
        for (uint256 i; i < NUM_SIGNERS; i++) {
            out[i] = _signers[i];
        }
        return out;
    }

    function proposers() external view returns (address[] memory) {
        return _proposers;
    }

    function ghostExpectedImageHash() external view returns (bytes32) {
        return _ghostGameTypeImageHash[GameType.unwrap(ghostGameType)];
    }

    function debugModePcr0Hash() external pure returns (bytes32) {
        return DEBUG_MODE_PCR0_HASH;
    }

    function _trackProposer(address _proposer) private {
        for (uint256 i; i < _proposers.length; i++) {
            if (_proposers[i] == _proposer) return;
        }
        _proposers.push(_proposer);
        ghostIsValidProposer[_proposer] = _registry.isValidProposer(_proposer);
    }

    function _recordViolation(string memory _reason) private {
        if (bytes(transitionViolation).length == 0) transitionViolation = _reason;
    }

    function _prepareAttestation(
        uint256 _signerIdx,
        uint256 _pcr0Idx,
        uint64 _ageSeed,
        uint8 _fault
    )
        private
        returns (bytes memory)
    {
        bytes memory pcr0 = _fault == 7 ? new bytes(48) : _pcr0s[_pcr0Idx];
        bytes memory pubKey = _fault == 9
            ? abi.encodePacked(uint8(0x02), bytes32(uint256(1)), bytes32(uint256(2)))
            : _pubKeys[_signerIdx];
        uint64 timestampMs = _selectAttestationTimestampMs(_ageSeed, _fault);
        _validator.setNext(_buildPtrs(timestampMs, _fault, _ageSeed), _fault == 2);
        return abi.encodePacked(pcr0, pubKey);
    }

    function _selectAttestationTimestampMs(uint64 _ageSeed, uint8 _fault) private view returns (uint64) {
        uint256 nowSec = block.timestamp;
        if (_fault == 3) {
            // Boundary: attestationTimestamp + MAX_AGE <= block.timestamp
            uint256 staleSec = nowSec - _maxAge - (_ageSeed % 2);
            return uint64(staleSec * MS_PER_SECOND + (_ageSeed % MS_PER_SECOND));
        }
        if (_fault == 4) {
            // Boundary: attestationTimestamp >= block.timestamp
            uint256 futureSec = nowSec + (_ageSeed % 2);
            return uint64(futureSec * MS_PER_SECOND + (_ageSeed % MS_PER_SECOND));
        }

        uint256 age;
        if (_ageSeed % 4 == 0) {
            age = 1;
        } else if (_ageSeed % 4 == 1) {
            age = _maxAge - 1;
        } else {
            age = 1 + (uint256(_ageSeed) % (_maxAge - 1));
        }
        return uint64((nowSec - age) * MS_PER_SECOND + (_ageSeed % MS_PER_SECOND));
    }

    function _buildPtrs(
        uint64 _timestampMs,
        uint8 _fault,
        uint64 _seed
    )
        private
        pure
        returns (INitroValidator.Ptrs memory)
    {
        INitroValidator.Ptrs memory ptrs;
        ptrs.timestamp = _timestampMs;
        ptrs.cabundle = new CborElement[](0);

        if (_fault == 5 && _seed % 2 == 0) {
            ptrs.pcrs = new CborElement[](0);
        } else {
            ptrs.pcrs = new CborElement[](1);
            if (_fault == 5) {
                ptrs.pcrs[0] = LibCborElement.toCborElement(0xf6, 0, 0);
            } else if (_fault == 6) {
                uint256 badLen = _seed % 2 == 0 ? 47 : 49;
                ptrs.pcrs[0] = LibCborElement.toCborElement(0x40, 0, badLen);
            } else {
                ptrs.pcrs[0] = LibCborElement.toCborElement(0x40, 0, 48);
            }
        }

        uint256 pubKeyLen = _fault == 8 ? 64 : 65;
        ptrs.publicKey = LibCborElement.toCborElement(0x40, 48, pubKeyLen);
        return ptrs;
    }

    function _ownerOrManager(uint8 _callerMode) private view returns (address) {
        if (_callerMode % 2 == 1 && ghostManager != address(0)) {
            return ghostManager;
        }
        return ghostOwner;
    }

    function _unauthorizedForOwner(bool _preferManager) private view returns (address) {
        if (
            _preferManager && ghostManager != address(0) && ghostManager != ghostOwner && ghostManager != _proxyAdmin
                && ghostManager != address(_vm)
        ) {
            return ghostManager;
        }
        return _safeUnauthorized();
    }

    function _unauthorizedForOwnerOrManager() private view returns (address) {
        return _safeUnauthorized();
    }

    function _safeUnauthorized() private view returns (address) {
        if (UNAUTHORIZED != ghostOwner && UNAUTHORIZED != ghostManager) {
            return UNAUTHORIZED;
        }
        return ALT_UNAUTHORIZED;
    }

    function _roleCandidate(uint8 _actorIdx) private view returns (address) {
        uint256 pick = _actorIdx % 4;
        if (pick == 0) return ROLE_ACTOR_A;
        if (pick == 1) return ROLE_ACTOR_B;
        if (pick == 2) return ROLE_ACTOR_C;
        return _factoryOwner;
    }
}

/// @title TEEProverRegistry_Invariant_Base
/// @notice Shared invariant assertions for `TEEProverRegistry` suites.
abstract contract TEEProverRegistry_Invariant_Base is CommonTest {
    TEEProverRegistry internal _target;
    TEEProverRegistry_Invariant_Harness internal _handler;

    /// @custom:invariant `_registeredSigners` / `getRegisteredSigners()` stays in bijection with `isRegisteredSigner`
    ///                   and `signerImageHash`, `isValidSigner` reflects `isRegisteredSigner` and the current
    ///                   `gameType`'s `TEE_IMAGE_HASH` across verifier and `gameType` rotations, `isValidProposer`
    ///                   and role ownership stay consistent with authorized transitions, and unauthorized or invalid
    ///                   calls never mutate state.
    function invariant_teeProverRegistry() external view {
        string memory violation = _handler.transitionViolation();
        assertEq(bytes(violation).length, 0, violation);

        _assertRolesAndGameType();
        _assertSignerSetAndValidity();
        _assertProposers();
    }

    function _initInvariant(address _owner, address _manager, address[] memory _initialProposers) internal {
        StubNitroValidator validator = new StubNitroValidator();
        GameType initialGameType = GameTypes.AGGREGATE_VERIFIER;

        address initialVerifier = address(new StubImageHashVerifier(keccak256("initial-tee-image-hash")));
        address factoryOwner = disputeGameFactory.owner();
        vm.prank(factoryOwner);
        disputeGameFactory.setImplementation(initialGameType, IDisputeGame(initialVerifier));

        TEEProverRegistry impl =
            new TEEProverRegistry({ nitroValidator: INitroValidator(address(validator)), factory: disputeGameFactory });
        Proxy proxy = new Proxy(address(proxyAdmin));
        vm.prank(address(proxyAdmin));
        proxy.upgradeToAndCall(
            address(impl),
            abi.encodeCall(TEEProverRegistry.initialize, (_owner, _manager, _initialProposers, initialGameType))
        );

        _target = TEEProverRegistry(address(proxy));
        _handler = new TEEProverRegistry_Invariant_Harness(
            _target, validator, disputeGameFactory, vm, factoryOwner, address(proxyAdmin), _initialProposers
        );
        targetContract(address(_handler));

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = _handler.registerSigner.selector;
        selectors[1] = _handler.deregisterSigner.selector;
        selectors[2] = _handler.setProposer.selector;
        selectors[3] = _handler.setGameType.selector;
        selectors[4] = _handler.rotateVerifierImageHash.selector;
        selectors[5] = _handler.transferManagement.selector;
        selectors[6] = _handler.renounceManagement.selector;
        selectors[7] = _handler.transferOwnership.selector;
        selectors[8] = _handler.warp.selector;
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    function _assertRolesAndGameType() private view {
        assertEq(_target.owner(), _handler.ghostOwner(), "owner disagrees with model");
        assertTrue(_target.owner() != address(0), "owner unexpectedly zero");
        assertEq(_target.manager(), _handler.ghostManager(), "manager disagrees with model");
        assertEq(
            GameType.unwrap(_target.gameType()),
            GameType.unwrap(_handler.ghostGameType()),
            "gameType disagrees with model"
        );
        assertEq(
            _target.getExpectedImageHash(),
            _handler.ghostExpectedImageHash(),
            "getExpectedImageHash disagrees with model"
        );
    }

    function _assertSignerSetAndValidity() private view {
        address[] memory registered = _target.getRegisteredSigners();
        assertEq(registered.length, _handler.ghostRegisteredCount(), "registered signers length mismatch");

        bytes32 expectedImageHash = _target.getExpectedImageHash();
        bytes32 debugPcr0Hash = _handler.debugModePcr0Hash();

        // Every address in getRegisteredSigners() must be unique, registered, and have a valid non-debug image hash.
        for (uint256 i; i < registered.length; i++) {
            address s = registered[i];
            assertTrue(_target.isRegisteredSigner(s), "enumerable member not registered in mapping");
            assertTrue(_handler.ghostIsRegistered(s), "enumerable member missing from model");
            bytes32 hash = _target.signerImageHash(s);
            assertEq(hash, _handler.ghostSignerImageHash(s), "enumerable member image hash mismatch");
            assertTrue(hash != bytes32(0), "registered signer has zero image hash");
            assertTrue(hash != debugPcr0Hash, "registered signer has debug-mode PCR0 hash");

            for (uint256 j = i + 1; j < registered.length; j++) {
                assertTrue(s != registered[j], "duplicate address in getRegisteredSigners");
            }
        }

        // Every candidate signer in the pool must agree across mappings, enumerable set, and isValidSigner().
        address[] memory pool = _handler.signers();
        for (uint256 i; i < pool.length; i++) {
            address s = pool[i];
            bool expectedReg = _handler.ghostIsRegistered(s);
            bytes32 expectedHash = _handler.ghostSignerImageHash(s);

            assertEq(_target.isRegisteredSigner(s), expectedReg, "isRegisteredSigner disagrees with model");
            assertEq(_target.signerImageHash(s), expectedHash, "signerImageHash disagrees with model");

            if (!expectedReg) {
                assertEq(_target.signerImageHash(s), bytes32(0), "unregistered signer has non-zero image hash");
            }

            bool inSet = _contains(registered, s);
            assertEq(inSet, expectedReg, "getRegisteredSigners membership disagrees with isRegisteredSigner");

            bool expectedValid = expectedReg && expectedHash == expectedImageHash;
            assertEq(_target.isValidSigner(s), expectedValid, "isValidSigner disagrees with model");
        }
    }

    function _assertProposers() private view {
        address[] memory pool = _handler.proposers();
        for (uint256 i; i < pool.length; i++) {
            address p = pool[i];
            assertEq(
                _target.isValidProposer(p), _handler.ghostIsValidProposer(p), "isValidProposer disagrees with model"
            );
        }
    }

    function _contains(address[] memory _values, address _targetAddr) private pure returns (bool) {
        for (uint256 i; i < _values.length; i++) {
            if (_values[i] == _targetAddr) return true;
        }
        return false;
    }
}

/// @title TEEProverRegistry_Invariant_Test
/// @notice Runs `TEEProverRegistry` invariants with `owner == manager` (matching `SystemDeploy` defaults).
contract TEEProverRegistry_Invariant_Test is TEEProverRegistry_Invariant_Base {
    function setUp() public override {
        super.setUp();
        address[] memory initialProposers = new address[](2);
        initialProposers[0] = makeAddr("tee-proposer");
        initialProposers[1] = makeAddr("tee-challenger");
        _initInvariant(proxyAdminOwner, proxyAdminOwner, initialProposers);
    }
}

/// @title TEEProverRegistry_DistinctManager_Invariant_Test
/// @notice Runs `TEEProverRegistry` invariants against a proxy initialized with distinct owner and manager roles
///         and an initial proposer list containing `address(0)`.
contract TEEProverRegistry_DistinctManager_Invariant_Test is TEEProverRegistry_Invariant_Base {
    function setUp() public override {
        super.setUp();
        address[] memory initialProposers = new address[](3);
        initialProposers[0] = makeAddr("initial-proposer-1");
        initialProposers[1] = address(0); // Must be skipped during initialize.
        initialProposers[2] = makeAddr("initial-proposer-2");
        _initInvariant(makeAddr("distinct-owner"), makeAddr("distinct-manager"), initialProposers);
    }
}
