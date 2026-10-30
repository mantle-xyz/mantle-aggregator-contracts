// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, B, SwapRequest, ExecutionReceipt} from "../helpers/RouterTestBase.sol";

/// @notice A payer may name itself as the recipient. Its balance must then move by exactly one combined delta,
///         the input it paid and the net output it received, with the fee going only to the treasury.
contract RouterActorOverlapTest is RouterTestBase {
    uint256 private constant AMOUNT = 10_000;
    uint256 private constant FEE = 25; // 25 bps of a 1:1 fill
    uint256 private constant NET = AMOUNT - FEE;

    function setUp() public override {
        super.setUp();
        setSpotFee(25);
        preparedVersion = router.executionVersion();
        // Historical balances make accidental consumption observable.
        a.mint(address(router), 17);
        a.mint(address(engine), 19);
        b.mint(address(router), 23);
        b.mint(address(engine), 29);
        vm.deal(address(router), 31);
        wrapped.deposit{value: 37}();
        wrapped.transfer(address(engine), 37);
    }

    function testPayerAsRecipientSettlesWithOneCombinedDelta() public {
        SwapRequest memory req = _toSelf(address(a), address(b));
        uint256 aBefore = a.balanceOf(user);
        uint256 bBefore = b.balanceOf(user);
        vm.prank(user);
        ExecutionReceipt memory r = router.swap(req, fixedRoute(1));
        assertEq(r.payer, user);
        assertEq(r.recipient, user);
        assertEq(r.netAmountOut, NET);
        assertEq(aBefore - a.balanceOf(user), AMOUNT);
        assertEq(b.balanceOf(user) - bBefore, NET);
        assertEq(b.balanceOf(treasury), FEE);
        _assertDust();
    }

    /// The input and the output are the same token, so the payer's single balance first falls by the input and
    /// then rises by the net output. The Router checks the debit before any payout, so neither is double counted.
    function testSameAssetRoundTripBackToThePayer() public {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 1));
        ins[1] = B.single(0, 1, 0, 0, 2, B.candidate(1, address(v2), 1));
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"000100", ins);
        SwapRequest memory req = _toSelf(address(a), address(a));
        uint256 before = a.balanceOf(user);
        vm.prank(user);
        ExecutionReceipt memory r = router.swap(req, route);
        assertEq(r.grossAmountOut, AMOUNT);
        assertEq(r.netAmountOut, NET);
        assertEq(before - a.balanceOf(user), FEE, "the payer only loses the fee");
        assertEq(a.balanceOf(treasury), FEE);
        _assertDust();
    }

    function testNativeOutputBackToThePayer() public {
        SwapRequest memory req = _toSelf(address(a), router.NATIVE());
        uint256 aBefore = a.balanceOf(user);
        uint256 nativeBefore = user.balance;
        vm.prank(user);
        ExecutionReceipt memory r =
            router.swap(req, routeFor(address(a), address(wrapped), B.candidate(1, address(v), 1), 0));
        assertEq(r.netAmountOut, NET);
        assertEq(aBefore - a.balanceOf(user), AMOUNT);
        assertEq(user.balance - nativeBefore, NET);
        assertEq(wrapped.balanceOf(treasury), FEE);
        _assertDust();
    }

    function testNativeRoundTripBackToThePayer() public {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 1));
        ins[1] = B.single(0, 1, 0, 0, 2, B.candidate(1, address(v2), 1));
        bytes memory route = B.route(tokens2(address(wrapped), address(b)), hex"000100", ins);
        SwapRequest memory req = _toSelf(router.NATIVE(), router.NATIVE());
        uint256 before = user.balance;
        vm.prank(user);
        ExecutionReceipt memory r = router.swap{value: AMOUNT}(req, route);
        assertEq(r.netAmountOut, NET);
        assertEq(before - user.balance, FEE, "the payer only loses the fee");
        assertEq(wrapped.balanceOf(treasury), FEE);
        _assertDust();
    }

    function _toSelf(address input, address output) private view returns (SwapRequest memory req) {
        req = swapReq(input, output, AMOUNT, NET);
        req.recipient = user;
    }

    function _assertDust() private view {
        assertEq(a.balanceOf(address(router)), 17);
        assertEq(a.balanceOf(address(engine)), 19);
        assertEq(b.balanceOf(address(router)), 23);
        assertEq(b.balanceOf(address(engine)), 29);
        assertEq(address(router).balance, 31);
        assertEq(wrapped.balanceOf(address(engine)), 37);
        assertEq(wrapped.balanceOf(address(router)), 0);
        assertFalse(router.executionActive());
    }
}
