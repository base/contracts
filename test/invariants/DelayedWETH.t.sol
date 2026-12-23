// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";

import { IDelayedWETH } from "interfaces/L1/proofs/IDelayedWETH.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";

import { CommonTest } from "test/setup/CommonTest.sol";

/// @title DelayedWETH_Invariant_Harness
/// @notice Stateful handler driving `DelayedWETH` deposits, transfers, unlock delay resets, partial/full withdrawals,
///         owner `hold()`/`recover()` actions, `SystemConfig` pause/unpause/extend/expiry transitions, and
/// exact-boundary warps.
/// @dev Designed for `fail-on-revert = true`: every transition assertion reverts immediately via `require`.
contract DelayedWETH_Invariant_Harness {
    struct UnlockModel {
        uint256 amount;
        uint256 timestamp;
    }

    uint256 private constant ACTOR_COUNT = 4;
    uint256 private constant MAX_DEPOSIT = 5 ether;
    address private constant UNAUTHORIZED = address(0xBAD);

    bytes32 private constant ERR_PAUSED =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: contract is paused"));
    bytes32 private constant ERR_INSUFFICIENT_UNLOCKED =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: insufficient unlocked withdrawal"));
    bytes32 private constant ERR_NOT_UNLOCKED =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: withdrawal not unlocked"));
    bytes32 private constant ERR_DELAY_NOT_MET =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: withdrawal delay not met"));
    bytes32 private constant ERR_NOT_OWNER =
        keccak256(abi.encodeWithSignature("Error(string)", "DelayedWETH: not owner"));

    uint256 public immutable INITIAL_ETH_BALANCE;
    uint256 public immutable DELAY_SECONDS;
    uint256 public immutable PAUSE_EXPIRY;

    Vm private immutable _vm;
    IDelayedWETH private immutable _weth;
    ISystemConfig private immutable _systemConfig;
    address private immutable _owner;
    address private immutable _guardian;
    address private immutable _incidentResponder;

    address[ACTOR_COUNT] private _actors;
    mapping(address => uint256) public expectedBalance;
    mapping(address => mapping(address => UnlockModel)) private _unlocks;

    uint256 public totalDeposited;
    uint256 public totalWithdrawn;
    uint256 public totalRecovered;
    uint256 public totalHeld;
    uint256 public pauseTimestamp;

    constructor(
        Vm _cheatcodes,
        IDelayedWETH _delayedWeth,
        ISystemConfig _config,
        address _actor0,
        address _actor1,
        address _actor2
    ) {
        _vm = _cheatcodes;
        _weth = _delayedWeth;
        _systemConfig = _config;
        _owner = _delayedWeth.proxyAdminOwner();
        _guardian = _config.guardian();
        _incidentResponder = _config.incidentResponder();

        DELAY_SECONDS = _delayedWeth.delay();
        PAUSE_EXPIRY = _config.pauseExpiry();
        INITIAL_ETH_BALANCE = address(_delayedWeth).balance;
        pauseTimestamp = _config.pauseTimestamp();

        _actors[0] = _actor0;
        _actors[1] = _actor1;
        _actors[2] = _actor2;
        _actors[3] = _owner;
    }

    function deposit(uint256 _actorSeed, uint256 _amount, uint8 _mode) external {
        address actor = _actor(_actorSeed);
        uint256 amount = _amount % (MAX_DEPOSIT + 1);
        _vm.deal(actor, actor.balance + amount);

        uint256 ethBefore = address(_weth).balance;
        uint256 balBefore = _weth.balanceOf(actor);

        _vm.prank(actor);
        if (_mode % 3 == 0) {
            _weth.deposit{ value: amount }();
        } else if (_mode % 3 == 1) {
            (bool ok,) = address(_weth).call{ value: amount }("");
            require(ok, "deposit: receive failed");
        } else {
            (bool ok,) = address(_weth).call{ value: amount }(hex"deadbeef");
            require(ok, "deposit: fallback failed");
        }

        require(address(_weth).balance == ethBefore + amount, "deposit: ETH balance mismatch");
        require(_weth.balanceOf(actor) == balBefore + amount, "deposit: WETH balance mismatch");

        expectedBalance[actor] += amount;
        totalDeposited += amount;
    }

    function transferWeth(uint256 _fromSeed, uint256 _toSeed, uint256 _amount, bool _useTransferFrom) external {
        address from = _actor(_fromSeed);
        address to = _actor(_toSeed);
        uint256 fromBal = expectedBalance[from];
        uint256 amount = fromBal == 0 ? 1 : _amount % (fromBal + 2);
        bool shouldSucceed = amount <= fromBal;

        if (_useTransferFrom && from != to) {
            _vm.prank(from);
            _weth.approve(to, amount);
            _vm.prank(to);
            try _weth.transferFrom(from, to, amount) returns (bool ok) {
                require(shouldSucceed && ok, "transferFrom: invalid call succeeded");
                expectedBalance[from] -= amount;
                expectedBalance[to] += amount;
            } catch {
                require(!shouldSucceed, "transferFrom: valid call reverted");
            }
            return;
        }

        _vm.prank(from);
        try _weth.transfer(to, amount) returns (bool ok) {
            require(shouldSucceed && ok, "transfer: invalid call succeeded");
            expectedBalance[from] -= amount;
            expectedBalance[to] += amount;
        } catch {
            require(!shouldSucceed, "transfer: valid call reverted");
        }
    }

    function unlock(uint256 _actorSeed, uint256 _subSeed, uint256 _amount) external {
        address actor = _actor(_actorSeed);
        address sub = _actor(_subSeed);
        uint256 amount = _amount % (MAX_DEPOSIT + 1);

        _vm.prank(actor);
        _weth.unlock(sub, amount);

        UnlockModel storage wd = _unlocks[actor][sub];
        wd.timestamp = block.timestamp;
        wd.amount += amount;

        (uint256 actualAmount, uint256 actualTimestamp) = _weth.withdrawals(actor, sub);
        require(actualAmount == wd.amount, "unlock: amount mismatch");
        require(actualTimestamp == wd.timestamp, "unlock: timestamp mismatch");
    }

    function withdraw(
        uint256 _actorSeed,
        uint256 _subSeed,
        uint256 _amountSeed,
        bool _singleArg,
        uint8 _probeMode
    )
        external
    {
        address actor = _actor(_actorSeed);
        address sub = _singleArg ? actor : _actor(_subSeed);
        UnlockModel storage wd = _unlocks[actor][sub];

        uint256 wad = _selectWithdrawAmount(actor, wd.amount, _amountSeed, _probeMode);
        uint256 ethBefore = address(_weth).balance;
        uint256 actorEthBefore = actor.balance;

        uint8 expectedError = _expectedWithdrawError(actor, wd, wad, ethBefore);

        _vm.prank(actor);
        if (_singleArg) {
            try _weth.withdraw(wad) {
                require(expectedError == 0, "withdraw(1): ineligible withdraw succeeded");
                _recordWithdrawSuccess(actor, wd, wad, ethBefore, actorEthBefore);
            } catch (bytes memory reason) {
                require(expectedError != 0, "withdraw(1): valid withdraw reverted");
                _assertWithdrawRevert(reason, expectedError);
            }
        } else {
            try _weth.withdraw(sub, wad) {
                require(expectedError == 0, "withdraw(2): ineligible withdraw succeeded");
                _recordWithdrawSuccess(actor, wd, wad, ethBefore, actorEthBefore);
            } catch (bytes memory reason) {
                require(expectedError != 0, "withdraw(2): valid withdraw reverted");
                _assertWithdrawRevert(reason, expectedError);
            }
        }
    }

    function hold(uint256 _actorSeed, uint256 _amountSeed, bool _holdAll, uint8 _fault) external {
        address guy = _actor(_actorSeed);
        uint256 guyBal = expectedBalance[guy];

        if (_fault % 4 == 0) {
            _vm.prank(UNAUTHORIZED);
            if (_holdAll) {
                try _weth.hold(guy) {
                    revert("hold(1): unauthorized succeeded");
                } catch (bytes memory reason) {
                    require(keccak256(reason) == ERR_NOT_OWNER, "hold(1): unexpected unauthorized error");
                }
            } else {
                try _weth.hold(guy, 1) {
                    revert("hold(2): unauthorized succeeded");
                } catch (bytes memory reason) {
                    require(keccak256(reason) == ERR_NOT_OWNER, "hold(2): unexpected unauthorized error");
                }
            }
            return;
        }

        uint256 ethBefore = address(_weth).balance;
        if (_holdAll) {
            _vm.prank(_owner);
            _weth.hold(guy);
            require(address(_weth).balance == ethBefore, "hold(1): ETH balance mutated");
            expectedBalance[guy] -= guyBal;
            expectedBalance[_owner] += guyBal;
            totalHeld += guyBal;
            return;
        }

        uint256 wad = guyBal == 0 ? 1 : _amountSeed % (guyBal + 2);
        bool shouldSucceed = wad <= guyBal;

        _vm.prank(_owner);
        try _weth.hold(guy, wad) {
            require(shouldSucceed, "hold(2): over-balance hold succeeded");
            require(address(_weth).balance == ethBefore, "hold(2): ETH balance mutated");
            expectedBalance[guy] -= wad;
            expectedBalance[_owner] += wad;
            totalHeld += wad;
        } catch {
            require(!shouldSucceed, "hold(2): valid hold reverted");
        }
    }

    function recover(uint256 _amountSeed, uint8 _mode, uint8 _fault) external {
        if (_fault % 4 == 0) {
            _vm.prank(UNAUTHORIZED);
            try _weth.recover(1 ether) {
                revert("recover: unauthorized succeeded");
            } catch (bytes memory reason) {
                require(keccak256(reason) == ERR_NOT_OWNER, "recover: unexpected unauthorized error");
            }
            return;
        }

        // Throttle recovery frequency so normal deposit/unlock/withdraw flows are heavily exercised before draining.
        if (_fault % 8 != 1) return;

        uint256 ethBefore = address(_weth).balance;
        uint256 ownerBefore = _owner.balance;
        uint256 requested;
        uint8 kind = _mode % 4;
        if (kind == 0) {
            requested = 0;
        } else if (kind == 1 && ethBefore > 0) {
            requested = (_amountSeed % ethBefore) + 1;
        } else if (kind == 2) {
            requested = ethBefore;
        } else {
            requested = ethBefore + 1 ether + (_amountSeed % 5 ether);
        }

        uint256 expectedPulled = requested < ethBefore ? requested : ethBefore;

        _vm.prank(_owner);
        _weth.recover(requested);

        require(address(_weth).balance == ethBefore - expectedPulled, "recover: contract ETH mismatch");
        require(_owner.balance == ownerBefore + expectedPulled, "recover: owner ETH mismatch");
        require(expectedPulled <= ethBefore && expectedPulled <= requested, "recover: pulled out of bounds");

        totalRecovered += expectedPulled;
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
        uint8 kind = _mode % 5;

        if (kind == 0 || kind == 1) {
            uint256 actorOffset = _seed % ACTOR_COUNT;
            uint256 subOffset = (_seed >> 4) % ACTOR_COUNT;
            for (uint256 i; i < ACTOR_COUNT; i++) {
                address actor = _actor(actorOffset + i);
                for (uint256 j; j < ACTOR_COUNT; j++) {
                    address sub = _actor(subOffset + j);
                    UnlockModel storage wd = _unlocks[actor][sub];
                    if (wd.timestamp == 0) continue;
                    uint256 target = kind == 0 ? wd.timestamp + DELAY_SECONDS - 1 : wd.timestamp + DELAY_SECONDS;
                    if (target > block.timestamp) {
                        _vm.warp(target);
                        return;
                    }
                }
            }
        }

        if ((kind == 2 || kind == 3) && pauseTimestamp != 0) {
            uint256 target = kind == 2 ? pauseTimestamp + PAUSE_EXPIRY - 1 : pauseTimestamp + PAUSE_EXPIRY;
            if (target > block.timestamp) {
                _vm.warp(target);
                return;
            }
        }

        _vm.warp(block.timestamp + 1 + (_seed % (DELAY_SECONDS + 1)));
    }

    function actorCount() external pure returns (uint256) {
        return ACTOR_COUNT;
    }

    function actorAt(uint256 _index) external view returns (address) {
        return _actors[_index];
    }

    function unlockFor(address _actorAddr, address _subAddr) external view returns (UnlockModel memory) {
        return _unlocks[_actorAddr][_subAddr];
    }

    function expectedPaused() public view returns (bool) {
        return pauseTimestamp != 0 && block.timestamp < pauseTimestamp + PAUSE_EXPIRY;
    }

    function _actor(uint256 _seed) private view returns (address) {
        return _actors[_seed % ACTOR_COUNT];
    }

    function _selectWithdrawAmount(
        address _actorAddr,
        uint256 _unlockedAmount,
        uint256 _amountSeed,
        uint8 _probeMode
    )
        private
        view
        returns (uint256)
    {
        uint8 mode = _probeMode % 4;
        if (mode == 0) {
            uint256 bal = expectedBalance[_actorAddr];
            return _unlockedAmount < bal ? _unlockedAmount : bal;
        }
        if (mode == 1) return _unlockedAmount + 1;
        if (mode == 2) return 0;
        return _unlockedAmount == 0 ? 1 : (_amountSeed % _unlockedAmount) + 1;
    }

    function _expectedWithdrawError(
        address _actorAddr,
        UnlockModel storage _wd,
        uint256 _wad,
        uint256 _contractEth
    )
        private
        view
        returns (uint8)
    {
        if (expectedPaused()) return 1;
        if (_wd.amount < _wad) return 2;
        if (_wd.timestamp == 0) return 3;
        if (_wd.timestamp + DELAY_SECONDS > block.timestamp) return 4;
        if (expectedBalance[_actorAddr] < _wad || _contractEth < _wad) return 5;
        return 0;
    }

    function _recordWithdrawSuccess(
        address _actorAddr,
        UnlockModel storage _wd,
        uint256 _wad,
        uint256 _ethBefore,
        uint256 _actorEthBefore
    )
        private
    {
        require(address(_weth).balance == _ethBefore - _wad, "withdraw: contract ETH mismatch");
        require(_actorAddr.balance == _actorEthBefore + _wad, "withdraw: actor ETH mismatch");
        _wd.amount -= _wad;
        expectedBalance[_actorAddr] -= _wad;
        totalWithdrawn += _wad;
    }

    function _assertWithdrawRevert(bytes memory _reason, uint8 _expectedError) private pure {
        if (_expectedError == 1) {
            require(keccak256(_reason) == ERR_PAUSED, "withdraw: expected paused revert");
        } else if (_expectedError == 2) {
            require(keccak256(_reason) == ERR_INSUFFICIENT_UNLOCKED, "withdraw: expected insufficient unlocked revert");
        } else if (_expectedError == 3) {
            require(keccak256(_reason) == ERR_NOT_UNLOCKED, "withdraw: expected not unlocked revert");
        } else if (_expectedError == 4) {
            require(keccak256(_reason) == ERR_DELAY_NOT_MET, "withdraw: expected delay not met revert");
        } else {
            require(_reason.length == 0, "withdraw: expected empty balance/ETH revert");
        }
    }
}

