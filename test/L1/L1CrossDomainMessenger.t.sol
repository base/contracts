// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing utilities
import { CommonTest } from "test/setup/CommonTest.sol";
import { Reverter, GasBurner } from "test/mocks/Callers.sol";
import { stdError } from "lib/forge-std/src/StdError.sol";
import { ForgeArtifacts, StorageSlot } from "scripts/libraries/ForgeArtifacts.sol";
import { EIP1967Helper } from "test/mocks/EIP1967Helper.sol";

// Libraries
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { Predeploys } from "src/libraries/Predeploys.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Encoding } from "src/libraries/Encoding.sol";
import { Math } from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";

// Target contract dependencies
import { IL1CrossDomainMessenger } from "interfaces/L1/IL1CrossDomainMessenger.sol";
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { IProxyAdminOwnedBase } from "interfaces/L1/IProxyAdminOwnedBase.sol";
import { IResourceMetering } from "interfaces/L1/IResourceMetering.sol";

/// @title L1CrossDomainMessenger_TestInit
/// @notice Reusable test initialization for L1CrossDomainMessenger tests.
abstract contract L1CrossDomainMessenger_TestInit is CommonTest {
    address internal constant recipient = address(0xabbaacdc);
}

/// @title L1CrossDomainMessenger_Constructor_Test
/// @notice Tests for the `constructor` of the L1CrossDomainMessenger.
contract L1CrossDomainMessenger_Constructor_Test is L1CrossDomainMessenger_TestInit {
    /// @notice Tests that the implementation is initialized correctly.
    function test_constructor_succeeds() external {
        IL1CrossDomainMessenger impl = IL1CrossDomainMessenger(addressManager.getAddress("OVM_L1CrossDomainMessenger"));
        assertEq(address(impl.systemConfig()), address(0));
        assertEq(address(impl.PORTAL()), address(0));
        assertEq(address(impl.portal()), address(0));

        // The constructor now uses _disableInitializers, whereas OP Mainnet has the other
        // messenger in storage
        returnIfForkTest("L1CrossDomainMessenger_Test: impl storage differs on forked network");
        assertEq(address(impl.OTHER_MESSENGER()), address(0));
        assertEq(address(impl.otherMessenger()), address(0));
        vm.expectRevert(IProxyAdminOwnedBase.ProxyAdminOwnedBase_NotResolvedDelegateProxy.selector);
        impl.proxyAdmin();
    }
}

/// @title L1CrossDomainMessenger_Initialize_Test
/// @notice Tests for the `initialize` function of the L1CrossDomainMessenger.
contract L1CrossDomainMessenger_Initialize_Test is L1CrossDomainMessenger_TestInit {
    function _resetInitialized() internal {
        StorageSlot memory initializedSlot = ForgeArtifacts.getSlot("L1CrossDomainMessenger", "_initialized");
        vm.store(address(l1CrossDomainMessenger), bytes32(initializedSlot.slot), bytes32(0));
    }

    function _initializedValue() internal view returns (uint8) {
        StorageSlot memory initializedSlot = ForgeArtifacts.getSlot("L1CrossDomainMessenger", "_initialized");
        bytes32 slotVal = vm.load(address(l1CrossDomainMessenger), bytes32(initializedSlot.slot));
        return uint8((uint256(slotVal) >> (initializedSlot.offset * 8)) & 0xFF);
    }

    /// @notice Tests that the proxy is initialized correctly.
    function test_initialize_succeeds() external view {
        assertEq(address(l1CrossDomainMessenger.systemConfig()), address(systemConfig));
        assertEq(address(l1CrossDomainMessenger.PORTAL()), address(optimismPortal2));
        assertEq(address(l1CrossDomainMessenger.portal()), address(optimismPortal2));
        assertEq(address(l1CrossDomainMessenger.OTHER_MESSENGER()), Predeploys.L2_CROSS_DOMAIN_MESSENGER);
        assertEq(address(l1CrossDomainMessenger.otherMessenger()), Predeploys.L2_CROSS_DOMAIN_MESSENGER);
        assertEq(address(l1CrossDomainMessenger.proxyAdmin()), address(proxyAdmin));
    }

    /// @notice Tests that the initializer value is correct. Trivial test for normal
    ///         initialization but confirms that the initValue is not incremented incorrectly if
    ///         an upgrade function is not present.
    function test_initialize_correctInitializerValue_succeeds() public view {
        assertEq(_initializedValue(), l1CrossDomainMessenger.initVersion());
    }

    /// @notice Tests that the initialize function reverts if called by a non-proxy admin or owner.
    /// @param _sender The address of the sender to test.
    function testFuzz_initialize_notProxyAdminOrProxyAdminOwner_reverts(address _sender) public {
        // Prank as the not ProxyAdmin or ProxyAdmin owner.
        vm.assume(_sender != address(proxyAdmin) && _sender != proxyAdminOwner);

        _resetInitialized();

        // Expect the revert with `ProxyAdminOwnedBase_NotProxyAdminOrProxyAdminOwner` selector
        vm.expectRevert(IProxyAdminOwnedBase.ProxyAdminOwnedBase_NotProxyAdminOrProxyAdminOwner.selector);

        // Call the `initialize` function with the sender
        vm.prank(_sender);
        l1CrossDomainMessenger.initialize(systemConfig, optimismPortal2);
    }

    /// @notice Fuzz test for initialize with any system config address.
    /// @param _systemConfig The system config address to test.
    function testFuzz_initialize_anySystemConfig_succeeds(address _systemConfig) external {
        _resetInitialized();

        // Initialize with the fuzzed system config address
        vm.prank(address(proxyAdmin));
        l1CrossDomainMessenger.initialize(ISystemConfig(_systemConfig), optimismPortal2);

        // Verify the address was set correctly
        assertEq(address(l1CrossDomainMessenger.systemConfig()), _systemConfig);
        assertEq(address(l1CrossDomainMessenger.portal()), address(optimismPortal2));
    }

    /// @notice Fuzz test for initialize with any portal address.
    /// @param _portal The portal address to test.
    function testFuzz_initialize_anyPortal_succeeds(address _portal) external {
        _resetInitialized();

        // Initialize with the fuzzed portal address
        vm.prank(address(proxyAdmin));
        l1CrossDomainMessenger.initialize(systemConfig, IOptimismPortal2(payable(_portal)));

        // Verify the address was set correctly
        assertEq(address(l1CrossDomainMessenger.systemConfig()), address(systemConfig));
        assertEq(address(l1CrossDomainMessenger.portal()), _portal);
    }
}

