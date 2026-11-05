// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {RouterTestBase, AggregatorRouter, FeeProduct} from "../helpers/RouterTestBase.sol";
import {RouterGovernance} from "../../src/router/RouterGovernance.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";

contract GovernanceEmergencyTest is RouterTestBase {
    uint256 private sequence;

    function _schedule(address target, bytes memory data) private returns (bytes32 salt, bytes32 id) {
        salt = bytes32(++sequence);
        timelock.schedule(target, 0, data, bytes32(0), salt, timelock.getMinDelay());
        id = timelock.hashOperation(target, 0, data, bytes32(0), salt);
    }

    function _govern(address target, bytes memory data) private {
        (bytes32 salt, bytes32 id) = _schedule(target, data);
        vm.warp(block.timestamp + timelock.getMinDelay());
        timelock.execute(target, 0, data, bytes32(0), salt);
        assertTrue(timelock.isOperationDone(id));
    }

    function testDelayedGovernanceCanPauseDisableRestoreAndResume() public {
        _govern(address(router), abi.encodeCall(router.setPaused, (true)));
        assertTrue(router.paused());
        _govern(address(router), abi.encodeCall(router.setFeePolicyEnabled, (spotHash, false)));
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertFalse(enabled);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
        vm.expectRevert(RouterGovernance.EntryPaused.selector);
        run(fixedRoute(0), 1000, 1);
        _govern(address(router), abi.encodeCall(router.setFeePolicyEnabled, (spotHash, true)));
        _govern(address(router), abi.encodeCall(router.setPaused, (false)));
        (, enabled) = router.getFeePolicy(spotHash);
        assertTrue(enabled);
        assertFalse(router.paused());
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testReducedGovernanceDelayCannotPauseOrRestoreDisabledFees() public {
        bytes memory pauseData = abi.encodeCall(router.setPaused, (true));
        bytes memory enableData = abi.encodeCall(router.setFeePolicyEnabled, (spotHash, true));
        (bytes32 pauseSalt, bytes32 pauseId) = _schedule(address(router), pauseData);
        (bytes32 enableSalt, bytes32 enableId) = _schedule(address(router), enableData);
        _govern(address(timelock), abi.encodeCall(timelock.updateDelay, (47 hours)));
        assertTrue(timelock.isOperationReady(pauseId));
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        timelock.execute(address(router), 0, pauseData, bytes32(0), pauseSalt);
        assertFalse(router.paused());
        assertTrue(timelock.isOperationReady(pauseId));
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        timelock.execute(address(router), 0, enableData, bytes32(0), enableSalt);
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertFalse(enabled);
        assertTrue(timelock.isOperationReady(enableId));
        vm.prank(guardian_);
        router.setPaused(true);
        assertTrue(router.paused());
        _govern(address(timelock), abi.encodeCall(timelock.updateDelay, (48 hours)));
        timelock.execute(address(router), 0, pauseData, bytes32(0), pauseSalt);
        timelock.execute(address(router), 0, enableData, bytes32(0), enableSalt);
        assertTrue(timelock.isOperationDone(pauseId));
        assertTrue(timelock.isOperationDone(enableId));
        _govern(address(router), abi.encodeCall(router.setPaused, (false)));
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testDelayedGovernanceDisablesAndReenablesRegistryWithoutChangingIdentity() public {
        AdapterRegistry realRegistry = AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(new AdapterRegistry()),
                    abi.encodeCall(AdapterRegistry.initialize, (address(timelock), guardian_))
                )
            )
        );
        _govern(
            address(realRegistry),
            abi.encodeCall(
                realRegistry.registerAdapter,
                (
                    address(executor),
                    address(quoter),
                    IAdapterRegistry.QuoteMode.STATIC,
                    uint32(300_000),
                    bytes32(uint256(1))
                )
            )
        );
        IAdapterRegistry.AdapterEntry memory original = realRegistry.getAdapter(1);
        _govern(address(realRegistry), abi.encodeCall(realRegistry.disableAdapter, (uint16(1))));
        IAdapterRegistry.AdapterEntry memory disabled = realRegistry.getAdapter(1);
        original.enabled = false;
        assertEq(abi.encode(disabled), abi.encode(original));
        _govern(address(realRegistry), abi.encodeCall(realRegistry.enableAdapter, (uint16(1))));
        original.enabled = true;
        assertEq(abi.encode(realRegistry.getAdapter(1)), abi.encode(original));
        assertEq(realRegistry.adapterCount(), 1);
    }

    function testGovernanceMayUseEmergencyBranchesOnlyWithValidDelay() public {
        // Governance takes the same emergency branch as the guardian, but still
        // passes the timelock delay floor check.
        vm.prank(address(timelock));
        router.setPaused(true);
        assertTrue(router.paused());
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, false);
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertFalse(enabled);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, true);
        vm.prank(address(timelock));
        router.setPaused(false);
        assertFalse(router.paused());
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }
}
