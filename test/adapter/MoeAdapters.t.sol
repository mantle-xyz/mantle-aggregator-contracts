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
            (uint256 actual, uint256 remaining) = engine.executeAndInspect(address(ce), input, output, 1e18, "");
            assertEq(actual, quoted);
            assertEq(remaining, 0);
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

    function testClassicRejectsPayloadAndMissingPair() public {
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        cq.quoteExactIn(address(a), address(b), 1e18, hex"00");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        engine.execute(address(ce), address(a), address(b), 1e18, hex"00");
        cf.setPair(address(0));
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        cq.quoteExactIn(address(a), address(b), 1e18, "");
    }

    /// @dev The wrong pair is funded, so only the token venue check can reject it.
    function testClassicRejectsFundedPairWithWrongTokens() public {
        Token c = new Token("C");
        ClassicPairFixture wrong = new ClassicPairFixture(address(a), address(c));
        a.mint(address(wrong), 1e24);
        c.mint(address(wrong), 1e24);
        wrong.sync();
        cf.setPair(address(wrong));
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        cq.quoteExactIn(address(a), address(b), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        engine.execute(address(ce), address(a), address(b), 1e18, "");
    }

    function testClassicRejectsZeroReservesAndInvalidAmounts() public {
        ClassicPairFixture empty = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(empty));
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        cq.quoteExactIn(address(a), address(b), 1, "");
        cf.setPair(address(cp));
        vm.expectRevert(AdapterBase.InvalidTokens.selector);
        cq.quoteExactIn(address(a), address(a), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        cq.quoteExactIn(address(a), address(b), 0, "");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        cq.quoteExactIn(address(a), address(b), type(uint256).max, "");
    }

    /// @dev A pair with no input reserve must not quote its whole output reserve.
    function testClassicRejectsOneSidedReservePair() public {
        ClassicPairFixture pair = new ClassicPairFixture(address(a), address(b));
        b.mint(address(pair), 1e24);
        pair.sync();
        cf.setPair(address(pair));
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        cq.quoteExactIn(address(a), address(b), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        engine.execute(address(ce), address(a), address(b), 1e18, "");
    }

    /// @dev The fixture prices X and Y asymmetrically, so a quote for the wrong direction mismatches.
    function testLBQuoteAndExecutionBothDirections() public {
        for (uint256 i; i < 2; ++i) {
            // Y is token a and X is token b: a -> b swaps Y for X.
            (address input, address output, uint256 expected) =
                i == 0 ? (address(a), address(b), 4995e14) : (address(b), address(a), 999e15);
            uint256 quoted = lq.quoteExactIn(input, output, 1e18, abi.encodePacked(uint16(20)));
            assertEq(quoted, expected);
            (uint256 actual, uint256 remaining) =
                engine.executeAndInspect(address(le), input, output, 1e18, abi.encodePacked(uint16(20)));
            assertEq(actual, quoted);
            assertEq(remaining, 0);
        }
    }

    function testLBRejectsZeroOutputButAcceptsSmallestPositiveOutput() public {
        // Y -> X rounds one input unit down to zero despite consuming the full input.
        (uint128 left, uint128 out,) = lp.getSwapOut(1, false);
        assertEq(left, 0);
        assertEq(out, 0);
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        lq.quoteExactIn(address(a), address(b), 1, hex"0014");

        assertEq(lq.quoteExactIn(address(a), address(b), 2, hex"0014"), 1);
        assertEq(lq.quoteExactIn(address(b), address(a), 1, hex"0014"), 1);
    }

    function testLBRejectsPartialQuoteAndSwap() public {
        lp.setCapacity(1e17);
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
        bytes memory reason = engine.executeExpectingRevert(address(le), address(a), address(b), 1e18, hex"0014");
        assertEq(reason, abi.encodeWithSignature("Error(string)", "insufficient depth"));
    }

    function testLBHookFailureIsExecutionFailureNotQuoteFailure() public {
        lp.setHookReverts(true);
        assertGt(lq.quoteExactIn(address(a), address(b), 1e18, hex"0014"), 0);
        vm.expectRevert(bytes("hook rejected"));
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
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        engine.execute(address(le), address(a), address(b), 1e18, hex"0014");
        lf.setPair(20, address(lp), false);
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0015");
        lf.setPair(21, address(lp), false);
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        engine.execute(address(le), address(a), address(b), 1e18, hex"0015");
    }

    function testLBRejectsWrongTokensAndMissingPair() public {
        vm.expectRevert(AdapterBase.InvalidTokens.selector);
        lq.quoteExactIn(address(a), address(0x123), 1e18, hex"0014");
        lf.setPair(20, address(0), false);
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        lq.quoteExactIn(address(a), address(b), 1e18, hex"0014");
    }

    function testLBRejectsOverflowAndPayloadLength() public {
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        lq.quoteExactIn(address(a), address(b), uint256(type(uint128).max) + 1, hex"0014");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        lq.quoteExactIn(address(a), address(b), 0, hex"0014");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        lq.quoteExactIn(address(a), address(b), 1, hex"14");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        lq.quoteExactIn(address(a), address(b), 1, hex"001400");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        engine.execute(address(le), address(a), address(b), 1, hex"001400");
    }

    function testExecutorsRejectDirectCallsAndBadDeployment() public {
        vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
        ce.swap(address(a), address(b), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
        le.swap(address(a), address(b), 1e18, hex"0014");
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MoeClassicExecutor(address(0));
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MoeLBQuoter(address(0));
    }

    function testLBRejectsMissingFactoryCode() public {
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MoeLBQuoter(address(0));
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MoeLBExecutor(address(0xBEEF));
    }

    function testLBRejectsMalformedBinStepBeforeSpendingFunds() public {
        bytes[4] memory payloads = [bytes(""), hex"14", hex"000014", hex"0000"];
        uint256 beforeInput = a.balanceOf(address(engine));
        uint256 beforePool = a.balanceOf(address(lp));
        for (uint256 i; i < payloads.length; ++i) {
            vm.expectRevert(AdapterBase.InvalidPayload.selector);
            lq.quoteExactIn(address(a), address(b), 1e18, payloads[i]);
            vm.expectRevert(AdapterBase.InvalidPayload.selector);
            engine.execute(address(le), address(a), address(b), 1e18, payloads[i]);
            assertEq(a.balanceOf(address(engine)), beforeInput);
            assertEq(a.balanceOf(address(lp)), beforePool);
        }
        assertGt(engine.execute(address(le), address(a), address(b), 1e18, hex"0014"), 0);
    }

    function testClassicRejectsRoundedZeroOutputAndRecovers() public {
        uint256 beforeInput = b.balanceOf(address(engine));
        uint256 beforePool = b.balanceOf(address(cp));
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        cq.quoteExactIn(address(b), address(a), 1, "");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        engine.execute(address(ce), address(b), address(a), 1, "");
        assertEq(b.balanceOf(address(engine)), beforeInput);
        assertEq(b.balanceOf(address(cp)), beforePool);
        assertGt(engine.execute(address(ce), address(b), address(a), 3, ""), 0);
    }

    function testClassicDonationCannotOverflowPostSwapReserve() public {
        a.mint(address(cp), type(uint112).max - a.balanceOf(address(cp)));
        uint256 beforeInput = a.balanceOf(address(engine));
        uint256 beforeOutput = b.balanceOf(address(engine));
        // Nominal input fits the saved reserve, but input plus the donation does not.
        assertGt(cq.quoteExactIn(address(a), address(b), 1e18, ""), 0);
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        engine.execute(address(ce), address(a), address(b), 1e18, "");
        assertEq(a.balanceOf(address(cp)), type(uint112).max);
        assertEq(a.balanceOf(address(engine)), beforeInput);
        assertEq(b.balanceOf(address(engine)), beforeOutput);
    }
}
