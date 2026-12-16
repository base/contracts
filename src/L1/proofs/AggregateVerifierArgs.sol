// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Clone } from "lib/solady/src/utils/Clone.sol";
import { Hash } from "src/libraries/bridge/Types.sol";
import { Claim } from "src/libraries/bridge/LibUDT.sol";

/// @title AggregateVerifierArgs
/// @notice Abstract base providing CWIA (Clone With Immutable Args) getters and calldata-size
///         validation for `AggregateVerifier`.
abstract contract AggregateVerifierArgs is Clone {
    ////////////////////////////////////////////////////////////////
    //                         Immutables                         //
    ////////////////////////////////////////////////////////////////

    /// @notice The number of intermediate output roots encoded in CWIA `extraData`.
    uint256 internal immutable INTERMEDIATE_OUTPUT_ROOTS_COUNT;

    /// @notice The fixed portion of `initializeWithInitData` calldata size, excluding the dynamic
    ///         proof offset, length, and padded payload.
    uint256 internal immutable INITIALIZE_CALLDATA_SIZE;

    constructor(uint256 intermediateRootsCount) {
        INTERMEDIATE_OUTPUT_ROOTS_COUNT = intermediateRootsCount;
        INITIALIZE_CALLDATA_SIZE = 0x8E + 0x20 * intermediateRootsCount;
    }

    /// @notice The number of intermediate output roots.
    /// @dev At least one as the proposal's root claim is considered an intermediate root.
    ///      The constructor requires both interval pairs to yield the same count, so this is constant
    ///      across the speedup activation and the CWIA `extraData` layout never changes.
    function intermediateOutputRootsCount() public view returns (uint256) {
        return INTERMEDIATE_OUTPUT_ROOTS_COUNT;
    }

    /// @notice The intermediate output roots of the game.
    function intermediateOutputRoots() public view returns (bytes memory) {
        return _getArgBytes(0x88, 0x20 * INTERMEDIATE_OUTPUT_ROOTS_COUNT);
    }

    /// @notice The intermediate output root at the given index.
    /// @param index The index of the intermediate output root.
    function intermediateOutputRoot(uint256 index) public view returns (bytes32) {
        if (index >= INTERMEDIATE_OUTPUT_ROOTS_COUNT) _revertInvalidIntermediateRootIndex();
        return _getArgBytes32(0x88 + 0x20 * index);
    }

    /// @notice Getter for the extra data.
    function extraData() public view returns (bytes memory) {
        // The extra data starts at the second word within the cwia calldata and
        // is 52 + 32 x intermediateRootsCount() bytes long.
        // 32 bytes are for the l2BlockNumber
        // 20 bytes are for the parent address
        // 32 bytes are for each intermediate root
        return _getArgBytes(0x54, 0x34 + 0x20 * INTERMEDIATE_OUTPUT_ROOTS_COUNT);
    }

    /// @notice Getter for the creator of the dispute game.
    function gameCreator() public pure returns (address) {
        return _getArgAddress(0x00);
    }

    /// @notice Getter for the root claim.
    function rootClaim() public pure returns (Claim) {
        return Claim.wrap(_getArgBytes32(0x14));
    }

    /// @notice Getter for the parent hash of the L1 block when the dispute game was created.
    /// @dev Proofs submitted through `verifyProposalProof`, `challenge`, and `nullify` journal this factory-captured
    /// hash. Initialization instead journals the independently verified L1 origin hash supplied to
    /// `initializeWithInitData`.
    function l1Head() public pure returns (Hash) {
        return Hash.wrap(_getArgBytes32(0x34));
    }

    /// @notice The L2 sequence number for which this game is proposing an output root (in this case - the block
    /// number).
    function l2SequenceNumber() public pure returns (uint256) {
        return _getArgUint256(0x54);
    }

    /// @notice The parent UUID of the game.
    function parentAddress() public pure returns (address) {
        return _getArgAddress(0x74);
    }

    /// @notice Reverts with `InvalidIntermediateRootIndex()`.
    function _revertInvalidIntermediateRootIndex() internal pure virtual;

    /// @notice Reverts with `BadExtraData()` if the CWIA-appended calldata size for
    ///         `initializeWithInitData` does not match the exact expected length.
    /// @dev Prevents adding extra or omitting bytes from `extraData` that would result in a different
    ///      game UUID in the factory without affecting the game's decoded arguments.
    function _assertInitializeCalldataSize(uint256 proofByteLength) internal view {
        // Expected length: 0x8E + 0x20 * intermediateOutputRootsCount()
        // - 0x04 selector
        // - 0x14 creator address (CWIA data offset: 0x00)
        // - 0x20 root claim (CWIA data offset: 0x14)
        // - 0x20 l1 head (CWIA data offset: 0x34)
        // - 0x20 extraData (l2BlockNumber) (CWIA data offset: 0x54)
        // - 0x14 extraData (parent game address) (CWIA data offset: 0x74)
        // - 0x20 x intermediateOutputRootsCount() extraData (intermediate roots) (CWIA data offset: 0x88)
        // - 0x02 CWIA bytes
        // - 0x20 proof length location
        // - 0x20 proof length
        // - ((proof.length + 32 - 1) / 32) * 32 (round up to the nearest 32 bytes)
        uint256 proofLength = (proofByteLength + 32 - 1) / 32 * 32;
        uint256 expectedCallDataSize = INITIALIZE_CALLDATA_SIZE + 0x40 + proofLength;
        assembly {
            if iszero(eq(calldatasize(), expectedCallDataSize)) {
                // Store the selector for `BadExtraData()` & revert.
                mstore(0x00, 0x9824bdab)
                revert(0x1C, 0x04)
            }
        }
    }
}
