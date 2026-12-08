// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Vm } from "lib/forge-std/src/Vm.sol";
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { IResourceMetering } from "interfaces/L1/IResourceMetering.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { Constants } from "src/libraries/Constants.sol";
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { CommonTest } from "test/setup/CommonTest.sol";

/// @title OptimismPortal2_Deposit_Harness
/// @notice Stateful handler driving `OptimismPortal2` deposits, `donateETH`, `ResourceMetering`, and address aliasing.
/// @dev Designed for `fail-on-revert = true`: every transition assertion reverts immediately via `require`.
contract OptimismPortal2_Deposit_Harness {
    enum CallerKind {
        Contract,
        Eoa,
        DelegatedEoa
    }

    enum DepositKind {
        Standard,
        Receive,
        Creation,
        HighGas,
        ExactTarget,
        Donate
    }

    struct DepositCall {
        CallerKind callerKind;
        address caller;
        address expectedFrom;
        address to;
        uint256 mintAmount;
        uint256 l2Value;
        uint64 gasLimit;
        bool isReceive;
        bool isCreation;
        bytes data;
    }

    uint256 private constant DEPOSIT_VERSION = 0;
    uint64 private constant RECEIVE_DEFAULT_GAS_LIMIT = 100_000;
    uint64 private constant FULL_BURN_GAS_THRESHOLD = 200_000;
    uint256 private constant MAX_DEPOSIT_GAS_OVERHEAD = 90_000;
    bytes32 private constant TRANSACTION_DEPOSITED_TOPIC =
        keccak256("TransactionDeposited(address,address,uint256,bytes)");
    address private constant DEPOSIT_EOA = address(0xE0A1);
    address private constant ACCEPTING_DELEGATE = address(0xD77022);

    Vm private immutable _vm;
    IOptimismPortal2 private immutable _portal;
    ISystemConfig private immutable _config;
    uint256 private immutable _pauseExpiry;
    uint32 private immutable _targetResourceLimit;
    address private immutable _delegatedEoa;

    IResourceMetering.ResourceConfig private _resourceConfig;
    uint256 private _trackedPauseTimestamp;

    uint128 public ghostPrevBaseFee;
    uint64 public ghostPrevBoughtGas;
    uint64 public ghostPrevBlockNum;
    uint256 public deposited;

    constructor(Vm _cheatcodes, IOptimismPortal2 _portalProxy, ISystemConfig _systemConfig, address _delegatedAddr) {
        _vm = _cheatcodes;
        _portal = _portalProxy;
        _config = _systemConfig;
        _pauseExpiry = _systemConfig.pauseExpiry();
        _resourceConfig = _systemConfig.resourceConfig();
        _targetResourceLimit = _resourceConfig.maxResourceLimit / _resourceConfig.elasticityMultiplier;
        _delegatedEoa = _delegatedAddr;
        _trackedPauseTimestamp = _systemConfig.pauseTimestamp();
        (ghostPrevBaseFee, ghostPrevBoughtGas, ghostPrevBlockNum) = _portalProxy.params();

        _vm.etch(ACCEPTING_DELEGATE, hex"00");
        _vm.etch(_delegatedEoa, abi.encodePacked(hex"EF0100", ACCEPTING_DELEGATE));
    }

    function deposit(
        uint64 _mintAmount,
        uint64 _l2Value,
        uint32 _gasSeed,
        uint8 _callerKind,
        uint8 _depositKind,
        uint8 _dataLen
    )
        external
    {
        uint256 mintAmount = uint256(_mintAmount) % 1 ether;
        DepositKind kind = DepositKind(_depositKind % 6);
        if (kind == DepositKind.Donate) {
            if (address(this).balance < mintAmount) _vm.deal(address(this), mintAmount);
            _vm.recordLogs();
            _portal.donateETH{ value: mintAmount }();
            require(_vm.getRecordedLogs().length == 0, "deposit: donateETH emitted unexpected log");
            deposited += mintAmount;
            return;
        }
        _executeDeposit(
            _buildDepositCall(
                mintAmount, uint256(_l2Value) % 1 ether, _gasSeed, CallerKind(_callerKind % 3), kind, _dataLen
            ),
            _gasSeed
        );
    }

    function roll(uint8 _blockStep, uint8 _pauseOp) external {
        // Step 1 block 2/3 of the time (single-block EIP-1559) and 2..7 blocks 1/3 of the time (multi-block decay).
        uint256 step = (_blockStep % 3) != 0 ? 1 : 2 + ((_blockStep / 3) % 6);
        _vm.roll(block.number + step);
        _vm.warp(block.timestamp + step * 12);

        // Toggle pause on 1/4 of rolls so deposits run both paused and unpaused without burning a whole selector.
        if ((_pauseOp & 3) == 0) {
            _vm.prank(_config.guardian());
            if (_trackedPauseTimestamp == 0) {
                _config.pause();
                _trackedPauseTimestamp = block.timestamp;
            } else {
                _config.unpause();
                _trackedPauseTimestamp = 0;
            }
            require(_portal.paused() == expectedPaused(), "deposit: pause state disagrees with model");
        }
    }

    function expectedPaused() public view returns (bool) {
        return _trackedPauseTimestamp != 0 && block.timestamp < _trackedPauseTimestamp + _pauseExpiry;
    }

    function _buildDepositCall(
        uint256 _mintAmount,
        uint256 _l2Value,
        uint32 _gasSeed,
        CallerKind _callerKind,
        DepositKind _kind,
        uint8 _dataLen
    )
        private
        returns (DepositCall memory)
    {
        DepositCall memory dep;
        dep.callerKind = _callerKind;
        dep.caller = _callerKind == CallerKind.Contract
            ? address(this)
            : (_callerKind == CallerKind.Eoa ? DEPOSIT_EOA : _delegatedEoa);
        // Only contracts are aliased; plain EOAs (tx.origin == msg.sender) and 7702 delegated EOAs are never aliased.
        dep.expectedFrom =
            _callerKind == CallerKind.Contract ? AddressAliasHelper.applyL1ToL2Alias(dep.caller) : dep.caller;
        if (dep.caller == address(this)) {
            if (address(this).balance < _mintAmount) _vm.deal(address(this), _mintAmount);
        } else {
            _vm.deal(dep.caller, dep.caller.balance + _mintAmount);
        }

        dep.isReceive = _kind == DepositKind.Receive;
        dep.isCreation = _kind == DepositKind.Creation;
        dep.to = dep.isReceive ? dep.caller : (dep.isCreation ? address(0) : address(0xBEEF));
        dep.mintAmount = _mintAmount;
        dep.l2Value = dep.isReceive ? _mintAmount : _l2Value;

        uint256 len = dep.isReceive ? 0 : (dep.isCreation ? _dataLen % 64 : _dataLen);
        bytes memory data = new bytes(len);
        if (len > 0) {
            data[0] = bytes1(uint8(_gasSeed));
            data[len - 1] = bytes1(uint8(_gasSeed) ^ 0xA5);
        }
        dep.data = data;
        dep.gasLimit = _selectDepositGasLimit(_kind, uint64(len), _gasSeed);
        return dep;
    }

    function _executeDeposit(DepositCall memory _dep, uint32 _gasSeed) private {
        (uint128 oldBaseFee, uint64 oldBoughtGas, uint64 oldBlockNum) = _portal.params();
        // Run unscaled (and occasional sub-1-gwei) L1 basefee on low-gas deposits so `Burn.gas` and the
        // `Math.max(block.basefee, 1 gwei)` floor execute; scale high-gas calls for speed.
        uint256 l1BaseFee;
        if (_dep.gasLimit <= FULL_BURN_GAS_THRESHOLD && oldBaseFee <= 2 gwei && (_gasSeed & 2) == 0) {
            l1BaseFee = (_gasSeed & 4) == 0 ? 0 : 0.2 gwei;
        } else if (_dep.gasLimit <= FULL_BURN_GAS_THRESHOLD) {
            l1BaseFee = uint256(oldBaseFee);
        } else {
            l1BaseFee = uint256(oldBaseFee) * 1000;
        }
        _vm.fee(l1BaseFee);

        uint256 blockDiff = block.number - oldBlockNum;
        uint256 projectedBought = blockDiff > 0 ? uint256(_dep.gasLimit) : uint256(oldBoughtGas) + _dep.gasLimit;
        bool expectOog = projectedBought > _resourceConfig.maxResourceLimit;

        _vm.recordLogs();
        (bool ok, bytes memory reason, uint256 gasUsed) = _invokeDeposit(_dep);

        if (ok) {
            require(!expectOog, "deposit: exceeded maxResourceLimit without OutOfGas");
            deposited += _dep.mintAmount;
            _verifyDepositLog(_vm.getRecordedLogs(), _dep);
            uint128 newBaseFee =
                _verifyResourceMeteringUpdate(oldBaseFee, oldBoughtGas, blockDiff, uint64(projectedBought));
            uint256 expectedGasCost =
                (uint256(_dep.gasLimit) * uint256(newBaseFee)) / (l1BaseFee > 1 gwei ? l1BaseFee : 1 gwei);
            require(gasUsed >= expectedGasCost, "deposit: ResourceMetering burned less gas than resource cost");
            require(
                gasUsed <= expectedGasCost + MAX_DEPOSIT_GAS_OVERHEAD,
                "deposit: ResourceMetering burned excessive gas or ignored 1 gwei L1 basefee floor"
            );
        } else {
            _vm.getRecordedLogs();
            require(expectOog, "deposit: valid deposit unexpectedly reverted");
            require(
                reason.length >= 4 && bytes4(reason) == IResourceMetering.OutOfGas.selector,
                "deposit: unexpected revert selector on resource overflow"
            );
            (uint128 curBaseFee, uint64 curBoughtGas, uint64 curBlockNum) = _portal.params();
            require(
                curBaseFee == oldBaseFee && curBoughtGas == oldBoughtGas && curBlockNum == oldBlockNum,
                "deposit: reverted deposit mutated resource params"
            );
        }
    }

    function _invokeDeposit(DepositCall memory _dep) private returns (bool, bytes memory, uint256) {
        if (_dep.callerKind == CallerKind.Contract) {
            _vm.prank(address(this), DEPOSIT_EOA);
        } else if (_dep.callerKind == CallerKind.Eoa) {
            _vm.prank(DEPOSIT_EOA, DEPOSIT_EOA);
        } else {
            // 7702 delegated EOA invoked through a relayer/subcall (msg.sender != tx.origin).
            _vm.prank(_delegatedEoa, DEPOSIT_EOA);
        }

        uint256 gasBefore = gasleft();
        if (_dep.isReceive) {
            (bool ok, bytes memory reason) = address(_portal).call{ value: _dep.mintAmount }("");
            return (ok, reason, gasBefore - gasleft());
        }
        try _portal.depositTransaction{ value: _dep.mintAmount }(
            _dep.to, _dep.l2Value, _dep.gasLimit, _dep.isCreation, _dep.data
        ) {
            return (true, bytes(""), gasBefore - gasleft());
        } catch (bytes memory err) {
            return (false, err, gasBefore - gasleft());
        }
    }

    function _verifyResourceMeteringUpdate(
        uint128 _oldBaseFee,
        uint64 _oldBoughtGas,
        uint256 _blockDiff,
        uint64 _expectedBoughtGas
    )
        private
        returns (uint128)
    {
        (uint128 newBaseFee, uint64 newBoughtGas, uint64 newBlockNum) = _portal.params();
        require(
            newBlockNum == uint64(block.number) && newBoughtGas == _expectedBoughtGas,
            "deposit: resource params block/gas disagrees with model"
        );
        require(newBaseFee >= _resourceConfig.minimumBaseFee, "deposit: base fee dropped below minimum");
        require(newBaseFee <= _resourceConfig.maximumBaseFee, "deposit: base fee exceeded maximum");

        // Independent EIP-1559 check without importing `Arithmetic`: exact single-block step, and exact rational
        // `((d - 1) / d)^k` decay within `powWad` rounding tolerance for `k = blockDiff - 1` empty blocks.
        if (_blockDiff == 0) {
            require(newBaseFee == _oldBaseFee, "deposit: same-block base fee mutated");
        } else {
            uint128 afterFirstBlock = _singleBlockBaseFee(_oldBaseFee, _oldBoughtGas);
            if (_blockDiff == 1) {
                require(newBaseFee == afterFirstBlock, "deposit: single-block base fee disagrees with EIP-1559");
            } else {
                (uint128 lower, uint128 upper) = _multiBlockBaseFeeBounds(afterFirstBlock, _blockDiff - 1);
                require(
                    newBaseFee >= lower && newBaseFee <= upper,
                    "deposit: multi-block base fee decay outside exponential bounds"
                );
            }
        }

        ghostPrevBaseFee = newBaseFee;
        ghostPrevBoughtGas = newBoughtGas;
        ghostPrevBlockNum = newBlockNum;
        return newBaseFee;
    }

    function _verifyDepositLog(Vm.Log[] memory _logs, DepositCall memory _dep) private view {
        bytes memory opaqueData =
            abi.encodePacked(_dep.mintAmount, _dep.l2Value, _dep.gasLimit, _dep.isCreation, _dep.data);
        uint256 matches;
        for (uint256 i; i < _logs.length; i++) {
            Vm.Log memory entry = _logs[i];
            if (entry.emitter != address(_portal) || entry.topics.length != 4) continue;
            if (entry.topics[0] != TRANSACTION_DEPOSITED_TOPIC) continue;
            ++matches;
            require(
                entry.topics[1] == bytes32(uint256(uint160(_dep.expectedFrom)))
                    && entry.topics[2] == bytes32(uint256(uint160(_dep.to)))
                    && entry.topics[3] == bytes32(DEPOSIT_VERSION)
                    && keccak256(entry.data) == keccak256(abi.encode(opaqueData)),
                "deposit: TransactionDeposited event disagrees with model"
            );
        }
        require(matches == 1, "deposit: missing TransactionDeposited event");
    }

    function _selectDepositGasLimit(DepositKind _kind, uint64 _dataLen, uint32 _gasSeed) private view returns (uint64) {
        if (_kind == DepositKind.Receive) return RECEIVE_DEFAULT_GAS_LIMIT;
        uint32 maxLimit = _resourceConfig.maxResourceLimit;
        uint64 minRequired = _dataLen * 40 + 21_000;
        require(_portal.minimumGasLimit(_dataLen) == minRequired, "deposit: minimumGasLimit disagrees with model");
        (, uint64 oldBoughtGas, uint64 oldBlockNum) = _portal.params();
        if (oldBlockNum == block.number && oldBoughtGas > 0 && (_gasSeed & 1) == 0) {
            uint256 remaining = uint256(maxLimit) - oldBoughtGas;
            // Alternate between hitting exact maxResourceLimit (`==` must succeed) and overflowing by 1 (`>` must OOG).
            if ((_gasSeed & 2) == 0 && remaining >= minRequired) return uint64(remaining);
            uint64 minOverflow = uint64(remaining + 1);
            if (minOverflow < minRequired) minOverflow = minRequired;
            if (minOverflow <= maxLimit) return minOverflow;
        }
        if (_kind == DepositKind.ExactTarget && _targetResourceLimit >= minRequired) {
            return _targetResourceLimit;
        }
        if (_kind == DepositKind.HighGas && maxLimit > _targetResourceLimit) {
            return uint64(
                uint256(_targetResourceLimit) + 1 + (uint256(_gasSeed) % (uint256(maxLimit) - _targetResourceLimit))
            );
        }
        uint256 span = uint256(_targetResourceLimit) * 2;
        if (uint256(minRequired) + span > maxLimit) {
            span = maxLimit > minRequired ? uint256(maxLimit) - minRequired : 1;
        }
        return uint64(uint256(minRequired) + (uint256(_gasSeed) % span));
    }

    function _singleBlockBaseFee(uint128 _oldBaseFee, uint64 _oldBoughtGas) private view returns (uint128) {
        int256 target = int256(uint256(_targetResourceLimit));
        int256 denom = int256(uint256(_resourceConfig.baseFeeMaxChangeDenominator));
        int256 gasDelta = int256(uint256(_oldBoughtGas)) - target;
        int256 feeDelta = (int256(uint256(_oldBaseFee)) * gasDelta) / (target * denom);
        return _clampFee(int256(uint256(_oldBaseFee)) + feeDelta);
    }

    function _multiBlockBaseFeeBounds(uint128 _startFee, uint256 _emptyBlocks) private view returns (uint128, uint128) {
        uint256 d = _resourceConfig.baseFeeMaxChangeDenominator;
        uint256 exact = _startFee;
        for (uint256 i; i < _emptyBlocks; i++) {
            exact = (exact * (d - 1)) / d;
            if (exact == 0) break;
        }
        // Allow tiny rounding slack for `FixedPointMathLib.powWad` plus up to 1 wei truncation per division step.
        uint256 tol = (exact / 1e12) + _emptyBlocks + 2;
        uint256 lower = exact > tol ? exact - tol : 0;
        return (_clampFee(int256(lower)), _clampFee(int256(exact + tol)));
    }

    function _clampFee(int256 _value) private view returns (uint128) {
        int256 minFee = int256(uint256(_resourceConfig.minimumBaseFee));
        int256 maxFee = int256(uint256(_resourceConfig.maximumBaseFee));
        if (_value < minFee) return uint128(uint256(minFee));
        if (_value > maxFee) return uint128(uint256(maxFee));
        return uint128(uint256(_value));
    }
}

