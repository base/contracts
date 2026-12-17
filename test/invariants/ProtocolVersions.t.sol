// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";
import { Proxy } from "src/universal/Proxy.sol";
import { EIP1967Helper } from "test/mocks/EIP1967Helper.sol";
import { CommonTest } from "test/setup/CommonTest.sol";

/// @notice Computes the expected `activatedScheduleId(_timestamp)` from a schedule and its hash-chain links.
function expectedActivatedScheduleId(
    uint64[] memory _schedule,
    bytes32[] memory _links,
    uint64 _timestamp
)
    pure
    returns (bytes32)
{
    bytes32 active = bytes32(0);
    for (uint256 i; i < _schedule.length; i++) {
        uint64 ts = _schedule[i];
        if (ts != 0 && ts <= _timestamp) active = _links[i + 1];
    }
    return active;
}

/// @title ProtocolVersions_Invariant_Harness
/// @notice Stateful handler driving `ProtocolVersions` across valid writes, boundary probes, and warps.
contract ProtocolVersions_Invariant_Harness {
    struct Observation {
        uint64 timestamp;
        bytes32 scheduleId;
    }

    uint256 private constant MAX_WINDOW_OBSERVATIONS = 6;
    uint256 private constant MAX_UPGRADES = 10;
    uint64 private constant MAX_SCHEDULE_HORIZON = 5 days;
    address private constant UNAUTHORIZED = address(0xBAD);
    address private constant ALT_UNAUTHORIZED = address(0xBAD2);
    address private constant FALLBACK_RESPONDER = address(0x1337);

    IProtocolVersions private immutable _versions;
    Vm private immutable _vm;
    address private immutable _owner;
    address private immutable _proxyAdmin;
    uint64 private immutable _freezeWindow;
    uint64 private immutable _minNotice;
    uint64 private immutable _immutableWindow;

    uint64[] private _ghostSchedule;
    uint64[] private _frozenTimestamps;
    uint256 public staticHolesMask;
    uint256 public boundaryPinnedMask;
    Observation[] private _boundaryObservations;
    Observation[] private _windowObservations;
    uint256 private _nextEvictSlot;

    address public ghostIncidentResponder;
    uint256 public ghostMinimumProtocolVersion;
    // Invariant handlers ignore target-call reverts, so transition failures persist for the invariant to assert.
    string public transitionViolation;

    constructor(IProtocolVersions _protocolVersions, Vm _cheatcodes, address _proxyAdminOwner, address _admin) {
        _versions = _protocolVersions;
        _vm = _cheatcodes;
        _owner = _proxyAdminOwner;
        _proxyAdmin = _admin;
        _freezeWindow = _protocolVersions.FREEZE_WINDOW();
        _minNotice = _protocolVersions.MIN_NOTICE();
        // `activatedScheduleId(t)` is immutable for `t < now + min(FREEZE_WINDOW, MIN_NOTICE)` (strict `<`):
        // an entry at `now + FREEZE_WINDOW` is frozen (`<=`), but a new upgrade can still be registered at
        // `now + MIN_NOTICE`, which shifts `activatedScheduleId(now + MIN_NOTICE)`.
        _immutableWindow = _freezeWindow < _minNotice ? _freezeWindow : _minNotice;
        require(_immutableWindow > 0, "ProtocolVersions_Invariant_Harness: zero immutable window");

        uint64[] memory initial = _versions.getSchedule();
        _ghostSchedule = initial;
        _frozenTimestamps = new uint64[](initial.length);
        ghostIncidentResponder = _versions.incidentResponder();
        ghostMinimumProtocolVersion = _versions.minimumProtocolVersion();

        uint64 now_ = uint64(block.timestamp);
        _pinScheduleAnchors(now_, initial);
        _pinObservations(now_, initial, false, 0);
    }

    function registerUpgrade(bool _schedule, uint64 _offset, uint256 _minVersion, uint8 _fault) external {
        uint64[] memory beforeSchedule = _ghostSchedule;
        if (beforeSchedule.length >= MAX_UPGRADES) return;

        uint64 noticeFloor = uint64(block.timestamp) + _minNotice;
        bool authorized = _fault % 16 != 0;
        (uint64 prevScheduled,) = _timestampBounds(beforeSchedule, beforeSchedule.length);
        uint64 timestamp;
        if (_fault % 16 == 1) {
            timestamp = noticeFloor - 1;
        } else if (_fault % 16 == 2 && prevScheduled > 0) {
            timestamp = prevScheduled - 1;
        } else if (_schedule) {
            timestamp = _max(prevScheduled, noticeFloor) + (_offset % 4 == 0 ? 0 : _offset % MAX_SCHEDULE_HORIZON);
        }

        uint256 minVersion = _fault % 16 == 3
            ? uint256(type(uint128).max) + 1 + (_minVersion % 1024)
            : (_minVersion % 4 == 0 ? 0 : uint256(uint128(_minVersion)));
        bool shouldSucceed = authorized && (timestamp == 0 || (timestamp >= noticeFloor && timestamp >= prevScheduled))
            && minVersion <= type(uint128).max;

        _vm.prank(authorized ? _owner : _unauthorizedCaller(_owner, ghostIncidentResponder, (_fault & 16) == 0));
        try _versions.registerUpgrade(timestamp, minVersion) returns (uint256 id) {
            if (!shouldSucceed) {
                _recordViolation("registerUpgrade: invalid call succeeded");
                return;
            }
            if (id != beforeSchedule.length) _recordViolation("registerUpgrade: unexpected upgrade id");
            _ghostSchedule.push(timestamp);
            _frozenTimestamps.push(0);
            if (minVersion != 0) ghostMinimumProtocolVersion = minVersion;
            _pinScheduleAnchors(uint64(block.timestamp), _ghostSchedule);
        } catch {
            if (shouldSucceed) _recordViolation("registerUpgrade: valid call reverted");
        }
    }

    function setTimestamp(uint256 _id, uint64 _offset, uint8 _action, uint8 _fault) external {
        uint64[] memory schedule = _ghostSchedule;
        bool authorized = _fault % 16 != 0;
        bool registered = schedule.length > 0 && _fault % 16 != 1;
        uint256 id = registered ? _id % schedule.length : schedule.length;
        (uint64 timestamp, bool shouldSucceed) =
            _selectSetTimestamp(schedule, id, registered, uint64(block.timestamp), _offset, _action);
        shouldSucceed = shouldSucceed && authorized && registered;

        _vm.prank(authorized ? _owner : _unauthorizedCaller(_owner, ghostIncidentResponder, (_fault & 16) == 0));
        try _versions.setTimestamp(id, timestamp) {
            if (!shouldSucceed) {
                _recordViolation("setTimestamp: invalid call succeeded");
                return;
            }
            if (timestamp != schedule[id]) {
                _ghostSchedule[id] = timestamp;
                _pinScheduleAnchors(uint64(block.timestamp), _ghostSchedule);
            }
        } catch {
            if (shouldSucceed) _recordViolation("setTimestamp: valid call reverted");
        }
    }

    function delayTimestamp(uint256 _id, uint64 _offset, uint8 _action, uint8 _fault) external {
        uint64[] memory schedule = _ghostSchedule;
        bool authorized = ghostIncidentResponder != address(0) && _fault % 16 != 0;
        bool registered = schedule.length > 0 && _fault % 16 != 1;
        uint256 id = registered ? _id % schedule.length : schedule.length;
        (uint64 timestamp, bool shouldSucceed) =
            _selectDelayTimestamp(schedule, id, registered, uint64(block.timestamp), _offset, _action);
        shouldSucceed = shouldSucceed && authorized && registered;

        _vm.prank(
            authorized
                ? ghostIncidentResponder
                : _unauthorizedCaller(ghostIncidentResponder, _owner, (_fault & 16) == 0)
        );
        try _versions.delayTimestamp(id, timestamp) {
            if (!shouldSucceed) {
                _recordViolation("delayTimestamp: invalid call succeeded");
                return;
            }
            _ghostSchedule[id] = timestamp;
            _pinScheduleAnchors(uint64(block.timestamp), _ghostSchedule);
        } catch {
            if (shouldSucceed) _recordViolation("delayTimestamp: valid call reverted");
        }
    }

    function setMinimumProtocolVersion(uint256 _version, uint8 _fault) external {
        uint8 faultKind = _fault % 16;
        bool authorized = faultKind != 0;
        uint256 version;
        if (faultKind == 1) {
            version = 0;
        } else if (faultKind == 2) {
            version = uint256(type(uint128).max) + 1 + (_version % 1024);
        } else {
            uint128 bounded = uint128(_version);
            version = bounded == 0 ? 1 : uint256(bounded);
        }
        bool shouldSucceed = authorized && version != 0 && version <= type(uint128).max;

        _vm.prank(authorized ? _owner : _unauthorizedCaller(_owner, ghostIncidentResponder, (_fault & 16) == 0));
        try _versions.setMinimumProtocolVersion(version) {
            if (!shouldSucceed) {
                _recordViolation("setMinimumProtocolVersion: invalid call succeeded");
                return;
            }
            ghostMinimumProtocolVersion = version;
        } catch {
            if (shouldSucceed) _recordViolation("setMinimumProtocolVersion: valid call reverted");
        }
    }

    function setIncidentResponder(address _responder, uint8 _fault) external {
        uint8 faultKind = _fault % 16;
        bool authorized = faultKind != 0;
        // Skip `_proxyAdmin` (OP `Proxy` intercepts admin calls) and `address(_vm)` (cannot be pranked).
        address target = faultKind == 1
            ? address(0)
            : (_responder == _proxyAdmin || _responder == address(0) || _responder == address(_vm)
                    ? FALLBACK_RESPONDER
                    : _responder);

        _vm.prank(authorized ? _owner : _unauthorizedCaller(_owner, ghostIncidentResponder, (_fault & 16) == 0));
        try _versions.setIncidentResponder(target) {
            if (!authorized) {
                _recordViolation("setIncidentResponder: invalid call succeeded");
                return;
            }
            ghostIncidentResponder = target;
        } catch {
            if (authorized) _recordViolation("setIncidentResponder: valid call reverted");
        }
    }

    function warp(uint64 _seconds, uint64 _cutoff, uint8 _mode) external {
        uint64[] memory schedule = _ghostSchedule;
        uint64 nextTime = _nextWarpTimestamp(uint64(block.timestamp), _seconds, _mode, schedule);
        _vm.warp(nextTime);
        _pinScheduleAnchors(nextTime, schedule);
        _pinObservations(nextTime, schedule, true, _cutoff);
    }

    function ghostSchedule() external view returns (uint64[] memory) {
        return _ghostSchedule;
    }

    function frozenTimestamps() external view returns (uint64[] memory) {
        return _frozenTimestamps;
    }

    function boundaryObservations() external view returns (Observation[] memory) {
        return _boundaryObservations;
    }

    function windowObservations() external view returns (Observation[] memory) {
        return _windowObservations;
    }

    function _recordViolation(string memory _reason) private {
        if (bytes(transitionViolation).length == 0) transitionViolation = _reason;
    }

    /// @dev Pins entries entering `FREEZE_WINDOW` and zero holes that sit below a frozen successor.
    function _pinScheduleAnchors(uint64 _now, uint64[] memory _schedule) private {
        uint64 freezeCutoff = _now + _freezeWindow;
        bool hasFrozenAfter;
        for (uint256 i = _schedule.length; i > 0; i--) {
            uint256 idx = i - 1;
            uint64 ts = _schedule[idx];
            if (ts != 0) {
                if (_frozenTimestamps[idx] == 0 && ts <= freezeCutoff) {
                    _frozenTimestamps[idx] = ts;
                }
                if (_frozenTimestamps[idx] != 0) hasFrozenAfter = true;
            } else if (hasFrozenAfter) {
                staticHolesMask |= uint256(1) << idx;
            }
        }
    }

    /// @dev Records immutable `activatedScheduleId` checkpoints: permanent `(ts - 1, ts)` boundary pins per upgrade
    ///      once `ts < now + _immutableWindow`, plus a bounded sliding window of recent horizon samples.
    function _pinObservations(uint64 _now, uint64[] memory _schedule, bool _includeCutoff, uint64 _cutoff) private {
        bytes32[] memory links = _computeLinks(_schedule);
        uint64 immutableCutoff = _now + _immutableWindow;

        for (uint256 i; i < _schedule.length; i++) {
            uint64 ts = _schedule[i];
            if (ts == 0 || (boundaryPinnedMask & (uint256(1) << i)) != 0 || ts >= immutableCutoff) continue;
            boundaryPinnedMask |= uint256(1) << i;
            uint256 count = _boundaryObservations.length;
            if (count >= 2 && _boundaryObservations[count - 2].timestamp == ts) continue;
            _boundaryObservations.push(
                Observation({ timestamp: ts, scheduleId: expectedActivatedScheduleId(_schedule, links, ts) })
            );
            _boundaryObservations.push(
                Observation({ timestamp: ts - 1, scheduleId: expectedActivatedScheduleId(_schedule, links, ts - 1) })
            );
        }

        _pinWindow(_schedule, links, _now);
        uint64 horizon = immutableCutoff - 1;
        _pinWindow(_schedule, links, horizon);
        if (_includeCutoff) {
            uint64 sample = _cutoff % immutableCutoff;
            if (sample != _now && sample != horizon) _pinWindow(_schedule, links, sample);
        }
    }

    function _pinWindow(uint64[] memory _schedule, bytes32[] memory _links, uint64 _timestamp) private {
        bytes32 expected = expectedActivatedScheduleId(_schedule, _links, _timestamp);
        if (_windowObservations.length < MAX_WINDOW_OBSERVATIONS) {
            _windowObservations.push(Observation({ timestamp: _timestamp, scheduleId: expected }));
        } else {
            Observation storage slot = _windowObservations[_nextEvictSlot];
            slot.timestamp = _timestamp;
            slot.scheduleId = expected;
            _nextEvictSlot = (_nextEvictSlot + 1) % MAX_WINDOW_OBSERVATIONS;
        }
    }

    function _selectSetTimestamp(
        uint64[] memory _schedule,
        uint256 _id,
        bool _registered,
        uint64 _now,
        uint64 _offset,
        uint8 _action
    )
        private
        view
        returns (uint64, bool)
    {
        (uint64 prevScheduled, uint64 nextScheduled) = _timestampBounds(_schedule, _id);
        uint64 current = _registered ? _schedule[_id] : 0;
        uint64 noticeFloor = _now + _minNotice;
        uint64 ts;
        uint8 kind = _action % 8;
        if (kind == 0) ts = 0;
        else if (kind == 1) ts = noticeFloor - 1;
        else if (kind == 2 && prevScheduled > 0) ts = prevScheduled - 1;
        else if (kind == 3 && nextScheduled != type(uint64).max) ts = nextScheduled + 1;
        else if (kind == 4 && current != 0) ts = current;
        else ts = _boundedTimestamp(_max(prevScheduled, noticeFloor), nextScheduled, _offset);

        bool valid = ts == current
            || ((current == 0 || current > _now + _freezeWindow)
                && (ts == 0 || ts >= noticeFloor)
                && (((current == 0) == (ts == 0)) || nextScheduled == type(uint64).max)
                && (ts == 0 || (ts >= prevScheduled && ts <= nextScheduled)));
        return (ts, valid);
    }

    function _selectDelayTimestamp(
        uint64[] memory _schedule,
        uint256 _id,
        bool _registered,
        uint64 _now,
        uint64 _offset,
        uint8 _action
    )
        private
        view
        returns (uint64, bool)
    {
        (uint64 prevScheduled, uint64 nextScheduled) = _timestampBounds(_schedule, _id);
        uint64 current = _registered ? _schedule[_id] : 0;
        uint64 noticeFloor = _now + _minNotice;
        uint64 floor = _max(prevScheduled, noticeFloor);
        uint64 earliest = floor > current ? floor : (current < type(uint64).max ? current + 1 : type(uint64).max);
        uint64 ts;
        uint8 kind = _action % 16;
        if (kind == 0) ts = 0;
        else if (kind == 1) ts = current;
        else if (kind == 2) ts = current > 0 ? current - 1 : 0;
        else if (kind == 3 && nextScheduled != type(uint64).max) ts = nextScheduled + 1;
        else if (kind == 4 && current > 0 && current + 1 < noticeFloor) ts = current + 1;
        else if (earliest > nextScheduled) ts = current;
        else ts = _boundedTimestamp(earliest, nextScheduled, _offset);

        bool valid =
            current != 0 && current > _now + _freezeWindow && ts > current && ts >= noticeFloor && ts <= nextScheduled;
        return (ts, valid);
    }

    function _nextWarpTimestamp(
        uint64 _now,
        uint64 _seconds,
        uint8 _mode,
        uint64[] memory _schedule
    )
        private
        view
        returns (uint64)
    {
        if (_mode % 3 == 0) {
            for (uint256 i; i < _schedule.length; i++) {
                uint64 ts = _schedule[i];
                if (ts <= _now) continue;
                uint64 target;
                uint64 pick = _seconds % 4;
                if (pick == 0 && ts > _freezeWindow + 1) target = ts - _freezeWindow - 1;
                else if (pick == 1 && ts > _freezeWindow) target = ts - _freezeWindow;
                else if (pick == 2 && ts > _freezeWindow) target = ts - _freezeWindow + 1;
                else target = ts;
                if (target > _now) return target;
            }
        }
        if (_mode % 3 == 1) return _now + 1 + _seconds % 15 minutes;
        return _now + 1 + _seconds % 2 hours;
    }

    function _unauthorizedCaller(address _authorized, address _alt, bool _preferAlt) private view returns (address) {
        if (_preferAlt && _alt != _authorized && _alt != _proxyAdmin && _alt != address(0) && _alt != address(_vm)) {
            return _alt;
        }
        return _authorized == UNAUTHORIZED ? ALT_UNAUTHORIZED : UNAUTHORIZED;
    }

    function _computeLinks(uint64[] memory _schedule) private pure returns (bytes32[] memory) {
        bytes32[] memory links = new bytes32[](_schedule.length + 1);
        bytes32 expected;
        for (uint256 i; i < _schedule.length; i++) {
            expected = keccak256(abi.encode(expected, i, _schedule[i]));
            links[i + 1] = expected;
        }
        return links;
    }

    function _timestampBounds(uint64[] memory _schedule, uint256 _id) private pure returns (uint64, uint64) {
        uint64 prevScheduled;
        for (uint256 i = _id; i > 0; i--) {
            uint64 previous = _schedule[i - 1];
            if (previous != 0) {
                prevScheduled = previous;
                break;
            }
        }
        for (uint256 i = _id + 1; i < _schedule.length; i++) {
            uint64 next = _schedule[i];
            if (next != 0) return (prevScheduled, next);
        }
        return (prevScheduled, type(uint64).max);
    }

    function _boundedTimestamp(uint64 _earliest, uint64 _latest, uint64 _offset) private pure returns (uint64) {
        if (_earliest >= _latest) return _latest;
        if (_offset % 4 == 0) return _earliest;
        if (_offset % 4 == 1 && _latest != type(uint64).max) return _latest;
        uint64 span = _latest - _earliest;
        if (span > MAX_SCHEDULE_HORIZON) span = MAX_SCHEDULE_HORIZON;
        return _earliest + (_offset % (span + 1));
    }

    function _max(uint64 _a, uint64 _b) private pure returns (uint64) {
        return _a > _b ? _a : _b;
    }
}

