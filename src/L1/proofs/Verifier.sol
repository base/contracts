// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { IVerifier } from "interfaces/L1/proofs/IVerifier.sol";

abstract contract Verifier is IVerifier {
    /// @notice The anchor state registry.
    IAnchorStateRegistry public immutable ANCHOR_STATE_REGISTRY;

    /// @notice Whether this verifier has been nullified.
    /// @dev This is used to prevent further proof verification after a soundness issue is found.
    bool public nullified;

    /// @notice Emitted when the verifier is nullified.
    /// @param game The game that nullified this verifier.
    event VerifierNullified(IDisputeGame game);

    /// @notice Thrown when the verifier has been nullified.
    error Nullified();

    /// @notice Thrown when the caller trying to nullify is not a proper dispute game.
    error NotProperGame();

    /// @notice Thrown when a required address argument is the zero address.
    error ZeroAddress();

    /// @notice Modifier to prevent execution if the verifier has been nullified.
    modifier notNullified() {
        if (nullified) revert Nullified();
        _;
    }

    /// @notice Constructs the Verifier contract.
    /// @param anchorStateRegistry The anchor state registry for nullification checks.
    constructor(IAnchorStateRegistry anchorStateRegistry) {
        if (address(anchorStateRegistry) == address(0)) revert ZeroAddress();
        ANCHOR_STATE_REGISTRY = anchorStateRegistry;
    }

    /// @notice Nullifies the verifier to prevent further proof verification.
    /// @dev Should only occur if a soundness issue is found.
    /// @dev Should only be callable by a registered, respected, not blacklisted, not retired dispute game.
    function nullify() external override {
        if (
            !ANCHOR_STATE_REGISTRY.isGameRegistered(IDisputeGame(msg.sender))
                || !ANCHOR_STATE_REGISTRY.isGameRespected(IDisputeGame(msg.sender))
                || ANCHOR_STATE_REGISTRY.isGameBlacklisted(IDisputeGame(msg.sender))
                || ANCHOR_STATE_REGISTRY.isGameRetired(IDisputeGame(msg.sender))
        ) revert NotProperGame();
        nullified = true;

        emit VerifierNullified(IDisputeGame(msg.sender));
    }
}
