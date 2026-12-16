// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { Test } from "lib/forge-std/src/Test.sol";

import { Artifacts } from "scripts/Artifacts.s.sol";
import { SystemDeploy } from "scripts/deploy/SystemDeploy.s.sol";
import { Types } from "scripts/libraries/Types.sol";
import { SystemDeployAssertions } from "test/deploy/SystemDeployAssertions.sol";

import { ISP1Verifier } from "interfaces/L1/proofs/zk/ISP1Verifier.sol";
import { INitroValidator } from "interfaces/L1/proofs/tee/INitroValidator.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { SystemConfig } from "src/L1/SystemConfig.sol";
import { AggregateVerifier } from "src/L1/proofs/AggregateVerifier.sol";
import { TEEProverRegistry } from "src/L1/proofs/tee/TEEProverRegistry.sol";
import { TEEVerifier } from "src/L1/proofs/tee/TEEVerifier.sol";
import { ZKVerifier } from "src/L1/proofs/zk/ZKVerifier.sol";
import { GameType, Hash, Proposal } from "src/libraries/bridge/Types.sol";
import { EIP1967Helper } from "test/mocks/EIP1967Helper.sol";
import { MockNitroValidator } from "test/mocks/MockNitroValidator.sol";

contract MockInvalidTEEProverRegistry {
    function NITRO_VALIDATOR() external pure returns (INitroValidator) {
        return INitroValidator(address(0));
    }
}

contract MockSP1Verifier {
    function verifyProof(bytes32, bytes calldata, bytes calldata) external pure { }
}

