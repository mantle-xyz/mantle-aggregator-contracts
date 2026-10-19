// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Token} from "../helpers/Mocks.sol";
import {AdapterHarness, ClassicFactoryFixture, ClassicPairFixture} from "./AdapterFixtures.sol";
import {E2EFailureControl, E2EFailingClassicExecutor} from "../e2e/FailureExecutor.sol";

contract E2EFailureExecutorTest is Test {
    function testPostSwapRevertRollsBackThenRecovers() public {
        Token input = new Token("IN");
        Token output = new Token("OUT");
        AdapterHarness engine = new AdapterHarness();
        ClassicFactoryFixture factory = new ClassicFactoryFixture();
        ClassicPairFixture pool = new ClassicPairFixture(address(input), address(output));
        factory.setPair(address(pool));
        input.mint(address(pool), 1e24);
        output.mint(address(pool), 1e24);
        pool.sync();
        input.mint(address(engine), 1e18);
        E2EFailureControl control = new E2EFailureControl(address(this));
        E2EFailingClassicExecutor executor = new E2EFailingClassicExecutor(address(factory), control);
        vm.prank(address(0xBAD));
        vm.expectRevert(bytes("not test owner"));
        control.setArmed(true);
        control.setArmed(true);
        // One pool call in the reverted attempt and one in the successful recovery.
        vm.expectCall(
            address(pool), abi.encodePacked(bytes4(keccak256("swap(uint256,uint256,address,bytes)"))), uint64(2)
        );
        bytes memory reason =
            engine.executeExpectingRevert(address(executor), address(input), address(output), 1e18, "");
        assertEq(reason, abi.encodeWithSelector(E2EFailingClassicExecutor.InjectedExecutionFailure.selector));
        assertEq(input.balanceOf(address(engine)), 1e18);
        assertEq(output.balanceOf(address(engine)), 0);
        assertEq(input.balanceOf(address(pool)), 1e24);
        assertEq(output.balanceOf(address(pool)), 1e24);
        assertTrue(control.armed());
        control.setArmed(false);
        assertGt(engine.execute(address(executor), address(input), address(output), 1e18, ""), 0);
        assertEq(input.balanceOf(address(engine)), 0);
    }
}
