// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Contracts
import { CrossDomainMessenger } from "src/universal/CrossDomainMessenger.sol";

// Libraries
import { Math } from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { Predeploys } from "src/libraries/Predeploys.sol";

// Interfaces
import { ISemver } from "interfaces/universal/ISemver.sol";
import { IL2ToL1MessagePasser } from "interfaces/L2/IL2ToL1MessagePasser.sol";

/// @custom:proxied true
/// @custom:predeploy 0x4200000000000000000000000000000000000007
/// @title L2CrossDomainMessenger
/// @notice The L2CrossDomainMessenger is a high-level interface for message passing between L1 and
///         L2 on the L2 side. Users are generally encouraged to use this contract instead of lower
///         level message passing contracts.
contract L2CrossDomainMessenger is CrossDomainMessenger, ISemver {
    /// @custom:semver 2.2.1
    string public constant version = "2.2.1";

    /// @notice Upper bound on the EIP-7623 floor term in `baseGas` for L2 -> L1 messages. Preserves
    ///         the post-call gas buffer for ~38-77 KB messages while keeping ~350 KB+ withdrawals
    ///         finalizable under EIP-7825's 16,777,216-gas L1 transaction cap.
    uint64 private constant MAX_FLOOR_CALLDATA_GAS = 2_200_000;

    /// @notice Constructs the L2CrossDomainMessenger contract.
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializer.
    /// @param _l1CrossDomainMessenger L1CrossDomainMessenger contract on the other network.
    function initialize(CrossDomainMessenger _l1CrossDomainMessenger) external initializer {
        __CrossDomainMessenger_init({ _otherMessenger: _l1CrossDomainMessenger });
    }

    /// @notice Getter for the remote messenger.
    ///         Public getter is legacy and will be removed in the future. Use `otherMessenger()` instead.
    /// @return L1CrossDomainMessenger contract.
    /// @custom:legacy
    function l1CrossDomainMessenger() public view returns (CrossDomainMessenger) {
        return otherMessenger;
    }

    /// @inheritdoc CrossDomainMessenger
    /// @dev Caps the EIP-7623 calldata floor (`FLOOR_CALLDATA_OVERHEAD`) at `MAX_FLOOR_CALLDATA_GAS`
    ///      because L2 -> L1 messages are relayed via an internal call from OptimismPortal2 rather
    ///      than a top-level L1 transaction. An uncapped floor inflates `gasLimit` enough that large
    ///      withdrawals (~350 KB) exceed EIP-7825's 16,777,216-gas L1 transaction cap, while keeping
    ///      a bounded floor prevents a post-call OOG trough on medium (~38-77 KB) messages.
    function baseGas(bytes memory _message, uint32 _minGasLimit) public pure override returns (uint64) {
        uint64 executionGas = uint64(
            RELAY_CONSTANT_OVERHEAD + RELAY_CALL_OVERHEAD + RELAY_RESERVED_GAS + RELAY_GAS_CHECK_BUFFER
                + ((_minGasLimit * MIN_GAS_DYNAMIC_OVERHEAD_NUMERATOR) / MIN_GAS_DYNAMIC_OVERHEAD_DENOMINATOR)
        );
        uint64 totalMessageSize = uint64(_message.length + ENCODING_OVERHEAD);
        uint64 floorGas = uint64(Math.min(uint256(totalMessageSize) * FLOOR_CALLDATA_OVERHEAD, MAX_FLOOR_CALLDATA_GAS));
        return TX_BASE_GAS + uint64(Math.max(executionGas + (totalMessageSize * MIN_GAS_CALLDATA_OVERHEAD), floorGas));
    }

    /// @inheritdoc CrossDomainMessenger
    function _sendMessage(address _to, uint64 _gasLimit, uint256 _value, bytes memory _data) internal override {
        IL2ToL1MessagePasser(payable(Predeploys.L2_TO_L1_MESSAGE_PASSER)).initiateWithdrawal{ value: _value }(
            _to, _gasLimit, _data
        );
    }

    /// @inheritdoc CrossDomainMessenger
    function _isOtherMessenger() internal view override returns (bool) {
        return AddressAliasHelper.undoL1ToL2Alias(msg.sender) == address(otherMessenger);
    }

    /// @inheritdoc CrossDomainMessenger
    function _isUnsafeTarget(address _target) internal view override returns (bool) {
        return _target == address(this) || _target == address(Predeploys.L2_TO_L1_MESSAGE_PASSER);
    }
}
