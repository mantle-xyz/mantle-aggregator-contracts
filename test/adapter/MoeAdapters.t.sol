// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Token} from "../helpers/Mocks.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {
    AdapterHarness,
    ClassicFactoryFixture,
    ClassicPairFixture,
    LBFactoryFixture,
    LBPairFixture
} from "./AdapterFixtures.sol";

contract MoeAdaptersTest is Test {
    Token internal a;
    Token internal b;
    AdapterHarness internal engine;
    ClassicFactoryFixture internal cf;
    ClassicPairFixture internal cp;
    MoeClassicExecutor internal ce;
    MoeClassicQuoter internal cq;
    LBFactoryFixture internal lf;
    LBPairFixture internal lp;
    MoeLBExecutor internal le;
    MoeLBQuoter internal lq;

    function setUp() public {
        a = new Token("A");
        b = new Token("B");
        engine = new AdapterHarness();
        cf = new ClassicFactoryFixture();
        cp = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(cp));
        ce = new MoeClassicExecutor(address(cf));
        cq = new MoeClassicQuoter(address(cf));
        lf = new LBFactoryFixture();
        // Deliberately reverse address order: LB X/Y need not follow sorted token order.
        lp = new LBPairFixture(address(b), address(a), 20);
        lf.setPair(20, address(lp), false);
        le = new MoeLBExecutor(address(lf));
        lq = new MoeLBQuoter(address(lf));
        a.mint(address(cp), 1e24);
        b.mint(address(cp), 2e24);
        cp.sync();
        a.mint(address(lp), 1e24);
        b.mint(address(lp), 2e24);
        lp.sync();
        a.mint(address(engine), 1e22);
        b.mint(address(engine), 1e22);
    }

    function testClassicQuoteAndExecutionBothDirections() public {
        for (uint256 i; i < 2; ++i) {
            (address input, address output) = i == 0 ? (address(a), address(b)) : (address(b), address(a));
            uint256 quoted = cq.quoteExactIn(input, output, 1e18, "");
            uint256 actual = engine.execute(address(ce), input, output, 1e18, "");
            assertEq(actual, quoted);
            assertTrue(engine.contextClosed());
        }
    }

    function testFuzzClassicFormulaAndDust(uint96 raw, bool reverse) public {
        uint256 amount = bound(raw, 1e6, 1e21);
        (Token input, Token output) = reverse ? (b, a) : (a, b);
        uint256 reserveIn = input.balanceOf(address(cp));
        uint256 reserveOut = output.balanceOf(address(cp));
        uint256 expected = amount * 997 * reserveOut / (reserveIn * 1000 + amount * 997);
        assertEq(cq.quoteExactIn(address(input), address(output), amount, ""), expected);
        uint256 beforeIn = input.balanceOf(address(engine));
        assertEq(engine.execute(address(ce), address(input), address(output), amount, ""), expected);
        assertEq(input.balanceOf(address(engine)), beforeIn - amount);
        assertEq(input.allowance(address(engine), address(cp)), 0);
    }

    function testClassicDonationDoesNotSpendEngineDust() public {
        a.mint(address(cp), 1e18);
        uint256 beforeIn = a.balanceOf(address(engine));
        uint256 quoted = cq.quoteExactIn(address(a), address(b), 1e18, "");
        assertGt(engine.execute(address(ce), address(a), address(b), 1e18, ""), quoted);
        assertEq(a.balanceOf(address(engine)), beforeIn - 1e18);
    }

    function testClassicRejectsPayloadAndMissingOrWrongPair() public {
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(b), 1e18, hex"00");
        vm.expectRevert();
        engine.execute(address(ce), address(a), address(b), 1e18, hex"00");
        cf.setPair(address(0));
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(b), 1e18, "");
        cf.setPair(address(new ClassicPairFixture(address(a), address(new Token("C")))));
        vm.expectRevert();
        engine.execute(address(ce), address(a), address(b), 1e18, "");
    }

    function testClassicRejectsZeroReservesAndInvalidAmounts() public {
        ClassicPairFixture empty = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(empty));
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(b), 1, "");
        cf.setPair(address(cp));
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(a), 1e18, "");
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(b), 0, "");
        vm.expectRevert();
        cq.quoteExactIn(address(a), address(b), type(uint256).max, "");
    }

    function testLBQuoteAndExecutionBothDirections() public {
        for (uint256 i; i < 2; ++i) {
            (address input, address output) = i == 0 ? (address(a), address(b)) : (address(b), address(a));
            uint256 quoted = lq.quoteExactIn(input, output, 1e18, abi.encodePacked(uint16(20)));
            assertEq(engine.execute(address(le), input, output, 1e18, abi.encodePacked(uint16(20))), quoted);
            assertTrue(engine.contextClosed());
        }
    }

    function testLBRejectsPartialQuoteAndSwapRollsBackFunding() public {
        lp.setCapacity(1e17);
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
        uint256 beforeIn = a.balanceOf(address(engine));
        vm.expectRevert();
        engine.execute(address(le), address(a), address(b), 1e18, hex"0014");
        assertEq(a.balanceOf(address(engine)), beforeIn);
        assertTrue(engine.contextClosed());
    }

    function testLBHookFailureIsExecutionFailureNotQuoteFailure() public {
        lp.setHookReverts(true);
        assertGt(lq.quoteExactIn(address(a), address(b), 1e18, hex"0014"), 0);
        vm.expectRevert();
        engine.execute(address(le), address(a), address(b), 1e18, hex"0014");
        assertEq(lp.swaps(), 0);
    }

    function testLBDonationUsesOnlyRequestedEngineInput() public {
        b.mint(address(lp), 1e18);
        uint256 beforeIn = b.balanceOf(address(engine));
        uint256 quote = lq.quoteExactIn(address(b), address(a), 1e18, hex"0014");
        assertGt(engine.execute(address(le), address(b), address(a), 1e18, hex"0014"), quote);
        assertEq(b.balanceOf(address(engine)), beforeIn - 1e18);
    }

    function testRejectsMismatchedSharedExecutionContext() public {
        for (uint8 mode; mode < 5; ++mode) {
            vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
            engine.executeMismatched(address(ce), address(a), address(b), 1e18, "", mode);
            vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
            engine.executeMismatched(address(le), address(a), address(b), 1e18, hex"0014", mode);
        }
    }

    function testLBRejectsIgnoredPairAndWrongBinStep() public {
        lf.setPair(20, address(lp), true);
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
        vm.expectRevert();
        engine.execute(address(le), address(a), address(b), 1e18, hex"0014");
        lf.setPair(20, address(lp), false);
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0015");
        lf.setPair(21, address(lp), false);
        vm.expectRevert();
        engine.execute(address(le), address(a), address(b), 1e18, hex"0015");
    }

    function testLBRejectsWrongTokensAndMissingPair() public {
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(0x123), 1e18, hex"0014");
        lf.setPair(20, address(0), false);
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
    }

    function testLBRejectsOverflowAndPayloadLength() public {
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), uint256(type(uint128).max) + 1, hex"0014");
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 0, hex"0014");
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1, hex"14");
        vm.expectRevert();
        lq.quoteExactIn(address(a), address(b), 1, hex"001400");
        vm.expectRevert();
        engine.execute(address(le), address(a), address(b), 1, hex"001400");
    }

    function testExecutorsRejectDirectCallsAndBadDeployment() public {
        vm.expectRevert();
        ce.swap(address(a), address(b), 1e18, "");
        vm.expectRevert();
        le.swap(address(a), address(b), 1e18, hex"0014");
        vm.expectRevert();
        new MoeClassicExecutor(address(0));
        vm.expectRevert();
        new MoeLBQuoter(address(0));
    }
}
