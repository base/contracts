// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Forge
import { Vm } from "lib/forge-std/src/Vm.sol";

// Contracts
import { ERC20 } from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

// Libraries
import { Constants } from "src/libraries/Constants.sol";
import { Encoding } from "src/libraries/Encoding.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Predeploys } from "src/libraries/Predeploys.sol";
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { ForgeArtifacts, StorageSlot } from "scripts/libraries/ForgeArtifacts.sol";

// Interfaces
import { IL1CrossDomainMessenger } from "interfaces/L1/IL1CrossDomainMessenger.sol";
import { IL1StandardBridge } from "interfaces/L1/IL1StandardBridge.sol";
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { IL2CrossDomainMessenger } from "interfaces/L2/IL2CrossDomainMessenger.sol";
import { IL2StandardBridge } from "interfaces/L2/IL2StandardBridge.sol";
import { ICrossDomainMessenger } from "interfaces/universal/ICrossDomainMessenger.sol";
import { IOptimismMintableERC20Full } from "interfaces/universal/IOptimismMintableERC20Full.sol";
import { IStandardBridge } from "interfaces/universal/IStandardBridge.sol";

// Testing
import { CommonTest } from "test/setup/CommonTest.sol";

/// @title StandardBridge_Harness
/// @notice Stateful handler driving `L1StandardBridge` and `L2StandardBridge` ETH/ERC20 bridging,
///         cross-domain message relaying, pause transitions, and authentication/guard probes.
/// @dev Designed for `fail-on-revert = true`: every transition assertion reverts immediately via `require`.
contract StandardBridge_Harness {
    enum AssetKind {
        Eth,
        L1NativeErc20,
        L2NativeErc20
    }

    struct PendingMessage {
        AssetKind assetKind;
        uint256 nonce;
        address from;
        address to;
        uint256 amount;
        uint32 minGasLimit;
        bytes message;
    }

    struct InitConfig {
        Vm cheatcodes;
        IL1StandardBridge l1Bridge;
        IL2StandardBridge l2Bridge;
        IL1CrossDomainMessenger l1Messenger;
        IL2CrossDomainMessenger l2Messenger;
        IOptimismPortal2 portal;
        ISystemConfig config;
        ERC20 l1Token;
        IOptimismMintableERC20Full l2Token;
        ERC20 nativeL2Token;
        IOptimismMintableERC20Full remoteL1Token;
        ERC20 badL1Token;
        address actor0;
        address actor1;
    }

    uint32 private constant RECEIVE_DEFAULT_GAS_LIMIT = 200_000;
    uint32 private constant DEFAULT_MIN_GAS_LIMIT = 200_000;
    uint256 private constant MAX_BRIDGE_AMOUNT = 10 ether;
    bytes private constant EXTRA_DATA = hex"cafe";

    bytes32 private constant ERR_ONLY_OTHER_BRIDGE = keccak256(
        abi.encodeWithSignature("Error(string)", "StandardBridge: function can only be called from the other bridge")
    );
    bytes32 private constant ERR_ONLY_EOA =
        keccak256(abi.encodeWithSignature("Error(string)", "StandardBridge: function can only be called from an EOA"));
    bytes32 private constant ERR_BRIDGE_PAUSED =
        keccak256(abi.encodeWithSignature("Error(string)", "StandardBridge: paused"));
    bytes32 private constant ERR_XDM_PAUSED =
        keccak256(abi.encodeWithSignature("Error(string)", "CrossDomainMessenger: paused"));
    bytes32 private constant ERR_XDM_SENDER_NOT_SET =
        keccak256(abi.encodeWithSignature("Error(string)", "CrossDomainMessenger: xDomainMessageSender is not set"));
    bytes32 private constant ERR_WRONG_TOKEN_PAIR = keccak256(
        abi.encodeWithSignature(
            "Error(string)", "StandardBridge: wrong remote token for Optimism Mintable ERC20 local token"
        )
    );

    Vm private immutable _vm;
    IL1StandardBridge private immutable _l1Bridge;
    IL2StandardBridge private immutable _l2Bridge;
    IL1CrossDomainMessenger private immutable _l1Messenger;
    IL2CrossDomainMessenger private immutable _l2Messenger;
    IOptimismPortal2 private immutable _portal;
    ISystemConfig private immutable _config;
    ERC20 private immutable _l1Token;
    IOptimismMintableERC20Full private immutable _l2Token;
    ERC20 private immutable _nativeL2Token;
    IOptimismMintableERC20Full private immutable _remoteL1Token;
    ERC20 private immutable _badL1Token;
    address private immutable _aliasedL1Messenger;
    bytes32 private immutable _portalL2SenderSlot;
    uint256 private immutable _pauseExpiry;
    uint32 private immutable _maxResourceLimit;

    address[2] private _actors;
    PendingMessage[] private _l1ToL2Queue;
    PendingMessage[] private _l2ToL1Queue;
    uint256 private _trackedPauseTimestamp;
    uint240 private _spoofNonce;

    mapping(address => uint256) public ghostL2EthBalance;
    uint256 public totalEthDeposited;
    uint256 public totalEthDepositedFinalized;
    uint256 public totalEthWithdrawn;
    uint256 public totalEthWithdrawnFinalized;
    uint256 public pendingL1ToL2Eth;
    uint256 public pendingL2ToL1Eth;
    uint256 public pendingL1ToL2Erc20;
    uint256 public pendingL2ToL1Erc20;
    uint256 public pendingL2ToL1Native;
    uint256 public pendingL1ToL2Native;

    constructor(InitConfig memory _cfg) {
        _vm = _cfg.cheatcodes;
        _l1Bridge = _cfg.l1Bridge;
        _l2Bridge = _cfg.l2Bridge;
        _l1Messenger = _cfg.l1Messenger;
        _l2Messenger = _cfg.l2Messenger;
        _portal = _cfg.portal;
        _config = _cfg.config;
        _l1Token = _cfg.l1Token;
        _l2Token = _cfg.l2Token;
        _nativeL2Token = _cfg.nativeL2Token;
        _remoteL1Token = _cfg.remoteL1Token;
        _badL1Token = _cfg.badL1Token;
        _aliasedL1Messenger = AddressAliasHelper.applyL1ToL2Alias(address(_cfg.l1Messenger));

        StorageSlot memory l2SenderSlot = ForgeArtifacts.getSlot("OptimismPortal2", "l2Sender");
        _portalL2SenderSlot = bytes32(l2SenderSlot.slot);

        _pauseExpiry = _cfg.config.pauseExpiry();
        _maxResourceLimit = _cfg.config.resourceConfig().maxResourceLimit;
        _trackedPauseTimestamp = _cfg.config.pauseTimestamp();
        _spoofNonce = uint240(1 << 128);

        _actors[0] = _cfg.actor0;
        _actors[1] = _cfg.actor1;
    }

    function depositETH(uint8 _fromIdx, uint8 _toIdx, uint64 _amountSeed, uint8 _methodSeed) external {
        address from = _actors[_fromIdx & 1];
        address to = _actors[_toIdx & 1];
        uint256 maxSpendable = from.balance > ghostL2EthBalance[from] ? from.balance - ghostL2EthBalance[from] : 0;
        if (maxSpendable == 0) return;

        uint256 amount = _boundAmount(_amountSeed, maxSpendable);
        uint8 method = _methodSeed % 5;

        // `receive`, `depositETH`, and `bridgeETH` always target `msg.sender` on L2.
        if (method == 0 || method == 1 || method == 3) {
            to = from;
        }
        uint32 minGasLimit = method == 0 ? RECEIVE_DEFAULT_GAS_LIMIT : DEFAULT_MIN_GAS_LIMIT;
        bytes memory extraData = method == 0 ? bytes("") : EXTRA_DATA;

        _ensurePortalGasCapacity();
        uint256 nonce = _l1Messenger.messageNonce();
        uint256 portalBefore = address(_portal).balance;

        _vm.prank(from, from);
        if (method == 0) {
            (bool ok,) = address(_l1Bridge).call{ value: amount }("");
            require(ok, "depositETH: receive reverted");
        } else if (method == 1) {
            _l1Bridge.depositETH{ value: amount }(minGasLimit, extraData);
        } else if (method == 2) {
            _l1Bridge.depositETHTo{ value: amount }(to, minGasLimit, extraData);
        } else if (method == 3) {
            _l1Bridge.bridgeETH{ value: amount }(minGasLimit, extraData);
        } else {
            _l1Bridge.bridgeETHTo{ value: amount }(to, minGasLimit, extraData);
        }

        require(address(_portal).balance == portalBefore + amount, "depositETH: portal balance delta mismatch");
        require(address(_l1Bridge).balance == 0, "depositETH: L1 bridge retained ETH");

        totalEthDeposited += amount;
        pendingL1ToL2Eth += amount;
        _l1ToL2Queue.push(
            PendingMessage({
                assetKind: AssetKind.Eth,
                nonce: nonce,
                from: from,
                to: to,
                amount: amount,
                minGasLimit: minGasLimit,
                message: abi.encodeCall(IStandardBridge.finalizeBridgeETH, (from, to, amount, extraData))
            })
        );
    }

    function depositERC20(
        uint8 _fromIdx,
        uint8 _toIdx,
        uint64 _amountSeed,
        uint8 _tokenKind,
        uint8 _methodSeed
    )
        external
    {
        address from = _actors[_fromIdx & 1];
        address to = _actors[_toIdx & 1];
        bool isL1Native = (_tokenKind & 1) == 0;
        address localToken = isL1Native ? address(_l1Token) : address(_remoteL1Token);
        address remoteToken = isL1Native ? address(_l2Token) : address(_nativeL2Token);

        uint256 balance = ERC20(localToken).balanceOf(from);
        if (balance == 0) return;

        uint256 amount = _boundAmount(_amountSeed, balance);
        uint8 method = _methodSeed % 4;
        if (method == 0 || method == 2) {
            to = from;
        }

        _ensurePortalGasCapacity();
        uint256 nonce = _l1Messenger.messageNonce();
        uint256 depositsBefore = _l1Bridge.deposits(localToken, remoteToken);
        uint256 supplyBefore = ERC20(localToken).totalSupply();

        if (isL1Native) {
            _vm.prank(from, from);
            _l1Token.approve(address(_l1Bridge), amount);
        }

        _vm.prank(from, from);
        if (method == 0) {
            _l1Bridge.depositERC20(localToken, remoteToken, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else if (method == 1) {
            _l1Bridge.depositERC20To(localToken, remoteToken, to, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else if (method == 2) {
            _l1Bridge.bridgeERC20(localToken, remoteToken, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else {
            _l1Bridge.bridgeERC20To(localToken, remoteToken, to, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        }

        if (isL1Native) {
            require(
                _l1Bridge.deposits(localToken, remoteToken) == depositsBefore + amount,
                "depositERC20: L1 deposits delta mismatch"
            );
            pendingL1ToL2Erc20 += amount;
        } else {
            require(
                _l1Bridge.deposits(localToken, remoteToken) == depositsBefore,
                "depositERC20: mintable token mutated L1 deposits"
            );
            require(
                ERC20(localToken).totalSupply() == supplyBefore - amount, "depositERC20: RemoteL1Token burn mismatch"
            );
            pendingL1ToL2Native += amount;
        }

        _l1ToL2Queue.push(
            PendingMessage({
                assetKind: isL1Native ? AssetKind.L1NativeErc20 : AssetKind.L2NativeErc20,
                nonce: nonce,
                from: from,
                to: to,
                amount: amount,
                minGasLimit: DEFAULT_MIN_GAS_LIMIT,
                message: abi.encodeCall(
                    IStandardBridge.finalizeBridgeERC20, (remoteToken, localToken, from, to, amount, EXTRA_DATA)
                )
            })
        );
    }

    function withdrawETH(uint8 _fromIdx, uint8 _toIdx, uint64 _amountSeed, uint8 _methodSeed) external {
        address from = _actors[_fromIdx & 1];
        address to = _actors[_toIdx & 1];
        uint256 available = ghostL2EthBalance[from];
        if (available == 0) return;

        uint256 amount = _boundAmount(_amountSeed, available);
        uint8 method = _methodSeed % 5;
        if (method == 0 || method == 1 || method == 3) {
            to = from;
        }
        uint32 minGasLimit = method == 0 ? RECEIVE_DEFAULT_GAS_LIMIT : DEFAULT_MIN_GAS_LIMIT;
        bytes memory extraData = method == 0 ? bytes("") : EXTRA_DATA;

        uint256 nonce = _l2Messenger.messageNonce();
        uint256 passerBefore = Predeploys.L2_TO_L1_MESSAGE_PASSER.balance;

        _vm.prank(from, from);
        if (method == 0) {
            (bool ok,) = address(_l2Bridge).call{ value: amount }("");
            require(ok, "withdrawETH: receive reverted");
        } else if (method == 1) {
            _l2Bridge.withdraw{ value: amount }(Predeploys.LEGACY_ERC20_ETH, amount, minGasLimit, extraData);
        } else if (method == 2) {
            _l2Bridge.withdrawTo{ value: amount }(Predeploys.LEGACY_ERC20_ETH, to, amount, minGasLimit, extraData);
        } else if (method == 3) {
            _l2Bridge.bridgeETH{ value: amount }(minGasLimit, extraData);
        } else {
            _l2Bridge.bridgeETHTo{ value: amount }(to, minGasLimit, extraData);
        }

        require(
            Predeploys.L2_TO_L1_MESSAGE_PASSER.balance == passerBefore + amount,
            "withdrawETH: message passer balance delta mismatch"
        );
        require(address(_l2Bridge).balance == 0, "withdrawETH: L2 bridge retained ETH");

        ghostL2EthBalance[from] -= amount;
        totalEthWithdrawn += amount;
        pendingL2ToL1Eth += amount;
        _l2ToL1Queue.push(
            PendingMessage({
                assetKind: AssetKind.Eth,
                nonce: nonce,
                from: from,
                to: to,
                amount: amount,
                minGasLimit: minGasLimit,
                message: abi.encodeCall(IStandardBridge.finalizeBridgeETH, (from, to, amount, extraData))
            })
        );
    }

    function withdrawERC20(
        uint8 _fromIdx,
        uint8 _toIdx,
        uint64 _amountSeed,
        uint8 _tokenKind,
        uint8 _methodSeed
    )
        external
    {
        address from = _actors[_fromIdx & 1];
        address to = _actors[_toIdx & 1];
        bool isL1Native = (_tokenKind & 1) == 0;
        address localToken = isL1Native ? address(_l2Token) : address(_nativeL2Token);
        address remoteToken = isL1Native ? address(_l1Token) : address(_remoteL1Token);

        uint256 balance = ERC20(localToken).balanceOf(from);
        if (balance == 0) return;

        uint256 amount = _boundAmount(_amountSeed, balance);
        // `L2StandardBridge.withdraw`/`withdrawTo` only support OptimismMintableERC20 (they query `l1Token()`).
        uint8 method = isL1Native ? (_methodSeed % 4) : (2 + (_methodSeed & 1));
        if (method == 0 || method == 2) {
            to = from;
        }

        uint256 nonce = _l2Messenger.messageNonce();
        uint256 depositsBefore = _l2Bridge.deposits(localToken, remoteToken);
        uint256 supplyBefore = ERC20(localToken).totalSupply();

        if (!isL1Native) {
            _vm.prank(from, from);
            _nativeL2Token.approve(address(_l2Bridge), amount);
        }

        _vm.prank(from, from);
        if (method == 0) {
            _l2Bridge.withdraw(localToken, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else if (method == 1) {
            _l2Bridge.withdrawTo(localToken, to, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else if (method == 2) {
            _l2Bridge.bridgeERC20(localToken, remoteToken, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        } else {
            _l2Bridge.bridgeERC20To(localToken, remoteToken, to, amount, DEFAULT_MIN_GAS_LIMIT, EXTRA_DATA);
        }

        if (isL1Native) {
            require(
                _l2Bridge.deposits(localToken, remoteToken) == depositsBefore,
                "withdrawERC20: mintable token mutated L2 deposits"
            );
            require(ERC20(localToken).totalSupply() == supplyBefore - amount, "withdrawERC20: L2Token burn mismatch");
            pendingL2ToL1Erc20 += amount;
        } else {
            require(
                _l2Bridge.deposits(localToken, remoteToken) == depositsBefore + amount,
                "withdrawERC20: L2 deposits delta mismatch"
            );
            pendingL2ToL1Native += amount;
        }

        _l2ToL1Queue.push(
            PendingMessage({
                assetKind: isL1Native ? AssetKind.L1NativeErc20 : AssetKind.L2NativeErc20,
                nonce: nonce,
                from: from,
                to: to,
                amount: amount,
                minGasLimit: DEFAULT_MIN_GAS_LIMIT,
                message: abi.encodeCall(
                    IStandardBridge.finalizeBridgeERC20, (remoteToken, localToken, from, to, amount, EXTRA_DATA)
                )
            })
        );
    }

    function relayL1ToL2(uint16 _queueIdx) external {
        if (_l1ToL2Queue.length == 0) return;

        uint256 idx = _queueIdx % _l1ToL2Queue.length;
        PendingMessage memory pending = _l1ToL2Queue[idx];
        _removePending(_l1ToL2Queue, idx);

        uint256 value = pending.assetKind == AssetKind.Eth ? pending.amount : 0;
        if (value > 0) {
            _vm.deal(_aliasedL1Messenger, _aliasedL1Messenger.balance + value);
        }

        bytes32 msgHash = Hashing.hashCrossDomainMessageV1({
            _nonce: pending.nonce,
            _sender: address(_l1Bridge),
            _target: address(_l2Bridge),
            _value: value,
            _gasLimit: pending.minGasLimit,
            _data: pending.message
        });

        // L2StandardBridge is never paused even when L1 SystemConfig is paused.
        require(!_l2Bridge.paused(), "relayL1ToL2: L2 bridge unexpectedly paused");

        _vm.prank(_aliasedL1Messenger, _aliasedL1Messenger);
        _l2Messenger.relayMessage{ value: value }(
            pending.nonce, address(_l1Bridge), address(_l2Bridge), value, pending.minGasLimit, pending.message
        );

        require(_l2Messenger.successfulMessages(msgHash), "relayL1ToL2: relay did not succeed");
        require(!_l2Messenger.failedMessages(msgHash), "relayL1ToL2: relay unexpectedly marked failed");

        if (pending.assetKind == AssetKind.Eth) {
            pendingL1ToL2Eth -= pending.amount;
            totalEthDepositedFinalized += pending.amount;
            ghostL2EthBalance[pending.to] += pending.amount;
        } else if (pending.assetKind == AssetKind.L1NativeErc20) {
            pendingL1ToL2Erc20 -= pending.amount;
        } else {
            pendingL1ToL2Native -= pending.amount;
        }
    }

    function relayL2ToL1(uint16 _queueIdx) external {
        if (_l2ToL1Queue.length == 0) return;

        uint256 idx = _queueIdx % _l2ToL1Queue.length;
        PendingMessage memory pending = _l2ToL1Queue[idx];

        uint256 value = pending.assetKind == AssetKind.Eth ? pending.amount : 0;
        bytes32 msgHash = Hashing.hashCrossDomainMessageV1({
            _nonce: pending.nonce,
            _sender: address(_l2Bridge),
            _target: address(_l1Bridge),
            _value: value,
            _gasLimit: pending.minGasLimit,
            _data: pending.message
        });

        if (expectedPaused()) {
            _assertPausedL1Rejection(pending, value, msgHash);
            return;
        }

        _removePending(_l2ToL1Queue, idx);
        uint256 portalBefore = address(_portal).balance;

        _setPortalL2Sender(Predeploys.L2_CROSS_DOMAIN_MESSENGER);
        _vm.prank(address(_portal), address(_portal));
        _l1Messenger.relayMessage{ value: value }(
            pending.nonce, address(_l2Bridge), address(_l1Bridge), value, pending.minGasLimit, pending.message
        );
        _setPortalL2Sender(Constants.DEFAULT_L2_SENDER);

        require(_l1Messenger.successfulMessages(msgHash), "relayL2ToL1: relay did not succeed");
        require(!_l1Messenger.failedMessages(msgHash), "relayL2ToL1: relay unexpectedly marked failed");
        require(address(_portal).balance == portalBefore - value, "relayL2ToL1: portal balance delta mismatch");

        if (pending.assetKind == AssetKind.Eth) {
            pendingL2ToL1Eth -= pending.amount;
            totalEthWithdrawnFinalized += pending.amount;
        } else if (pending.assetKind == AssetKind.L1NativeErc20) {
            pendingL2ToL1Erc20 -= pending.amount;
        } else {
            pendingL2ToL1Native -= pending.amount;
        }
    }

    function togglePause(uint8 _op, uint32 _warpSeed) external {
        uint8 op = _op % 3;
        if (op == 0) {
            _vm.prank(_config.guardian());
            if (_trackedPauseTimestamp == 0) {
                _config.pause();
                _trackedPauseTimestamp = block.timestamp;
            } else {
                _config.unpause();
                _trackedPauseTimestamp = 0;
            }
        } else if (op == 1) {
            uint256 step = 12 + (uint256(_warpSeed) % 1 days);
            _vm.roll(block.number + 1);
            _vm.warp(block.timestamp + step);
        } else {
            // Warp past pause expiry to exercise automatic pause expiration.
            _vm.roll(block.number + 1);
            _vm.warp(block.timestamp + _pauseExpiry + 1);
        }

        require(_l1Bridge.paused() == expectedPaused(), "togglePause: L1 bridge pause state disagrees with model");
        require(_l1Messenger.paused() == expectedPaused(), "togglePause: L1 messenger pause state disagrees with model");
        require(!_l2Bridge.paused(), "togglePause: L2 bridge unexpectedly paused");
    }

    function probeAuthAndGuards(uint8 _caseSeed, uint8 _actorIdx, uint64 _amountSeed) external {
        address attacker = _actors[_actorIdx & 1];
        uint256 amount = (uint256(_amountSeed) % 1 ether) + 1;
        uint8 caseId = _caseSeed % 8;

        if (caseId == 0) {
            // Non-messenger cannot finalize ETH on L1StandardBridge.
            _vm.prank(attacker, attacker);
            (bool ok, bytes memory err) = address(_l1Bridge)
                .call(abi.encodeCall(IStandardBridge.finalizeBridgeETH, (attacker, attacker, 0, hex"")));
            require(!ok && keccak256(err) == ERR_ONLY_OTHER_BRIDGE, "auth: L1 finalizeBridgeETH allowed non-messenger");
        } else if (caseId == 1) {
            // Non-messenger cannot finalize ERC20 on L1StandardBridge.
            _vm.prank(attacker, attacker);
            (bool ok, bytes memory err) = address(_l1Bridge)
                .call(
                    abi.encodeCall(
                        IL1StandardBridge.finalizeERC20Withdrawal,
                        (address(_l1Token), address(_l2Token), attacker, attacker, amount, hex"")
                    )
                );
            require(
                !ok && keccak256(err) == ERR_ONLY_OTHER_BRIDGE, "auth: L1 finalizeERC20Withdrawal allowed non-messenger"
            );
        } else if (caseId == 2) {
            // Non-messenger cannot finalize ERC20 on L2StandardBridge.
            _vm.prank(attacker, attacker);
            (bool ok, bytes memory err) = address(_l2Bridge)
                .call(
                    abi.encodeCall(
                        IStandardBridge.finalizeBridgeERC20,
                        (address(_l2Token), address(_l1Token), attacker, attacker, amount, hex"")
                    )
                );
            require(
                !ok && keccak256(err) == ERR_ONLY_OTHER_BRIDGE, "auth: L2 finalizeBridgeERC20 allowed non-messenger"
            );
        } else if (caseId == 3) {
            // Messenger itself cannot finalize when `xDomainMessageSender()` is not `otherBridge`.
            _vm.prank(address(_l1Messenger), address(_l1Messenger));
            (bool ok, bytes memory err) = address(_l1Bridge)
                .call(
                    abi.encodeCall(
                        IStandardBridge.finalizeBridgeERC20,
                        (address(_l1Token), address(_l2Token), attacker, attacker, amount, hex"")
                    )
                );
            require(
                !ok && keccak256(err) == ERR_XDM_SENDER_NOT_SET,
                "auth: L1 finalizeBridgeERC20 allowed unset xDomainMessageSender"
            );
        } else if (caseId == 4) {
            // Real L1CrossDomainMessenger relay with spoofed `_sender != address(l2Bridge)` must fail cleanly.
            if (expectedPaused()) return;
            uint256 depositsBefore = _l1Bridge.deposits(address(_l1Token), address(_l2Token));
            uint256 nonce = Encoding.encodeVersionedNonce(++_spoofNonce, 1);
            bytes memory payload = abi.encodeCall(
                IStandardBridge.finalizeBridgeERC20,
                (address(_l1Token), address(_l2Token), attacker, attacker, amount, hex"")
            );
            bytes32 msgHash = Hashing.hashCrossDomainMessageV1({
                _nonce: nonce,
                _sender: attacker,
                _target: address(_l1Bridge),
                _value: 0,
                _gasLimit: DEFAULT_MIN_GAS_LIMIT,
                _data: payload
            });

            _setPortalL2Sender(Predeploys.L2_CROSS_DOMAIN_MESSENGER);
            _vm.prank(address(_portal), address(_portal));
            _l1Messenger.relayMessage(nonce, attacker, address(_l1Bridge), 0, DEFAULT_MIN_GAS_LIMIT, payload);
            _setPortalL2Sender(Constants.DEFAULT_L2_SENDER);

            require(!_l1Messenger.successfulMessages(msgHash), "auth: spoofed L1 relay succeeded");
            require(_l1Messenger.failedMessages(msgHash), "auth: spoofed L1 relay not marked failed");
            require(
                _l1Bridge.deposits(address(_l1Token), address(_l2Token)) == depositsBefore,
                "auth: spoofed L1 relay mutated deposits"
            );
        } else if (caseId == 5) {
            // Real L2CrossDomainMessenger relay with spoofed `_sender != address(l1Bridge)` must fail cleanly.
            uint256 supplyBefore = _l2Token.totalSupply();
            uint256 nonce = Encoding.encodeVersionedNonce(++_spoofNonce, 1);
            bytes memory payload = abi.encodeCall(
                IStandardBridge.finalizeBridgeERC20,
                (address(_l2Token), address(_l1Token), attacker, attacker, amount, hex"")
            );
            bytes32 msgHash = Hashing.hashCrossDomainMessageV1({
                _nonce: nonce,
                _sender: attacker,
                _target: address(_l2Bridge),
                _value: 0,
                _gasLimit: DEFAULT_MIN_GAS_LIMIT,
                _data: payload
            });

            _vm.prank(_aliasedL1Messenger, _aliasedL1Messenger);
            _l2Messenger.relayMessage(nonce, attacker, address(_l2Bridge), 0, DEFAULT_MIN_GAS_LIMIT, payload);

            require(!_l2Messenger.successfulMessages(msgHash), "auth: spoofed L2 relay succeeded");
            require(_l2Messenger.failedMessages(msgHash), "auth: spoofed L2 relay not marked failed");
            require(_l2Token.totalSupply() == supplyBefore, "auth: spoofed L2 relay minted tokens");
        } else if (caseId == 6) {
            // `onlyEOA` functions must reject contract callers (`msg.sender != tx.origin`).
            _vm.prank(address(this), attacker);
            (bool ok1, bytes memory err1) =
                address(_l1Bridge).call(abi.encodeCall(IL1StandardBridge.depositETH, (DEFAULT_MIN_GAS_LIMIT, hex"")));
            require(!ok1 && keccak256(err1) == ERR_ONLY_EOA, "guard: L1 depositETH allowed contract caller");

            _vm.prank(address(this), attacker);
            (bool ok2, bytes memory err2) = address(_l2Bridge)
                .call(
                    abi.encodeCall(
                        IL2StandardBridge.withdraw, (Predeploys.LEGACY_ERC20_ETH, 0, DEFAULT_MIN_GAS_LIMIT, hex"")
                    )
                );
            require(!ok2 && keccak256(err2) == ERR_ONLY_EOA, "guard: L2 withdraw allowed contract caller");
        } else {
            // Wrong remote token for OptimismMintableERC20 must revert.
            _vm.prank(attacker, attacker);
            (bool ok, bytes memory err) = address(_l2Bridge)
                .call(
                    abi.encodeCall(
                        IStandardBridge.bridgeERC20,
                        (address(_l2Token), address(_badL1Token), 0, DEFAULT_MIN_GAS_LIMIT, hex"")
                    )
                );
            require(!ok && keccak256(err) == ERR_WRONG_TOKEN_PAIR, "guard: wrong token pair did not revert");
        }
    }

    function expectedPaused() public view returns (bool) {
        return _trackedPauseTimestamp != 0 && block.timestamp < _trackedPauseTimestamp + _pauseExpiry;
    }

    function _assertPausedL1Rejection(PendingMessage memory _pending, uint256 _value, bytes32 _msgHash) private {
        uint256 l1DepositsBefore = _l1Bridge.deposits(address(_l1Token), address(_l2Token));
        uint256 remoteSupplyBefore = _remoteL1Token.totalSupply();
        uint256 portalBefore = address(_portal).balance;

        // 1. Relaying through L1CrossDomainMessenger must revert while paused without recording message state.
        _setPortalL2Sender(Predeploys.L2_CROSS_DOMAIN_MESSENGER);
        _vm.prank(address(_portal), address(_portal));
        (bool relayOk, bytes memory relayErr) = address(_l1Messenger).call{ value: _value }(
            abi.encodeCall(
                ICrossDomainMessenger.relayMessage,
                (_pending.nonce, address(_l2Bridge), address(_l1Bridge), _value, _pending.minGasLimit, _pending.message)
            )
        );
        _setPortalL2Sender(Constants.DEFAULT_L2_SENDER);

        require(!relayOk && keccak256(relayErr) == ERR_XDM_PAUSED, "pause: L1 messenger relay succeeded while paused");
        require(!_l1Messenger.successfulMessages(_msgHash), "pause: paused relay marked successful");
        require(!_l1Messenger.failedMessages(_msgHash), "pause: paused relay marked failed");

        // 2. Direct call from authenticated messenger to L1StandardBridge must also revert with `StandardBridge:
        // paused`.
        _vm.mockCall(
            address(_l1Messenger),
            abi.encodeCall(ICrossDomainMessenger.xDomainMessageSender, ()),
            abi.encode(address(_l2Bridge))
        );
        uint256 messengerBefore = address(_l1Messenger).balance;
        if (_value > 0) {
            _vm.deal(address(_l1Messenger), messengerBefore + _value);
        }
        _vm.prank(address(_l1Messenger), address(_l1Messenger));
        (bool bridgeOk, bytes memory bridgeErr) = address(_l1Bridge).call{ value: _value }(_pending.message);
        if (_value > 0) {
            _vm.deal(address(_l1Messenger), messengerBefore);
        }
        _vm.clearMockedCalls();

        require(!bridgeOk && keccak256(bridgeErr) == ERR_BRIDGE_PAUSED, "pause: L1 bridge finalized while paused");
        require(
            _l1Bridge.deposits(address(_l1Token), address(_l2Token)) == l1DepositsBefore,
            "pause: L1 deposits mutated while paused"
        );
        require(_remoteL1Token.totalSupply() == remoteSupplyBefore, "pause: RemoteL1Token minted while paused");
        require(address(_portal).balance == portalBefore, "pause: portal balance mutated while paused");
    }

    function _ensurePortalGasCapacity() private {
        (, uint64 prevBoughtGas, uint64 prevBlockNum) = _portal.params();
        if (prevBlockNum == block.number && uint256(prevBoughtGas) + 1_000_000 > _maxResourceLimit) {
            _vm.roll(block.number + 1);
            _vm.warp(block.timestamp + 12);
        }
    }

    function _setPortalL2Sender(address _sender) private {
        _vm.store(address(_portal), _portalL2SenderSlot, bytes32(uint256(uint160(_sender))));
    }

    function _boundAmount(uint64 _seed, uint256 _available) private pure returns (uint256) {
        uint256 cap = _available < MAX_BRIDGE_AMOUNT ? _available : MAX_BRIDGE_AMOUNT;
        return (uint256(_seed) % cap) + 1;
    }

    function _removePending(PendingMessage[] storage _queue, uint256 _idx) private {
        uint256 lastIdx = _queue.length - 1;
        if (_idx != lastIdx) {
            _queue[_idx] = _queue[lastIdx];
        }
        _queue.pop();
    }
}

/// @title StandardBridge_Invariant_Test
/// @notice Stateful invariant suite for `L1StandardBridge` and `L2StandardBridge` ETH/ERC20 accounting,
///         escrow-to-supply conservation, pause enforcement, and cross-domain authentication.
contract StandardBridge_Invariant_Test is CommonTest {
    uint256 private constant INITIAL_ERC20_BALANCE = 1_000 ether;

    StandardBridge_Harness private _handler;
    uint256 private _initialPortalBalance;
    uint256 private _initialPasserBalance;
    uint256 private _initialTotalEth;
    uint256 private _initialL1TokenSupply;
    uint256 private _initialNativeL2TokenSupply;

    function setUp() public override {
        super.setUp();

        deal(address(L1Token), alice, INITIAL_ERC20_BALANCE, true);
        deal(address(L1Token), bob, INITIAL_ERC20_BALANCE, true);
        deal(address(NativeL2Token), alice, INITIAL_ERC20_BALANCE, true);
        deal(address(NativeL2Token), bob, INITIAL_ERC20_BALANCE, true);

        _initialPortalBalance = address(optimismPortal2).balance;
        _initialPasserBalance = Predeploys.L2_TO_L1_MESSAGE_PASSER.balance;
        _initialTotalEth = alice.balance + bob.balance + _initialPortalBalance + _initialPasserBalance;
        _initialL1TokenSupply = L1Token.totalSupply();
        _initialNativeL2TokenSupply = NativeL2Token.totalSupply();

        _handler = new StandardBridge_Harness(
            StandardBridge_Harness.InitConfig({
                cheatcodes: vm,
                l1Bridge: l1StandardBridge,
                l2Bridge: l2StandardBridge,
                l1Messenger: l1CrossDomainMessenger,
                l2Messenger: l2CrossDomainMessenger,
                portal: optimismPortal2,
                config: systemConfig,
                l1Token: L1Token,
                l2Token: L2Token,
                nativeL2Token: NativeL2Token,
                remoteL1Token: RemoteL1Token,
                badL1Token: BadL1Token,
                actor0: alice,
                actor1: bob
            })
        );

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = _handler.depositETH.selector;
        selectors[1] = _handler.depositERC20.selector;
        selectors[2] = _handler.withdrawETH.selector;
        selectors[3] = _handler.withdrawERC20.selector;
        selectors[4] = _handler.relayL1ToL2.selector;
        selectors[5] = _handler.relayL2ToL1.selector;
        selectors[6] = _handler.togglePause.selector;
        selectors[7] = _handler.probeAuthAndGuards.selector;

        targetContract(address(_handler));
        targetSelector(FuzzSelector({ addr: address(_handler), selectors: selectors }));
    }

    /// forge-config: default.invariant.fail-on-revert = true
    /// @custom:invariant ETH and ERC20 deposit/withdrawal accounting holds across `L1StandardBridge` and
    ///                   `L2StandardBridge`: `deposits[l1Token][l2Token]` equals escrowed token balances and
    ///                   conserves against L2/L1 minted supply plus in-flight messages; bridge contracts retain
    ///                   zero ETH; pause state matches `SystemConfig`; and unauthenticated calls never mutate state.
    function invariant_standardBridgeAccounting() external view {
        // 1. ETH accounting and custody invariants.
        assertEq(address(l1StandardBridge).balance, 0, "L1StandardBridge must not retain ETH");
        assertEq(address(l2StandardBridge).balance, 0, "L2StandardBridge must not retain ETH");
        assertEq(
            address(optimismPortal2).balance,
            _initialPortalBalance + _handler.totalEthDeposited() - _handler.totalEthWithdrawnFinalized(),
            "OptimismPortal2 ETH balance disagrees with net bridged ETH"
        );
        assertEq(
            Predeploys.L2_TO_L1_MESSAGE_PASSER.balance,
            _initialPasserBalance + _handler.totalEthWithdrawn(),
            "L2ToL1MessagePasser ETH balance disagrees with withdrawn ETH"
        );
        assertEq(
            _handler.totalEthDeposited(),
            _handler.totalEthDepositedFinalized() + _handler.pendingL1ToL2Eth(),
            "L1->L2 ETH deposit flow does not reconcile"
        );
        assertEq(
            _handler.totalEthWithdrawn(),
            _handler.totalEthWithdrawnFinalized() + _handler.pendingL2ToL1Eth(),
            "L2->L1 ETH withdrawal flow does not reconcile"
        );
        assertLe(
            _handler.totalEthWithdrawn(),
            _handler.totalEthDepositedFinalized(),
            "L2 withdrawn ETH exceeds finalized L1 deposits"
        );
        assertEq(
            alice.balance + bob.balance + address(optimismPortal2).balance + Predeploys.L2_TO_L1_MESSAGE_PASSER.balance,
            _initialTotalEth + _handler.totalEthDepositedFinalized(),
            "Total ETH conservation violated"
        );

        // 2. L1-native ERC20 conservation: `L1StandardBridge.deposits[L1Token][L2Token]` vs escrow and L2 supply.
        uint256 l1Deposits = l1StandardBridge.deposits(address(L1Token), address(L2Token));
        assertEq(
            l1Deposits,
            L1Token.balanceOf(address(l1StandardBridge)),
            "L1StandardBridge deposits mapping disagrees with escrowed L1Token balance"
        );
        assertEq(
            l1Deposits,
            L2Token.totalSupply() + _handler.pendingL1ToL2Erc20() + _handler.pendingL2ToL1Erc20(),
            "L1StandardBridge deposits disagrees with L2Token supply plus in-flight messages"
        );
        assertLe(L2Token.totalSupply(), l1Deposits, "L2Token minted supply exceeds L1 escrowed deposits");
        assertEq(
            l2StandardBridge.deposits(address(L2Token), address(L1Token)),
            0,
            "L2StandardBridge must not record deposits for mintable L2Token"
        );
        assertEq(
            L1Token.balanceOf(alice) + L1Token.balanceOf(bob) + L1Token.balanceOf(address(l1StandardBridge)),
            _initialL1TokenSupply,
            "L1Token total conservation violated"
        );
        assertEq(L2Token.balanceOf(alice) + L2Token.balanceOf(bob), L2Token.totalSupply(), "L2Token supply mismatch");

        // 3. L2-native ERC20 conservation: `L2StandardBridge.deposits[NativeL2Token][RemoteL1Token]` vs escrow and L1
        // supply.
        uint256 l2Deposits = l2StandardBridge.deposits(address(NativeL2Token), address(RemoteL1Token));
        assertEq(
            l2Deposits,
            NativeL2Token.balanceOf(address(l2StandardBridge)),
            "L2StandardBridge deposits mapping disagrees with escrowed NativeL2Token balance"
        );
        assertEq(
            l2Deposits,
            RemoteL1Token.totalSupply() + _handler.pendingL2ToL1Native() + _handler.pendingL1ToL2Native(),
            "L2StandardBridge deposits disagrees with RemoteL1Token supply plus in-flight messages"
        );
        assertLe(RemoteL1Token.totalSupply(), l2Deposits, "RemoteL1Token minted supply exceeds L2 escrowed deposits");
        assertEq(
            l1StandardBridge.deposits(address(RemoteL1Token), address(NativeL2Token)),
            0,
            "L1StandardBridge must not record deposits for mintable RemoteL1Token"
        );
        assertEq(
            NativeL2Token.balanceOf(alice) + NativeL2Token.balanceOf(bob)
                + NativeL2Token.balanceOf(address(l2StandardBridge)),
            _initialNativeL2TokenSupply,
            "NativeL2Token total conservation violated"
        );
        assertEq(
            RemoteL1Token.balanceOf(alice) + RemoteL1Token.balanceOf(bob),
            RemoteL1Token.totalSupply(),
            "RemoteL1Token supply mismatch"
        );

        // 4. Pause & messenger authentication invariants.
        assertEq(l1StandardBridge.paused(), _handler.expectedPaused(), "L1StandardBridge pause state disagrees");
        assertEq(
            l1CrossDomainMessenger.paused(), _handler.expectedPaused(), "L1CrossDomainMessenger pause state disagrees"
        );
        assertFalse(l2StandardBridge.paused(), "L2StandardBridge must never be paused");
        assertEq(address(l1StandardBridge.messenger()), address(l1CrossDomainMessenger), "L1 bridge messenger drifted");
        assertEq(address(l2StandardBridge.messenger()), address(l2CrossDomainMessenger), "L2 bridge messenger drifted");
        assertEq(address(l1StandardBridge.otherBridge()), address(l2StandardBridge), "L1 otherBridge drifted");
        assertEq(address(l2StandardBridge.otherBridge()), address(l1StandardBridge), "L2 otherBridge drifted");
        assertEq(optimismPortal2.l2Sender(), Constants.DEFAULT_L2_SENDER, "OptimismPortal2 l2Sender leaked");
    }
}
