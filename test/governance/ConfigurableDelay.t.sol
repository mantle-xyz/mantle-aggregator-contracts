// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterGovernance} from "../../src/router/RouterGovernance.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {DeployGovernance} from "../../script/governance/DeployGovernance.s.sol";
import {TimelockChecks} from "../../script/libraries/TimelockChecks.sol";

contract DelayRole {}

contract ConfigurableDelayTest is Test {
    address private operator;
    address private guardian = address(0x1234);

    function setUp() public {
        operator = address(new DelayRole());
    }

    function lock(uint256 delay) private returns (TimelockController t) {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        t = new TimelockController(delay, roles, roles, address(0));
    }

    function proxies(uint256 delay) private returns (TimelockController t, AggregatorRouter r, AdapterRegistry a) {
        t = lock(delay);
        AdapterRegistry impl = new AdapterRegistry();
        a = AdapterRegistry(
            address(new ERC1967Proxy(address(impl), abi.encodeCall(impl.initialize, (address(t), guardian))))
        );
        AggregatorRouter routerImpl = new AggregatorRouter();
        r = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(routerImpl),
                        abi.encodeCall(routerImpl.initialize, (address(t), operator, guardian, operator, address(a)))
                    )
                ))
        );
    }

    function exercise(uint256 delay) private {
        (TimelockController t, AggregatorRouter r, AdapterRegistry a) = proxies(delay);
        assertEq(r.MIN_GOVERNANCE_DELAY(), delay);
        assertEq(a.MIN_GOVERNANCE_DELAY(), delay);
        address[] memory targets = new address[](2);
        targets[0] = address(r);
        targets[1] = address(a);
        uint256[] memory values = new uint256[](2);
        bytes[] memory data = new bytes[](2);
        data[0] = abi.encodeCall(r.setRoles, (operator, address(0x5678)));
        data[1] = abi.encodeCall(a.setGuardian, (address(0x5678)));
        uint256 start = block.timestamp;
        t.scheduleBatch(targets, values, data, bytes32(0), bytes32(0), delay);
        vm.warp(start + delay - 1);
        vm.expectRevert();
        t.executeBatch(targets, values, data, bytes32(0), bytes32(0));
        assertEq(r.guardian(), guardian);
        assertEq(a.guardian(), guardian);
        vm.warp(start + delay);
        t.executeBatch(targets, values, data, bytes32(0), bytes32(0));
        assertEq(r.guardian(), address(0x5678));
        assertEq(a.guardian(), address(0x5678));
        vm.prank(address(t));
        t.updateDelay(delay - 1);
        vm.prank(address(t));
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        r.setPaused(true);
        vm.prank(address(t));
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        a.setGuardian(guardian);
        assertEq(r.MIN_GOVERNANCE_DELAY(), delay);
        assertEq(a.MIN_GOVERNANCE_DELAY(), delay);
        vm.prank(address(t));
        t.updateDelay(delay + 1);
        vm.prank(address(t));
        r.setPaused(true);
        vm.prank(address(t));
        a.setGuardian(guardian);
    }

    function testSixtySecondPolicyWorksOnAnyChainWithoutSourcePatching() public {
        vm.chainId(5003);
        exercise(60);
    }

    function testMainnetProfilePolicyPreservesFortyEightHourBoundary() public {
        vm.chainId(5000);
        exercise(172800);
    }

    function testFuzzConfiguredPositiveFloorCannotFollowAWeakenedTimelock(uint32 delay) public {
        delay = uint32(bound(delay, 1, type(uint32).max));
        exercise(delay);
    }

    function testZeroAndOversizedTimelockDelaysRejected() public {
        TimelockController t = lock(0);
        AdapterRegistry a = new AdapterRegistry();
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        new ERC1967Proxy(address(a), abi.encodeCall(a.initialize, (address(t), guardian)));
        AggregatorRouter r = new AggregatorRouter();
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        new ERC1967Proxy(
            address(r), abi.encodeCall(r.initialize, (address(t), operator, guardian, operator, address(a)))
        );
        t = lock(uint256(type(uint32).max) + 1);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        new ERC1967Proxy(address(a), abi.encodeCall(a.initialize, (address(t), guardian)));
    }
}

/// @dev Kept apart from ConfigurableDelayTest on purpose. Without dynamic test linking (the
/// local acceptance runner), every contract a test deploys with `new` is embedded in the test
/// bytecode, and DeployGovernance alone adds about 20 KiB. Solc 0.8.28 encodes code-data offsets
/// in two bytes, so a test contract above 64 KiB reads its CODECOPY-backed constants (including
/// the `vm` address) from the wrong offset and every test in it reverts before its first call.
contract GovernanceDelayManifestTest is Test {
    function testYamlDelayBindsDeploymentManifestAndCodeCheck() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "60");
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0xD3)));
        TimelockController t = (new DeployGovernance()).run();
        assertEq(t.getMinDelay(), 60);
        string memory path =
            string.concat("deployments/governance-", vm.toString(block.chainid), "-", vm.toString(address(t)), ".json");
        assertEq(vm.parseJsonUint(vm.readFile(path), ".minDelay"), 60);
        vm.removeFile(path);
        address[] memory outsiders = new address[](0);
        TimelockChecks.requireGovernanceTimelock(address(t), address(this), outsiders);
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        vm.expectRevert();
        this.checkLock(address(t));
    }

    function checkLock(address t) external view {
        address[] memory outsiders = new address[](0);
        TimelockChecks.requireGovernanceTimelock(t, address(this), outsiders);
    }
}