/// @title OptimismPortal2_Deposits_Invariant_Test
/// @notice Stateful invariant suite for `OptimismPortal2` deposits, `ResourceMetering`, aliasing, and pause
/// independence.
contract OptimismPortal2_Deposits_Invariant_Test is CommonTest {
    OptimismPortal2_Deposit_Harness private _handler;
    IResourceMetering.ResourceConfig private _resourceConfig;
    uint256 private _initialBalance;

    /// forge-config: default.invariant.fail-on-revert = true
    /// @custom:invariant `ResourceMetering` bounds and EIP-1559/decay math hold across single-block, same-block, and
    ///                   multi-block deposits; `Burn.gas` burns at least the resource cost; address aliasing matches
    ///                   contract/EOA/7702 rules; deposits stay live while paused; and ETH balances reconcile exactly.
    function invariant_optimismPortal2Deposits() external view {
        (uint128 prevBaseFee, uint64 prevBoughtGas, uint64 prevBlockNum) = optimismPortal2.params();
        assertEq(prevBaseFee, _handler.ghostPrevBaseFee(), "resource base fee drifted outside deposit");
        assertEq(prevBoughtGas, _handler.ghostPrevBoughtGas(), "bought gas drifted outside deposit");
        assertEq(prevBlockNum, _handler.ghostPrevBlockNum(), "resource block drifted outside deposit");
        assertLe(prevBoughtGas, _resourceConfig.maxResourceLimit, "bought gas exceeds max resource limit");
        assertGe(prevBaseFee, _resourceConfig.minimumBaseFee, "base fee below minimum");
        assertLe(prevBaseFee, _resourceConfig.maximumBaseFee, "base fee exceeds maximum");
        assertLe(prevBlockNum, block.number, "resource metering block ahead of chain");
        assertEq(optimismPortal2.l2Sender(), Constants.DEFAULT_L2_SENDER, "L2 sender mutated by deposit");
        assertEq(optimismPortal2.paused(), _handler.expectedPaused(), "portal pause state disagrees with model");
        assertEq(
            address(optimismPortal2).balance,
            _initialBalance + _handler.deposited(),
            "portal balance disagrees with deposits"
        );
    }

    function setUp() public override {
        skipIfForkTest("OptimismPortal2 deposit invariant requires a local deployment");
        super.setUp();
        _resourceConfig = systemConfig.resourceConfig();
        _handler =
            new OptimismPortal2_Deposit_Harness(vm, optimismPortal2, systemConfig, makeAddr("delegated-depositor"));
        vm.deal(address(_handler), 1_000 ether);
        _initialBalance = address(optimismPortal2).balance;

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = _handler.deposit.selector;
        selectors[1] = _handler.roll.selector;
        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }
}
