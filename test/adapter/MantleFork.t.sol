// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry, ExecutionReceipt} from "./AdapterTestBase.sol";
import {IProtocolQuoter} from "../../src/router/interfaces/IProtocolAdapter.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";

/// @dev Opt-in, pinned mainnet fork. All writes and deployments occur in the local EVM only.
contract AdapterMantleForkTest is AdapterTestBase {
    uint256 private constant FORK_BLOCK = 101698859;
    address private constant WMNT = 0x78c1b0C915c4FAA5FffA6CAbf0219DA63d7f4cb8;
    address private constant USDC = 0x09Bc4E0D864854c6aFB6eB9A9cdF58aC190D0dF9;
    address private constant USDT = 0x201EBa5CC46D216Ce6DC03F6a759e8E766e956aE;
    address private quoteToken = USDC;
    uint256 private inputWMNT = 1e18;
    uint256 private inputStable = 1e6;

    function _fork() private {
        vm.skip(!vm.envOr("ADAPTER_FORK", false));
        vm.createSelectFork(vm.envOr("MANTLE_RPC_URL", string("https://rpc.mantle.xyz")), FORK_BLOCK);
        assertEq(block.chainid, 5000);
        _deployStack(WMNT);
    }

    function testForkMoeClassic() public {
        _fork();
        address factory = 0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc;
        _exercise(
            address(new MoeClassicExecutor(factory)),
            address(new MoeClassicQuoter(factory)),
            IAdapterRegistry.QuoteMode.STATIC,
            ""
        );
    }

    function testForkMoeLB22() public {
        _fork();
        quoteToken = USDT;
        address factory = 0xa6630671775c4EA2743840F9A5016dCf2A104054;
        _exercise(
            address(new MoeLBExecutor(factory)),
            address(new MoeLBQuoter(factory)),
            IAdapterRegistry.QuoteMode.STATIC,
            abi.encodePacked(uint16(15))
        );
    }

    function testForkAgni() public {
        _fork();
        _v3(0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035, "agniSwapCallback(int256,int256,bytes)", 500);
    }

    function testForkFluxion() public {
        _fork();
        _v3(0xF883162Ed9c7E8EF604214c964c678E40c9B737C, "uniswapV3SwapCallback(int256,int256,bytes)", 3000);
    }

    function testForkOku() public {
        _fork();
        // This pool has less than 0.18 WMNT available in this direction at the pinned block.
        inputWMNT = 1e15;
        inputStable = 1000;
        _v3(0x0d922Fb1Bc191F64970ac40376643808b4B74Df9, "uniswapV3SwapCallback(int256,int256,bytes)", 3000);
    }

    function testForkEmptyLBAndInsufficientOkuDepthRejectFullInput() public {
        _fork();
        MoeLBQuoter lb = new MoeLBQuoter(0xa6630671775c4EA2743840F9A5016dCf2A104054);
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        lb.quoteExactIn(WMNT, USDC, 1e18, abi.encodePacked(uint16(25)));
        V3Quoter v3 = new V3Quoter(
            0x0d922Fb1Bc191F64970ac40376643808b4B74Df9, bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"))
        );
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        v3.quoteExactIn(WMNT, USDC, 1e18, abi.encodePacked(uint24(3000)));
    }

    function testForkFusionX() public {
        _fork();
        _v3(0x530d2766D1988CC1c000C8b7d00334c14B69AD71, "fusionXV3SwapCallback(int256,int256,bytes)", 500);
    }

    function _v3(address factory, string memory callback, uint24 fee) private {
        bytes4 selector = bytes4(keccak256(bytes(callback)));
        _exercise(
            address(new V3Executor(factory, selector)),
            address(new V3Quoter(factory, selector)),
            IAdapterRegistry.QuoteMode.SANDBOX_CALL,
            abi.encodePacked(fee)
        );
    }

    function _exercise(address executor, address quoter, IAdapterRegistry.QuoteMode mode, bytes memory data) private {
        uint16 id = _register(executor, quoter, mode);
        for (uint256 i; i < 2; ++i) {
            (address input, address output, uint256 amount) =
                i == 0 ? (WMNT, quoteToken, inputWMNT) : (quoteToken, WMNT, inputStable);
            deal(input, USER, amount * 2);
            deal(input, address(engine), 11);
            deal(output, address(engine), 13);
            deal(input, address(router), 17);
            deal(output, address(router), 19);
            for (uint256 j; j < 2; ++j) {
                uint256 beforeIn = IERC20(input).balanceOf(USER);
                uint256 beforeOut = IERC20(output).balanceOf(RECIPIENT);
                uint256 quoted = IProtocolQuoter(quoter).quoteExactIn(input, output, amount, data);
                assertGt(quoted, 0);
                ExecutionReceipt memory receipt =
                    _swap(input, output, amount, quoted, _route(input, output, id, data, j == 1));
                assertEq(receipt.grossAmountOut, quoted);
                assertEq(IERC20(output).balanceOf(RECIPIENT) - beforeOut, quoted);
                assertEq(beforeIn - IERC20(input).balanceOf(USER), amount);
                assertEq(IERC20(input).balanceOf(address(engine)), 11);
                assertEq(IERC20(output).balanceOf(address(engine)), 13);
                assertEq(IERC20(input).balanceOf(address(router)), 17);
                assertEq(IERC20(output).balanceOf(address(router)), 19);
            }
        }
    }
}
