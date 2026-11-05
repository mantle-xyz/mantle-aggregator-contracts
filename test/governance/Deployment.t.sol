// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {DeployGovernance} from "../../script/governance/DeployGovernance.s.sol";
import {RoleMock} from "../helpers/Mocks.sol";

/// @dev These scripts mutate process-wide environment variables; run with --threads 1.
contract GovernanceDeploymentTest is Test {
    address private constant DEPLOYER = address(0xD3);
    bytes32 private constant ROLE_GRANTED = keccak256("RoleGranted(bytes32,address,address)");

    DeployGovernance private script;
    address private multisig;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        script = new DeployGovernance();
        multisig = address(new RoleMock());
    }

    function testDeploysOneTimelockWithoutTemporaryOrOpenRoles() public {
        _pinEnvironment(DEPLOYER, multisig);
        uint64 nonce = vm.getNonce(DEPLOYER);
        vm.recordLogs();
        TimelockController timelock = script.run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _clearSigner();
        _takeManifest(address(timelock));

        assertEq(address(timelock), vm.computeCreateAddress(DEPLOYER, nonce));
        assertEq(vm.getNonce(DEPLOYER), nonce + 1);
        assertEq(address(timelock).code, type(TimelockController).runtimeCode);
        assertEq(timelock.getMinDelay(), 48 hours);
        bytes32[4] memory roles = [
            timelock.DEFAULT_ADMIN_ROLE(), timelock.PROPOSER_ROLE(), timelock.EXECUTOR_ROLE(), timelock.CANCELLER_ROLE()
        ];
        for (uint256 i; i < roles.length; ++i) {
            assertFalse(timelock.hasRole(roles[i], DEPLOYER));
            assertFalse(timelock.hasRole(roles[i], address(0)));
            assertEq(timelock.hasRole(roles[i], address(timelock)), i == 0);
            assertEq(timelock.hasRole(roles[i], multisig), i != 0);
        }

        uint256 grants;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(timelock) || logs[i].topics[0] != ROLE_GRANTED) continue;
            ++grants;
            address recipient = address(uint160(uint256(logs[i].topics[2])));
            if (logs[i].topics[1] == timelock.DEFAULT_ADMIN_ROLE()) assertEq(recipient, address(timelock));
            else assertEq(recipient, multisig);
        }
        assertEq(grants, 4, "constructor must grant only the four reviewed roles");
    }

    function testManifestBindsExactCreationPlanAndDoesNotClaimMinedProvenance() public {
        _pinEnvironment(DEPLOYER, multisig);
        vm.setNonce(DEPLOYER, 7);
        TimelockController timelock = script.run();
        _clearSigner();
        string memory manifest = _takeManifest(address(timelock));
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        bytes memory arguments = abi.encode(uint256(48 hours), roles, roles, address(0));

        assertEq(vm.parseJsonUint(manifest, ".schemaVersion"), 1);
        assertEq(vm.parseJsonString(manifest, ".status"), "simulated-not-verified");
        assertEq(vm.parseJsonUint(manifest, ".chainId"), block.chainid);
        assertEq(vm.parseJsonUint(manifest, ".simulatedAtBlock"), block.number);
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), DEPLOYER);
        assertEq(vm.parseJsonUint(manifest, ".creationNonce"), 7);
        assertEq(vm.parseJsonAddress(manifest, ".timelock"), address(timelock));
        assertEq(vm.parseJsonAddress(manifest, ".governanceMultisig"), multisig);
        assertEq(vm.parseJsonUint(manifest, ".minDelay"), 48 hours);
        assertEq(vm.parseJsonAddress(manifest, ".bootstrapAdmin"), address(0));
        assertEq(vm.parseJsonAddressArray(manifest, ".proposers"), roles);
        assertEq(vm.parseJsonAddressArray(manifest, ".executors"), roles);
        assertEq(vm.parseJsonBytes(manifest, ".constructorArguments"), arguments);
        assertEq(vm.parseJsonBytes32(manifest, ".creationCodeHash"), keccak256(type(TimelockController).creationCode));
        assertEq(
            vm.parseJsonBytes32(manifest, ".initCodeHash"),
            keccak256(bytes.concat(type(TimelockController).creationCode, arguments))
        );
        assertEq(vm.parseJsonBytes32(manifest, ".runtimeCodeHash"), keccak256(type(TimelockController).runtimeCode));
        assertFalse(vm.keyExistsJson(manifest, ".transactionHash"));
        assertFalse(vm.keyExistsJson(manifest, ".receipt"));
    }

    function testRejectsZeroEOAAndDelegatedGovernanceBeforeBroadcast() public {
        address delegated = makeAddr("delegated account");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", multisig));
        address[3] memory invalid = [address(0), makeAddr("eoa"), delegated];
        for (uint256 i; i < invalid.length; ++i) {
            _pinEnvironment(DEPLOYER, invalid[i]);
            uint64 nonce = vm.getNonce(DEPLOYER);
            vm.expectRevert(abi.encodeWithSelector(DeployGovernance.InvalidGovernanceMultisig.selector, invalid[i]));
            script.run();
            _clearSigner();
            assertEq(vm.getNonce(DEPLOYER), nonce);
        }
    }

    function testRejectsDeployerAsGovernanceBeforeBroadcast() public {
        _pinEnvironment(multisig, multisig);
        uint64 nonce = vm.getNonce(multisig);
        vm.expectRevert(abi.encodeWithSelector(DeployGovernance.InvalidGovernanceMultisig.selector, multisig));
        script.run();
        _clearSigner();
        assertEq(vm.getNonce(multisig), nonce);
    }

    function testLegacySignerDeploysWithNoAdministrativePrivileges() public {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "1");
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
        address deployer = vm.addr(1);
        uint64 nonce = vm.getNonce(deployer);
        TimelockController timelock = script.run();
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0");
        _takeManifest(address(timelock));
        assertEq(address(timelock), vm.computeCreateAddress(deployer, nonce));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), deployer));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), deployer));
    }

    function testGovernanceMustWaitAndCanCancelWithoutAnAdminShortcut() public {
        _pinEnvironment(DEPLOYER, multisig);
        TimelockController timelock = script.run();
        _clearSigner();
        _takeManifest(address(timelock));
        bytes memory payload = abi.encodeCall(timelock.updateDelay, (72 hours));
        bytes32 salt = keccak256("governance delay change");
        bytes32 id = timelock.hashOperation(address(timelock), 0, payload, bytes32(0), salt);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, multisig));
        vm.prank(multisig);
        timelock.updateDelay(72 hours);
        vm.prank(multisig);
        timelock.schedule(address(timelock), 0, payload, bytes32(0), salt, 48 hours);
        vm.expectPartialRevert(TimelockController.TimelockUnexpectedOperationState.selector);
        vm.prank(multisig);
        timelock.execute(address(timelock), 0, payload, bytes32(0), salt);
        vm.prank(multisig);
        timelock.cancel(id);
        assertFalse(timelock.isOperation(id));
        vm.prank(multisig);
        timelock.schedule(address(timelock), 0, payload, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(multisig);
        timelock.execute(address(timelock), 0, payload, bytes32(0), salt);
        assertTrue(timelock.isOperationDone(id));
        assertEq(timelock.getMinDelay(), 72 hours);
    }

    function _pinEnvironment(address sender, address governance) private {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(sender));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(governance));
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "not-a-private-key");
    }

    function _clearSigner() private {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0");
    }

    function _takeManifest(address timelock) private returns (string memory manifest) {
        string memory path =
            string.concat("deployments/governance-", vm.toString(block.chainid), "-", vm.toString(timelock), ".json");
        manifest = vm.readFile(path);
        vm.removeFile(path);
    }
}
