// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    RouterTestBase,
    AggregatorRouter,
    RouterGovernance,
    ERC1967Proxy,
    RoleMock
} from "../helpers/RouterTestBase.sol";

contract RouterRoleRotationTest is RouterTestBase {
    AggregatorRouter private implementation;
    address private nextOperator;
    address private nextGuardian;

    function setUp() public override {
        super.setUp();
        implementation = new AggregatorRouter();
        nextOperator = address(new RoleMock());
        nextGuardian = makeAddr("next guardian");
    }

    function testInitializationAcceptsContractOperatorAndEOAGuardian() public {
        AggregatorRouter fresh = _deploy(nextOperator, nextGuardian);
        assertEq(fresh.operator(), nextOperator);
        assertEq(fresh.guardian(), nextGuardian);
        assertEq(fresh.governance(), address(timelock));
        assertTrue(fresh.paused());
    }

    function testInitializationAllowsOneContractToHoldBothRoles() public {
        AggregatorRouter fresh = _deploy(nextOperator, nextOperator);
        assertEq(fresh.operator(), nextOperator);
        assertEq(fresh.guardian(), nextOperator);
    }

    function testInitializationRejectsZeroRolesAndEOAOperator() public {
        _expectInvalidInitialization(address(0), nextGuardian);
        _expectInvalidInitialization(nextOperator, address(0));
        _expectInvalidInitialization(makeAddr("EOA operator"), nextGuardian);
    }

    function testInitializationRejectsDelegatedEOAOperator() public {
        address delegated = makeAddr("delegated operator");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", nextOperator));
        assertEq(delegated.code.length, 23);
        _expectInvalidInitialization(delegated, nextGuardian);
    }

    function testInitializationRejectsTimelockInEitherRole() public {
        _expectInvalidInitialization(address(timelock), nextGuardian);
        _expectInvalidInitialization(nextOperator, address(timelock));
    }

    function testInitializationRejectsProxyAsOperatorDuringConstruction() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        assertEq(predicted.code.length, 0);
        _expectInvalidInitialization(predicted, nextGuardian);
    }

    function testInitializationRejectsProxyAsGuardianDuringConstruction() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        assertEq(predicted.code.length, 0);
        _expectInvalidInitialization(nextOperator, predicted);
    }

    function testRotationRejectsZeroRolesEOAAndDelegatedOperatorWithoutChangingRoles() public {
        _expectInvalidRotation(address(0), nextGuardian);
        _expectInvalidRotation(nextOperator, address(0));
        _expectInvalidRotation(makeAddr("EOA operator"), nextGuardian);
        address delegated = makeAddr("delegated operator");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", nextOperator));
        _expectInvalidRotation(delegated, nextGuardian);
    }

    function testRotationRejectsRouterAndTimelockInEitherRoleWithoutChangingRoles() public {
        _expectInvalidRotation(address(router), nextGuardian);
        _expectInvalidRotation(nextOperator, address(router));
        _expectInvalidRotation(address(timelock), nextGuardian);
        _expectInvalidRotation(nextOperator, address(timelock));
    }

    function testOnlyTimelockCanRotateRoles() public {
        address[3] memory callers = [user, operator_, guardian_];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.setRoles(nextOperator, nextGuardian);
            _assertOriginalRoles();
        }
    }

    function testTimelockRotationReplacesBothRolesAndRevokesOldAuthorities() public {
        bytes memory payload = abi.encodeCall(router.setRoles, (nextOperator, nextGuardian));
        bytes32 salt = keccak256("role rotation");
        timelock.schedule(address(router), 0, payload, bytes32(0), salt, timelock.getMinDelay());
        _assertOriginalRoles();
        pause();
        unpause();
        vm.warp(block.timestamp + timelock.getMinDelay());
        timelock.execute(address(router), 0, payload, bytes32(0), salt);
        assertEq(router.operator(), nextOperator);
        assertEq(router.guardian(), nextGuardian);
        assertEq(router.governance(), address(timelock));
        assertEq(router.executionVersion(), preparedVersion);
        assertFalse(router.paused());

        vm.prank(guardian_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(true);
        vm.prank(nextGuardian);
        router.setPaused(true);
        assertTrue(router.paused());
        vm.prank(operator_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(false);
        vm.prank(nextGuardian);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(false);
        vm.prank(nextOperator);
        router.setPaused(false);
        assertFalse(router.paused());
        vm.prank(nextOperator);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(true);
    }

    function testRotationAcceptsContractGuardianAndSharedRoleAccount() public {
        address contractGuardian = address(new RoleMock());
        vm.prank(address(timelock));
        router.setRoles(nextOperator, contractGuardian);
        assertEq(router.guardian(), contractGuardian);
        vm.prank(contractGuardian);
        router.setPaused(true);
        vm.prank(nextOperator);
        router.setPaused(false);

        vm.prank(address(timelock));
        router.setRoles(nextOperator, nextOperator);
        assertEq(router.operator(), nextOperator);
        assertEq(router.guardian(), nextOperator);
        vm.startPrank(nextOperator);
        router.setPaused(true);
        router.setPaused(false);
        vm.stopPrank();
        assertFalse(router.paused());
    }

    function testInitializationRejectsGovernanceWithoutCode() public {
        address[2] memory codeless = [address(0), makeAddr("eoa governance")];
        for (uint256 i; i < codeless.length; ++i) {
            vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
            _deployWith(codeless[i], nextOperator, nextGuardian);
        }
    }

    function _deploy(address operatorAddress, address guardianAddress) private returns (AggregatorRouter) {
        return _deployWith(address(timelock), operatorAddress, guardianAddress);
    }

    function _deployWith(address governanceAddress, address operatorAddress, address guardianAddress)
        private
        returns (AggregatorRouter)
    {
        return AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(implementation),
                        abi.encodeCall(
                            AggregatorRouter.initialize,
                            (governanceAddress, operatorAddress, guardianAddress, address(wrapped), address(registry))
                        )
                    )
                ))
        );
    }

    function _expectInvalidInitialization(address operatorAddress, address guardianAddress) private {
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        _deploy(operatorAddress, guardianAddress);
    }

    function _expectInvalidRotation(address operatorAddress, address guardianAddress) private {
        vm.prank(address(timelock));
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        router.setRoles(operatorAddress, guardianAddress);
        _assertOriginalRoles();
    }

    function _assertOriginalRoles() private view {
        assertEq(router.operator(), operator_);
        assertEq(router.guardian(), guardian_);
    }
}
