// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test} from "forge-std/Test.sol";
import {DeployRouter} from "../../script/router/DeployRouter.s.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {RegistryMock, Wrapped, RoleMock} from "../helpers/Mocks.sol";

contract RouterDeploymentTest is Test {
    function testScriptDeploysPausedWithOnlyMultisigGovernance() public {
        RegistryMock registry = new RegistryMock();
        Wrapped wrapped = new Wrapped();
        RoleMock operator_ = new RoleMock();
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("OPERATOR_MULTISIG", vm.toString(address(operator_)));
        vm.setEnv("GUARDIAN", vm.toString(address(0x1001)));
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("WRAPPED_NATIVE", vm.toString(address(wrapped)));
        vm.setEnv("FEE_RECIPIENT", vm.toString(address(0x1002)));
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0xD3)));
        DeployRouter deployer = new DeployRouter();
        (AggregatorRouter router, RouterEngine engine, TimelockController timelock) = deployer.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        assertEq(router.engine(), address(0));
        assertTrue(router.paused());
        assertEq(engine.executionRevision(), 1);
        assertEq(engine.ROUTER(), address(router));
        assertEq(address(engine.REGISTRY()), address(registry));
        assertEq(router.governance(), address(timelock));
        assertEq(timelock.getMinDelay(), 48 hours);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), address(this)));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(this)));
        assertFalse(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(this)));
        assertTrue(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(timelock)));
        string memory path = string.concat(
            "deployments/router-", vm.toString(block.chainid), "-", vm.toString(address(router)), ".json"
        );
        string memory manifest = vm.readFile(path);
        bytes32 implSlot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        address routerImpl = vm.parseJsonAddress(manifest, ".routerImplementation");
        address engineImpl = vm.parseJsonAddress(manifest, ".engineImplementation");
        assertEq(vm.load(address(router), implSlot), bytes32(uint256(uint160(routerImpl))));
        assertEq(vm.load(address(engine), implSlot), bytes32(uint256(uint160(engineImpl))));
        assertEq(vm.parseJsonBytes32(manifest, ".routerImplementationCodehash"), routerImpl.codehash);
        assertEq(vm.parseJsonBytes32(manifest, ".engineImplementationCodehash"), engineImpl.codehash);
        bytes memory schedule = vm.parseJsonBytes(manifest, ".scheduleCalldata");
        bytes memory execute = vm.parseJsonBytes(manifest, ".executeCalldata");
        (bool scheduled,) = address(timelock).call(schedule);
        assertTrue(scheduled);
        (bool premature,) = address(timelock).call(execute);
        assertFalse(premature);
        vm.warp(block.timestamp + 48 hours);
        (bool activated,) = address(timelock).call(execute);
        assertTrue(activated);
        assertEq(router.engine(), address(engine));
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), vm.parseJsonBytes32(manifest, ".spotFeePolicy"));
        assertTrue(router.paused());
        vm.prank(address(operator_));
        router.setPaused(false);
        assertFalse(router.paused());
        assertTrue(router.executionVersion() != bytes32(0));
        vm.removeFile(path);
    }
}
