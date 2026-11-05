// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {
    RouterTestBase,
    B,
    SwapRequest,
    ExecutionReceipt,
    FeePolicy,
    FeeProduct,
    AggregatorRouter,
    RouterFees,
    RouterGovernance
} from "../helpers/RouterTestBase.sol";
import {IAggregatorRouter} from "../../src/interfaces/IAggregatorRouter.sol";

contract RouterGovernanceAndFeesTest is RouterTestBase {
    function testZeroFeePolicyAndReceipt() public {
        uint256 beforeInput = a.balanceOf(user);
        SwapRequest memory request = swapReq(address(a), address(b), 10_000, 10_000);
        vm.prank(user);
        ExecutionReceipt memory r = IAggregatorRouter(address(router)).swap(request, fixedRoute(0));
        assertEq(r.payer, user);
        assertEq(r.executionVersion, router.executionVersion());
        assertEq(r.grossAmountOut, 10_000);
        assertEq(r.feeAmount, 0);
        assertEq(r.netAmountOut, 10_000);
        assertEq(r.feePolicyHash, spotHash);
        assertEq(b.balanceOf(treasury), 0);
        assertEq(b.balanceOf(recipient), 10_000);
        assertEq(beforeInput - a.balanceOf(user), 10_000);
    }

    function testFeePolicyHashBoundToChainAndProxy() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("FeePolicy(uint256 chainId,address router,uint8 product,uint16 feeBps,address feeRecipient)"),
                block.chainid,
                address(router),
                uint8(1),
                uint16(0),
                treasury
            )
        );
        assertEq(spotHash, expected);
        assertEq(router.hashFeePolicy(FeePolicy(FeeProduct.SPOT, 0, treasury)), expected);
    }

    function testRegistrationDoesNotSelectOrOverwritePolicy() public {
        bytes32 initial = spotHash;
        bytes32 next = registerPolicy(FeeProduct.SPOT, 25, treasury);
        assertNotEq(next, initial);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), initial);
        (FeePolicy memory oldTerms, bool oldEnabled) = router.getFeePolicy(initial);
        (FeePolicy memory newTerms, bool newEnabled) = router.getFeePolicy(next);
        assertEq(oldTerms.feeBps, 0);
        assertEq(newTerms.feeBps, 25);
        assertTrue(oldEnabled && newEnabled);
        ExecutionReceipt memory r = run(fixedRoute(0), 10_000, 10_000);
        assertEq(r.feePolicyHash, initial);
        assertEq(r.feeAmount, 0);
        assertEq(b.balanceOf(treasury), 0);
    }

    function testNonzeroFeeConfigurationThroughTimelockWithoutUpgrade() public {
        bytes32 initial = spotHash;
        bytes32 version = router.executionVersion();
        bytes32 implementationSlot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        bytes32 routerImpl = vm.load(address(router), implementationSlot);
        bytes32 engineImpl = vm.load(address(engine), implementationSlot);
        SwapRequest memory prepared = swapReq(address(a), address(b), 10_000, 10_000);
        prepared.deadline = block.timestamp + 3 days;
        FeePolicy memory policy = FeePolicy(FeeProduct.SPOT, 25, treasury);
        bytes32 next = router.hashFeePolicy(policy);
        address[] memory targets = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory calls = new bytes[](2);
        targets[0] = address(router);
        targets[1] = address(router);
        calls[0] = abi.encodeCall(router.registerFeePolicy, (policy));
        calls[1] = abi.encodeCall(router.setCurrentFeePolicy, (FeeProduct.SPOT, next));
        bytes32 salt = keccak256("configure-spot-fee");
        timelock.scheduleBatch(targets, values, calls, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.executeBatch(targets, values, calls, bytes32(0), salt);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), initial);
        vm.warp(timelock.getTimestamp(timelock.hashOperationBatch(targets, values, calls, bytes32(0), salt)));
        timelock.executeBatch(targets, values, calls, bytes32(0), salt);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), next);
        assertEq(router.executionVersion(), version);
        assertEq(vm.load(address(router), implementationSlot), routerImpl);
        assertEq(vm.load(address(engine), implementationSlot), engineImpl);
        assertFalse(router.paused());

        uint256 beforeInput = a.balanceOf(user);
        uint256 beforeAllowance = a.allowance(user, address(router));
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        vm.prank(user);
        router.swap(prepared, fixedRoute(0));
        assertEq(a.balanceOf(user), beforeInput);
        assertEq(a.allowance(user, address(router)), beforeAllowance);
        assertEq(v.calls(), 0);
        assertEq(b.balanceOf(treasury), 0);
        assertEq(b.balanceOf(recipient), 0);

        spotHash = next;
        ExecutionReceipt memory charged = run(fixedRoute(0), 10_000, 9_975);
        assertEq(charged.feePolicyHash, next);
        assertEq(charged.feeAmount, 25);
        assertEq(charged.netAmountOut, 9_975);
        assertEq(b.balanceOf(treasury), 25);
        assertEq(b.balanceOf(recipient), 9_975);

        // Existing policies are immutable and can be selected again without registration.
        bytes memory restore = abi.encodeCall(router.setCurrentFeePolicy, (FeeProduct.SPOT, initial));
        bytes32 restoreSalt = keccak256("restore-zero-spot-fee");
        timelock.schedule(address(router), 0, restore, bytes32(0), restoreSalt, 48 hours);
        vm.warp(timelock.getTimestamp(timelock.hashOperation(address(router), 0, restore, bytes32(0), restoreSalt)));
        timelock.execute(address(router), 0, restore, bytes32(0), restoreSalt);
        spotHash = initial;
        ExecutionReceipt memory free = run(fixedRoute(0), 10_000, 10_000);
        assertEq(free.feeAmount, 0);
        assertEq(free.netAmountOut, 10_000);
        assertEq(b.balanceOf(treasury), 25);
        assertEq(b.balanceOf(recipient), 19_975);
        assertEq(router.executionVersion(), version);
        assertEq(vm.load(address(router), implementationSlot), routerImpl);
        assertEq(vm.load(address(engine), implementationSlot), engineImpl);
    }

    function testProductionAcceptsMinimumAndMaximumNonzeroRates() public {
        uint16[2] memory rates = [uint16(1), uint16(9_999)];
        for (uint256 i; i < rates.length; ++i) {
            uint256 treasuryBefore = b.balanceOf(treasury);
            uint256 recipientBefore = b.balanceOf(recipient);
            setSpotFee(rates[i]);
            ExecutionReceipt memory r = run(fixedRoute(0), 10_000, 10_000 - rates[i]);
            assertEq(r.feeAmount, rates[i]);
            assertEq(r.netAmountOut, 10_000 - rates[i]);
            assertEq(b.balanceOf(treasury) - treasuryBefore, rates[i]);
            assertEq(b.balanceOf(recipient) - recipientBefore, 10_000 - rates[i]);
        }
    }

    function testNonGovernanceCannotRegisterOrSelectFees() public {
        bytes32 next = registerPolicy(FeeProduct.SPOT, 25, treasury);
        address[3] memory callers = [user, operator_, guardian_];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 50, treasury));
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.setCurrentFeePolicy(FeeProduct.SPOT, next);
            vm.stopPrank();
        }
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
    }

    function testFeeRecipientHistorySurvivesDisableAndPolicySwitch() public {
        address destination = address(0x999);
        assertFalse(router.isFeeRecipient(destination));
        bytes32 next = registerPolicy(FeeProduct.SPOT, 25, destination);
        assertTrue(router.isFeeRecipient(destination));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, next);
        vm.prank(guardian_);
        router.setFeePolicyEnabled(next, false);
        assertTrue(router.isFeeRecipient(destination));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spotHash);
        assertTrue(router.isFeeRecipient(destination));
        assertTrue(router.isFeeRecipient(treasury));
        assertFalse(router.isFeeRecipient(address(engine)));
    }

    function testFuzzProductionFeeRounding(uint96 raw, uint16 rawRate) public {
        uint256 amount = bound(raw, 1, 1e24);
        uint16 rate = uint16(bound(rawRate, 1, 9999));
        setSpotFee(rate);
        uint256 fee = amount * rate / 10_000;
        ExecutionReceipt memory r = run(fixedRoute(0), amount, amount - fee);
        assertEq(r.feeAmount, fee);
        assertEq(r.netAmountOut, amount - fee);
        assertEq(b.balanceOf(treasury), fee);
        assertEq(b.balanceOf(recipient), amount - fee);
    }

    function testFeeChargedOnceAfterSplitAggregation() public {
        setSpotFee(100);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        // Two gross outputs of 50. Rounding each leg would incorrectly charge zero.
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"000101", ins);
        ExecutionReceipt memory r = run(route, 100, 99);
        assertEq(r.feeAmount, 1);
        assertEq(b.balanceOf(treasury), 1);
        assertEq(b.balanceOf(recipient), 99);
    }

    function testMinOutProtectsNetNotGross() public {
        setSpotFee(100);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, 9900, 10_000));
        run(fixedRoute(0), 10_000, 10_000);
        assertEq(b.balanceOf(treasury), 0);
        assertEq(v.calls(), 0);
    }

    function testSpotPointerChangeInvalidatesOldPrepare() public {
        bytes32 next = registerPolicy(FeeProduct.SPOT, 0, address(0x999));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, next);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        run(fixedRoute(0), 100, 1);
    }

    function testUnknownAndDisabledPoliciesRejected() public {
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, bytes32(uint256(55))));
        router.getFeePolicy(bytes32(uint256(55)));
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, spotHash));
        run(fixedRoute(0), 100, 1);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
    }

    function testRegistrationCannotOverwriteOrResetDisabledPolicy() public {
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.prank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, treasury));
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertFalse(enabled);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, true);
        run(fixedRoute(0), 100, 100);
    }

    function testGuardianCanOnlyReduceAvailability() public {
        vm.startPrank(guardian_);
        router.setPaused(true);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(spotHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setEngine(address(engine));
        vm.stopPrank();
        vm.expectRevert(RouterGovernance.EntryPaused.selector);
        run(fixedRoute(0), 100, 1);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, true);
        unpause();
        run(fixedRoute(0), 100, 100);
    }

    function testOperatorOnlyUnpauses() public {
        vm.startPrank(operator_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(spotHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(0x777)));
        vm.stopPrank();
    }

    function testFeeRecipientCannotOverlapEngineRouterPayerOrRecipient() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(engine)));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(router)));
        vm.stopPrank();
        SwapRequest memory req = swapReq(address(a), address(b), 100, 1);
        req.recipient = treasury;
        vm.prank(user);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.swap(req, fixedRoute(0));
        req.recipient = recipient;
        vm.prank(treasury);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.swap(req, fixedRoute(0));
    }

    function testInvalidProductAndFeeBoundRejected() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.NONE, 0, treasury));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 10_000, treasury));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, type(uint16).max, treasury));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.setCurrentFeePolicy(FeeProduct.NONE, spotHash);
        vm.stopPrank();
    }
}