/// @title L1CrossDomainMessenger_Paused_Test
/// @notice Tests for the `paused` functionality of the L1CrossDomainMessenger.
contract L1CrossDomainMessenger_Paused_Test is L1CrossDomainMessenger_TestInit {
    /// @notice Tests that the superchain config is called by the messenger's paused function.
    function test_pause_callsSystemConfig_succeeds() external {
        // We use abi.encodeWithSignature because paused is overloaded.
        // nosemgrep: sol-style-use-abi-encodecall
        vm.expectCall(address(systemConfig), abi.encodeWithSignature("paused()"));
        l1CrossDomainMessenger.paused();
    }

    /// @notice Tests that changing the superchain config paused status changes the return value
    ///         of the messenger.
    function test_pause_matchesSystemConfig_succeeds() external {
        assertFalse(l1CrossDomainMessenger.paused());
        assertEq(l1CrossDomainMessenger.paused(), systemConfig.paused());

        vm.prank(systemConfig.guardian());
        systemConfig.pause();

        assertTrue(l1CrossDomainMessenger.paused());
        assertEq(l1CrossDomainMessenger.paused(), systemConfig.paused());
    }
}

/// @title L1CrossDomainMessenger_portal_Test
/// @notice Tests for the `PORTAL` legacy getter function of the L1CrossDomainMessenger.
contract L1CrossDomainMessenger_portal_Test is L1CrossDomainMessenger_TestInit {
    /// @notice Tests that `PORTAL` returns the correct portal address.
    function test_portal_succeeds() external view {
        assertEq(address(l1CrossDomainMessenger.PORTAL()), address(optimismPortal2));
        assertEq(address(l1CrossDomainMessenger.PORTAL()), address(l1CrossDomainMessenger.portal()));
    }
}

/// @notice The following tests are not testing any function of the L1CrossDomainMessenger
///         contract directly, but are testing the functionality of the CrossDomainMessenger
///         contract that is inherited from.

