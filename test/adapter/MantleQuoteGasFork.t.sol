// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry, ExecutionReceipt, SwapRequest} from "./AdapterTestBase.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";
import {IMoeClassicFactory, IMoeLBFactory} from "../../src/adapter/interfaces/IMoe.sol";
import {IV3Factory} from "../../src/adapter/interfaces/IV3.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";

/// @dev Explicit GAS_FORK opt-in. No broadcast; every swap occurs in the local fork EVM.
///      Reports describe the sampled pools and amounts, never a worst-case bound for an entire protocol.
contract MantleQuoteGasForkTest is AdapterTestBase {
    uint256 private constant DEFAULT_BLOCK = 101698859;
    bytes32 private constant DEFAULT_HASH = 0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f;
    uint32 private constant PROBE_GAS = 2_000_000;
    uint32 private constant RETRY_GAS = 30_000_000;
    uint32 private constant QUOTE_GAS_CEILING = 20_000_000;
    address private constant WMNT = 0x78c1b0C915c4FAA5FffA6CAbf0219DA63d7f4cb8;
    address private constant USDC = 0x09Bc4E0D864854c6aFB6eB9A9cdF58aC190D0dF9;
    address private constant USDT = 0x201EBa5CC46D216Ce6DC03F6a759e8E766e956aE;

    struct Venue {
        string name;
        address factory;
        address executor;
        address quoter;
        IAdapterRegistry.QuoteMode mode;
        bytes data;
    }

    struct Sample {
        address pool;
        address input;
        address output;
        uint256 amount;
        bool probeSuccess;
        uint256 probeGas;
        bytes4 probeSelector;
        bool success;
        uint256 gasUsed;
        bytes4 selector;
        uint256 amountOut;
        bool gasLimited;
        bool cappedSuccess;
        uint256 cappedGasUsed;
        bytes4 cappedReturnSelector;
        bool jitVerified;
        uint256 jitGas;
    }

    function testGasMoeClassic() public {
        _fork();
        address f = 0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc;
        _calibrate(
            Venue(
                "MOE_CLASSIC",
                f,
                address(new MoeClassicExecutor(f)),
                address(new MoeClassicQuoter(f)),
                IAdapterRegistry.QuoteMode.STATIC,
                ""
            ),
            USDC,
            false
        );
    }

    function testGasMoeLB() public {
        _fork();
        address f = 0xa6630671775c4EA2743840F9A5016dCf2A104054;
        _calibrate(
            Venue(
                "MOE_LB",
                f,
                address(new MoeLBExecutor(f)),
                address(new MoeLBQuoter(f)),
                IAdapterRegistry.QuoteMode.STATIC,
                abi.encodePacked(uint16(15))
            ),
            USDT,
            false
        );
    }

    function testGasAgni() public {
        _fork();
        _v3("AGNI", 0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035, "agniSwapCallback(int256,int256,bytes)", 500, false);
    }

    function testGasFluxion() public {
        _fork();
        _v3(
            "FLUXION",
            0xF883162Ed9c7E8EF604214c964c678E40c9B737C,
            "uniswapV3SwapCallback(int256,int256,bytes)",
            3000,
            false
        );
    }

    function testGasOku() public {
        _fork();
        _v3(
            "OKU", 0x0d922Fb1Bc191F64970ac40376643808b4B74Df9, "uniswapV3SwapCallback(int256,int256,bytes)", 3000, false
        );
    }

    function testGasFusionX() public {
        _fork();
        _v3(
            "FUSIONX",
            0x530d2766D1988CC1c000C8b7d00334c14B69AD71,
            "fusionXV3SwapCallback(int256,int256,bytes)",
            500,
            true
        );
    }

    function _fork() private {
        vm.skip(!vm.envOr("GAS_FORK", false));
        uint256 number = vm.envOr("GAS_FORK_BLOCK", DEFAULT_BLOCK);
        vm.createSelectFork(vm.envOr("MANTLE_RPC_URL", string("https://rpc.mantle.xyz")), number);
        assertEq(block.chainid, 5000);
        assertEq(block.number, number);
        _deployStack(WMNT);
    }

    function _v3(string memory name, address f, string memory callback, uint24 fee, bool extraPool) private {
        bytes4 selector = bytes4(keccak256(bytes(callback)));
        _calibrate(
            Venue(
                name,
                f,
                address(new V3Executor(f, selector)),
                address(new V3Quoter(f, selector)),
                IAdapterRegistry.QuoteMode.SANDBOX_CALL,
                abi.encodePacked(fee)
            ),
            USDC,
            extraPool
        );
    }

    function _calibrate(Venue memory v, address stable, bool extraPool) private {
        Sample[] memory samples = new Sample[](extraPool ? 32 : 16);
        uint256 maxSuccess;
        uint256 maxRevert;
        uint256 successes;
        uint256 gasLimitedSamples;
        for (uint256 i; i < samples.length; ++i) {
            address quote = i >= 16 ? USDT : stable;
            bool reverse = i % 16 >= 8;
            (address input, address output) = reverse ? (quote, WMNT) : (WMNT, quote);
            uint256 amount = _amount(i % 8, reverse);
            Sample memory s = this.measureQuote(v, input, output, amount);
            if (s.success) {
                ++successes;
                if (s.gasUsed > maxSuccess) maxSuccess = s.gasUsed;
            } else if (s.gasLimited) {
                ++gasLimitedSamples;
            } else if (s.gasUsed > maxRevert) {
                maxRevert = s.gasUsed;
            }
            samples[i] = s;
        }
        assertGt(successes, 0, "No successful quote in the selected venue snapshot");
        uint256 maximum = maxSuccess > maxRevert ? maxSuccess : maxRevert;
        uint256 padded = ((maximum * 125 / 100 + 50_000 + 49_999) / 50_000) * 50_000;
        uint32 suggested = gasLimitedSamples > 0 || padded > QUOTE_GAS_CEILING ? QUOTE_GAS_CEILING : uint32(padded);
        vm.prank(GUARDIAN);
        router.setPaused(true);
        engine = new RouterEngine(address(router), registry, RouterEngine.Limits(32, 8, 4, 65_536, suggested, 50_000));
        vm.startPrank(address(timelock));
        router.setEngine(address(engine));
        uint16 id =
            registry.registerAdapter(v.executor, v.quoter, v.mode, suggested, keccak256(abi.encode(v.name, suggested)));
        vm.stopPrank();
        router.setPaused(false);
        for (uint256 i; i < samples.length; ++i) {
            samples[i] = this.verifyBaseline(v, id, samples[i], suggested);
        }
        _report(v, samples, maxSuccess, maxRevert, suggested, successes, gasLimitedSamples);
    }

    function _amount(uint256 index, bool stable) private pure returns (uint256) {
        uint256[8] memory stableAmounts = [uint256(1_000), 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12];
        uint256[8] memory nativeAmounts = [uint256(1e14), 1e15, 1e16, 1e17, 1e18, 1e20, 1e22, 1e24];
        return stable ? stableAmounts[index] : nativeAmounts[index];
    }

    function _pool(Venue memory v, address input, address output) private view returns (address) {
        if (v.data.length == 0) return IMoeClassicFactory(v.factory).getPair(input, output);
        if (v.data.length == 2) {
            return IMoeLBFactory(v.factory).getLBPairInformation(input, output, uint16(bytes2(v.data))).LBPair;
        }
        return IV3Factory(v.factory).getPool(input, output, uint24(bytes3(v.data)));
    }

    /// @dev A separate frame releases large recorder arrays between samples. The self-call overhead
    ///      is outside measured quote gas; this never runs as a live-chain transaction.
    function measureQuote(Venue memory v, address input, address output, uint256 amount)
        external
        returns (Sample memory s)
    {
        require(msg.sender == address(this));
        s.pool = _pool(v, input, output);
        assertTrue(s.pool != address(0), "The sampled pool does not exist");
        s.input = input;
        s.output = output;
        s.amount = amount;
        bytes memory payload = abi.encodeCall(IProtocolQuoter.quoteExactIn, (input, output, amount, v.data));
        // Discover ALL touched accounts, including accesses inside reverted V3 callbacks. Restore state,
        // then cool existing dependency accounts and their storage before each measured call. A quoter
        // created in this test may remain warm despite vm.cool; the 50k padding includes a 2,600-gas
        // target-access allowance before the operational ceiling. Reported gas is not adjusted.
        uint256 snapshot = vm.snapshotState();
        vm.startStateDiffRecording();
        _call(v, payload, RETRY_GAS);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertTrue(vm.revertToStateAndDelete(snapshot));
        _cool(accesses);
        bytes memory result;
        (s.probeSuccess, result, s.probeGas) = _call(v, payload, PROBE_GAS);
        if (!s.probeSuccess && result.length >= 4) s.probeSelector = bytes4(result);
        s.success = s.probeSuccess;
        s.gasUsed = s.probeGas;
        if (!s.success) {
            _cool(accesses);
            (s.success, result, s.gasUsed) = _call(v, payload, RETRY_GAS);
        }
        if (s.success) {
            assertEq(result.length, 32, "Unexpected successful quote encoding");
            s.amountOut = abi.decode(result, (uint256));
            assertGt(s.amountOut, 0);
        } else if (result.length == 0 && s.gasUsed >= RETRY_GAS * 95 / 100) {
            // This is a diagnostic budget exhaustion, not a measured semantic-rejection upper bound.
            // The independently capped quote and Router baseline below must prove it is unavailable.
            s.gasLimited = true;
        } else {
            assertGe(result.length, 4, "Unclassified high-budget failure; no safe calibration");
            s.selector = bytes4(result);
            assertLt(s.gasUsed, RETRY_GAS * 95 / 100, "High-budget path may still be gas-limited");
        }
    }

    function _call(Venue memory v, bytes memory payload, uint256 budget)
        private
        returns (bool ok, bytes memory result, uint256 used)
    {
        uint256 before = gasleft();
        if (v.mode == IAdapterRegistry.QuoteMode.STATIC) (ok, result) = v.quoter.staticcall{gas: budget}(payload);
        else (ok, result) = v.quoter.call{gas: budget}(payload);
        used = before - gasleft();
    }

    function _cool(Vm.AccountAccess[] memory accesses) private {
        for (uint256 i; i < accesses.length; ++i) {
            // vm.cool marks both the address AND all its storage slots cold.
            vm.cool(accesses[i].account);
        }
    }

    /// @dev Isolate recorder-array memory without changing the quote or Router budgets.
    function verifyBaseline(Venue memory v, uint16 id, Sample memory s, uint32 cap) external returns (Sample memory) {
        require(msg.sender == address(this));
        uint256 snapshot = vm.snapshotState();
        deal(s.input, USER, s.amount);
        // Quote discovery is outside the measured swap and the state snapshot; pools remain unchanged.
        bytes memory payload = abi.encodeCall(IProtocolQuoter.quoteExactIn, (s.input, s.output, s.amount, v.data));
        vm.startStateDiffRecording();
        _call(v, payload, RETRY_GAS);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        _cool(accesses);
        bytes memory result;
        (s.cappedSuccess, result, s.cappedGasUsed) = _call(v, payload, cap);
        if (s.cappedSuccess) {
            assertTrue(s.success, "Capped quote succeeded after a failed diagnostic quote");
            assertEq(result.length, 32, "Unexpected capped quote encoding");
            uint256 amountOut = abi.decode(result, (uint256));
            assertGt(amountOut, 0);
            assertEq(amountOut, s.amountOut, "Capped and diagnostic quote outputs disagree");
        } else if (result.length >= 4) {
            s.cappedReturnSelector = bytes4(result);
        }
        _cool(accesses);
        uint256 beforeGas = gasleft();
        // The JIT baseline quote is not capped, so its outcome follows the diagnostic quote. The cap
        // above only decides whether this source could be quoted as an optional candidate.
        if (s.success) {
            uint256 beforeOut = IERC20(s.output).balanceOf(RECIPIENT);
            ExecutionReceipt memory receipt =
                _swap(s.input, s.output, s.amount, s.amountOut, _route(s.input, s.output, id, v.data, true));
            s.jitGas = beforeGas - gasleft();
            assertEq(receipt.grossAmountOut, s.amountOut, "JIT quote and execution disagree");
            assertEq(IERC20(s.output).balanceOf(RECIPIENT) - beforeOut, s.amountOut);
        } else {
            // Bound the transaction to the diagnostic budget so a gas-limited quote exhausts it.
            (bool ok, bytes memory reason) = address(this).call{gas: RETRY_GAS}(
                abi.encodeCall(this.runFailedBaseline, (s.input, s.output, s.amount, id, v.data))
            );
            s.jitGas = beforeGas - gasleft();
            assertFalse(ok, "A baseline that failed its diagnostic quote unexpectedly executed");
            // A gas-limited sample exhausts gas inside the venue; the Quoter bubbles that revert while
            // keeping its own 1/64 share, so the uncapped baseline still reports QuoteFailed.
            assertEq(bytes4(reason), RouterEngine.QuoteFailed.selector, "Unexpected baseline failure");
            assertEq(IERC20(s.input).balanceOf(USER), s.amount, "Failed baseline must roll back funding");
        }
        s.jitVerified = true;
        assertTrue(vm.revertToStateAndDelete(snapshot));
        return s;
    }

    function runFailedBaseline(address input, address output, uint256 amount, uint16 id, bytes calldata data) external {
        require(msg.sender == address(this));
        bytes32 version = router.executionVersion();
        vm.prank(USER);
        IERC20(input).approve(address(router), amount);
        vm.prank(USER);
        router.swap(
            SwapRequest(input, output, amount, 1, RECIPIENT, block.timestamp + 60, spot, version),
            _route(input, output, id, data, true)
        );
    }

    function _report(
        Venue memory v,
        Sample[] memory samples,
        uint256 maxSuccess,
        uint256 maxRevert,
        uint32 cap,
        uint256 successes,
        uint256 gasLimitedSamples
    ) private {
        string memory rows = "[";
        uint256 availableAtCapSamples;
        for (uint256 i; i < samples.length; ++i) {
            Sample memory s = samples[i];
            string memory rowKey = string.concat(v.name, "-", vm.toString(i));
            vm.serializeAddress(rowKey, "pool", s.pool);
            vm.serializeAddress(rowKey, "tokenIn", s.input);
            vm.serializeAddress(rowKey, "tokenOut", s.output);
            vm.serializeUint(rowKey, "amountIn", s.amount);
            vm.serializeBool(rowKey, "probeSuccess", s.probeSuccess);
            vm.serializeUint(rowKey, "probeGasUsed", s.probeGas);
            vm.serializeBytes(rowKey, "probeReturnSelector", abi.encodePacked(s.probeSelector));
            vm.serializeBool(rowKey, "success", s.success);
            vm.serializeUint(rowKey, "gasUsed", s.gasUsed);
            vm.serializeBytes(rowKey, "returnSelector", abi.encodePacked(s.selector));
            vm.serializeUint(rowKey, "amountOut", s.amountOut);
            vm.serializeBool(rowKey, "gasLimited", s.gasLimited);
            vm.serializeBool(rowKey, "cappedSuccess", s.cappedSuccess);
            vm.serializeUint(rowKey, "cappedGasUsed", s.cappedGasUsed);
            vm.serializeBytes(rowKey, "cappedReturnSelector", abi.encodePacked(s.cappedReturnSelector));
            if (s.cappedSuccess) ++availableAtCapSamples;
            vm.serializeBool(rowKey, "jitBaselineVerified", s.jitVerified);
            string memory row = vm.serializeUint(rowKey, "jitSwapHarnessGas", s.jitGas);
            rows = string.concat(rows, i == 0 ? "" : ",", row);
        }
        rows = string.concat(rows, "]");
        string memory k = v.name;
        vm.serializeJson(k, string.concat("{\"cases\":", rows, "}"));
        vm.serializeString(k, "venue", v.name);
        vm.serializeString(
            k,
            "measurement",
            "Existing pool/factory/dependency accounts and storage are cooled before measurement. The freshly deployed local quoter may remain warm; the fixed 50k headroom includes a 2,600-gas target-access allowance before applying the operational ceiling. Gas is the observed external-call cost including caller setup/return-copy overhead, with no refunds subtracted. Each measurement and JIT verification uses an independent guarded self-call frame to release recorder-array memory; that self-call overhead is outside measured gas. 2M probe, 30M diagnostic retry on failure. Empty diagnostic failures consuming at least 95% of the retry budget are gasLimited and excluded from semantic-revert maxima. Suggested cap adds 25% plus 50k headroom rounded up to 50k, subject to a 20M operational ceiling; any gasLimited sample selects that ceiling. This is a bounded operating budget, not a guarantee that all sampled quotes are available or a protocol-wide upper bound. Every sample is re-quoted at the chosen cap, which decides availability as an optional JIT candidate, and verified through a real Router JIT baseline, whose quote is not capped: diagnostic successes execute; diagnostic failures, including gas-limited samples whose venue exhausts the gas inside a 30M call budget, revert with QuoteFailed and roll back input funding. JIT gas covers the local swap harness including approval and metadata reads; excludes fixture deployment and funding; not a cold user-transaction gas estimate."
        );
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "blockNumber", block.number);
        bytes32 hash = block.number == DEFAULT_BLOCK
            ? vm.envOr("GAS_FORK_BLOCK_HASH", DEFAULT_HASH)
            : vm.envBytes32("GAS_FORK_BLOCK_HASH");
        vm.serializeBytes32(k, "blockHash", hash);
        vm.serializeAddress(k, "factory", v.factory);
        vm.serializeUint(k, "probeGas", PROBE_GAS);
        vm.serializeUint(k, "retryGas", RETRY_GAS);
        vm.serializeUint(k, "quoteGasCeiling", QUOTE_GAS_CEILING);
        vm.serializeUint(k, "gasLimitedSamples", gasLimitedSamples);
        vm.serializeUint(k, "availableAtCapSamples", availableAtCapSamples);
        vm.serializeUint(k, "unavailableAtCapSamples", samples.length - availableAtCapSamples);
        vm.serializeUint(k, "maxSuccessGas", maxSuccess);
        vm.serializeUint(k, "maxRevertGas", maxRevert);
        vm.serializeUint(k, "suggestedQuoteGas", cap);
        vm.serializeUint(k, "successfulSamples", successes);
        string memory report = vm.serializeUint(k, "failedSamples", samples.length - successes);
        vm.writeJson(report, string.concat("deployments/quote-gas-", vm.toString(block.number), "-", v.name, ".json"));
        emit log_named_string("Venue", v.name);
        emit log_named_uint("Maximum successful measured quote gas", maxSuccess);
        emit log_named_uint("Maximum semantic-revert measured quote gas", maxRevert);
        emit log_named_uint("Suggested bounded quote cap", cap);
        emit log_named_uint("Diagnostic gas-limited samples", gasLimitedSamples);
        emit log_named_uint("Samples available at the configured cap", availableAtCapSamples);
        emit log_named_uint("Samples unavailable at the configured cap", samples.length - availableAtCapSamples);
    }
}