contract SystemDeploy_Test is Test, SystemDeployAssertions {
    Artifacts internal constant artifacts =
        Artifacts(address(uint160(uint256(keccak256(abi.encode("optimism.artifacts"))))));
    SystemDeploy internal systemDeploy;

    address internal owner = address(this);
    address internal guardian = makeAddr("guardian");
    address internal incidentResponder = makeAddr("incidentResponder");
    address internal batcher = makeAddr("batcher");
    address internal unsafeBlockSigner = makeAddr("unsafeBlockSigner");
    address internal proposer = makeAddr("proposer");
    address internal challenger = makeAddr("challenger");
    MockNitroValidator internal nitroValidator;
    MockSP1Verifier internal sp1Verifier;

    uint256 internal l2ChainId = 901;

    function setUp() public {
        systemDeploy = new SystemDeploy();
        nitroValidator = new MockNitroValidator();
        sp1Verifier = new MockSP1Verifier();
    }

    function testFuzz_deploy_bindsGuardianRoles_succeeds(address _guardian, address _incidentResponder) public {
        vm.assume(_guardian != address(0));

        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.implementationsInput.guardian = _guardian;
        input.implementationsInput.incidentResponder = _incidentResponder;

        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);
        ISystemConfig systemConfigProxy = output.opChain.systemConfigProxy;

        assertEq(systemConfigProxy.guardian(), _guardian, "proxy guardian");
        assertEq(ISystemConfig(output.impls.systemConfigImpl).guardian(), _guardian, "impl guardian");
        assertEq(systemConfigProxy.incidentResponder(), _incidentResponder, "proxy incident responder");
        assertEq(
            ISystemConfig(output.impls.systemConfigImpl).incidentResponder(),
            _incidentResponder,
            "impl incident responder"
        );

        assertEq(
            EIP1967Helper.getImplementation(address(systemConfigProxy)), output.impls.systemConfigImpl, "implementation"
        );
    }

    function test_deploy_nullGuardian_reverts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(abi.encodeWithSelector(SystemDeploy.InvalidRoleAddress.selector, "guardian"));
        systemDeploy.deploy(input);
    }

    function test_deploy_reuseImplementationAddresses_succeeds() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        SystemDeploy.DeployOutput memory output0 = systemDeploy.deploy(input);

        // Implementations are deployed deterministically, so a second chain on the same
        // implementation input reuses them while getting fresh proxies.
        input.opChainInput.l2ChainId = l2ChainId + 1;
        input.opChainInput.saltMixer = "system-deploy-reuse-impls-test";
        SystemDeploy.DeployOutput memory output1 = systemDeploy.deploy(input);

        assertEq(output0.impls.systemConfigImpl, output1.impls.systemConfigImpl, "system config impl");
        assertEq(output0.impls.optimismPortalImpl, output1.impls.optimismPortalImpl, "portal impl");
        assertNotEq(
            address(output0.opChain.systemConfigProxy),
            address(output1.opChain.systemConfigProxy),
            "system config proxy"
        );
    }

    function test_deploy_withoutManagerAddress_succeeds() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);

        assertNotEq(address(output.opChain.opChainProxyAdmin), address(0), "proxy admin");
        assertNotEq(address(output.opChain.systemConfigProxy), address(0), "system config");
        assertNotEq(address(output.opChain.optimismPortalProxy), address(0), "portal");
        assertNotEq(address(output.opChain.delayedWETHProxy), address(0), "delayed weth");
        assertNotEq(address(output.opChain.protocolVersionsProxy), address(0), "protocol versions");
        assertEq(
            output.opChain.protocolVersionsProxy.incidentResponder(),
            incidentResponder,
            "protocol versions incident responder"
        );

        assertEq(output.opChain.opChainProxyAdmin.owner(), owner, "op chain proxy admin owner");
        assertEq(output.opChain.systemConfigProxy.batchInbox(), Types.chainIdToBatchInboxAddress(l2ChainId), "inbox");
        _assertMultiproofDeployed(output, input);
        assertEq(output.opChain.systemConfigProxy.guardian(), guardian, "system config guardian");
        assertEq(
            output.opChain.systemConfigProxy.incidentResponder(), incidentResponder, "system config incident responder"
        );
        assertValidStandardSystem(_expected(output, input));
    }

    /// @notice A chain that already has a hardfork history has to seed the registry and minimum protocol version at
    /// deploy time. `registerUpgrade` cannot enter activations that are already in the past, and `initialize` runs
    /// once, so an empty import here would be permanent.
    function test_deploy_seedsProtocolVersionsWithInitialState_succeeds() public {
        vm.warp(1_800_000_000);

        uint64[] memory schedule = new uint64[](4);
        schedule[0] = 1_686_789_347;
        schedule[1] = 1_704_992_401;
        schedule[2] = 0; // Unscheduled on this chain.
        schedule[3] = 1_710_374_401;

        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialUpgradeSchedule = schedule;
        input.opChainInput.initialMinimumProtocolVersion = 42;

        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);

        uint64[] memory imported = output.opChain.protocolVersionsProxy.getSchedule();
        assertEq(imported.length, schedule.length, "schedule length");
        for (uint256 i = 0; i < schedule.length; i++) {
            assertEq(imported[i], schedule[i], "schedule entry");
        }
        assertEq(output.opChain.protocolVersionsProxy.minimumProtocolVersion(), 42, "minimum protocol version");

        assertEq(
            address(AggregateVerifier(address(output.opChain.aggregateVerifier)).PROTOCOL_VERSIONS()),
            address(output.opChain.protocolVersionsProxy),
            "verifier bound to seeded registry"
        );
    }

    /// @notice Pins ProtocolVersions input validation before implementation deployment can broadcast.
    function test_deploy_zeroInitialMinimumProtocolVersion_reverts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialMinimumProtocolVersion = 0;
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(IProtocolVersions.ProtocolVersions_InvalidProtocolVersion.selector);
        systemDeploy.deploy(input);
    }

    /// @notice Pins the packed-version bound check before implementation deployment can broadcast.
    function test_deploy_initialMinimumProtocolVersionTooLarge_reverts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialMinimumProtocolVersion = uint256(type(uint128).max) + 1;
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(IProtocolVersions.ProtocolVersions_InvalidProtocolVersion.selector);
        systemDeploy.deploy(input);
    }

    /// @notice Pins imported schedule ordering validation before implementation deployment can broadcast.
    function test_deploy_unorderedInitialSchedule_reverts() public {
        vm.warp(31);
        uint64[] memory schedule = new uint64[](3);
        schedule[0] = 30;
        schedule[2] = 10;

        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialUpgradeSchedule = schedule;
        input.opChainInput.initialMinimumProtocolVersion = 42;
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IProtocolVersions.ProtocolVersions_TimestampNotAfterPrevious.selector,
                uint256(2),
                uint256(0),
                uint64(30),
                uint64(10)
            )
        );
        systemDeploy.deploy(input);
    }

    /// @notice Pins a deployment buffer beyond the initializer's minimum notice before any broadcast.
    function test_deploy_initialFutureActivationWithoutDeploymentBuffer_reverts() public {
        uint64 activation = uint64(block.timestamp) + 1 hours;
        uint64[] memory schedule = new uint64[](1);
        schedule[0] = activation;

        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialUpgradeSchedule = schedule;
        input.opChainInput.initialMinimumProtocolVersion = 42;
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(
            abi.encodeWithSelector(IProtocolVersions.ProtocolVersions_InsufficientNotice.selector, activation)
        );
        systemDeploy.deploy(input);
    }

    /// @notice Pins the inclusive future activation boundary after the deployment notice buffer.
    function test_deploy_initialFutureActivationAtDeploymentBuffer_succeeds() public {
        uint64 activation = uint64(block.timestamp) + 2 hours;
        uint64[] memory schedule = new uint64[](1);
        schedule[0] = activation;

        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.opChainInput.initialUpgradeSchedule = schedule;
        input.opChainInput.initialMinimumProtocolVersion = 42;

        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);

        assertEq(output.opChain.protocolVersionsProxy.getSchedule()[0], activation);
    }

    function test_deploy_multiproofDisabled_allowsUnsetL2BlockTime_succeeds() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.implementationsInput.multiproofConfigHash = bytes32(0);
        input.implementationsInput.scheduleConfig = AggregateVerifier.ScheduleConfig({
            protocolVersions: IProtocolVersions(address(0)),
            genesisBlockNumber: 0,
            genesisTimestamp: 0,
            blockTime: 0,
            fastBlockUpgradeIndex: 0,
            fastBlocksPerSecond: 0
        });

        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);

        assertNotEq(address(output.opChain.protocolVersionsProxy), address(0), "protocol versions");
        assertEq(address(output.opChain.aggregateVerifier), address(0), "aggregate verifier");
        assertEq(address(output.opChain.teeProverRegistryProxy), address(0), "tee registry");
        assertEq(output.impls.aggregateVerifierImpl, address(0), "aggregate verifier impl");
    }

    function test_deploy_multiproofEnabled_withoutL2GenesisTimestamp_reverts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.implementationsInput.scheduleConfig.genesisTimestamp = 0;

        vm.expectRevert("SystemDeploy: L2 genesis timestamp not set");
        systemDeploy.deploy(input);
    }

    function test_deploy_withoutNitroValidator_reverts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        input.implementationsInput.nitroValidator = address(0);

        vm.expectRevert("SystemDeploy: nitroValidator not set");
        systemDeploy.deploy(input);
    }

    function test_deploy_suppliedRegistryWithInvalidNitroValidator_reverts() public {
        SystemDeploy.DeployInput memory input = _reuseImplementationsInput();
        input.implementations.teeProverRegistryImpl = address(new MockInvalidTEEProverRegistry());

        vm.expectRevert("DeployUtils: zero address");
        systemDeploy.deploy(input);
    }

    function test_deploy_reusingImplementations_doesNotSaveZeroImplementationOnlyArtifacts() public {
        SystemDeploy.DeployInput memory input = _defaultDeployInput();
        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(input);

        input.saveArtifacts = true;
        input.implementations = output.impls;
        input.opChainInput.l2ChainId = l2ChainId + 1;
        input.opChainInput.saltMixer = "system-deploy-reuse-test";

        vm.mockCallRevert(
            address(artifacts),
            abi.encodeCall(Artifacts.save, ("AggregateVerifier", address(0))),
            "zero aggregate verifier"
        );
        SystemDeploy.DeployOutput memory reuseOutput = systemDeploy.deploy(input);

        _assertMultiproofDeployed(reuseOutput, input);
    }

    /// @notice The Guardian is immutable on the SystemConfig implementation, so a supplied implementation would
    /// otherwise install a pause authority that the deploy input never asked for.
    function test_deploy_suppliedSystemConfigImplWithWrongGuardian_reverts() public {
        SystemDeploy.DeployInput memory input = _reuseImplementationsInput();
        input.implementations.systemConfigImpl = address(new SystemConfig(makeAddr("otherGuardian"), incidentResponder));

        vm.expectRevert("SystemDeploy: SystemConfig guardian mismatch");
        systemDeploy.deploy(input);
    }

    /// @notice Same hazard as the Guardian, for the second role that can pause the system.
    function test_deploy_suppliedSystemConfigImplWithWrongIncidentResponder_reverts() public {
        SystemDeploy.DeployInput memory input = _reuseImplementationsInput();
        input.implementations.systemConfigImpl = address(new SystemConfig(guardian, makeAddr("otherIncidentResponder")));

        vm.expectRevert("SystemDeploy: SystemConfig incident responder mismatch");
        systemDeploy.deploy(input);
    }

    /// @notice Supplied implementations must clear the same Guardian check as freshly deployed ones, otherwise the
    /// chain deploys with nobody able to unpause it.
    function test_deploy_suppliedImplementationsWithoutGuardian_reverts() public {
        SystemDeploy.DeployInput memory input = _reuseImplementationsInput();
        input.implementationsInput.guardian = address(0);

        vm.expectRevert(abi.encodeWithSelector(SystemDeploy.InvalidRoleAddress.selector, "guardian"));
        systemDeploy.deploy(input);
    }

    /// @notice Deployed TEEProverRegistry implementation and proxy must both reject reinitialization; the bare
    /// implementation must be locked at type(uint8).max rather than initialized to sentinel addresses.
    function test_deploy_teeProverRegistryCannotReinitialize_succeeds() public {
        SystemDeploy.DeployOutput memory output = systemDeploy.deploy(_defaultDeployInput());

        address impl = output.impls.teeProverRegistryImpl;
        address proxy = address(output.opChain.teeProverRegistryProxy);
        assertEq(EIP1967Helper.getImplementation(proxy), impl, "implementation");

        assertEq(uint8(uint256(vm.load(impl, bytes32(0)))), type(uint8).max, "impl _initialized");
        assertEq(TEEProverRegistry(impl).owner(), address(0), "impl owner");
        assertEq(TEEProverRegistry(impl).manager(), address(0), "impl manager");
        assertEq(uint8(uint256(vm.load(proxy, bytes32(0)))), 1, "proxy _initialized");

        vm.expectRevert("Initializable: contract is already initialized");
        TEEProverRegistry(impl).initialize(owner, owner, new address[](0), GameType.wrap(0));

        vm.expectRevert("Initializable: contract is already initialized");
        TEEProverRegistry(proxy).initialize(owner, owner, new address[](0), GameType.wrap(0));
    }

    /// @notice Returns a deploy input for a second chain that reuses the implementations of a completed deploy.
    function _reuseImplementationsInput() internal returns (SystemDeploy.DeployInput memory input_) {
        input_ = _defaultDeployInput();
        input_.implementations = systemDeploy.deploy(input_).impls;
        input_.opChainInput.l2ChainId = l2ChainId + 1;
        input_.opChainInput.saltMixer = "system-deploy-supplied-impls-test";
    }

    function _defaultDeployInput() internal view returns (SystemDeploy.DeployInput memory input_) {
        input_.saveArtifacts = false;
        input_.implementationsInput = SystemDeploy.ImplementationInput({
            withdrawalDelaySeconds: 100,
            proofMaturityDelaySeconds: 400,
            disputeGameFinalityDelaySeconds: 500,
            teeImageHash: bytes32(uint256(1)),
            zkRangeHash: bytes32(uint256(2)),
            zkAggregationHash: bytes32(uint256(3)),
            multiproofConfigHash: bytes32(uint256(4)),
            multiproofGameType: 621,
            nitroValidator: address(nitroValidator),
            scheduleConfig: AggregateVerifier.ScheduleConfig({
                protocolVersions: IProtocolVersions(address(0)),
                genesisBlockNumber: 0,
                genesisTimestamp: 1,
                blockTime: 2,
                fastBlockUpgradeIndex: 13,
                fastBlocksPerSecond: 5
            }),
            multiproofSlowBlockInterval: 100,
            multiproofSlowIntermediateBlockInterval: 10,
            multiproofFastBlockInterval: 1000,
            multiproofFastIntermediateBlockInterval: 100,
            sp1Verifier: ISP1Verifier(address(sp1Verifier)),
            teeProposer: proposer,
            teeChallenger: challenger,
            guardian: guardian,
            incidentResponder: incidentResponder
        });
        input_.opChainInput = Types.DeployInput({
            roles: Types.Roles({
                opChainProxyAdminOwner: owner,
                systemConfigOwner: owner,
                batcher: batcher,
                unsafeBlockSigner: unsafeBlockSigner,
                incidentResponder: incidentResponder
            }),
            basefeeScalar: 100,
            blobBasefeeScalar: 200,
            l2ChainId: l2ChainId,
            startingAnchorRoot: Proposal({ root: Hash.wrap(bytes32(uint256(1))), l2SequenceNumber: 0 }),
            saltMixer: "system-deploy-test",
            gasLimit: 60_000_000,
            initialUpgradeSchedule: new uint64[](0),
            initialMinimumProtocolVersion: 1
        });
    }

    function _assertMultiproofDeployed(
        SystemDeploy.DeployOutput memory _output,
        SystemDeploy.DeployInput memory _input
    )
        internal
        view
    {
        address teeProverRegistryProxyAddr = address(_output.opChain.teeProverRegistryProxy);
        address teeVerifierAddr = address(_output.opChain.teeVerifier);
        address zkVerifierAddr = address(_output.opChain.zkVerifier);
        Types.Implementations memory impls = _output.impls;

        assertNotEq(teeProverRegistryProxyAddr, address(0), "tee prover registry proxy");
        assertNotEq(impls.teeProverRegistryImpl, address(0), "tee prover registry impl");
        assertEq(impls.aggregateVerifierImpl, address(_output.opChain.aggregateVerifier), "aggregate verifier impl");
        assertEq(impls.teeVerifierImpl, teeVerifierAddr, "tee verifier impl");
        assertEq(impls.zkVerifierImpl, zkVerifierAddr, "zk verifier impl");
        assertEq(address(_output.opChain.nitroValidator), _input.implementationsInput.nitroValidator, "nitro validator");
        assertEq(address(_output.opChain.sp1Verifier), address(_input.implementationsInput.sp1Verifier), "sp1 verifier");
        assertEq(
            _output.opChain.opChainProxyAdmin.getProxyImplementation(teeProverRegistryProxyAddr),
            impls.teeProverRegistryImpl,
            "tee registry proxy impl"
        );

        TEEProverRegistry teeProverRegistry = TEEProverRegistry(teeProverRegistryProxyAddr);
        assertEq(teeProverRegistry.owner(), _input.opChainInput.roles.opChainProxyAdminOwner, "tee registry owner");
        assertEq(teeProverRegistry.manager(), _input.opChainInput.roles.opChainProxyAdminOwner, "tee registry manager");
        assertTrue(teeProverRegistry.isValidProposer(_input.implementationsInput.teeProposer), "tee proposer");
        assertTrue(teeProverRegistry.isValidProposer(_input.implementationsInput.teeChallenger), "tee challenger");
        assertEq(
            address(teeProverRegistry.NITRO_VALIDATOR()),
            _input.implementationsInput.nitroValidator,
            "tee registry nitro validator"
        );
        assertEq(
            address(teeProverRegistry.DISPUTE_GAME_FACTORY()),
            address(_output.opChain.disputeGameFactoryProxy),
            "tee registry dgf"
        );

        assertEq(
            address(TEEVerifier(teeVerifierAddr).TEE_PROVER_REGISTRY()),
            teeProverRegistryProxyAddr,
            "tee verifier registry"
        );
        assertEq(
            address(ZKVerifier(zkVerifierAddr).SP1_VERIFIER()),
            address(_input.implementationsInput.sp1Verifier),
            "zk verifier sp1"
        );
    }

    function _expected(
        SystemDeploy.DeployOutput memory _output,
        SystemDeploy.DeployInput memory _input
    )
        internal
        pure
        returns (SystemDeployAssertions.ExpectedSystemDeployState memory expected_)
    {
        expected_ = SystemDeployAssertions.ExpectedSystemDeployState({
            systemConfig: _output.opChain.systemConfigProxy,
            anchorStateRegistry: _output.opChain.anchorStateRegistryProxy,
            implementations: _output.impls,
            delayedWETH: _output.opChain.delayedWETHProxy,
            proxyAdminOwner: _input.opChainInput.roles.opChainProxyAdminOwner,
            multiproofGameType: GameType.wrap(uint32(_input.implementationsInput.multiproofGameType)),
            teeImageHash: _input.implementationsInput.teeImageHash,
            zkRangeHash: _input.implementationsInput.zkRangeHash,
            zkAggregationHash: _input.implementationsInput.zkAggregationHash,
            multiproofConfigHash: _input.implementationsInput.multiproofConfigHash,
            l2ChainId: _input.opChainInput.l2ChainId,
            l2GenesisBlockNumber: _input.implementationsInput.scheduleConfig.genesisBlockNumber,
            l2GenesisTimestamp: _input.implementationsInput.scheduleConfig.genesisTimestamp,
            l2BlockTime: _input.implementationsInput.scheduleConfig.blockTime,
            multiproofSlowBlockInterval: _input.implementationsInput.multiproofSlowBlockInterval,
            multiproofSlowIntermediateBlockInterval: _input.implementationsInput
            .multiproofSlowIntermediateBlockInterval,
            multiproofFastBlockInterval: _input.implementationsInput.multiproofFastBlockInterval,
            multiproofFastIntermediateBlockInterval: _input.implementationsInput
            .multiproofFastIntermediateBlockInterval,
            withdrawalDelaySeconds: _input.implementationsInput.withdrawalDelaySeconds
        });
    }
}
