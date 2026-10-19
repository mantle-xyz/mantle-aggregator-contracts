// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Token} from "../helpers/Mocks.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";

/// @dev Exposes the real library for state-machine testing. This is not a production executor.
contract StepLifecycleHarness {
    function beginQuote() external {
        StepContext.beginQuote();
    }

    function endQuote() external {
        StepContext.endQuote();
    }

    function open(address executor, address input, address output, uint256 amount, address router) external {
        StepContext.open(executor, input, output, amount, router);
    }

    function bind(address venue) external {
        StepContext.bindVenue(venue);
    }

    function pay(address token, address venue, uint256 amount) external {
        StepContext.pay(token, venue, amount);
    }

    function approve(address token, address venue, uint256 amount) external {
        StepContext.approveExact(token, venue, amount);
    }

    function enter(address venue) external returns (address) {
        return StepContext.enterCallback(venue);
    }

    function leave() external {
        StepContext.leaveCallback();
    }

    function close() external {
        StepContext.close();
    }

    function field(uint256 index) external view returns (uint256) {
        return StepContext.load(index);
    }

    function seedApproval(address token, address venue, uint256 amount) external {
        IERC20(token).approve(venue, amount);
    }
}

contract StickyApprovalToken is Token {
    bool public ignoreReset;
    constructor() Token("STICKY") {}

    function setIgnoreReset(bool value) external {
        ignoreReset = value;
    }

    function approve(address spender, uint256 amount) public override returns (bool) {
        if (ignoreReset && amount == 0) return true;
        return super.approve(spender, amount);
    }
}