/// @title L1CrossDomainMessenger_SendMessage_Test
/// @notice Tests for the `sendMessage` functionality of the L1CrossDomainMessenger.
contract L1CrossDomainMessenger_SendMessage_Test is L1CrossDomainMessenger_TestInit {
    /// @notice Tests that the `sendMessage` function is able to send a single message.
    /// TODO: this same test needs to be done with the legacy message type
    ///       by setting the message version to 0
    function test_sendMessage_succeeds() external {
        uint32 minGasLimit = 100;
        bytes memory message = hex"ff";
        uint256 nonce = l1CrossDomainMessenger.messageNonce();
        uint64 baseGas = l1CrossDomainMessenger.baseGas(message, minGasLimit);
        bytes memory xDomainCalldata =
            Encoding.encodeCrossDomainMessage(nonce, alice, recipient, 0, minGasLimit, message);

        // deposit transaction on the optimism portal should be called
        vm.expectCall(
            address(optimismPortal2),
            abi.encodeCall(
                IOptimismPortal2.depositTransaction,
                (Predeploys.L2_CROSS_DOMAIN_MESSENGER, 0, baseGas, false, xDomainCalldata)
            )
        );

        // TransactionDeposited event
        vm.expectEmit(address(optimismPortal2));
        emitTransactionDeposited(
            AddressAliasHelper.applyL1ToL2Alias(address(l1CrossDomainMessenger)),
            Predeploys.L2_CROSS_DOMAIN_MESSENGER,
            0,
            0,
            baseGas,
            false,
            xDomainCalldata
        );

        // SentMessage event
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit SentMessage(recipient, alice, message, nonce, minGasLimit);

        // SentMessageExtension1 event
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit SentMessageExtension1(alice, 0);

        vm.prank(alice);
        l1CrossDomainMessenger.sendMessage(recipient, message, minGasLimit);
    }

    /// @notice Fuzz test for sendMessage with various gas limits and message data.
    /// @param _gasLimit Gas limit for the message (bounded to reasonable range).
    /// @param _message Message data to send.
    /// @param _sender Address sending the message.
    function testFuzz_sendMessage_varyingInputs_succeeds(
        uint32 _gasLimit,
        bytes calldata _message,
        address _sender
    )
        external
    {
        // Bound gas limit to reasonable range to avoid OutOfGas errors
        _gasLimit = uint32(bound(uint256(_gasLimit), 21000, 1_000_000));
        bytes calldata message = _message[:_message.length > 1000 ? 1000 : _message.length];
        vm.assume(_sender != address(0));

        uint256 nonceBefore = l1CrossDomainMessenger.messageNonce();

        vm.prank(_sender);
        l1CrossDomainMessenger.sendMessage(recipient, message, _gasLimit);

        assertEq(l1CrossDomainMessenger.messageNonce(), nonceBefore + 1);
    }

    /// @notice Tests that the sendMessage function is able to send the same message twice.
    function test_sendMessage_twice_succeeds() external {
        uint256 nonce = l1CrossDomainMessenger.messageNonce();
        l1CrossDomainMessenger.sendMessage(recipient, hex"aa", 500_000);
        l1CrossDomainMessenger.sendMessage(recipient, hex"aa", 500_000);
        // the nonce increments for each message sent
        assertEq(nonce + 2, l1CrossDomainMessenger.messageNonce());
    }

    /// @notice Tests sendMessage with zero gas limit.
    function test_sendMessage_zeroGasLimit_succeeds() external {
        uint256 nonce = l1CrossDomainMessenger.messageNonce();

        // Even with zero gas limit, message should send
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit SentMessage(recipient, alice, hex"1234", nonce, 0);

        vm.prank(alice);
        l1CrossDomainMessenger.sendMessage(recipient, hex"1234", 0);

        assertEq(l1CrossDomainMessenger.messageNonce(), nonce + 1);
    }

    /// @notice Tests that `sendMessage` reverts when `baseGas` exceeds `MAX_GAS_LIMIT`, including the
    ///         previously unreplayable 19,269,702..19,379,604 deposit range under Azul's EIP-7825 cap,
    ///         without transferring ETH to `OptimismPortal2`.
    function test_sendMessage_unreplayableDepositRange_reverts() external {
        bytes memory bridgeCalldata = new bytes(164);
        uint32 unreplayableMinGas = 19_269_702;
        uint256 depositValue = 1 ether;
        uint256 portalBalanceBefore = address(optimismPortal2).balance;

        assertGt(
            l1CrossDomainMessenger.baseGas(bridgeCalldata, unreplayableMinGas), l1CrossDomainMessenger.MAX_GAS_LIMIT()
        );

        vm.deal(alice, depositValue);
        vm.prank(alice);
        vm.expectRevert("L1CrossDomainMessenger: gas limit exceeds max");
        l1CrossDomainMessenger.sendMessage{ value: depositValue }(recipient, bridgeCalldata, unreplayableMinGas);

        assertEq(address(optimismPortal2).balance, portalBalanceBefore);
        assertEq(alice.balance, depositValue);
    }

    /// @notice Tests that `sendMessage` succeeds when `baseGas` is exactly `MAX_GAS_LIMIT`.
    function test_sendMessage_maxGasLimitBoundary_succeeds() external {
        // Roll to a fresh block so fork tests do not fail if prevBoughtGas is already high.
        vm.roll(block.number + 1);
        // For a 164-byte message, minGasLimit = 15_245_229 yields baseGas = 15_800_000 (MAX_GAS_LIMIT).
        bytes memory message = new bytes(164);
        uint32 maxValidMinGas = 15_245_229;

        assertEq(l1CrossDomainMessenger.baseGas(message, maxValidMinGas), l1CrossDomainMessenger.MAX_GAS_LIMIT());

        vm.prank(alice);
        l1CrossDomainMessenger.sendMessage(recipient, message, maxValidMinGas);
    }

    /// @notice Tests that `sendMessage` reverts when `baseGas` exceeds `MAX_GAS_LIMIT` by 1 gas.
    function test_sendMessage_exceedsMaxGasLimit_reverts() external {
        vm.roll(block.number + 1);
        // For a 164-byte message, minGasLimit = 15_245_230 yields baseGas = 15_800_001 (MAX_GAS_LIMIT + 1).
        bytes memory message = new bytes(164);
        uint32 minInvalidMinGas = 15_245_230;

        assertEq(l1CrossDomainMessenger.baseGas(message, minInvalidMinGas), l1CrossDomainMessenger.MAX_GAS_LIMIT() + 1);

        vm.prank(alice);
        vm.expectRevert("L1CrossDomainMessenger: gas limit exceeds max");
        l1CrossDomainMessenger.sendMessage(recipient, message, minInvalidMinGas);
    }

    /// @notice Tests that cumulative `sendMessage` calls within a single block still enforce
    ///         `ResourceMetering.OutOfGas` when total block resource usage exceeds `maxResourceLimit`.
    function test_sendMessage_cumulativeGasExceedsResourceLimit_reverts() external {
        vm.roll(block.number + 1);
        bytes memory message = new bytes(164);
        uint32 maxValidMinGas = 15_245_229;

        vm.startPrank(alice);
        l1CrossDomainMessenger.sendMessage(recipient, message, maxValidMinGas);
        vm.expectRevert(IResourceMetering.OutOfGas.selector);
        l1CrossDomainMessenger.sendMessage(recipient, message, maxValidMinGas);
        vm.stopPrank();
    }

    /// @notice Tests that a `MAX_GAS_LIMIT` deposit at OptimismPortal2's 120,000-byte calldata cap
    ///         (119,744 predominantly non-zero bytes) that fails first delivery on L2 can be replayed
    ///         from cold state through a relayer hop and `L2CrossDomainMessenger`'s Proxy within
    ///         EIP-7825's 16,777,216 L2 tx gas cap while delivering the full `maxMinGas` to target.
    function test_sendMessage_maxCalldataReplayUnderEIP7825_succeeds() external {
        skipIfForkTest("L2CrossDomainMessenger doesn't exist on L1 in forked test");
        vm.roll(block.number + 1);

        // 119,744 non-zero bytes + 228 bytes relayMessage ABI framing = 119,972 <= 120,000 portal cap.
        bytes memory maxPayload = new bytes(119_744);
        for (uint256 i = 0; i < maxPayload.length; i++) {
            maxPayload[i] = bytes1(0xab);
        }

        // Largest _minGasLimit such that baseGas(maxPayload, maxMinGas) <= MAX_GAS_LIMIT (15_800_000).
        _assertReplayUnderEIP7825(maxPayload, 13_361_844);
    }

    /// @notice Tests that a `MAX_GAS_LIMIT` deposit with an empty payload (highest possible
    ///         `_minGasLimit = 15_247_812`) can be replayed from cold state through a relayer hop
    ///         and `L2CrossDomainMessenger`'s Proxy within EIP-7825's 16,777,216 L2 tx gas cap while
    ///         delivering the full `_minGasLimit` to target.
    function test_sendMessage_smallPayloadReplayUnderEIP7825_succeeds() external {
        skipIfForkTest("L2CrossDomainMessenger doesn't exist on L1 in forked test");
        vm.roll(block.number + 1);
        _assertReplayUnderEIP7825(hex"", 15_247_812);
    }

    function _assertReplayUnderEIP7825(bytes memory _payload, uint32 _maxMinGas) internal {
        uint64 gasLimit = l1CrossDomainMessenger.baseGas(_payload, _maxMinGas);
        assertLe(gasLimit, l1CrossDomainMessenger.MAX_GAS_LIMIT(), "baseGas should be <= MAX_GAS_LIMIT");
        assertGt(
            l1CrossDomainMessenger.baseGas(_payload, _maxMinGas + 1),
            l1CrossDomainMessenger.MAX_GAS_LIMIT(),
            "maxMinGas + 1 should exceed MAX_GAS_LIMIT"
        );

        uint256 nonce = l1CrossDomainMessenger.messageNonce();
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        l1CrossDomainMessenger.sendMessage{ value: 1 ether }(address(0xbeef), _payload, _maxMinGas);

        // First L2 delivery fails `hasMinGas` (since `baseGas` omits L2 Proxy 64/63 overhead) and
        // records `failedMessages` without calling the target.
        bytes memory replayCalldata =
            Encoding.encodeCrossDomainMessage(nonce, alice, address(0xbeef), 1 ether, _maxMinGas, _payload);
        bytes32 msgHash = keccak256(replayCalldata);
        {
            (uint256 standardIntrinsic,) = _eip7623Gas(replayCalldata);
            address l1Alias = AddressAliasHelper.applyL1ToL2Alias(address(l1CrossDomainMessenger));
            vm.deal(l1Alias, 1 ether);
            vm.prank(l1Alias);
            (bool firstOk,) = address(l2CrossDomainMessenger).call{ value: 1 ether, gas: gasLimit - standardIntrinsic }(
                replayCalldata
            );
            assertTrue(firstOk, "first delivery should record failedMessages without OOG");
            assertTrue(l2CrossDomainMessenger.failedMessages(msgHash), "message should be marked failed on L2");
        }

        // Replay permissionlessly from cold state through a relayer contract hop within EIP-7825,
        // verifying the target actually receives at least `_maxMinGas`.
        L1CrossDomainMessenger_SimpleRelayer_Harness relayer = new L1CrossDomainMessenger_SimpleRelayer_Harness();
        bytes memory relayerCalldata = abi.encodeCall(relayer.relay, (address(l2CrossDomainMessenger), replayCalldata));
        (uint256 relayerIntrinsic, uint256 relayerFloor) = _eip7623Gas(relayerCalldata);

        vm.cool(address(relayer));
        vm.cool(address(l2CrossDomainMessenger));
        vm.cool(EIP1967Helper.getImplementation(address(l2CrossDomainMessenger)));
        vm.cool(address(0xbeef));
        vm.expectCallMinGas(address(0xbeef), 1 ether, _maxMinGas, _payload);

        vm.prank(bob);
        uint256 g0 = gasleft();
        (bool replayOk,) = address(relayer).call{ gas: 16_777_216 - relayerIntrinsic }(relayerCalldata);
        uint256 totalTxGas = Math.max(relayerIntrinsic + (g0 - gasleft()), relayerFloor);

        assertTrue(replayOk, "L2 replay through relayer + Proxy should succeed under EIP-7825");
        assertLe(totalTxGas, 16_777_216, "total L2 replay tx gas should be <= 16,777,216");
        assertTrue(l2CrossDomainMessenger.successfulMessages(msgHash), "replayed message should succeed");
        assertEq(address(0xbeef).balance, 1 ether, "target should receive bridged ETH on replay");
    }

    function _eip7623Gas(bytes memory _calldata) internal pure returns (uint256, uint256) {
        uint256 zeroBytes;
        uint256 nonZeroBytes;
        for (uint256 i = 0; i < _calldata.length; i++) {
            if (_calldata[i] == 0) {
                zeroBytes++;
            } else {
                nonZeroBytes++;
            }
        }
        uint256 tokens = zeroBytes + (nonZeroBytes * 4);
        return (21_000 + (tokens * 4), 21_000 + (tokens * 10));
    }
}

