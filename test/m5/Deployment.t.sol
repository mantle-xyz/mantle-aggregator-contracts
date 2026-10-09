// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Test} from "forge-std/Test.sol";
import {DeployM5} from "../../script/m5/DeployM5.s.sol";
import {AggregatorRouter} from "../../src/m5/AggregatorRouter.sol";
import {RouterEngine} from "../../src/m5/RouterEngine.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {RegistryMock, Wrapped, OrderManagerMock} from "./Mocks.sol";

contract M5DeploymentTest is Test {
    function testScriptDeploysPausedWithOnlyMultisigGovernance() public {
        RegistryMock registry = new RegistryMock();
        Wrapped wrapped = new Wrapped();
        OrderManagerMock operator_ = new OrderManagerMock();
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("OPERATOR_MULTISIG", vm.toString(address(operator_)));
        vm.setEnv("GUARDIAN", vm.toString(address(0x1001)));
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("WRAPPED_NATIVE", vm.toString(address(wrapped)));
        vm.setEnv("FEE_RECIPIENT", vm.toString(address(0x1002)));
        DeployM5 deployer = new DeployM5();
        (AggregatorRouter router, RouterEngine engine, TimelockController timelock) = deployer.run();
        assertEq(router.engine(), address(0));
        assertTrue(router.entryPaused(false));
        assertTrue(router.entryPaused(true));
        assertEq(engine.ROUTER(), address(router));
        assertEq(address(engine.REGISTRY()), address(registry));
        assertEq(router.governance(), address(timelock));
        assertEq(timelock.getMinDelay(), 48 hours);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), address(this)));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(this)));
        assertFalse(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(this)));
        assertTrue(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(timelock)));
        vm.removeFile(
            string.concat("deployments/m5-", vm.toString(block.chainid), "-", vm.toString(address(router)), ".json")
        );
    }
}
