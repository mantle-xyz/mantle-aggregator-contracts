// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, RouterEngine, SwapRequest, ExecutionReceipt, IERC20, B} from "../helpers/RouterTestBase.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";

contract EngineMergeLimitTest is RouterTestBase {
    function testFiveWayMergeExecutesAtConfiguredLimit() public {
        _setMergeLimit(5);
        _seedDust();
        uint256 amount = 1001;
        uint256 userBefore = a.balanceOf(user);
        uint256 recipientBefore = c.balanceOf(recipient);
        bytes memory route = _mergeRoute(5);
        SwapRequest memory request = swapReq(address(a), address(c), amount, amount);

        vm.prank(user);
        ExecutionReceipt memory result = router.swap(request, route);

        assertEq(result.grossAmountOut, amount);
        assertEq(result.netAmountOut, amount);
        assertEq(result.feeAmount, 0);
        assertEq(a.balanceOf(user), userBefore - amount);
        assertEq(c.balanceOf(recipient), recipientBefore + amount);
        assertEq(v.calls(), 5);
        assertEq(v.lastInput(), 601, "the last branch consumes the rounding remainder");
        assertEq(v2.calls(), 1);
        assertEq(v2.lastInput(), amount, "the merge consumes all five branch outputs");
        assertEq(a.balanceOf(address(v)), 1e30 + amount);
        assertEq(b.balanceOf(address(v)), 1e30 - amount);
        assertEq(b.balanceOf(address(v2)), 1e30 + amount);
        assertEq(c.balanceOf(address(v2)), 1e30 - amount);
        assertEq(a.balanceOf(address(router)), 3);
        assertEq(b.balanceOf(address(router)), 5);
        assertEq(c.balanceOf(address(router)), 7);
        assertEq(a.balanceOf(address(engine)), 7);
        assertEq(b.balanceOf(address(engine)), 11);
        assertEq(c.balanceOf(address(engine)), 13);
        assertEq(a.allowance(address(engine), address(v)), 0);
        assertEq(b.allowance(address(engine), address(v2)), 0);
    }

    function testFiveWayMergeAboveLimitFourRollsBackFunding() public {
        _assertMergeRejected(5, 4);
    }

    function testSixWayMergeAboveLimitFiveRollsBackFunding() public {
        _assertMergeRejected(6, 5);
    }

    function _assertMergeRejected(uint8 count, uint8 cap) private {
        _setMergeLimit(cap);
        _seedDust();
        uint256 amount = 1001;
        vm.prank(user);
        a.approve(address(router), amount);
        bytes memory route = _mergeRoute(count);
        SwapRequest memory request = swapReq(address(a), address(c), amount, amount);
        bytes32 beforeFunds = _fundsHash();

        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        vm.prank(user);
        router.swap(request, route);

        assertEq(_fundsHash(), beforeFunds, "all balances and the funding allowance must roll back");
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 0);
    }

    function _setMergeLimit(uint8 cap) private {
        pause();
        RouterEngine.Limits memory configured = limits();
        configured.mergeInputs = cap;
        engine = new RouterEngine(address(router), registry, configured);
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        unpause();
    }

    function _mergeRoute(uint8 count) private view returns (bytes memory) {
        address[] memory tokens = new address[](3);
        tokens[0] = address(a);
        tokens[1] = address(b);
        tokens[2] = address(c);
        bytes memory slots = new bytes(uint256(count) + 3);
        bytes memory members = new bytes(count);
        bytes[] memory instructions = new bytes[](uint256(count) + 1);
        bytes memory payload = B.candidate(1, address(v), 0);
        for (uint8 i; i < count; ++i) {
            uint8 output = i + 1;
            slots[output] = bytes1(uint8(1));
            members[i] = bytes1(output);
            instructions[i] =
                i + 1 == count ? B.single(0, 0, 2, 0, output, payload) : B.single(0, 0, 1, 1000, output, payload);
        }
        slots[count + 1] = bytes1(uint8(1));
        slots[count + 2] = bytes1(uint8(2));
        instructions[count] = B.merge(0, count + 1, 0, 0, members, count + 2, B.candidate(1, address(v2), 0));
        return B.route(tokens, slots, instructions);
    }

    function _seedDust() private {
        a.mint(address(router), 3);
        b.mint(address(router), 5);
        c.mint(address(router), 7);
        a.mint(address(engine), 7);
        b.mint(address(engine), 11);
        c.mint(address(engine), 13);
    }

    function _fundsHash() private view returns (bytes32) {
        address[3] memory tokens = [address(a), address(b), address(c)];
        address[7] memory holders =
            [user, recipient, treasury, address(router), address(engine), address(v), address(v2)];
        uint256[21] memory balances;
        for (uint256 i; i < tokens.length; ++i) {
            for (uint256 j; j < holders.length; ++j) {
                balances[i * holders.length + j] = IERC20(tokens[i]).balanceOf(holders[j]);
            }
        }
        return keccak256(abi.encode(balances, a.allowance(user, address(router))));
    }
}
