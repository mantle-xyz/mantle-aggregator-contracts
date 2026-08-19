// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IMantlePropAmmFactory, IMantlePropAmmPool} from "../../src/interfaces/IPropAMM.sol";
import {IUniswapV3Factory, IUniswapV3Pool, IQuoterV2, ISwapRouter} from "../../src/interfaces/IUniswapV3.sol";
import {MockERC20} from "./MockERC20.sol";

contract RouterStub {}

contract MockPropFactory is IMantlePropAmmFactory {
    mapping(bytes32 marketId => bytes32 pairId) private _pairByMarket;
    mapping(bytes32 pairId => address pool) private _activePool;

    function register(address pool, bytes32 pairId, uint64, bool makeActive) external {
        IMantlePropAmmPool propPool = IMantlePropAmmPool(pool);
        _pairByMarket[_marketId(propPool.baseToken(), propPool.quoteToken())] = pairId;
        if (makeActive) _activePool[pairId] = pool;
    }

    function setActive(bytes32 pairId, address pool) external {
        _activePool[pairId] = pool;
    }

    function resolveActivePool(address tokenA, address tokenB) external view returns (address pool, bytes32 pairId) {
        pairId = _pairByMarket[_marketId(tokenA, tokenB)];
        pool = _activePool[pairId];
    }

    function _marketId(address tokenA, address tokenB) private view returns (bytes32) {
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return keccak256(abi.encode(block.chainid, token0, token1));
    }
}

contract MockPropPool is IMantlePropAmmPool {
    bytes32 public immutable override pairId;
    address public immutable override baseToken;
    address public immutable override quoteToken;
    uint256 public amountOut;
    bool public shouldRevert;

    constructor(bytes32 pairId_, address baseToken_, address quoteToken_) {
        pairId = pairId_;
        baseToken = baseToken_;
        quoteToken = quoteToken_;
    }

    function configure(uint256 amountOut_, bool shouldRevert_) external {
        amountOut = amountOut_;
        shouldRevert = shouldRevert_;
    }

    function quoteExactInput(address tokenIn, uint256) external view returns (uint256, uint32, bytes32) {
        require(!shouldRevert, "PROP_QUOTE");
        require(tokenIn == baseToken || tokenIn == quoteToken, "TOKEN");
        return (amountOut, uint32(block.timestamp), keccak256("state"));
    }

    function swapExactInput(
        address tokenIn,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external returns (uint256) {
        require(!shouldRevert, "PROP_SWAP");
        require(block.timestamp <= deadline, "DEADLINE");
        require(amountOut >= minAmountOut, "MIN_OUT");
        require(MockERC20(tokenIn).transferFrom(msg.sender, address(0xdead), amountIn), "PULL");
        address tokenOut = tokenIn == baseToken ? quoteToken : baseToken;
        MockERC20(tokenOut).mint(recipient, amountOut);
        return amountOut;
    }
}

    contract MockV3Pool is IUniswapV3Pool {
        address public immutable token0;
        address public immutable token1;
        uint24 public immutable override fee;

        constructor(address token0_, address token1_, uint24 fee_) {
            token0 = token0_;
            token1 = token1_;
            fee = fee_;
        }
    }

        contract MockV3Factory is IUniswapV3Factory {
            mapping(bytes32 key => address pool) private _pools;

            function setPool(address tokenA, address tokenB, uint24 fee, address pool) external {
                _pools[_key(tokenA, tokenB, fee)] = pool;
            }

            function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool) {
                return _pools[_key(tokenA, tokenB, fee)];
            }

            function _key(address tokenA, address tokenB, uint24 fee) private pure returns (bytes32) {
                (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
                return keccak256(abi.encode(token0, token1, fee));
            }
        }

        contract MockQuoterV2 is IQuoterV2 {
            address public immutable override factory;
            uint256 public amountOut;
            bool public shouldRevert;

            constructor(address factory_) {
                factory = factory_;
            }

            function configure(uint256 amountOut_, bool shouldRevert_) external {
                amountOut = amountOut_;
                shouldRevert = shouldRevert_;
            }

            function quoteExactInputSingle(QuoteExactInputSingleParams memory)
                external
                view
                returns (uint256, uint160, uint32, uint256)
            {
                require(!shouldRevert, "V3_QUOTE");
                return (amountOut, 1, 0, 100_000);
            }
        }

            contract MockSwapRouter is ISwapRouter {
                address public immutable override factory;
                uint256 public amountOut;
                bool public shouldRevert;

                constructor(address factory_) {
                    factory = factory_;
                }

                function configure(uint256 amountOut_, bool shouldRevert_) external {
                    amountOut = amountOut_;
                    shouldRevert = shouldRevert_;
                }

                function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256) {
                    require(!shouldRevert, "V3_SWAP");
                    require(block.timestamp <= params.deadline, "DEADLINE");
                    require(amountOut >= params.amountOutMinimum, "MIN_OUT");
                    require(
                        MockERC20(params.tokenIn).transferFrom(msg.sender, address(0xdead), params.amountIn), "PULL"
                    );
                    MockERC20(params.tokenOut).mint(params.recipient, amountOut);
                    return amountOut;
                }
            }
