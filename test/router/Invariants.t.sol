// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    RouterTestBase,
    AggregatorRouter,
    RouterEngine,
    IAdapterRegistry,
    SwapRequest,
    ExecutionReceipt,
    B
} from "../helpers/RouterTestBase.sol";
import {Token, VenueMock, ICallback} from "../helpers/Mocks.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";

/// @dev Mantle PropAMM Venue stand-in: quotes and fills 1:1 from an exact pull, or misbehaves on request.
///      1 pulls one unit less, 2 pulls one unit more than approved, 3 reverts after pulling,
///      4 calls back into the Engine before pulling.
contract PropAmmVenueHarness {
    address public immutable factory = address(0xFAC7);
    uint8 public behavior;

    function setBehavior(uint8 value) external {
        behavior = value;
    }

    function quote(address, address, uint256 amountIn) external pure returns (uint256) {
        return amountIn;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256, address recipient, uint256)
        external
        returns (uint256)
    {
        uint8 mode = behavior;
        if (mode == 4) ICallback(msg.sender).uniswapV3SwapCallback(int256(amountIn), 0, "");
        uint256 pull = mode == 1 ? amountIn - 1 : mode == 2 ? amountIn + 1 : amountIn;
        IERC20(tokenIn).transferFrom(msg.sender, address(this), pull);
        if (mode == 3) revert("venue failed after pull");
        IERC20(tokenOut).transfer(recipient, amountIn);
        return amountIn;
    }
}

contract TradingHandler is Test {
    uint16 public constant PROPAMM_ID = 3;
    AggregatorRouter public immutable router;
    Token public immutable input;
    Token public immutable output;
    VenueMock public immutable first;
    VenueMock public immutable second;
    VenueMock public immutable baseline;
    PropAmmVenueHarness public immutable propVenue;
    address public immutable trader;
    address public immutable recipient;
    bytes32 public immutable feePolicy;
    uint256 public spent;
    uint256 public received;
    uint256 public unexpectedOutcomes;

    constructor(
        AggregatorRouter r,
        Token a,
        Token b,
        VenueMock[3] memory venues,
        PropAmmVenueHarness prop,
        address user,
        address to,
        bytes32 policy
    ) {
        router = r;
        input = a;
        output = b;
        first = venues[0];
        second = venues[1];
        baseline = venues[2];
        propVenue = prop;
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
        if (!_swap(B.route(_tokens(), hex"000101", ins), amount) && (!failFirst || amount * bps / 10_000 == 0)) {
            ++unexpectedOutcomes;
        }
        first.setSwapBehavior(false, 0);
    }

    /// A fixed or JIT hop through the real Mantle PropAMM Executor, the first adapter that pays by an exact
    /// approval the Venue pulls. In the JIT form the baseline quotes 0.9x, so PropAMM wins and executes.
    /// An honest Venue must settle; every misbehaviour must roll the whole swap back.
    function tradePropAmm(uint96 raw, uint8 rawBehavior, bool jit) external {
        uint256 amount = bound(raw, 1, 1e20);
        uint8 behavior = uint8(bound(rawBehavior, 0, 4));
        propVenue.setBehavior(behavior);
        bytes memory prop = abi.encodePacked(PROPAMM_ID, uint16(0));
        bytes memory payload =
            jit ? abi.encodePacked(B.candidate(1, address(baseline), 1), uint8(1), prop, uint16(0)) : prop;
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(jit ? 1 : 0, 0, 0, 0, 1, payload);
        if (_swap(B.route(_tokens(), hex"0001", ins), amount) == (behavior != 0)) ++unexpectedOutcomes;
        propVenue.setBehavior(0);
    }

    function _tokens() private view returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = address(input);
        tokens[1] = address(output);
    }

    function _swap(bytes memory route, uint256 amount) private returns (bool ok) {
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
            ok = true;
        } catch {
            assertEq(input.balanceOf(trader), beforeInput);
            assertEq(output.balanceOf(recipient), beforeOutput);
        }
    }
}

contract RouterInvariantTest is RouterTestBase {
    TradingHandler internal handler;
    PropAmmVenueHarness internal propVenue;

    function setUp() public override {
        super.setUp();
        a.mint(address(engine), 17);
        b.mint(address(engine), 19);
        a.mint(address(router), 23);
        b.mint(address(router), 29);
        propVenue = new PropAmmVenueHarness();
        b.mint(address(propVenue), 1e30);
        MantlePropAmmExecutor propExecutor = new MantlePropAmmExecutor(address(propVenue));
        MantlePropAmmQuoter propQuoter = new MantlePropAmmQuoter(address(propVenue));
        registry.set(
            3,
            IAdapterRegistry.AdapterEntry(
                address(propExecutor),
                address(propQuoter),
                IAdapterRegistry.QuoteMode.STATIC,
                300_000,
                true,
                address(propExecutor).codehash,
                address(propQuoter).codehash,
                bytes32(uint256(1))
            )
        );
        v3.configure(9_000, 10_000);
        handler = new TradingHandler(router, a, b, [v, v2, v3], propVenue, user, recipient, spotHash);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = TradingHandler.trade.selector;
        selectors[1] = TradingHandler.tradePropAmm.selector;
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
        assertEq(a.allowance(address(engine), address(propVenue)), 0);
        assertEq(handler.unexpectedOutcomes(), 0);
    }
}