/// @notice Minimal relayer / smart-wallet hop helper for testing L2 replay headroom under EIP-7825.
contract L1CrossDomainMessenger_SimpleRelayer_Harness {
    function relay(address _target, bytes calldata _data) external returns (bool) {
        (bool ok,) = _target.call(_data);
        require(ok, "SimpleRelayer: call failed");
        return ok;
    }
}

/// @title L1CrossDomainMessenger_Uncategorized_Test
/// @notice General tests that are not testing any function directly of the L1CrossDomainMessenger
///         but are testing functionality of the CrossDomainMessenger contract that is inherited
///         from.
contract L1CrossDomainMessenger_Uncategorized_Test is L1CrossDomainMessenger_TestInit {
    bool reentrancyAttacked;
    uint256 constant reentrancyMessageValue = 50;

    function _versionedNonce(uint16 _version) internal pure returns (uint256) {
        return Encoding.encodeVersionedNonce({ _nonce: 0, _version: _version });
    }

    function _reentrancyMessage() internal view returns (bytes memory) {
        return abi.encodeCall(this.reinitAndReenter, ());
    }

    function _reentrancyHash() internal view returns (bytes32) {
        return Hashing.hashCrossDomainMessage(
            _versionedNonce(1),
            Predeploys.L2_CROSS_DOMAIN_MESSENGER,
            address(this),
            reentrancyMessageValue,
            0,
            _reentrancyMessage()
        );
    }

    function _setPortalL2Sender(address _sender) internal {
        StorageSlot memory senderSlot = ForgeArtifacts.getSlot("OptimismPortal2", "l2Sender");
        vm.store(address(optimismPortal2), bytes32(senderSlot.slot), bytes32(abi.encode(_sender)));
    }

    function _assertMessageStatus(bytes32 _hash, bool _successful, bool _failed) internal view {
        assertEq(l1CrossDomainMessenger.successfulMessages(_hash), _successful);
        assertEq(l1CrossDomainMessenger.failedMessages(_hash), _failed);
    }

    function _assertMessageRecorded(bytes32 _hash) internal view {
        assertTrue(l1CrossDomainMessenger.successfulMessages(_hash) || l1CrossDomainMessenger.failedMessages(_hash));
    }

    /// @notice This method will be called by the relayed message, and will attempt to reenter the
    ///         `relayMessage` function once.
    function reinitAndReenter() external payable {
        // only attempt the attack once
        if (!reentrancyAttacked) {
            reentrancyAttacked = true;
            // set initialized to false
            vm.store(address(l1CrossDomainMessenger), 0, bytes32(uint256(0)));

            // call the initializer function
            l1CrossDomainMessenger.initialize(ISystemConfig(systemConfig), IOptimismPortal2(optimismPortal2));

            // attempt to re-replay the withdrawal
            vm.expectEmit(address(l1CrossDomainMessenger));
            bytes32 hash = _reentrancyHash();
            bytes memory message = _reentrancyMessage();
            emit FailedRelayedMessage(hash);
            l1CrossDomainMessenger.relayMessage(
                _versionedNonce(1),
                Predeploys.L2_CROSS_DOMAIN_MESSENGER,
                address(this),
                reentrancyMessageValue,
                0,
                message
            );
        }
    }

    /// @notice Tests that the version can be decoded from the message nonce.
    function test_messageVersion_succeeds() external view {
        (, uint16 version) = Encoding.decodeVersionedNonce(l1CrossDomainMessenger.messageNonce());
        assertEq(version, l1CrossDomainMessenger.MESSAGE_VERSION());
    }

    /// @notice Tests that the xDomainMessageSender reverts when not set.
    function test_xDomainSender_notSet_reverts() external {
        vm.expectRevert("CrossDomainMessenger: xDomainMessageSender is not set");
        l1CrossDomainMessenger.xDomainMessageSender();
    }

    /// @notice Tests that the `relayMessage` function reverts when the message version is not 0 or
    ///         1.
    function test_relayMessage_v2_reverts() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;

        _setPortalL2Sender(sender);

        // Expect a revert.
        vm.expectRevert("CrossDomainMessenger: only version 0 or 1 messages are supported at this time");

        // Try to relay a v2 message.
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(
            _versionedNonce(2),
            sender,
            target,
            0, // value
            0,
            hex"1111"
        );
    }

    /// @notice Tests that the `relayMessage` function is able to relay a message
    ///         successfully by calling the target contract.
    function test_relayMessage_succeeds() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;

        vm.expectCall(target, hex"1111");

        _setPortalL2Sender(sender);
        vm.prank(address(optimismPortal2));

        vm.expectEmit(address(l1CrossDomainMessenger));

        uint256 nonce = _versionedNonce(1);
        bytes32 hash = Hashing.hashCrossDomainMessage(nonce, sender, target, 0, 0, hex"1111");

        emit RelayedMessage(hash);

        l1CrossDomainMessenger.relayMessage(nonce, sender, target, 0, 0, hex"1111");

        _assertMessageStatus(hash, true, false);
    }

    /// @notice Fuzz test for relaying messages with various parameters.
    /// @param _target Target address for the message.
    /// @param _minGasLimit Minimum gas limit for message execution.
    /// @param _message Message data to relay.
    function testFuzz_relayMessage_varyingInputs_succeeds(
        address _target,
        uint32 _minGasLimit,
        bytes calldata _message
    )
        external
    {
        // Ensure target is not a blocked address
        vm.assume(_target != address(l1CrossDomainMessenger));
        vm.assume(_target != address(optimismPortal2));
        vm.assume(_target != address(0));

        _minGasLimit = uint32(bound(uint256(_minGasLimit), 0, 100_000));
        bytes calldata message = _message[:_message.length > 100 ? 100 : _message.length];

        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;

        _setPortalL2Sender(sender);

        uint256 nonce = _versionedNonce(1);
        bytes32 hash = Hashing.hashCrossDomainMessage(nonce, sender, _target, 0, _minGasLimit, message);

        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(nonce, sender, _target, 0, _minGasLimit, message);

        _assertMessageRecorded(hash);
    }

    /// @notice Tests that `relayMessage` reverts if the caller is optimismPortal2 and the value
    ///         sent does not match the amount.
    function test_relayMessage_fromOtherMessengerValueMismatch_reverts() external {
        address target = alice;
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        _setPortalL2Sender(sender);

        // correctly sending as OptimismPortal but amount does not match msg.value
        vm.deal(address(optimismPortal2), 10 ether);
        vm.prank(address(optimismPortal2));
        vm.expectRevert(stdError.assertionError);
        l1CrossDomainMessenger.relayMessage{ value: 10 ether }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, 9 ether, 0, message
        );
    }

    /// @notice Tests that `relayMessage` reverts if a failed message is attempted to be replayed
    ///         via the optimismPortal2.
    function test_relayMessage_fromOtherMessengerFailedMessageReplay_reverts() external {
        address target = alice;
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        _setPortalL2Sender(sender);

        // make a failed message
        vm.etch(target, hex"fe");
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, 0, 0, message
        );

        // cannot replay messages when optimism portal is msg.sender
        vm.prank(address(optimismPortal2));
        vm.expectRevert(stdError.assertionError);
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, 0, 0, message
        );
    }

    /// @notice Tests that `relayMessage` reverts if attempting to relay a message with
    ///         l1CrossDomainMessenger as the target.
    function test_relayMessage_toSelf_reverts() external {
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        _setPortalL2Sender(sender);

        vm.prank(address(optimismPortal2));
        vm.expectRevert("CrossDomainMessenger: cannot send message to blocked system address");
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }),
            sender,
            address(l1CrossDomainMessenger),
            0,
            0,
            message
        );
    }

    /// @notice Tests that `relayMessage` reverts if attempting to relay a message with
    ///         optimismPortal as the target.
    function test_relayMessage_toOptimismPortal_reverts() external {
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        _setPortalL2Sender(sender);

        vm.prank(address(optimismPortal2));
        vm.expectRevert("CrossDomainMessenger: cannot send message to blocked system address");
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, address(optimismPortal2), 0, 0, message
        );
    }

    /// @notice Tests that `relayMessage` reverts if the message is called by a non-optimismPortal2
    ///         address and is not a failed message eligible for replay.
    function test_relayMessage_relayingNewMessageByExternalUser_reverts() external {
        address target = alice;
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        _setPortalL2Sender(sender);

        vm.prank(bob);
        vm.expectRevert("CrossDomainMessenger: message cannot be replayed");
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, 0, 0, message
        );
    }

    /// @notice Tests that the `relayMessage` function on L2 will always succeed for any potential
    ///         message, regardless of the size of the message, the minimum gas limit, or the
    ///         amount of gas used by the target contract.
    function testFuzz_relayMessage_baseGasSufficient_succeeds(
        uint24 _messageLength,
        uint32 _minGasLimit,
        uint32 _gasToUse
    )
        external
    {
        // TODO(#14609): Update this test to use default.isolate = true once a new stable Foundry
        // release is available that includes #9904. That will allow us to use this test to check
        // for changes to the EVM itself that might cause our gas formula to be incorrect.

        // Skip if this is a fork test, won't work.
        skipIfForkTest("L2CrossDomainMessenger doesn't exist on L1 in forked test");

        // Using smaller uint so the fuzzer doesn't give as many massive values that get bounded.
        // Keep fuzz message length bounded for fast CI execution; larger payloads up to 350 KB are
        // covered by dedicated tests in `L2CrossDomainMessenger_BaseGas_Test`.
        _messageLength = uint24(bound(_messageLength, 0, 34_000));

        // Need more than 500 since GasBurner requires it.
        // It's ok to try to use more than minGasLimit since the L2CrossDomainMessenger should
        // catch the revert and store the message hash in the failedMessages mapping.
        _gasToUse = uint32(bound(_gasToUse, 500, type(uint32).max));

        // Generate random bytes, more useful than having a _message parameter.
        bytes memory _message = vm.randomBytes(_messageLength);

        // Compute the base gas.
        // Base gas should really be computed on the fully encoded message but that would break the
        // expected API, so we instead just add the encoding overhead to the message length inside
        // of the baseGas function.
        uint64 baseGas = l1CrossDomainMessenger.baseGas(_message, _minGasLimit);

        // Deploy a gas burner.
        address target = address(new GasBurner(_gasToUse));

        // Encode the message.
        bytes memory encoded = Encoding.encodeCrossDomainMessage(
            Encoding.encodeVersionedNonce(0, 1), // nonce
            alice, // Sender doesn't matter
            target,
            0, // Value doesn't matter
            _minGasLimit,
            _message
        );

        // Count calldata bytes so the EIP-7623 floor can be checked against actual encoded data.
        uint256 nonzeroBytesInCalldata = 0;
        for (uint256 i = 0; i < encoded.length; i++) {
            if (encoded[i] != bytes1(0)) {
                nonzeroBytesInCalldata++;
            }
        }

        uint256 zeroBytesInCalldata = encoded.length - nonzeroBytesInCalldata;
        uint256 calldataTokens = zeroBytesInCalldata + nonzeroBytesInCalldata * 4;
        uint256 floorCost = l1CrossDomainMessenger.TX_BASE_GAS() + calldataTokens
            * (l1CrossDomainMessenger.FLOOR_CALLDATA_OVERHEAD() / 4);

        // Base gas must always be sufficient to cover the floor cost from EIP-7623.
        assertGt(baseGas, floorCost);

        // Actual gas on L2 will be the base gas minus the intrinsic gas cost. Note that even after
        // EIP-7623, we still deduct 21k + 16 gas per calldata token from the gas limit before
        // execution happens. After execution, if the message didn't spend enough in execution gas,
        // the EVM will floor the cost of the transaction to 21k + 40 gas per calldata token.
        uint256 intrinsicCost = l1CrossDomainMessenger.TX_BASE_GAS() + calldataTokens
            * (l1CrossDomainMessenger.MIN_GAS_CALLDATA_OVERHEAD() / 4);
        uint256 gasSupplied = baseGas - intrinsicCost;

        // We'll trigger the L2CrossDomainMessenger as if we're the L1CrossDomainMessenger
        address caller = AddressAliasHelper.applyL1ToL2Alias(address(l1CrossDomainMessenger));
        vm.prank(caller);

        // Trigger the L2CrossDomainMessenger.
        // Should NOT fail.
        (bool success,) = address(l2CrossDomainMessenger).call{ gas: gasSupplied }(encoded);
        assertTrue(success, "L2CrossDomainMessenger call should not fail");

        // Message should either be in the failed or successful messages mapping.
        bytes32 encodedHash = keccak256(encoded);
        bool inFailedMessages = l2CrossDomainMessenger.failedMessages(encodedHash);
        bool inSuccessfulMessages = l2CrossDomainMessenger.successfulMessages(encodedHash);
        assertTrue(
            inFailedMessages || inSuccessfulMessages, "message should be in either failed or successful messages"
        );
    }

    /// @notice Tests that the `relayMessage` function reverts if ETH is sent from a contract other
    ///         than the standard bridge.
    function test_replayMessage_withValue_reverts() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        bytes memory message = hex"1111";

        vm.expectRevert("CrossDomainMessenger: value must be zero unless message is from a system address");
        l1CrossDomainMessenger.relayMessage{ value: 100 }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, 0, 0, message
        );
    }

    /// @notice Tests that the `ENCODING_OVERHEAD` is always greater than or equal to the number of
    ///         bytes in an encoded message OTHER than the size of the data field.
    ///         `ENCODING_OVERHEAD` needs to account for these other bytes so that the total
    ///         message size used in the `baseGas` function is accurate. This test ensures that if
    ///         the encoding ever changes, this test will fail and the developer will need to
    ///         update the `ENCODING_OVERHEAD` constant.
    /// @param _nonce The nonce to encode into the message.
    /// @param _version The version to encode into the message.
    /// @param _sender The sender to encode into the message.
    /// @param _target The target to encode into the message.
    /// @param _value The value to encode into the message.
    /// @param _minGasLimit The minimum gas limit to encode into the message.
    /// @param _message The message to encode into the message.
    function testFuzz_encodingOverhead_sufficient_succeeds(
        uint240 _nonce,
        uint16 _version,
        address _sender,
        address _target,
        uint256 _value,
        uint256 _minGasLimit,
        bytes memory _message
    )
        external
        view
    {
        // Clamp the version to 0 or 1.
        _version = _version % 2;

        // Encode the message.
        bytes memory encoded = Encoding.encodeCrossDomainMessage(
            Encoding.encodeVersionedNonce({ _nonce: _nonce, _version: _version }),
            _sender,
            _target,
            _value,
            _minGasLimit,
            _message
        );

        // Total size should always be greater than or equal to the overhead bytes.
        assertGe(l1CrossDomainMessenger.ENCODING_OVERHEAD(), encoded.length - _message.length);
    }

    /// @notice Tests that the xDomainMessageSender is reset to the original value
    ///         after a message is relayed.
    function test_xDomainMessageSender_reset_succeeds() external {
        vm.expectRevert("CrossDomainMessenger: xDomainMessageSender is not set");
        l1CrossDomainMessenger.xDomainMessageSender();

        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;

        _setPortalL2Sender(sender);
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), address(0), address(0), 0, 0, hex""
        );

        vm.expectRevert("CrossDomainMessenger: xDomainMessageSender is not set");
        l1CrossDomainMessenger.xDomainMessageSender();
    }

    /// @notice Tests that xDomainMessageSender remains unset after sendMessage.
    function test_xDomainMessageSender_afterSend_reverts() external {
        vm.prank(alice);
        l1CrossDomainMessenger.sendMessage(recipient, hex"1234", 100);

        vm.expectRevert("CrossDomainMessenger: xDomainMessageSender is not set");
        l1CrossDomainMessenger.xDomainMessageSender();
    }

    /// @notice Tests that `relayMessage` should successfully call the target contract after the
    ///         first message fails and ETH is stuck, but the second message succeeds with a
    ///         version 1 message.
    function test_relayMessage_retryAfterFailure_succeeds() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        uint256 value = 100;

        vm.expectCall(target, hex"1111");

        bytes32 hash = Hashing.hashCrossDomainMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), sender, target, value, 0, hex"1111"
        );

        _setPortalL2Sender(sender);
        vm.etch(target, type(Reverter).runtimeCode);
        vm.deal(address(optimismPortal2), value);
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage{ value: value }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        assertEq(address(l1CrossDomainMessenger).balance, value);
        assertEq(address(target).balance, 0);
        _assertMessageStatus(hash, false, true);

        vm.expectEmit(address(l1CrossDomainMessenger));

        emit RelayedMessage(hash);

        vm.etch(target, address(0).code);
        vm.prank(address(sender));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        assertEq(address(l1CrossDomainMessenger).balance, 0);
        assertEq(address(target).balance, value);
        _assertMessageStatus(hash, true, true);
    }

    /// @notice Tests that `relayMessage` should successfully call the target contract after the
    ///         first message fails and ETH is stuck, but the second message succeeds with a
    ///         legacy message (version 0).
    function test_relayMessage_legacy_succeeds() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;

        // Compute the message hash.
        bytes32 hash = Hashing.hashCrossDomainMessageV1(
            // Using a legacy nonce with version 0.
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }),
            sender,
            target,
            0,
            0,
            hex"1111"
        );

        _setPortalL2Sender(sender);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Expect RelayedMessage event to be emitted.
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit RelayedMessage(hash);

        // Relay the message.
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            0, // value
            0,
            hex"1111"
        );

        _assertMessageStatus(hash, true, false);
    }

    /// @notice Tests that `relayMessage` should revert if the message is already replayed.
    function test_relayMessage_legacyOldReplay_reverts() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        uint256 nonce = _versionedNonce(0);

        // Compute the message hash.
        bytes32 hash = Hashing.hashCrossDomainMessageV1(nonce, sender, target, 0, 0, hex"1111");

        _setPortalL2Sender(sender);
        // Mark legacy message as already relayed.
        bytes32 oldHash = Hashing.hashCrossDomainMessageV0(target, sender, hex"1111", 0);
        StorageSlot memory successfulMessagesSlot =
            ForgeArtifacts.getSlot("L1CrossDomainMessenger", "successfulMessages");
        bytes32 slot = keccak256(abi.encode(oldHash, successfulMessagesSlot.slot));
        vm.store(address(l1CrossDomainMessenger), slot, bytes32(uint256(1)));

        // Expect revert.
        vm.expectRevert("CrossDomainMessenger: legacy withdrawal already relayed");

        // Relay the message.
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage(nonce, sender, target, 0, 0, hex"1111");

        _assertMessageStatus(hash, false, false);
    }

    /// @notice Tests that `relayMessage` can be retried after a failure with a legacy message.
    function test_relayMessage_legacyRetryAfterFailure_succeeds() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        uint256 value = 100;

        // Compute the message hash.
        bytes32 hash = Hashing.hashCrossDomainMessageV1(
            // Using a legacy nonce with version 0.
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }),
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        _setPortalL2Sender(sender);

        vm.etch(target, type(Reverter).runtimeCode);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Expect FailedRelayedMessage event to be emitted.
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit FailedRelayedMessage(hash);

        // Relay the message.
        vm.deal(address(optimismPortal2), value);
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage{ value: value }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        // Message failed.
        assertEq(address(l1CrossDomainMessenger).balance, value);
        assertEq(address(target).balance, 0);
        _assertMessageStatus(hash, false, true);

        // Make the target not revert anymore.
        vm.etch(target, address(0).code);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Expect RelayedMessage event to be emitted.
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit RelayedMessage(hash);

        // Retry the message.
        vm.prank(address(sender));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        // Message was successfully relayed.
        assertEq(address(l1CrossDomainMessenger).balance, 0);
        assertEq(address(target).balance, value);
        _assertMessageStatus(hash, true, true);
    }

    /// @notice Tests that `relayMessage` cannot be retried after success with a legacy message.
    function test_relayMessage_legacyRetryAfterSuccess_reverts() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        uint256 value = 100;

        // Compute the message hash.
        bytes32 hash = Hashing.hashCrossDomainMessageV1(
            // Using a legacy nonce with version 0.
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }),
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        _setPortalL2Sender(sender);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Expect RelayedMessage event to be emitted.
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit RelayedMessage(hash);

        // Relay the message.
        vm.deal(address(optimismPortal2), value);
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage{ value: value }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        // Message was successfully relayed.
        assertEq(address(l1CrossDomainMessenger).balance, 0);
        assertEq(address(target).balance, value);
        _assertMessageStatus(hash, true, false);

        // Expect a revert.
        vm.expectRevert("CrossDomainMessenger: message cannot be replayed");

        // Retry the message.
        vm.prank(address(sender));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );
    }

    /// @notice Tests that `relayMessage` cannot be called after a failure and a successful replay.
    function test_relayMessage_legacyRetryAfterFailureThenSuccess_reverts() external {
        address target = address(0xabcd);
        address sender = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        uint256 value = 100;

        // Compute the message hash.
        bytes32 hash = Hashing.hashCrossDomainMessageV1(
            // Using a legacy nonce with version 0.
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }),
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        _setPortalL2Sender(sender);

        vm.etch(target, type(Reverter).runtimeCode);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Relay the message.
        vm.deal(address(optimismPortal2), value);
        vm.prank(address(optimismPortal2));
        l1CrossDomainMessenger.relayMessage{ value: value }(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        // Message failed.
        assertEq(address(l1CrossDomainMessenger).balance, value);
        assertEq(address(target).balance, 0);
        _assertMessageStatus(hash, false, true);

        // Make the target not revert anymore.
        vm.etch(target, address(0).code);

        // Target should be called with expected data.
        vm.expectCall(target, hex"1111");

        // Expect RelayedMessage event to be emitted.
        vm.expectEmit(address(l1CrossDomainMessenger));
        emit RelayedMessage(hash);

        // Retry the message
        vm.prank(address(sender));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );

        // Message was successfully relayed.
        assertEq(address(l1CrossDomainMessenger).balance, 0);
        assertEq(address(target).balance, value);
        _assertMessageStatus(hash, true, true);

        // Expect a revert.
        vm.expectRevert("CrossDomainMessenger: message has already been relayed");

        // Retry the message again.
        vm.prank(address(sender));
        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 0 }), // nonce
            sender,
            target,
            value,
            0,
            hex"1111"
        );
    }

    /// @notice Tests that relayMessage reverts while the messenger is paused.
    function test_relayMessage_paused_reverts() external {
        vm.prank(systemConfig.guardian());
        systemConfig.pause();
        vm.expectRevert("CrossDomainMessenger: paused");

        l1CrossDomainMessenger.relayMessage(
            Encoding.encodeVersionedNonce({ _nonce: 0, _version: 1 }), // nonce
            address(0),
            address(0),
            0, // value
            0,
            hex"1111"
        );
    }

    /// @notice A regression test against a reentrancy vulnerability in the `CrossDomainMessenger`
    ///         contract, which was possible by intercepting and sandwiching a signed Safe
    ///         Transaction to upgrade it. Tests that the `relayMessage` function cannot be
    ///         reentered by calling the `initialize` function within the relayed message.
    function test_relayMessage_replayStraddlingReinit_reverts() external {
        // Setup balance for this specific test
        vm.deal(address(l1CrossDomainMessenger), reentrancyMessageValue * 2);

        uint256 balanceBeforeThis = address(this).balance;
        uint256 balanceBeforeMessenger = address(l1CrossDomainMessenger).balance;
        bytes32 hash = _reentrancyHash();
        bytes memory message = _reentrancyMessage();
        StorageSlot memory failedMessagesSlot = ForgeArtifacts.getSlot("L1CrossDomainMessenger", "failedMessages");

        // A requisite for the attack is that the message has already been attempted and written
        // to the failedMessages mapping, so that it can be replayed.
        vm.store(
            address(l1CrossDomainMessenger), keccak256(abi.encode(hash, failedMessagesSlot.slot)), bytes32(uint256(1))
        );
        assertTrue(l1CrossDomainMessenger.failedMessages(hash));

        vm.expectEmit(address(l1CrossDomainMessenger));
        emit FailedRelayedMessage(hash);
        l1CrossDomainMessenger.relayMessage(
            _versionedNonce(1), Predeploys.L2_CROSS_DOMAIN_MESSENGER, address(this), reentrancyMessageValue, 0, message
        );

        // The message hash is not in the successfulMessages mapping.
        assertFalse(l1CrossDomainMessenger.successfulMessages(hash));
        // The balance of this contract is unchanged.
        assertEq(address(this).balance, balanceBeforeThis);
        // The balance of the messenger contract is unchanged.
        assertEq(address(l1CrossDomainMessenger).balance, balanceBeforeMessenger);
    }
}
