// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Constants } from "src/libraries/Constants.sol";
import { Proxy } from "src/universal/Proxy.sol";
import { ProxyAdmin } from "src/universal/ProxyAdmin.sol";

import { BalanceTracker } from "src/L1/BalanceTracker.sol";

import { Test } from "lib/forge-std/src/Test.sol";
import { ReenterProcessFees } from "test/mocks/ReenterProcessFees.sol";

/// @notice Minimal contract admin with no `owner()` method, mirroring a Gnosis Safe proxy admin.
contract SafeAdminMock {
    function upgrade(Proxy proxy, address impl) external {
        proxy.upgradeTo(impl);
    }

    function upgradeAndCall(Proxy proxy, address impl, bytes calldata data) external {
        proxy.upgradeToAndCall(impl, data);
    }
}

contract BalanceTrackerTest is Test {
    event ProcessedFunds(
        address indexed systemAddress, bool indexed success, uint256 balanceNeeded, uint256 balanceSent
    );
    event SentProfit(address indexed profitWallet, bool indexed success, uint256 balanceSent);
    event ReceivedFunds(address indexed sender, uint256 amount);

    uint256 constant MAX_SYSTEM_ADDRESS_COUNT = 20;
    uint256 constant INITIAL_BALANCE_TRACKER_BALANCE = 2_000 ether;
    uint256 constant BATCH_SENDER_TARGET_BALANCE = 1_000 ether;
    uint256 constant L2_OUTPUT_PROPOSER_TARGET_BALANCE = 100 ether;

    address payable constant L1_STANDARD_BRIDGE = payable(address(1000));
    address payable constant PROFIT_WALLET = payable(address(1001));
    address payable constant BATCH_SENDER = payable(address(1002));
    address payable constant L2_OUTPUT_PROPOSER = payable(address(1003));
    address constant PROXY_ADMIN_OWNER = address(2048);

    SafeAdminMock safeAdmin;
    BalanceTracker balanceTrackerImpl;
    BalanceTracker balanceTracker;

    address payable[] systemAddresses = [BATCH_SENDER, L2_OUTPUT_PROPOSER];
    uint256[] targetBalances = [BATCH_SENDER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE];

    function setUp() public {
        safeAdmin = new SafeAdminMock();
        balanceTrackerImpl = new BalanceTracker(PROFIT_WALLET);
        balanceTracker = _deployAndInitializeProxy(systemAddresses, targetBalances);
    }

    function test_constructor_fail_profitWallet_zeroAddress() external {
        vm.expectRevert(BalanceTracker.BalanceTracker_ZeroProfitWallet.selector);
        new BalanceTracker(payable(address(0)));
    }

    function test_constructor_success() external {
        BalanceTracker tracker = new BalanceTracker(PROFIT_WALLET);

        assertEq(tracker.MAX_SYSTEM_ADDRESS_COUNT(), MAX_SYSTEM_ADDRESS_COUNT);
        assertEq(tracker.PROFIT_WALLET(), PROFIT_WALLET);
        assertEq(tracker.version(), "1.0.0");
        assertEq(tracker.initVersion(), 3);

        vm.expectRevert("Initializable: contract is already initialized");
        tracker.initialize(systemAddresses, targetBalances);
    }

    function test_initializer_fail_systemAddresses_zeroLength() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        delete systemAddresses;

        vm.prank(address(safeAdmin));
        vm.expectRevert(BalanceTracker.BalanceTracker_EmptySystemAddresses.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function test_initializer_fail_systemAddresses_greaterThanMaxLength() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        address payable[] memory oversizedSystemAddresses = new address payable[](MAX_SYSTEM_ADDRESS_COUNT + 1);
        uint256[] memory oversizedTargetBalances = new uint256[](MAX_SYSTEM_ADDRESS_COUNT + 1);

        vm.prank(address(safeAdmin));
        vm.expectRevert(BalanceTracker.BalanceTracker_TooManySystemAddresses.selector);
        uninitialized.initialize(oversizedSystemAddresses, oversizedTargetBalances);
    }

    function test_initializer_fail_systemAddresses_lengthNotEqualToTargetBalancesLength() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        systemAddresses.push(payable(address(0)));

        vm.prank(address(safeAdmin));
        vm.expectRevert(BalanceTracker.BalanceTracker_ArrayLengthMismatch.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function test_initializer_fail_systemAddresses_containsZeroAddress() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        systemAddresses[1] = payable(address(0));

        vm.prank(address(safeAdmin));
        vm.expectRevert(BalanceTracker.BalanceTracker_ZeroSystemAddress.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function test_initializer_fail_targetBalances_containsZero() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        targetBalances[1] = 0;

        vm.prank(address(safeAdmin));
        vm.expectRevert(BalanceTracker.BalanceTracker_ZeroTargetBalance.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function testFuzz_initialize_unauthorizedCaller_reverts(address caller) external {
        vm.assume(caller != address(safeAdmin));
        BalanceTracker uninitialized = _deployUninitializedProxy();

        vm.prank(caller);
        vm.expectRevert(BalanceTracker.BalanceTracker_NotProxyAdmin.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function test_initialize_zeroAdminSlot_reverts() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();
        vm.store(address(uninitialized), Constants.PROXY_OWNER_ADDRESS, bytes32(0));

        vm.prank(address(0));
        vm.expectRevert(BalanceTracker.BalanceTracker_NotProxyAdmin.selector);
        uninitialized.initialize(systemAddresses, targetBalances);
    }

    function test_initialize_viaProxyAdminContract_succeeds() external {
        ProxyAdmin proxyAdminContract = new ProxyAdmin(PROXY_ADMIN_OWNER);
        Proxy proxy = new Proxy(address(proxyAdminContract));
        vm.prank(PROXY_ADMIN_OWNER);
        proxyAdminContract.upgradeAndCall(
            payable(address(proxy)),
            address(balanceTrackerImpl),
            abi.encodeCall(BalanceTracker.initialize, (systemAddresses, targetBalances))
        );

        BalanceTracker tracker = BalanceTracker(payable(address(proxy)));
        assertEq(tracker.systemAddresses(0), systemAddresses[0]);
        assertEq(tracker.systemAddresses(1), systemAddresses[1]);
        assertEq(tracker.targetBalances(0), targetBalances[0]);
        assertEq(tracker.targetBalances(1), targetBalances[1]);
    }

    function test_initialize_alreadyInitialized_reverts() external {
        vm.prank(address(safeAdmin));
        vm.expectRevert("Initializable: contract is already initialized");
        balanceTracker.initialize(systemAddresses, targetBalances);
    }

    function test_upgrade_alreadyInitializedProxy_preservesStateAndReentrancyGuard_succeeds() external {
        ReenterProcessFees reenter = new ReenterProcessFees();
        address payable reentrancySystemAddress = payable(address(reenter));
        systemAddresses[0] = reentrancySystemAddress;
        Proxy proxy = new Proxy(address(safeAdmin));
        safeAdmin.upgradeAndCall(
            proxy,
            address(balanceTrackerImpl),
            abi.encodeCall(BalanceTracker.initialize, (systemAddresses, targetBalances))
        );

        // Upgrade an already-initialized proxy (at _initialized == 3) via upgradeTo without re-initializing.
        BalanceTracker newImpl = new BalanceTracker(PROFIT_WALLET);
        safeAdmin.upgrade(proxy, address(newImpl));

        BalanceTracker upgraded = BalanceTracker(payable(address(proxy)));
        assertEq(upgraded.version(), "1.0.0");
        assertEq(upgraded.initVersion(), 3);
        assertEq(upgraded.systemAddresses(0), reentrancySystemAddress);
        assertEq(upgraded.systemAddresses(1), L2_OUTPUT_PROPOSER);
        assertEq(upgraded.targetBalances(0), BATCH_SENDER_TARGET_BALANCE);
        assertEq(upgraded.targetBalances(1), L2_OUTPUT_PROPOSER_TARGET_BALANCE);

        // Initializer remains locked after upgrade.
        vm.prank(address(safeAdmin));
        vm.expectRevert("Initializable: contract is already initialized");
        upgraded.initialize(systemAddresses, targetBalances);

        // ReentrancyGuard _status slot remains valid and processFees() still blocks reentrancy.
        vm.deal(address(upgraded), INITIAL_BALANCE_TRACKER_BALANCE);
        upgraded.processFees();
        assertTrue(reenter.reentered());
        assertFalse(reenter.reentrancySucceeded());
        assertEq(
            reenter.reentrancyRevertData(), abi.encodeWithSignature("Error(string)", "ReentrancyGuard: reentrant call")
        );
        assertEq(address(upgraded).balance, 0);
        assertEq(reentrancySystemAddress.balance, BATCH_SENDER_TARGET_BALANCE);
        assertEq(L2_OUTPUT_PROPOSER.balance, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
    }

    function test_upgradeAndCall_reinitializeFromLowerVersion_succeeds() external {
        Proxy proxy = new Proxy(address(safeAdmin));
        safeAdmin.upgradeAndCall(
            proxy,
            address(balanceTrackerImpl),
            abi.encodeCall(BalanceTracker.initialize, (systemAddresses, targetBalances))
        );

        // Simulate a proxy currently initialized at version 2 (prior to the v3 upgrade).
        vm.store(address(proxy), bytes32(0), bytes32(uint256(2)));

        address payable newSystemAddress = payable(address(4001));
        address payable[] memory newSystemAddresses = new address payable[](1);
        newSystemAddresses[0] = newSystemAddress;
        uint256[] memory newTargetBalances = new uint256[](1);
        newTargetBalances[0] = 500 ether;

        // Non-admin cannot front-run the v3 reinitialization.
        vm.prank(PROXY_ADMIN_OWNER);
        vm.expectRevert(BalanceTracker.BalanceTracker_NotProxyAdmin.selector);
        BalanceTracker(payable(address(proxy))).initialize(newSystemAddresses, newTargetBalances);

        // Proxy admin atomically upgrades and re-initializes to version 3.
        BalanceTracker newImpl = new BalanceTracker(PROFIT_WALLET);
        safeAdmin.upgradeAndCall(
            proxy, address(newImpl), abi.encodeCall(BalanceTracker.initialize, (newSystemAddresses, newTargetBalances))
        );

        BalanceTracker upgraded = BalanceTracker(payable(address(proxy)));
        assertEq(upgraded.systemAddresses(0), newSystemAddress);
        assertEq(upgraded.targetBalances(0), 500 ether);
        vm.expectRevert();
        upgraded.systemAddresses(1);

        vm.prank(address(safeAdmin));
        vm.expectRevert("Initializable: contract is already initialized");
        upgraded.initialize(newSystemAddresses, newTargetBalances);
    }

    function test_initializer_success() external view {
        assertEq(balanceTracker.version(), "1.0.0");
        assertEq(balanceTracker.initVersion(), 3);
        assertEq(balanceTracker.systemAddresses(0), systemAddresses[0]);
        assertEq(balanceTracker.systemAddresses(1), systemAddresses[1]);
        assertEq(balanceTracker.targetBalances(0), targetBalances[0]);
        assertEq(balanceTracker.targetBalances(1), targetBalances[1]);
    }

    function test_processFees_success_cannotBeReentered() external {
        ReenterProcessFees reenter = new ReenterProcessFees();
        address payable reentrancySystemAddress = payable(address(reenter));
        systemAddresses[0] = reentrancySystemAddress;
        balanceTracker = _deployAndInitializeProxy(systemAddresses, targetBalances);
        vm.deal(address(balanceTracker), INITIAL_BALANCE_TRACKER_BALANCE);
        uint256 expectedProfitWalletBalance =
            INITIAL_BALANCE_TRACKER_BALANCE - BATCH_SENDER_TARGET_BALANCE - L2_OUTPUT_PROPOSER_TARGET_BALANCE;

        _expectProcessedFunds(reentrancySystemAddress, true, BATCH_SENDER_TARGET_BALANCE, BATCH_SENDER_TARGET_BALANCE);
        _expectProcessedFunds(
            L2_OUTPUT_PROPOSER, true, L2_OUTPUT_PROPOSER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE
        );
        _expectSentProfit(expectedProfitWalletBalance);

        balanceTracker.processFees();

        assertTrue(reenter.reentered());
        assertFalse(reenter.reentrancySucceeded());
        assertEq(
            reenter.reentrancyRevertData(), abi.encodeWithSignature("Error(string)", "ReentrancyGuard: reentrant call")
        );
        assertEq(address(balanceTracker).balance, 0);
        assertEq(reentrancySystemAddress.balance, BATCH_SENDER_TARGET_BALANCE);
        assertEq(L2_OUTPUT_PROPOSER.balance, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
        assertEq(PROFIT_WALLET.balance, expectedProfitWalletBalance);
    }

    function test_processFees_fail_whenNotInitialized() external {
        BalanceTracker uninitialized = _deployUninitializedProxy();

        vm.expectRevert(BalanceTracker.BalanceTracker_EmptySystemAddresses.selector);
        uninitialized.processFees();
    }

    function test_processFees_success_continuesWhenSystemAddressReverts() external {
        vm.deal(address(balanceTracker), INITIAL_BALANCE_TRACKER_BALANCE);
        uint256 expectedProfitWalletBalance = INITIAL_BALANCE_TRACKER_BALANCE - L2_OUTPUT_PROPOSER_TARGET_BALANCE;
        vm.mockCallRevert(BATCH_SENDER, bytes(""), abi.encode("revert message"));
        _expectProcessedFunds(BATCH_SENDER, false, BATCH_SENDER_TARGET_BALANCE, BATCH_SENDER_TARGET_BALANCE);
        _expectProcessedFunds(
            L2_OUTPUT_PROPOSER, true, L2_OUTPUT_PROPOSER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE
        );
        _expectSentProfit(expectedProfitWalletBalance);

        balanceTracker.processFees();

        _assertBalances(0, expectedProfitWalletBalance, 0, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
    }

    function test_processFees_success_fundsSystemAddresses() external {
        vm.deal(address(balanceTracker), INITIAL_BALANCE_TRACKER_BALANCE);
        uint256 expectedProfitWalletBalance =
            INITIAL_BALANCE_TRACKER_BALANCE - BATCH_SENDER_TARGET_BALANCE - L2_OUTPUT_PROPOSER_TARGET_BALANCE;
        _expectProcessedFunds(BATCH_SENDER, true, BATCH_SENDER_TARGET_BALANCE, BATCH_SENDER_TARGET_BALANCE);
        _expectProcessedFunds(
            L2_OUTPUT_PROPOSER, true, L2_OUTPUT_PROPOSER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE
        );
        _expectSentProfit(expectedProfitWalletBalance);

        balanceTracker.processFees();

        _assertBalances(0, expectedProfitWalletBalance, BATCH_SENDER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
    }

    function test_processFees_success_noFunds() external {
        _expectProcessedFunds(BATCH_SENDER, true, BATCH_SENDER_TARGET_BALANCE, 0);
        _expectProcessedFunds(L2_OUTPUT_PROPOSER, true, L2_OUTPUT_PROPOSER_TARGET_BALANCE, 0);
        _expectSentProfit(0);

        balanceTracker.processFees();

        _assertBalances(0, 0, 0, 0);
    }

    function test_processFees_success_partialFunds() external {
        uint256 partialBalanceTrackerBalance = INITIAL_BALANCE_TRACKER_BALANCE / 3;
        vm.deal(address(balanceTracker), partialBalanceTrackerBalance);
        _expectProcessedFunds(BATCH_SENDER, true, BATCH_SENDER_TARGET_BALANCE, partialBalanceTrackerBalance);
        _expectProcessedFunds(L2_OUTPUT_PROPOSER, true, L2_OUTPUT_PROPOSER_TARGET_BALANCE, 0);
        _expectSentProfit(0);

        balanceTracker.processFees();

        _assertBalances(0, 0, partialBalanceTrackerBalance, 0);
    }

    function test_processFees_success_skipsAddressesAtTargetBalance() external {
        vm.deal(address(balanceTracker), INITIAL_BALANCE_TRACKER_BALANCE);
        vm.deal(BATCH_SENDER, BATCH_SENDER_TARGET_BALANCE);
        vm.deal(L2_OUTPUT_PROPOSER, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
        _expectProcessedFunds(BATCH_SENDER, false, 0, 0);
        _expectProcessedFunds(L2_OUTPUT_PROPOSER, false, 0, 0);
        _expectSentProfit(INITIAL_BALANCE_TRACKER_BALANCE);

        balanceTracker.processFees();

        _assertBalances(
            0, INITIAL_BALANCE_TRACKER_BALANCE, BATCH_SENDER_TARGET_BALANCE, L2_OUTPUT_PROPOSER_TARGET_BALANCE
        );
    }

    function test_processFees_success_maximumSystemAddresses() external {
        address payable[] memory maxSystemAddresses = new address payable[](MAX_SYSTEM_ADDRESS_COUNT);
        uint256[] memory maxTargetBalances = new uint256[](MAX_SYSTEM_ADDRESS_COUNT);
        for (uint256 i = 0; i < MAX_SYSTEM_ADDRESS_COUNT; i++) {
            maxSystemAddresses[i] = payable(vm.addr(i + 100));
            maxTargetBalances[i] = L2_OUTPUT_PROPOSER_TARGET_BALANCE;
        }
        balanceTracker = _deployAndInitializeProxy(maxSystemAddresses, maxTargetBalances);
        vm.deal(address(balanceTracker), INITIAL_BALANCE_TRACKER_BALANCE);

        balanceTracker.processFees();

        assertEq(address(balanceTracker).balance, 0);
        for (uint256 i = 0; i < MAX_SYSTEM_ADDRESS_COUNT; i++) {
            assertEq(maxSystemAddresses[i].balance, L2_OUTPUT_PROPOSER_TARGET_BALANCE);
        }
        assertEq(PROFIT_WALLET.balance, 0);
    }

    function test_receive_success() external {
        uint256 value = 100;
        vm.deal(L1_STANDARD_BRIDGE, value);

        vm.prank(L1_STANDARD_BRIDGE);
        vm.expectEmit(address(balanceTracker));
        emit ReceivedFunds(L1_STANDARD_BRIDGE, value);

        (bool success,) = payable(address(balanceTracker)).call{ value: value }("");
        assertTrue(success);

        assertEq(address(balanceTracker).balance, value);
    }

    function _deployUninitializedProxy() internal returns (BalanceTracker) {
        Proxy proxy = new Proxy(address(safeAdmin));
        safeAdmin.upgrade(proxy, address(balanceTrackerImpl));
        return BalanceTracker(payable(address(proxy)));
    }

    function _deployAndInitializeProxy(
        address payable[] memory systemAddresses_,
        uint256[] memory targetBalances_
    )
        internal
        returns (BalanceTracker)
    {
        Proxy proxy = new Proxy(address(safeAdmin));
        safeAdmin.upgradeAndCall(
            proxy,
            address(balanceTrackerImpl),
            abi.encodeCall(BalanceTracker.initialize, (systemAddresses_, targetBalances_))
        );
        return BalanceTracker(payable(address(proxy)));
    }

    function _expectProcessedFunds(
        address systemAddress,
        bool success,
        uint256 balanceNeeded,
        uint256 balanceSent
    )
        internal
    {
        vm.expectEmit(address(balanceTracker));
        emit ProcessedFunds(systemAddress, success, balanceNeeded, balanceSent);
    }

    function _expectSentProfit(uint256 balanceSent) internal {
        vm.expectEmit(address(balanceTracker));
        emit SentProfit(PROFIT_WALLET, true, balanceSent);
    }

    function _assertBalances(
        uint256 trackerBalance,
        uint256 profitWalletBalance,
        uint256 batchSenderBalance,
        uint256 l2OutputProposerBalance
    )
        internal
        view
    {
        assertEq(address(balanceTracker).balance, trackerBalance);
        assertEq(PROFIT_WALLET.balance, profitWalletBalance);
        assertEq(BATCH_SENDER.balance, batchSenderBalance);
        assertEq(L2_OUTPUT_PROPOSER.balance, l2OutputProposerBalance);
    }
}