/// @title DelayedWETH_Invariant_Test
/// @notice Stateful invariant suite for `DelayedWETH` against the deploy-script proxy and `SystemConfig`.
contract DelayedWETH_Invariant_Test is CommonTest {
    DelayedWETH_Invariant_Harness private _handler;

    function setUp() public override {
        super.setUp();

        assertGt(delayedWeth.delay(), 0, "delayed WETH delay is zero");
        assertEq(address(delayedWeth.systemConfig()), address(systemConfig), "unexpected systemConfig");
        assertEq(delayedWeth.proxyAdminOwner().code.length, 0, "proxyAdminOwner must accept ETH");

        _handler = new DelayedWETH_Invariant_Harness(
            vm, delayedWeth, systemConfig, makeAddr("weth-actor-0"), makeAddr("weth-actor-1"), makeAddr("weth-actor-2")
        );

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = _handler.deposit.selector;
        selectors[1] = _handler.transferWeth.selector;
        selectors[2] = _handler.unlock.selector;
        selectors[3] = _handler.withdraw.selector;
        selectors[4] = _handler.hold.selector;
        selectors[5] = _handler.recover.selector;
        selectors[6] = _handler.pauseAction.selector;
        selectors[7] = _handler.advanceTime.selector;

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
    /// @custom:invariant DelayedWETH ETH solvency (`balance >= totalSupply`), exact ETH/WETH conservation across
    ///                   deposits, withdrawals, holds, and recoveries, per-subaccount unlock delay state, and
    ///                   SystemConfig pause synchronization all agree with the independent state model.
    function invariant_delayedWeth() external view {
        uint256 contractEth = address(delayedWeth).balance;
        uint256 supply = delayedWeth.totalSupply();
        assertGe(contractEth, supply, "DelayedWETH: ETH balance below totalSupply");
        assertEq(contractEth, supply, "DelayedWETH: ETH balance disagrees with totalSupply");

        uint256 deposited = _handler.totalDeposited();
        uint256 withdrawn = _handler.totalWithdrawn();
        uint256 recovered = _handler.totalRecovered();
        assertEq(
            contractEth + recovered,
            _handler.INITIAL_ETH_BALANCE() + deposited - withdrawn,
            "DelayedWETH: ETH conservation violated"
        );

        uint256 count = _handler.actorCount();
        uint256 sumBalances;
        for (uint256 i; i < count; i++) {
            address actor = _handler.actorAt(i);
            uint256 actualBal = delayedWeth.balanceOf(actor);
            assertEq(actualBal, _handler.expectedBalance(actor), "DelayedWETH: actor balance mismatch");
            sumBalances += actualBal;

            for (uint256 j; j < count; j++) {
                address sub = _handler.actorAt(j);
                DelayedWETH_Invariant_Harness.UnlockModel memory model = _handler.unlockFor(actor, sub);
                (uint256 actualAmt, uint256 actualTs) = delayedWeth.withdrawals(actor, sub);
                assertEq(actualAmt, model.amount, "DelayedWETH: unlock amount mismatch");
                assertEq(actualTs, model.timestamp, "DelayedWETH: unlock timestamp mismatch");
            }
        }

        assertEq(sumBalances, deposited - withdrawn, "DelayedWETH: sum of WETH balances disagrees with net deposits");
        assertGe(contractEth + recovered, sumBalances, "DelayedWETH: unrecovered ETH below WETH liabilities");
        if (recovered == 0) {
            assertGe(contractEth, sumBalances, "DelayedWETH: insolvent prior to recovery");
        }

        assertEq(systemConfig.paused(), _handler.expectedPaused(), "DelayedWETH: SystemConfig pause mismatch");
        assertEq(systemConfig.pauseTimestamp(), _handler.pauseTimestamp(), "DelayedWETH: pauseTimestamp mismatch");
        assertEq(delayedWeth.delay(), _handler.DELAY_SECONDS(), "DelayedWETH: delay changed");
    }
}
