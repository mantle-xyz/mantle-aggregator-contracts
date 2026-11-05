// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {RouterTestBase, B, RouterEngine, ExecutionReceipt} from "../helpers/RouterTestBase.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";

contract EngineCandidateAndSplitBoundaryTest is RouterTestBase {
    function _replace(uint8 candidateLimit) private {
        pause();
        RouterEngine.Limits memory cfg = limits();
        cfg.jitCandidates = candidateLimit;
        engine = new RouterEngine(address(router), registry, cfg);
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        unpause();
    }

    function _maximumCandidates(bool sandbox) private view returns (bytes memory) {
        uint16 id = sandbox ? 2 : 1;
        bytes memory payload = abi.encodePacked(B.candidate(id, address(v), 0), uint8(255));
        for (uint256 i; i < 254; ++i) {
            payload = bytes.concat(payload, B.candidate(id, address(v), 0));
        }
        payload = bytes.concat(payload, B.candidate(id, address(v2), 0), bytes2(uint16(0)));
        return routeFor(address(a), address(b), payload, 1);
    }

    function testFullCandidateIndexRangeSelectsLastWinner() public {
        _replace(255);
        v2.configure(11_000, 11_000);
        for (uint256 mode; mode < 2; ++mode) {
            bytes memory route = _maximumCandidates(mode == 1);
            vm.recordLogs();
            ExecutionReceipt memory receipt = run(route, 1000, 1100);
            assertEq(receipt.netAmountOut, 1100);
            assertEq(v.calls(), 0);
            assertEq(v2.calls(), mode + 1);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bool found;
            for (uint256 i; i < logs.length; ++i) {
                if (
                    logs[i].emitter == address(engine)
                        && logs[i].topics[0] == keccak256("HopExecuted(uint16,uint8,uint16,uint256,uint256)")
                ) {
                    (uint16 instructionIndex, uint8 winner, uint16 adapter, uint256 input, uint256 output) =
                        abi.decode(logs[i].data, (uint16, uint8, uint16, uint256, uint256));
                    assertEq(instructionIndex, 0);
                    assertEq(winner, 255);
                    assertEq(adapter, mode == 1 ? 2 : 1);
                    assertEq(input, 1000);
                    assertEq(output, 1100);
                    found = true;
                }
            }
            assertTrue(found);
        }
    }

    function testMaximumEncodedCandidateCountRejectsAtLowerConfiguredLimit() public {
        _replace(254);
        uint256 beforeUser = a.balanceOf(user);
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        run(_maximumCandidates(false), 1000, 1);
        assertEq(a.balanceOf(user), beforeUser);
        assertEq(a.balanceOf(address(engine)), 0);
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 0);
    }

    function testFuzzLargeSplitPreservesExactRemainderAndDust(uint256 raw, uint16 part) public {
        uint256 amount = bound(raw, 1, type(uint256).max / 16);
        uint16 bps = uint16(bound(part, 1, 10_000));
        a.mint(user, amount);
        b.mint(address(v), amount);
        b.mint(address(v2), amount);
        a.mint(address(engine), 17);
        b.mint(address(engine), 19);
        a.mint(address(router), 23);
        b.mint(address(router), 29);
        bytes[] memory instructions = new bytes[](2);
        instructions[0] = B.single(0, 0, 1, bps, 1, B.candidate(1, address(v), 0));
        instructions[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 1));
        uint256 userBefore = a.balanceOf(user);
        ExecutionReceipt memory receipt =
            run(B.route(tokens2(address(a), address(b)), hex"000101", instructions), amount, amount);
        assertEq(receipt.grossAmountOut, amount);
        assertEq(a.balanceOf(user), userBefore - amount);
        assertEq(b.balanceOf(recipient), amount);
        assertEq(a.balanceOf(address(engine)), 17);
        assertEq(b.balanceOf(address(engine)), 19);
        assertEq(a.balanceOf(address(router)), 23);
        assertEq(b.balanceOf(address(router)), 29);
        assertEq(a.allowance(address(engine), address(v2)), 0);
    }
}
