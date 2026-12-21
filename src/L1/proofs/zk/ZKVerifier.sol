// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { ISP1Verifier } from "interfaces/L1/proofs/zk/ISP1Verifier.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";
import { Verifier } from "../Verifier.sol";

/// @title ZKVerifier
/// @notice Verifies ZK proofs via a Succinct SP1 verifier gateway.
/// @dev Adapts the SP1 verifier interface to the IVerifier interface used by AggregateVerifier.
///      The AggregateVerifier passes (proofBytes, imageId=ZK_IMAGE_HASH, journal=keccak256(publicInputs)).
///      This contract re-encodes the journal as SP1 public values and forwards the proof to the
///      SP1 verifier gateway, using imageId as the program verification key.
contract ZKVerifier is Verifier, ISemver {
    /// @notice The SP1 verifier gateway contract.
    ISP1Verifier public immutable SP1_VERIFIER;

    /// @param sp1Verifier The deployed SP1 verifier gateway address.
    /// @param anchorStateRegistry The anchor state registry for nullification checks.
    constructor(ISP1Verifier sp1Verifier, IAnchorStateRegistry anchorStateRegistry) Verifier(anchorStateRegistry) {
        if (address(sp1Verifier) == address(0)) revert ZeroAddress();
        SP1_VERIFIER = sp1Verifier;
    }

    /// @notice Verifies a ZK proof via the SP1 verifier gateway.
    /// @param proofBytes The SP1 proof bytes (first 4 bytes must match the verifier hash).
    /// @param imageId The SP1 program verification key (ZK_IMAGE_HASH from AggregateVerifier).
    /// @param journal The keccak256 hash of the proof's public inputs.
    /// @return True if the proof is valid.
    function verify(
        bytes calldata proofBytes,
        bytes32 imageId,
        bytes32 journal
    )
        external
        view
        override
        notNullified
        returns (bool)
    {
        SP1_VERIFIER.verifyProof(imageId, abi.encodePacked(journal), proofBytes);
        return true;
    }

    /// @notice Semantic version.
    /// @custom:semver 0.1.1
    function version() public pure virtual returns (string memory) {
        return "0.1.1";
    }
}
