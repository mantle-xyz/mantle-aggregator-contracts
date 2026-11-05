// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, AggregatorRouter, FeePolicy, FeeProduct} from "../helpers/RouterTestBase.sol";
import {AdapterTestBase, IAdapterRegistry} from "../adapter/AdapterTestBase.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {Wrapped} from "../helpers/Mocks.sol";

bytes4 constant INVALID_GOVERNANCE = bytes4(keccak256("InvalidGovernance()"));

/// d0747a0 appended `minimumGovernanceDelay` to the Router and Registry namespaced structs and dropped the
/// migration entry point. A proxy whose storage lacks the field (an implementation older than d0747a0 upgraded
/// in place) reads 0, and every Timelock action, including the upgrade that could repair it, fails closed.
contract RouterFloorZeroTest is RouterTestBase {
    bytes32 private constant GOVERNANCE_SLOT = 0x085207670290df59a4c6fc587afcd78e0c400ebee70d958f9479b3122ccfb800;

    function testZeroFloorLocksRouterGovernanceButKeepsEmergencyRoles() public {
        uint256 floor = router.MIN_GOVERNANCE_DELAY();
        assertGt(floor, 0);
        bytes32 slot = _floorSlot(address(router), GOVERNANCE_SLOT, floor);
        vm.store(address(router), slot, 0);
        assertEq(router.MIN_GOVERNANCE_DELAY(), 0);

        vm.prank(address(timelock));
        vm.expectRevert(INVALID_GOVERNANCE);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 5, address(0xFEE)));

        vm.prank(guardian_);
        router.setPaused(true);
        AggregatorRouter next = new AggregatorRouter();
        vm.prank(address(timelock));
        vm.expectRevert(INVALID_GOVERNANCE);
        router.upgradeToAndCall(address(next), "");

        vm.prank(operator_);
        router.setPaused(false);
        assertFalse(router.paused(), "operator can still unpause");
    }

    function _floorSlot(address target, bytes32 base, uint256 floor) private view returns (bytes32) {
        for (uint256 i; i < 8; ++i) {
            bytes32 slot = bytes32(uint256(base) + i);
            if (uint256(vm.load(target, slot)) == floor) return slot;
        }
        revert("floor slot not found");
    }
}

contract RegistryFloorZeroTest is AdapterTestBase {
    bytes32 private constant REGISTRY_SLOT = 0x17ef8dfa248f7b8897c6615b08de0af98a0b3dcdeb91fe43883ce891d7ba8b00;

    function setUp() public {
        _deployStack(address(new Wrapped()));
    }

    function testZeroFloorLocksRegistryGovernanceButKeepsGuardianDisable() public {
        uint16 id = _register(address(this), address(this), IAdapterRegistry.QuoteMode.STATIC);
        uint256 floor = registry.MIN_GOVERNANCE_DELAY();
        bytes32 slot;
        for (uint256 i; i < 8; ++i) {
            slot = bytes32(uint256(REGISTRY_SLOT) + i);
            if (uint256(vm.load(address(registry), slot)) == floor) break;
        }
        assertEq(uint256(vm.load(address(registry), slot)), floor, "floor slot found");
        vm.store(address(registry), slot, 0);

        vm.prank(address(timelock));
        vm.expectRevert(INVALID_GOVERNANCE);
        registry.registerAdapter(
            address(this), address(this), IAdapterRegistry.QuoteMode.STATIC, 1, bytes32(uint256(1))
        );

        AdapterRegistry next = new AdapterRegistry();
        vm.prank(address(timelock));
        vm.expectRevert(INVALID_GOVERNANCE);
        registry.upgradeToAndCall(address(next), "");

        vm.prank(GUARDIAN);
        registry.disableAdapter(id);
        assertFalse(registry.getAdapter(id).enabled, "guardian can still disable");
    }
}