/// @title ProtocolVersions_Invariant_Base
/// @notice Shared invariant assertions for `ProtocolVersions` suites.
abstract contract ProtocolVersions_Invariant_Base is CommonTest {
    IProtocolVersions internal _target;
    ProtocolVersions_Invariant_Harness internal _handler;

    /// @custom:invariant Schedule is append-only and monotonic, frozen entries and static holes stay immutable,
    ///                   hash-chain links match fresh recomputation, `activatedScheduleId` agrees with the schedule
    ///                   across past and future cutoffs and never drifts once pinned, and `minimumProtocolVersion`
    ///                   stays in `1..uint128.max` without altering schedule state.
    function invariant_protocolVersions() external view {
        string memory violation = _handler.transitionViolation();
        assertEq(bytes(violation).length, 0, violation);

        uint64[] memory schedule = _target.getSchedule();
        bytes32[] memory links = _assertScheduleAndChain(schedule);
        _assertActivatedScheduleId(schedule, links);
        _assertRolesAndMinVersion();
    }

    function setUp() public virtual override {
        skipIfForkTest("ProtocolVersions invariant requires a local ProtocolVersions deployment");
        super.setUp();
    }

    function _initInvariant(IProtocolVersions _protocolVersions, address _owner, address _admin) internal {
        _target = _protocolVersions;
        _handler = new ProtocolVersions_Invariant_Harness(_protocolVersions, vm, _owner, _admin);
        targetContract(address(_handler));

        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = _handler.registerUpgrade.selector;
        selectors[1] = _handler.setTimestamp.selector;
        selectors[2] = _handler.delayTimestamp.selector;
        selectors[3] = _handler.setMinimumProtocolVersion.selector;
        selectors[4] = _handler.setIncidentResponder.selector;
        selectors[5] = _handler.warp.selector;
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    function _assertScheduleAndChain(uint64[] memory _schedule) internal view returns (bytes32[] memory) {
        uint64[] memory expectedSchedule = _handler.ghostSchedule();
        uint64[] memory frozen = _handler.frozenTimestamps();
        uint256 holesMask = _handler.staticHolesMask();
        assertEq(_schedule.length, expectedSchedule.length, "schedule: length disagrees with model");

        bytes32[] memory links = new bytes32[](_schedule.length + 1);
        uint64 prevNonZero;
        bytes32 expected;
        for (uint256 i; i < _schedule.length; i++) {
            uint64 ts = _schedule[i];
            assertEq(ts, expectedSchedule[i], "schedule: entry disagrees with model");
            if (ts != 0) {
                assertGe(ts, prevNonZero, "schedule: timestamps decreased");
                prevNonZero = ts;
            }
            if (frozen[i] != 0) assertEq(ts, frozen[i], "schedule: frozen entry mutated");
            if ((holesMask & (uint256(1) << i)) != 0) assertEq(ts, 0, "schedule: static hole filled");

            expected = keccak256(abi.encode(expected, i, ts));
            links[i + 1] = expected;
            assertEq(_target.scheduleId(i), expected, "scheduleId(id): hash chain mismatch");
        }
        assertEq(_target.scheduleId(), expected, "scheduleId(): hash chain mismatch");
        return links;
    }

    function _assertActivatedScheduleId(uint64[] memory _schedule, bytes32[] memory _links) internal view {
        assertEq(
            _target.activatedScheduleId(0),
            expectedActivatedScheduleId(_schedule, _links, 0),
            "activatedScheduleId(0): mismatch"
        );
        assertEq(
            _target.activatedScheduleId(type(uint64).max),
            expectedActivatedScheduleId(_schedule, _links, type(uint64).max),
            "activatedScheduleId(max): mismatch"
        );

        uint256 pinnedMask = _handler.boundaryPinnedMask();
        for (uint256 i; i < _schedule.length; i++) {
            uint64 ts = _schedule[i];
            if (ts == 0 || (pinnedMask & (uint256(1) << i)) != 0) continue;
            assertEq(
                _target.activatedScheduleId(ts - 1),
                expectedActivatedScheduleId(_schedule, _links, ts - 1),
                "activatedScheduleId(ts - 1): mismatch"
            );
            assertEq(
                _target.activatedScheduleId(ts),
                expectedActivatedScheduleId(_schedule, _links, ts),
                "activatedScheduleId(ts): mismatch"
            );
        }

        _assertObservations(_schedule, _links, _handler.boundaryObservations(), "activatedScheduleId: boundary changed");
        _assertObservations(_schedule, _links, _handler.windowObservations(), "activatedScheduleId: window changed");
    }

    function _assertObservations(
        uint64[] memory _schedule,
        bytes32[] memory _links,
        ProtocolVersions_Invariant_Harness.Observation[] memory _observations,
        string memory _driftMsg
    )
        internal
        view
    {
        for (uint256 i; i < _observations.length; i++) {
            ProtocolVersions_Invariant_Harness.Observation memory obs = _observations[i];
            bytes32 actual = _target.activatedScheduleId(obs.timestamp);
            assertEq(actual, obs.scheduleId, _driftMsg);
            assertEq(actual, expectedActivatedScheduleId(_schedule, _links, obs.timestamp), _driftMsg);
        }
    }

    function _assertRolesAndMinVersion() internal view {
        assertEq(
            _target.incidentResponder(), _handler.ghostIncidentResponder(), "incident responder disagrees with model"
        );

        uint256 minVersion = _target.minimumProtocolVersion();
        assertGt(minVersion, 0, "minimumProtocolVersion: zero");
        assertLe(minVersion, type(uint128).max, "minimumProtocolVersion: exceeds uint128");
        assertEq(minVersion, _handler.ghostMinimumProtocolVersion(), "minimumProtocolVersion: disagrees with model");
    }
}

/// @title ProtocolVersions_Invariant_Test
/// @notice Runs `ProtocolVersions` invariants against the standard deploy-script proxy.
contract ProtocolVersions_Invariant_Test is ProtocolVersions_Invariant_Base {
    function setUp() public override {
        super.setUp();
        _initInvariant(protocolVersions, proxyAdminOwner, address(proxyAdmin));
    }
}

/// @title ProtocolVersions_ImportedSchedule_Invariant_Test
/// @notice Runs `ProtocolVersions` invariants against a proxy initialized with a historical schedule and static holes.
contract ProtocolVersions_ImportedSchedule_Invariant_Test is ProtocolVersions_Invariant_Base {
    function setUp() public override {
        super.setUp();
        vm.warp(100 days);

        uint64[] memory importedSchedule = new uint64[](6);
        importedSchedule[0] = 10 days;
        importedSchedule[1] = 0; // Historical zero hole below a past activation.
        importedSchedule[2] = 20 days;
        importedSchedule[3] = 0; // Static zero hole below a future activation (isolates StaticScheduleHole on fill).
        importedSchedule[4] = uint64(block.timestamp) + 4 hours;
        importedSchedule[5] = uint64(block.timestamp) + 12 hours;

        Proxy proxy = new Proxy(address(proxyAdmin));
        address impl = EIP1967Helper.getImplementation(address(protocolVersions));
        vm.prank(address(proxyAdmin));
        proxy.upgradeToAndCall(
            impl, abi.encodeCall(IProtocolVersions.initialize, (makeAddr("incident-responder"), importedSchedule, 1))
        );

        _initInvariant(IProtocolVersions(address(proxy)), proxyAdminOwner, address(proxyAdmin));
    }
}
