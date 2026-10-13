// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry} from "./AdapterTestBase.sol";

/// @dev Shared setup for the opt-in Mantle fork suites (ADAPTER_FORK=true), pinned to the block
///      documented in src/adapter/README.md.
///      All writes and deployments stay inside the local fork EVM; nothing is broadcast.
abstract contract MantleForkOracleBase is AdapterTestBase {
    uint256 internal constant FORK_BLOCK = 101698859;

    address internal constant WMNT = 0x78c1b0C915c4FAA5FffA6CAbf0219DA63d7f4cb8;
    address internal constant USDC = 0x09Bc4E0D864854c6aFB6eB9A9cdF58aC190D0dF9;
    address internal constant USDT = 0x201EBa5CC46D216Ce6DC03F6a759e8E766e956aE;
    address internal constant WETH = 0xdEAddEaDdeadDEadDEADDEAddEADDEAddead1111;
    address internal constant METH = 0xcDA86A272531e8640cD7F1a92c01839911B90bb0;

    /// @dev Payer and recipient for reference-periphery swaps, distinct from the Router's USER/RECIPIENT.
    address internal constant REF_USER = address(0x20001);
    address internal constant REF_RECIPIENT = address(0x20002);

    function _fork() internal {
        vm.skip(!vm.envOr("ADAPTER_FORK", false));
        vm.createSelectFork(vm.envOr("MANTLE_RPC_URL", string("https://rpc.mantle.xyz")), FORK_BLOCK);
        assertEq(block.chainid, 5000);
        assertEq(block.number, FORK_BLOCK);
        _deployStack(WMNT);
    }

    function _registerWithGas(address executor, address quoter, IAdapterRegistry.QuoteMode mode, uint32 quoteGas)
        internal
        returns (uint16)
    {
        vm.prank(address(timelock));
        return
            registry.registerAdapter(
                executor, quoter, mode, quoteGas, keccak256(abi.encode(executor, quoter, quoteGas))
            );
    }

    /// @dev Executes through the real Router and Engine; returns the recipient's output delta.
    function _routerSwap(address input, address output, uint256 amount, uint16 id, bytes memory data, bool jit)
        internal
        returns (uint256)
    {
        deal(input, USER, amount);
        uint256 before = IERC20(output).balanceOf(RECIPIENT);
        _swap(input, output, amount, 1, _route(input, output, id, data, jit));
        return IERC20(output).balanceOf(RECIPIENT) - before;
    }
}
