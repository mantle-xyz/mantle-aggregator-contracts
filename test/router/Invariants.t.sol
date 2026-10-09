// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test} from "forge-std/Test.sol";
import {
    RouterTestBase,
    AggregatorRouter,
    RouterEngine,
    SwapRequest,
    ExecutionReceipt,
    B
} from "../helpers/RouterTestBase.sol";
import {Token, VenueMock} from "../helpers/Mocks.sol";

contract TradingHandler is Test {
    AggregatorRouter public immutable router;
    Token public immutable input;
    Token public immutable output;
    VenueMock public immutable first;
    VenueMock public immutable second;
    address public immutable trader;
    address public immutable recipient;
    bytes32 public immutable feePolicy;
    uint256 public spent;
    uint256 public received;
    uint256 public unexpectedFailures;

    constructor(
        AggregatorRouter r,
        Token a,
        Token b,
        VenueMock v,
        VenueMock v2,
        address user,
        address to,
        bytes32 policy
    ) {
        router = r;
        input = a;
        output = b;
        first = v;
        second = v2;
        trader = user;
        recipient = to;
        feePolicy = policy;
    }

    function trade(uint96 raw, uint16 rawBps, uint8 rawMode, bool failFirst) external {
        uint256 amount = bound(raw, 1, 1e20);
        uint16 bps = uint16(bound(rawBps, 1, 10_000));
        uint8 mode = uint8(bound(rawMode, 0, 2));
        first.setSwapBehavior(failFirst, 0);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, bps, 1, B.candidate(1, address(first), mode));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(second), mode));
        address[] memory tokens = new address[](2);
        tokens[0] = address(input);
        tokens[1] = address(output);
        bytes memory route = B.route(tokens, hex"000101", ins);
        SwapRequest memory req = SwapRequest(
            address(input),
            address(output),
            amount,
            amount,
            recipient,
            block.timestamp,
            feePolicy,
            router.executionVersion()
        );
        uint256 beforeInput = input.balanceOf(trader);
        uint256 beforeOutput = output.balanceOf(recipient);
        vm.prank(trader);
        try router.swap(req, route) returns (ExecutionReceipt memory result) {
            spent += amount;
            received += result.netAmountOut;
            assertEq(beforeInput - input.balanceOf(trader), amount);
            assertEq(output.balanceOf(recipient) - beforeOutput, result.netAmountOut);
        } catch {
            if (!failFirst || amount * bps / 10_000 == 0) ++unexpectedFailures;
            assertEq(input.balanceOf(trader), beforeInput);
            assertEq(output.balanceOf(recipient), beforeOutput);
        }
        first.setSwapBehavior(false, 0);
    }
}

contract RouterInvariantTest is RouterTestBase {
    TradingHandler internal handler;

    function setUp() public override {
        super.setUp();
        a.mint(address(engine), 17);
        b.mint(address(engine), 19);
        a.mint(address(router), 23);
        b.mint(address(router), 29);
        handler = new TradingHandler(router, a, b, v, v2, user, recipient, spotHash);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = TradingHandler.trade.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    function invariantConservationAndNoFundingLeaks() public view {
        assertEq(a.balanceOf(user) + handler.spent(), 1e30);
        assertEq(b.balanceOf(recipient), handler.received());
        assertEq(handler.spent(), handler.received());
        assertEq(a.balanceOf(address(engine)), 17);
        assertEq(b.balanceOf(address(engine)), 19);
        assertEq(a.balanceOf(address(router)), 23);
        assertEq(b.balanceOf(address(router)), 29);
    }

    function invariantNoResidualApprovalsOrStickyLocks() public view {
        assertEq(a.allowance(address(engine), address(v)), 0);
        assertEq(a.allowance(address(engine), address(v2)), 0);
        assertEq(handler.unexpectedFailures(), 0);
    }
}
