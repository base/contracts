// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { IDisputeGameFactory } from "interfaces/L1/proofs/IDisputeGameFactory.sol";
import { INitroValidator } from "interfaces/L1/proofs/tee/INitroValidator.sol";
import { IProxyAdminOwnedBase } from "interfaces/L1/IProxyAdminOwnedBase.sol";
import { GameType } from "src/libraries/bridge/Types.sol";

interface ITEEProverRegistry is IProxyAdminOwnedBase {
    event SignerRegistered(address indexed signer);
    event SignerDeregistered(address indexed signer);
    event ProposerSet(address indexed proposer, bool isValid);
    event GameTypeUpdated(GameType gameType);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ManagementTransferred(address indexed previousManager, address indexed newManager);
    event Initialized(uint8 version);

    error AttestationTooOld();
    error AttestationFromFuture();
    error InvalidPublicKey();
    error PCR0NotFound();
    error InvalidPCR0();
    error NitroValidatorNotSet();
    error DisputeGameFactoryNotSet();
    error ImageHashReadFailed();
    error InvalidGameType();

    function __constructor__(INitroValidator nitroValidator, IDisputeGameFactory factory) external;

    function MAX_AGE() external view returns (uint256);
    function NITRO_VALIDATOR() external view returns (INitroValidator);
    function DISPUTE_GAME_FACTORY() external view returns (IDisputeGameFactory);
    function gameType() external view returns (GameType);
    function isRegisteredSigner(address) external view returns (bool);
    function signerImageHash(address) external view returns (bytes32);
    function isValidProposer(address) external view returns (bool);
    function owner() external view returns (address);
    function manager() external view returns (address);

    function transferOwnership(address newOwner) external;
    function transferManagement(address newManager) external;
    function renounceOwnership() external;
    function renounceManagement() external;
    function setProposer(address proposer, bool isValid) external;
    function setGameType(GameType gameType_) external;
    function registerSigner(bytes calldata attestationTbs, bytes calldata signature, bytes calldata hints) external;
    function deregisterSigner(address signer) external;
    function isValidSigner(address signer) external view returns (bool);
    function getRegisteredSigners() external view returns (address[] memory);
    function getExpectedImageHash() external view returns (bytes32);
    function initialize(
        address initialOwner,
        address initialManager,
        address[] memory initialProposers,
        GameType gameType_
    )
        external;
    function version() external pure returns (string memory);
}
