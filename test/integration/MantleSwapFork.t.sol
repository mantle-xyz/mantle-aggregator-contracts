// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry, ExecutionReceipt, B} from "../adapter/AdapterTestBase.sol";
import {SwapRequest, FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {IMoeClassicFactory, IMoeLBFactory} from "../../src/adapter/interfaces/IMoe.sol";
import {IV3Factory} from "../../src/adapter/interfaces/IV3.sol";

/// @notice Opt-in end-to-end swaps against pinned Mantle pools, entirely inside a local fork.
/// @dev Only caller funding and historical Router/Engine dust are synthetic; venues are never patched.
contract MantleSwapForkTest is AdapterTestBase {
    uint256 private constant FORK_BLOCK = 101698859;
    address private constant WMNT = 0x78c1b0C915c4FAA5FffA6CAbf0219DA63d7f4cb8;
    address private constant USDC = 0x09Bc4E0D864854c6aFB6eB9A9cdF58aC190D0dF9;
    address private constant USDT = 0x201EBa5CC46D216Ce6DC03F6a759e8E766e956aE;
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address private constant TREASURY = address(0x10004);
    bytes32 private constant HOP_TOPIC = keccak256("HopExecuted(uint16,uint8,uint16,uint256,uint256)");

    struct Venue {
        uint16 id;
        IProtocolQuoter quoter;
        address pool;
        bytes data;
    }

    struct Hop {
        uint16 instruction;
        uint8 candidate;
        uint16 adapter;
        uint256 amountIn;
        uint256 amountOut;
    }

    Venue private classic;
    Venue private agni;
    Venue private fluxion;
    Venue private fusion;
    Venue private lb;

    function setUp() public {
        vm.skip(!vm.envOr("SWAP_FORK", false));
        vm.createSelectFork(vm.envOr("MANTLE_RPC_URL", string("https://rpc.mantle.xyz")), FORK_BLOCK);
        assertEq(block.chainid, 5000);
        assertEq(block.number, FORK_BLOCK);
        _deployStack(WMNT);
        address factory = 0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc;
        classic = _admit(
            address(new MoeClassicExecutor(factory)),
            address(new MoeClassicQuoter(factory)),
            IAdapterRegistry.QuoteMode.STATIC,
            IMoeClassicFactory(factory).getPair(WMNT, USDC),
            ""
        );
        factory = 0xa6630671775c4EA2743840F9A5016dCf2A104054;
        lb = _admit(
            address(new MoeLBExecutor(factory)),
            address(new MoeLBQuoter(factory)),
            IAdapterRegistry.QuoteMode.STATIC,
            IMoeLBFactory(factory).getLBPairInformation(WMNT, USDT, 15).LBPair,
            abi.encodePacked(uint16(15))
        );
        agni = _v3(0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035, "agniSwapCallback(int256,int256,bytes)", 500);
        fluxion = _v3(0xF883162Ed9c7E8EF604214c964c678E40c9B737C, "uniswapV3SwapCallback(int256,int256,bytes)", 3000);
        fusion = _v3(0x530d2766D1988CC1c000C8b7d00334c14B69AD71, "fusionXV3SwapCallback(int256,int256,bytes)", 500);
        address[3] memory tokens = [WMNT, USDC, USDT];
        for (uint256 i; i < tokens.length; ++i) {
            deal(tokens[i], address(engine), 11 + i);
            deal(tokens[i], address(router), 21 + i);
        }
        vm.deal(address(router), 17);
    }

    function testForkMultihopUsesActualIntermediateOutput() public {
        uint256 amount = 1e6;
        uint256 middle = _quote(agni, USDC, WMNT, amount);
        uint256 gross = _quote(lb, WMNT, USDT, middle);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, _payload(agni));
        ins[1] = B.single(0, 1, 0, 0, 2, _payload(lb));
        bytes memory route = B.route(_tokens3(USDC, WMNT, USDT), hex"000102", ins);
        Hop[] memory hops = _checkedSwap(_request(USDC, USDT, amount, gross), route, gross, 0);
        assertEq(hops.length, 2);
        _assertHop(hops[0], 0, 0, agni.id, amount, middle);
        _assertHop(hops[1], 1, 0, lb.id, middle, gross);
    }

    function testForkSplitUsesFrozenInputAndAggregatesTerminalOutputs() public {
        uint256 amount = 1_000_003;
        uint256 first = amount * 3750 / 10_000;
        uint256 firstOut = _quote(agni, USDC, WMNT, first);
        uint256 secondOut = _quote(classic, USDC, WMNT, amount - first);
        bytes[] memory ins = _branches();
        bytes memory route = B.route(_tokens2(USDC, WMNT), hex"000101", ins);
        Hop[] memory hops =
            _checkedSwap(_request(USDC, WMNT, amount, firstOut + secondOut), route, firstOut + secondOut, 0);
        assertEq(hops.length, 2);
        _assertHop(hops[0], 0, 0, agni.id, first, firstOut);
        _assertHop(hops[1], 1, 0, classic.id, amount - first, secondOut);
    }

    function testForkSplitMergeMultihopChargesFeeOnlyOnFinalOutput() public {
        _setFee(25);
        uint256 amount = 1_000_003;
        uint256 first = amount * 3750 / 10_000;
        uint256 firstOut = _quote(agni, USDC, WMNT, first);
        uint256 secondOut = _quote(classic, USDC, WMNT, amount - first);
        uint256 gross = _quote(lb, WMNT, USDT, firstOut + secondOut);
        bytes[] memory ins = new bytes[](3);
        bytes[] memory branches = _branches();
        ins[0] = branches[0];
        ins[1] = branches[1];
        ins[2] = B.merge(0, 3, 0, 0, hex"0102", 4, _payload(lb));
        bytes memory route = B.route(_tokens3(USDC, WMNT, USDT), hex"0001010102", ins);
        Hop[] memory hops = _checkedSwap(_request(USDC, USDT, amount, gross - gross * 25 / 10_000), route, gross, 25);
        assertEq(hops.length, 3);
        _assertHop(hops[0], 0, 0, agni.id, first, firstOut);
        _assertHop(hops[1], 1, 0, classic.id, amount - first, secondOut);
        _assertHop(hops[2], 2, 0, lb.id, firstOut + secondOut, gross);
    }

    function testForkJITSelectsBestLiveQuoteAndOnlyChangesWinnerPool() public {
        uint256 amount = 1e6;
        Venue[4] memory venues = [classic, agni, fluxion, fusion];
        uint256 best;
        uint8 winner;
        bytes32[4] memory beforePools;
        for (uint8 i; i < venues.length; ++i) {
            uint256 quoted = _quote(venues[i], USDC, WMNT, amount);
            if (quoted > best) {
                best = quoted;
                winner = i;
            }
            beforePools[i] = _poolState(venues[i].pool);
        }
        uint256 winnerInputBefore = IERC20(USDC).balanceOf(venues[winner].pool);
        uint256 winnerOutputBefore = IERC20(WMNT).balanceOf(venues[winner].pool);
        bytes memory payload = abi.encodePacked(
            _payload(classic), uint8(3), _payload(agni), _payload(fluxion), _payload(fusion), uint16(0)
        );
        bytes memory route = _single(USDC, WMNT, payload, 1);
        Hop[] memory hops = _checkedSwap(_request(USDC, WMNT, amount, best), route, best, 0);
        assertEq(hops.length, 1);
        _assertHop(hops[0], 0, winner, venues[winner].id, amount, best);
        assertEq(IERC20(USDC).balanceOf(venues[winner].pool), winnerInputBefore + amount);
        assertEq(IERC20(WMNT).balanceOf(venues[winner].pool), winnerOutputBefore - best);
        for (uint256 i; i < venues.length; ++i) {
            if (i == winner) assertTrue(_poolState(venues[i].pool) != beforePools[i], "winner must execute");
            else assertEq(_poolState(venues[i].pool), beforePools[i], "losing quote must not change its pool");
        }
    }

    function testForkFailedRealCandidateKeepsValidBaseline() public {
        uint256 amount = 1e18;
        uint256 gross = _quote(agni, WMNT, USDC, amount);
        // Prove this optional real candidate fails, independently of the adapter fork suite.
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        lb.quoter.quoteExactIn(WMNT, USDC, amount, abi.encodePacked(uint16(25)));
        bytes memory payload =
            abi.encodePacked(_payload(agni), uint8(1), _candidate(lb.id, abi.encodePacked(uint16(25))), uint16(0));
        bytes memory route = _single(WMNT, USDC, payload, 1);
        Hop[] memory hops = _checkedSwap(_request(WMNT, USDC, amount, gross), route, gross, 0);
        assertEq(hops.length, 1);
        _assertHop(hops[0], 0, 0, agni.id, amount, gross);
    }

    function testForkNativeInputWrapsRealWMNTAndSettlesUSDC() public {
        uint256 amount = 1e18;
        uint256 gross = _quote(agni, WMNT, USDC, amount);
        bytes memory route = _single(WMNT, USDC, _payload(agni), 0);
        Hop[] memory hops = _checkedSwap(_request(router.NATIVE(), USDC, amount, gross), route, gross, 0);
        assertEq(hops.length, 1);
        _assertHop(hops[0], 0, 0, agni.id, amount, gross);
    }

    function testForkNativeOutputPaysWrappedFeeAndUnwrapsOnlyNet() public {
        _setFee(25);
        uint256 amount = 1e6;
        uint256 gross = _quote(agni, USDC, WMNT, amount);
        bytes memory route = _single(USDC, WMNT, _payload(agni), 0);
        Hop[] memory hops =
            _checkedSwap(_request(USDC, router.NATIVE(), amount, gross - gross * 25 / 10_000), route, gross, 25);
        assertEq(hops.length, 1);
        _assertHop(hops[0], 0, 0, agni.id, amount, gross);
    }

    function testForkCyclicSwapKeepsFundingSeparateFromReturnedAsset() public {
        uint256 amount = 1e6;
        uint256 middle = _quote(agni, USDC, WMNT, amount);
        uint256 gross = _quote(classic, WMNT, USDC, middle);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, _payload(agni));
        ins[1] = B.single(0, 1, 0, 0, 2, _payload(classic));
        bytes memory route = B.route(_tokens2(USDC, WMNT), hex"000100", ins);
        Hop[] memory hops = _checkedSwap(_request(USDC, USDC, amount, gross), route, gross, 0);
        assertEq(hops.length, 2);
        _assertHop(hops[0], 0, 0, agni.id, amount, middle);
        _assertHop(hops[1], 1, 0, classic.id, middle, gross);
    }

    function testForkFinalMinOutFailureRestoresPoolsFundingAllowanceAndFees() public {
        _setFee(25);
        uint256 amount = 1e6;
        uint256 middle = _quote(agni, USDC, WMNT, amount);
        uint256 gross = _quote(lb, WMNT, USDT, middle);
        uint256 net = gross - gross * 25 / 10_000;
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, _payload(agni));
        ins[1] = B.single(0, 1, 0, 0, 2, _payload(lb));
        bytes memory route = B.route(_tokens3(USDC, WMNT, USDT), hex"000102", ins);
        SwapRequest memory req = _request(USDC, USDT, amount, net + 1);
        bytes32 beforeState = _systemState();
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, net, net + 1));
        _callSwap(req, route);
        assertEq(_systemState(), beforeState, "late settlement failure must revert every prior hop and transfer");
        // A second call in this same transaction must not inherit a payment or callback context.
        req.minAmountOut = net;
        Hop[] memory hops = _checkedSwap(req, route, gross, 25);
        assertEq(hops.length, 2);
    }

    function testForkDisabledCandidateRejectsBeforeAnyPoolExecution() public {
        bytes memory payload = abi.encodePacked(_payload(classic), uint8(1), _payload(agni), uint16(0));
        bytes memory route = _single(USDC, WMNT, payload, 1);
        SwapRequest memory req = _request(USDC, WMNT, 1e6, 0);
        vm.prank(GUARDIAN);
        registry.disableAdapter(agni.id);
        bytes32 beforeState = _systemState();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, agni.id));
        _callSwap(req, route);
        assertEq(_systemState(), beforeState);
    }

    function _admit(address executor, address quoter, IAdapterRegistry.QuoteMode mode, address pool, bytes memory data)
        private
        returns (Venue memory)
    {
        assertGt(pool.code.length, 0, "pinned canonical pool must exist");
        return Venue(_register(executor, quoter, mode), IProtocolQuoter(quoter), pool, data);
    }

    function _v3(address factory, string memory signature, uint24 fee) private returns (Venue memory) {
        bytes4 selector = bytes4(keccak256(bytes(signature)));
        return _admit(
            address(new V3Executor(factory, selector)),
            address(new V3Quoter(factory, selector)),
            IAdapterRegistry.QuoteMode.SANDBOX_CALL,
            IV3Factory(factory).getPool(WMNT, USDC, fee),
            abi.encodePacked(fee)
        );
    }

    function _setFee(uint16 bps) private {
        vm.startPrank(address(timelock));
        spot = router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, bps, TREASURY));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spot);
        vm.stopPrank();
    }

    function _quote(Venue memory venue, address input, address output, uint256 amount)
        private
        returns (uint256 quoted)
    {
        bytes32 beforeState = _poolState(venue.pool);
        quoted = venue.quoter.quoteExactIn(input, output, amount, venue.data);
        assertGt(quoted, 0, "pinned route must have executable depth");
        assertEq(_poolState(venue.pool), beforeState, "quote must roll back optimistic pool changes");
    }

    function _payload(Venue memory venue) private pure returns (bytes memory) {
        return _candidate(venue.id, venue.data);
    }

    function _branches() private view returns (bytes[] memory ins) {
        ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 3750, 1, _payload(agni));
        ins[1] = B.single(0, 0, 2, 0, 2, _payload(classic));
    }

    function _single(address input, address output, bytes memory payload, uint8 opcode)
        private
        pure
        returns (bytes memory)
    {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(opcode, 0, 0, 0, 1, payload);
        return B.route(_tokens2(input, output), hex"0001", ins);
    }

    function _tokens2(address a, address b) private pure returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = a;
        tokens[1] = b;
    }

    function _tokens3(address a, address b, address c) private pure returns (address[] memory tokens) {
        tokens = new address[](3);
        tokens[0] = a;
        tokens[1] = b;
        tokens[2] = c;
    }

    function _request(address input, address output, uint256 amount, uint256 minimum)
        private
        returns (SwapRequest memory)
    {
        if (input == router.NATIVE()) {
            vm.deal(USER, amount + 31);
        } else {
            deal(input, USER, amount + 31);
            vm.prank(USER);
            IERC20(input).approve(address(router), amount);
        }
        return
            SwapRequest(
                input, output, amount, minimum, RECIPIENT, block.timestamp + 60, spot, router.executionVersion()
            );
    }

    function _callSwap(SwapRequest memory req, bytes memory route) private returns (ExecutionReceipt memory) {
        uint256 value = req.tokenIn == NATIVE ? req.amountIn : 0;
        vm.prank(USER);
        return router.swap{value: value}(req, route);
    }

    function _checkedSwap(SwapRequest memory req, bytes memory route, uint256 gross, uint16 feeBps)
        private
        returns (Hop[] memory hops)
    {
        address[3] memory tokens = [WMNT, USDC, USDT];
        uint256[3] memory userBefore;
        uint256[3] memory recipientBefore;
        uint256[3] memory treasuryBefore;
        for (uint256 i; i < tokens.length; ++i) {
            userBefore[i] = IERC20(tokens[i]).balanceOf(USER);
            recipientBefore[i] = IERC20(tokens[i]).balanceOf(RECIPIENT);
            treasuryBefore[i] = IERC20(tokens[i]).balanceOf(TREASURY);
        }
        uint256 nativeUserBefore = USER.balance;
        uint256 nativeRecipientBefore = RECIPIENT.balance;
        uint256 fee = gross * feeBps / 10_000;
        uint256 net = gross - fee;
        address feeToken = req.tokenOut == router.NATIVE() ? WMNT : req.tokenOut;
        vm.recordLogs();
        ExecutionReceipt memory receipt = _callSwap(req, route);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(
            abi.encode(receipt),
            abi.encode(
                ExecutionReceipt(
                    req.expectedExecutionVersion,
                    keccak256(route),
                    USER,
                    RECIPIENT,
                    req.tokenIn,
                    req.tokenOut,
                    req.amountIn,
                    spot,
                    feeToken,
                    gross,
                    fee,
                    net
                )
            ),
            "receipt must match actual settlement"
        );
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(IERC20(tokens[i]).balanceOf(USER), userBefore[i] - (req.tokenIn == tokens[i] ? req.amountIn : 0));
            assertEq(IERC20(tokens[i]).balanceOf(RECIPIENT), recipientBefore[i] + (req.tokenOut == tokens[i] ? net : 0));
            assertEq(IERC20(tokens[i]).balanceOf(TREASURY), treasuryBefore[i] + (feeToken == tokens[i] ? fee : 0));
            assertEq(IERC20(tokens[i]).balanceOf(address(engine)), 11 + i, "Engine must preserve historical dust");
            assertEq(IERC20(tokens[i]).balanceOf(address(router)), 21 + i, "Router must preserve historical dust");
        }
        assertEq(USER.balance, nativeUserBefore - (req.tokenIn == router.NATIVE() ? req.amountIn : 0));
        assertEq(RECIPIENT.balance, nativeRecipientBefore + (req.tokenOut == router.NATIVE() ? net : 0));
        assertEq(address(router).balance, 17);
        assertEq(address(engine).balance, 0);
        if (req.tokenIn != router.NATIVE()) assertEq(IERC20(req.tokenIn).allowance(USER, address(router)), 0);
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (_isHop(logs[i])) ++count;
        }
        hops = new Hop[](count);
        uint256 cursor;
        for (uint256 i; i < logs.length; ++i) {
            if (_isHop(logs[i])) hops[cursor++] = abi.decode(logs[i].data, (Hop));
        }
    }

    function _isHop(Vm.Log memory entry) private view returns (bool) {
        return entry.emitter == address(engine) && entry.topics.length == 1 && entry.topics[0] == HOP_TOPIC;
    }

    function _assertHop(Hop memory hop, uint16 position, uint8 candidate, uint16 adapter, uint256 input, uint256 output)
        private
        pure
    {
        assertEq(abi.encode(hop), abi.encode(Hop(position, candidate, adapter, input, output)));
    }

    function _poolState(address pool) private view returns (bytes32) {
        // Preserve both pool balances and protocol-specific price/reserve state. Unsupported getters
        // contribute their deterministic failed-call response; no storage slot assumptions are needed.
        (bool reserveOK, bytes memory reserves) = pool.staticcall(abi.encodeWithSignature("getReserves()"));
        (bool priceOK, bytes memory price) = pool.staticcall(abi.encodeWithSignature("slot0()"));
        (bool binOK, bytes memory bin) = pool.staticcall(abi.encodeWithSignature("getActiveId()"));
        return keccak256(
            abi.encode(
                IERC20(WMNT).balanceOf(pool),
                IERC20(USDC).balanceOf(pool),
                IERC20(USDT).balanceOf(pool),
                reserveOK,
                reserves,
                priceOK,
                price,
                binOK,
                bin
            )
        );
    }

    function _systemState() private view returns (bytes32 state) {
        state = keccak256(
            abi.encode(
                _poolState(classic.pool),
                _poolState(agni.pool),
                _poolState(fluxion.pool),
                _poolState(fusion.pool),
                _poolState(lb.pool)
            )
        );
        address[3] memory tokens = [WMNT, USDC, USDT];
        address[5] memory accounts = [USER, RECIPIENT, TREASURY, address(router), address(engine)];
        for (uint256 i; i < accounts.length; ++i) {
            state = keccak256(abi.encode(state, accounts[i].balance));
            for (uint256 j; j < tokens.length; ++j) {
                state = keccak256(
                    abi.encode(
                        state,
                        IERC20(tokens[j]).balanceOf(accounts[i]),
                        IERC20(tokens[j]).allowance(USER, address(router))
                    )
                );
            }
        }
    }
}
