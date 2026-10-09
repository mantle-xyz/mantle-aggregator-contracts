// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistry} from "../../src/router/interfaces/IAdapterRegistry.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/router/RouterEngine.sol";
import {SwapRequest, ExecutionReceipt, FeePolicy, FeeProduct} from "../../src/router/interfaces/RouterTypes.sol";
import {RouteBuilder as B} from "../router/RouteBuilder.sol";

abstract contract AdapterTestBase is Test {
    AdapterRegistry internal registry;
    AggregatorRouter internal router;
    RouterEngine internal engine;
    TimelockController internal timelock;
    bytes32 internal spot;
    address internal constant USER = address(0x10001);
    address internal constant RECIPIENT = address(0x10002);
    address internal constant GUARDIAN = address(0x10003);

    function _deployStack(address wrapped) internal {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        timelock = new TimelockController(48 hours, roles, roles, address(0));
        registry = AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(new AdapterRegistry()),
                    abi.encodeCall(AdapterRegistry.initialize, (address(timelock), GUARDIAN))
                )
            )
        );
        AggregatorRouter impl = new AggregatorRouter();
        router = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(impl),
                        abi.encodeCall(
                            AggregatorRouter.initialize,
                            (address(timelock), address(this), GUARDIAN, wrapped, address(registry))
                        )
                    )
                ))
        );
        engine = RouterEngine(
            address(
                new ERC1967Proxy(
                    address(new RouterEngine()),
                    abi.encodeCall(
                        RouterEngine.initialize,
                        (address(router), registry, RouterEngine.Limits(32, 8, 4, 65_536, 2_000_000, 100_000))
                    )
                )
            )
        );
        vm.startPrank(address(timelock));
        router.setEngine(address(engine));
        spot = router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(0x10004)));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spot);
        vm.stopPrank();
        router.setPaused(false);
    }

    function _register(address executor, address quoter, IAdapterRegistry.QuoteMode mode) internal returns (uint16 id) {
        vm.prank(address(timelock));
        return registry.registerAdapter(executor, quoter, mode, 1_000_000, keccak256(abi.encode(executor, quoter)));
    }

    function _candidate(uint16 id, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodePacked(id, uint16(data.length), data);
    }

    function _route(address input, address output, uint16 id, bytes memory data, bool quote)
        internal
        pure
        returns (bytes memory)
    {
        address[] memory tokens = new address[](2);
        tokens[0] = input;
        tokens[1] = output;
        bytes[] memory ins = new bytes[](1);
        bytes memory payload = _candidate(id, data);
        if (quote) payload = bytes.concat(payload, abi.encodePacked(uint8(0), uint16(0)));
        ins[0] = B.single(quote ? 1 : 0, 0, 0, 0, 1, payload);
        return B.route(tokens, hex"0001", ins);
    }

    function _swap(address input, address output, uint256 amount, uint256 minOut, bytes memory route)
        internal
        returns (ExecutionReceipt memory receipt)
    {
        bytes32 version = router.executionVersion();
        vm.startPrank(USER);
        IERC20(input).approve(address(router), amount);
        receipt = router.swap(
            SwapRequest(input, output, amount, minOut, RECIPIENT, block.timestamp + 60, spot, version), route
        );
        vm.stopPrank();
    }
}
