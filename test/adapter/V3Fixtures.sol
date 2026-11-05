// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract V3CallbackProxy {
    function forward(address target, bytes calldata data) external {
        (bool ok, bytes memory reason) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }
}

/// @dev Mirrors V3Quoter's transient layout, so a delegatecalled quoter callback sees an active quote.
/// Keep the declarations identical to V3Quoter's: a mismatch leaves activePool unset there, and the test
/// would then pass without exercising the SELF check. Re-run the SELF-check mutant after changing either.
contract V3QuoterCallbackDelegator {
    address private transient activePool;
    bool private transient activeZeroForOne;
    uint256 private transient activeAmount;

    /// @dev Delegatecalls `data` on the quoter with an active quote owned by msg.sender; returns the revert data.
    function probe(address quoter, bytes calldata data) external returns (bytes memory reason) {
        activePool = msg.sender;
        activeZeroForOne = true;
        activeAmount = 1;
        bool ok;
        (ok, reason) = quoter.delegatecall(data);
        require(!ok, "delegated callback succeeded");
    }
}

contract V3FactoryFixture {
    address public pool;

    function setPool(address target) external {
        pool = target;
    }

    function getPool(address, address, uint24) external view returns (address) {
        return pool;
    }
}

/// @dev Optimistic output transfer, callback debt settlement and input balance verification.
contract V3PoolFixture {
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    bytes4 public immutable callbackSelector;
    uint256 public rate = 10_000;
    uint8 public mode;
    uint256 public swaps;
    V3CallbackProxy private immutable proxy = new V3CallbackProxy();
    bytes private revertData;
    bool private nesting;

    function setRevertData(bytes calldata reason) external {
        revertData = reason;
    }

    constructor(address a, address b, uint24 f, bytes4 selector) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        fee = f;
        callbackSelector = selector;
    }

    function setRate(uint256 bps) external {
        rate = bps;
    }

    /// @dev 0 normal; 1 partial; 2 both positive; 3 wrong direction; 4 zero debt;
    /// 5 no callback; 6 forged data; 7 replay; 8 one nested quote, which must fail with
    /// InvalidExecutionContext; 9 int256 minimum output;
    /// 10 proxy sender; 11 arbitrary revert; 12 excessive debt; 13 minimum signed debt.
    function setMode(uint8 value) external {
        mode = value;
    }

    function swap(address recipient, bool zeroForOne, int256 amount, uint160 limit, bytes calldata data)
        external
        returns (int256 d0, int256 d1)
    {
        require(amount > 0, "exact input only");
        require(
            limit == (zeroForOne ? uint160(4295128740) : uint160(1461446703485210103287273052203988822378723970341)),
            "limit"
        );
        uint256 used = mode == 1 ? uint256(amount) / 2 : uint256(amount);
        uint256 out = used * rate / 10_000;
        address input = zeroForOne ? token0 : token1;
        address output = zeroForOne ? token1 : token0;
        uint256 beforeIn = IERC20(input).balanceOf(address(this));
        IERC20(output).transfer(recipient, out);
        (d0, d1) = zeroForOne ? (int256(used), -int256(out)) : (-int256(out), int256(used));
        if (mode == 2) (d0, d1) = (int256(used), int256(used));
        if (mode == 3) (d0, d1) = (d1, d0);
        if (mode == 4) (d0, d1) = (int256(0), int256(0));
        if (mode == 9) {
            if (zeroForOne) d1 = type(int256).min;
            else d0 = type(int256).min;
        }
        if (mode == 5) return (d0, d1);
        if (mode == 11) {
            bytes memory reason = revertData;
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
        if (mode == 12) {
            if (zeroForOne) d0 = amount + 1;
            else d1 = amount + 1;
        }
        if (mode == 13) {
            if (zeroForOne) d0 = type(int256).min;
            else d1 = type(int256).min;
        }
        if (mode == 8 && !nesting) {
            // Re-enter once only: without the quoter's guard the nested quote must succeed and fail this swap.
            nesting = true;
            (bool nested, bytes memory reason) = msg.sender
                .call(
                    abi.encodeWithSignature(
                        "quoteExactIn(address,address,uint256,bytes)",
                        input,
                        output,
                        uint256(amount),
                        abi.encodePacked(fee)
                    )
                );
            nesting = false;
            require(
                !nested && keccak256(reason) == keccak256(abi.encodeWithSignature("InvalidExecutionContext()")),
                "reentrant quote not rejected"
            );
        }
        bytes memory callbackData = mode == 6 ? abi.encode(input, recipient) : data;
        bytes memory callData = abi.encodeWithSelector(callbackSelector, d0, d1, callbackData);
        if (mode == 10) proxy.forward(msg.sender, callData);
        else _callback(msg.sender, callData);
        if (mode == 7) _callback(msg.sender, callData);
        require(IERC20(input).balanceOf(address(this)) >= beforeIn + used, "unpaid");
        ++swaps;
    }

    function _callback(address target, bytes memory callData) private {
        (bool ok, bytes memory reason) = target.call(callData);
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }
}
