// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Test } from "lib/forge-std/src/Test.sol";

import { IAnchorStateRegistry } from "interfaces/L1/proofs/IAnchorStateRegistry.sol";
import { IDisputeGame } from "interfaces/L1/proofs/IDisputeGame.sol";
import { ISP1Verifier } from "interfaces/L1/proofs/zk/ISP1Verifier.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";
import { Verifier } from "src/L1/proofs/Verifier.sol";
import { ZKVerifier } from "src/L1/proofs/zk/ZKVerifier.sol";

abstract contract ZKVerifier_TestInit is Test {
    IAnchorStateRegistry internal registry;
    ISP1Verifier internal sp1Verifier;
    ZKVerifier internal verifier;

    event VerifierNullified(IDisputeGame game);

    function setUp() public {
        registry = IAnchorStateRegistry(makeAddr("anchor-state-registry"));
        sp1Verifier = ISP1Verifier(makeAddr("sp1-verifier"));
        verifier = new ZKVerifier(sp1Verifier, registry);
    }

    function _mockGame(IDisputeGame game, bool registered, bool respected, bool blacklisted, bool retired) internal {
        vm.mockCall(address(registry), abi.encodeCall(registry.isGameRegistered, (game)), abi.encode(registered));
        vm.mockCall(address(registry), abi.encodeCall(registry.isGameRespected, (game)), abi.encode(respected));
        vm.mockCall(address(registry), abi.encodeCall(registry.isGameBlacklisted, (game)), abi.encode(blacklisted));
        vm.mockCall(address(registry), abi.encodeCall(registry.isGameRetired, (game)), abi.encode(retired));
    }
}

contract ZKVerifier_Constructor_Test is ZKVerifier_TestInit {
    function test_constructor_setsInitialState_succeeds() public view {
        assertEq(address(verifier.SP1_VERIFIER()), address(sp1Verifier));
        assertEq(address(verifier.ANCHOR_STATE_REGISTRY()), address(registry));
        assertFalse(verifier.nullified());
    }

    function test_constructor_zeroSp1Verifier_reverts() public {
        vm.expectRevert(Verifier.ZeroAddress.selector);
        new ZKVerifier(ISP1Verifier(address(0)), registry);
    }

    function test_constructor_zeroAnchorStateRegistry_reverts() public {
        vm.expectRevert(Verifier.ZeroAddress.selector);
        new ZKVerifier(sp1Verifier, IAnchorStateRegistry(address(0)));
    }
}

contract ZKVerifier_Version_Test is ZKVerifier_TestInit {
    function test_version_returnsSemver_succeeds() public view {
        assertEq(ISemver(verifier).version(), "0.1.1");
    }
}

contract ZKVerifier_Verify_Test is ZKVerifier_TestInit {
    function testFuzz_verify_forwardsProof_succeeds(bytes calldata proof, bytes32 imageId, bytes32 journal) public {
        bytes memory callData = abi.encodeCall(sp1Verifier.verifyProof, (imageId, abi.encodePacked(journal), proof));
        bytes memory selector = abi.encodeWithSelector(ISP1Verifier.verifyProof.selector);
        vm.mockCall(address(sp1Verifier), selector, "");
        vm.expectCall(address(sp1Verifier), selector, 1);
        vm.expectCall(address(sp1Verifier), callData, 1);
        assertTrue(verifier.verify(proof, imageId, journal));
    }

    function test_verify_propagatesSP1Revert_reverts() public {
        bytes memory revertData = abi.encodeWithSignature("InvalidProof(bytes32)", bytes32(uint256(5)));
        vm.mockCallRevert(address(sp1Verifier), abi.encodeWithSelector(ISP1Verifier.verifyProof.selector), revertData);
        vm.expectRevert(revertData);
        verifier.verify(hex"010203", bytes32(uint256(1)), bytes32(uint256(2)));
    }

    function test_verify_afterNullification_reverts() public {
        IDisputeGame game = IDisputeGame(makeAddr("game"));
        _mockGame(game, true, true, false, false);
        vm.prank(address(game));
        verifier.nullify();

        bytes memory revertData = abi.encodeWithSignature("InvalidProof(bytes32)", bytes32(uint256(5)));
        vm.mockCallRevert(address(sp1Verifier), abi.encodeWithSelector(ISP1Verifier.verifyProof.selector), revertData);
        vm.expectRevert(Verifier.Nullified.selector);
        verifier.verify(hex"010203", bytes32(uint256(1)), bytes32(uint256(2)));
    }
}

contract ZKVerifier_Nullify_Test is ZKVerifier_TestInit {
    IDisputeGame internal immutable GAME = IDisputeGame(makeAddr("game"));

    function test_nullify_unregisteredGame_reverts() public {
        _mockGame(GAME, false, true, false, false);
        vm.expectRevert(Verifier.NotProperGame.selector);
        vm.prank(address(GAME));
        verifier.nullify();
    }

    function test_nullify_unrespectedGame_reverts() public {
        _mockGame(GAME, true, false, false, false);
        vm.expectRevert(Verifier.NotProperGame.selector);
        vm.prank(address(GAME));
        verifier.nullify();
    }

    function test_nullify_blacklistedGame_reverts() public {
        _mockGame(GAME, true, true, true, false);
        vm.expectRevert(Verifier.NotProperGame.selector);
        vm.prank(address(GAME));
        verifier.nullify();
    }

    function test_nullify_retiredGame_reverts() public {
        _mockGame(GAME, true, true, false, true);
        vm.expectRevert(Verifier.NotProperGame.selector);
        vm.prank(address(GAME));
        verifier.nullify();
    }

    function test_nullify_properGame_succeeds() public {
        _mockGame(GAME, true, true, false, false);
        vm.expectEmit(address(verifier));
        emit VerifierNullified(GAME);
        vm.prank(address(GAME));
        verifier.nullify();
        assertTrue(verifier.nullified());
    }
}