contract StepContextLifecycleTest is Test {
    StepLifecycleHarness private harness;
    Token private input;
    Token private output;
    Token private venue;
    Token private router;
    address private constant EXECUTOR = address(0x1234);

    function setUp() public {
        harness = new StepLifecycleHarness();
        input = new Token("IN");
        output = new Token("OUT");
        venue = new Token("VENUE");
        router = new Token("ROUTER");
        input.mint(address(harness), 1e24);
    }

    function _open(uint256 amount) private {
        harness.open(EXECUTOR, address(input), address(output), amount, address(router));
    }

    function _assertCleared() private view {
        for (uint256 i; i < 8; ++i) {
            assertEq(harness.field(i), 0);
        }
    }

    function testQuoteLifecycleRejectsNestedAndOutOfPhaseTransitions() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.endQuote();
        harness.beginQuote();
        assertEq(harness.field(0), StepContext.QUOTE);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.beginQuote();
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.open(EXECUTOR, address(input), address(output), 100, address(router));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.close();
        harness.endQuote();
        _assertCleared();
        _open(100);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.beginQuote();
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.open(EXECUTOR, address(input), address(output), 100, address(router));
        assertEq(harness.field(4), 100);
        harness.close();
        _assertCleared();
    }

    function testVenueMustBeUniqueCodeOutsideEngineRouterAndTokens() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.bind(address(venue));
        _open(100);
        address[6] memory forbidden =
            [address(0), address(0xBEEF), address(harness), address(router), address(input), address(output)];
        for (uint256 i; i < forbidden.length; ++i) {
            vm.expectRevert(StepContext.BadStepContext.selector);
            harness.bind(forbidden[i]);
            assertEq(harness.field(5), 0);
            assertEq(harness.field(4), 100);
        }
        harness.bind(address(venue));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.bind(address(venue));
        assertEq(address(uint160(harness.field(5))), address(venue));
        harness.close();
        _assertCleared();
    }

    function testInvalidPaymentsPreserveBudgetAndBalances() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.pay(address(input), address(venue), 1);
        _open(100);
        harness.bind(address(venue));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.pay(address(output), address(venue), 1);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.pay(address(input), address(0), 1);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.pay(address(input), address(router), 1);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.pay(address(input), address(venue), 0);
        vm.expectRevert(StepContext.PaymentBudgetExceeded.selector);
        harness.pay(address(input), address(venue), 101);
        assertEq(harness.field(4), 100);
        assertEq(input.balanceOf(address(harness)), 1e24);
        assertEq(input.balanceOf(address(venue)), 0);
        harness.pay(address(input), address(venue), 100);
        assertEq(harness.field(4), 0);
        assertEq(input.balanceOf(address(harness)), 1e24 - 100);
        assertEq(input.balanceOf(address(venue)), 100);
        harness.close();
        _assertCleared();
    }

    function testCallbackIdentityNestingAndRecovery() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.enter(address(venue));
        _open(100);
        harness.bind(address(venue));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.enter(address(router));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.enter(address(0));
        assertEq(harness.enter(address(venue)), EXECUTOR);
        assertEq(harness.field(0), StepContext.CALLBACK);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.enter(address(venue));
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.approve(address(input), address(venue), 10);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.close();
        harness.pay(address(input), address(venue), 100);
        harness.leave();
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.leave();
        assertEq(input.balanceOf(address(venue)), 100);
        harness.close();
        _assertCleared();
    }

    function testApprovalRequiresCleanAllowanceAndCanOnlyBeGrantedOnce() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.approve(address(input), address(venue), 1);
        harness.seedApproval(address(input), address(venue), 7);
        _open(100);
        harness.bind(address(venue));
        vm.expectRevert(StepContext.ResidualApproval.selector);
        harness.approve(address(input), address(venue), 60);
        assertEq(input.allowance(address(harness), address(venue)), 7);
        assertEq(harness.field(4), 100);
        assertEq(harness.field(6), 0);
        harness.seedApproval(address(input), address(venue), 0);
        harness.approve(address(input), address(venue), 60);
        assertEq(input.allowance(address(harness), address(venue)), 60);
        assertEq(harness.field(4), 40);
        assertEq(harness.field(6), 1);
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.approve(address(input), address(venue), 1);
        assertEq(input.allowance(address(harness), address(venue)), 60);
        harness.close();
        assertEq(input.allowance(address(harness), address(venue)), 0);
        assertEq(input.balanceOf(address(harness)), 1e24);
        _assertCleared();
    }

    function testCleanupRejectsTokenThatClaimsToClearAllowanceButDoesNot() public {
        StickyApprovalToken sticky = new StickyApprovalToken();
        harness.open(EXECUTOR, address(sticky), address(output), 100, address(router));
        harness.bind(address(venue));
        harness.approve(address(sticky), address(venue), 100);
        sticky.setIgnoreReset(true);
        vm.expectRevert(StepContext.ResidualApproval.selector);
        harness.close();
        // A failed cleanup must roll its transient CLEANUP phase back to SWAP.
        assertEq(harness.field(0), StepContext.SWAP);
        assertEq(harness.field(6), 1);
        assertEq(sticky.allowance(address(harness), address(venue)), 100);
        sticky.setIgnoreReset(false);
        harness.close();
        assertEq(sticky.allowance(address(harness), address(venue)), 0);
        _assertCleared();
    }

    function testIdleCannotLeaveCallbackOrClose() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.leave();
        vm.expectRevert(StepContext.BadStepContext.selector);
        harness.close();
        _assertCleared();
    }

    function testFuzzPartialPaymentsConserveBudgetAcrossCallback(uint96 rawAmount, uint96 rawFirst, bool callback)
        public
    {
        uint256 amount = bound(rawAmount, 1, 1e18);
        uint256 first = bound(rawFirst, 1, amount);
        _open(amount);
        harness.bind(address(venue));
        harness.pay(address(input), address(venue), first);
        assertEq(harness.field(4), amount - first);
        if (callback) harness.enter(address(venue));
        if (amount > first) harness.pay(address(input), address(venue), amount - first);
        vm.expectRevert(StepContext.PaymentBudgetExceeded.selector);
        harness.pay(address(input), address(venue), 1);
        if (callback) harness.leave();
        assertEq(harness.field(4), 0);
        assertEq(input.balanceOf(address(harness)), 1e24 - amount);
        assertEq(input.balanceOf(address(venue)), amount);
        harness.close();
        _assertCleared();
    }
}
