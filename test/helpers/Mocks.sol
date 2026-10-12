// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../../src/interfaces/IProtocolAdapter.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";

// Deliberately permissive TEST doubles. These are not production protocol implementations.
contract Token is ERC20 {
    uint256 public tax;
    constructor(string memory symbol_) ERC20(symbol_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTax(uint256 value) external {
        tax = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && tax != 0) {
            uint256 fee = value / tax;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

contract Wrapped is ERC20 {
    constructor() ERC20("Wrapped MNT", "WMNT") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        // Exercise the WETH9-style 2300-gas stipend through the Router proxy.
        payable(msg.sender).transfer(amount);
    }
}

contract RegistryMock is IAdapterRegistry {
    mapping(uint16 => AdapterEntry) internal entries;

    function set(uint16 id, AdapterEntry memory entry) external {
        entries[id] = entry;
    }

    function disable(uint16 id) external {
        entries[id].enabled = false;
    }

    function getAdapter(uint16 id) external view returns (AdapterEntry memory) {
        return entries[id];
    }
}

interface ICallback {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

contract VenueMock {
    uint256 public quoteRate = 10_000;
    uint256 public swapRate = 10_000;
    uint256 public calls;
    uint256 public lastInput;
    uint256 public quoteCalls;
    uint8 public badQuote; // 1 revert, 2 oversized, 3 spoof QuoteResult, 4 burn gas
    bool public mutateQuote;
    bool public failSwap;
    uint256 public shortInput;
    uint8 public callbackMode; // 1 agni, 2 fusion, 3 wrong sender, 4 over budget, 5 twice
    address public reenterTarget;
    bytes public reenterData;
    bool public reenterSucceeded;

    function configure(uint256 qr, uint256 sr) external {
        quoteRate = qr;
        swapRate = sr;
    }

    function setQuoteBehavior(uint8 bad, bool mutate) external {
        badQuote = bad;
        mutateQuote = mutate;
    }

    function setSwapBehavior(bool fail, uint256 short_) external {
        failSwap = fail;
        shortInput = short_;
    }

    function setCallbackMode(uint8 mode) external {
        callbackMode = mode;
    }

    function setReentry(address target, bytes memory data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function quote(uint256 amount) external returns (uint256 out) {
        if (badQuote == 1) revert("bad quote");
        if (badQuote == 2) {
            assembly ("memory-safe") { return(mload(0x40), 4096) }
        }
        if (badQuote == 3) {
            bytes memory spoof = abi.encodeWithSignature("QuoteResult(uint256)", type(uint256).max);
            assembly ("memory-safe") { revert(add(spoof, 32), mload(spoof)) }
        }
        if (badQuote == 4) _burnGas();
        if (mutateQuote) ++quoteCalls;
        out = badQuote == 5 ? quoteRate : Math.mulDiv(amount, quoteRate, 10_000);
    }

    function _burnGas() private pure {
        assembly ("memory-safe") { invalid() }
    }

    function swap(address input, address output, uint256 amount, uint8 mode) external {
        require(!failSwap, "swap failed");
        ++calls;
        lastInput = amount;
        if (reenterTarget != address(0)) (reenterSucceeded,) = reenterTarget.call(reenterData);
        uint256 spend = amount - shortInput;
        if (mode == 1) IERC20(input).transferFrom(msg.sender, address(this), spend);
        if (mode == 2) {
            bytes4 selector = ICallback.uniswapV3SwapCallback.selector;
            if (callbackMode == 1) selector = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
            if (callbackMode == 2) selector = bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"));
            if (callbackMode == 4) spend = amount + 1;
            uint256 debt = callbackMode == 5 ? spend / 2 : spend;
            bytes memory cb = abi.encodeWithSelector(selector, int256(debt), int256(-1), bytes(""));
            bool ok;
            if (callbackMode == 3) ok = new WrongSender().callEngine(msg.sender, cb);
            else (ok,) = msg.sender.call(cb);
            require(ok, "callback rejected");
            if (callbackMode == 5) {
                (ok,) = msg.sender.call(abi.encodeWithSelector(selector, int256(spend - debt), int256(-1), bytes("")));
                require(ok);
            }
        }
        IERC20(output).transfer(msg.sender, Math.mulDiv(amount, swapRate, 10_000));
    }
}

contract WrongSender {
    function callEngine(address engine, bytes memory data) external returns (bool ok) {
        (ok,) = engine.call(data);
    }
}

contract QuoterMock is IProtocolQuoter {
    function quoteExactIn(address, address, uint256 amount, bytes calldata data) external returns (uint256) {
        (address v,) = abi.decode(data, (address, uint8));
        // Preserve malformed returndata for testing the Engine's fixed-size boundary.
        bytes memory callData = abi.encodeCall(VenueMock.quote, (amount));
        assembly ("memory-safe") {
            let ok := call(gas(), v, 0, add(callData, 32), mload(callData), 0, 0)
            let ptr := mload(0x40)
            returndatacopy(ptr, 0, returndatasize())
            if iszero(ok) { revert(ptr, returndatasize()) }
            return(ptr, returndatasize())
        }
    }
}

contract ExecutorMock is IProtocolExecutor {
    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        (address v, uint8 mode) = abi.decode(data, (address, uint8));
        StepContext.bindVenue(v);
        if (mode == 0) StepContext.pay(input, v, amount);
        if (mode == 1) StepContext.approveExact(input, v, amount);
        VenueMock(v).swap(input, output, amount, mode);
    }

    function uniswapV3SwapCallback(int256 debt, int256 other, bytes calldata) external {
        callback(debt, other);
    }

    function agniSwapCallback(int256 debt, int256 other, bytes calldata) external {
        callback(debt, other);
    }

    function fusionXV3SwapCallback(int256 debt, int256 other, bytes calldata) external {
        callback(debt, other);
    }

    function callback(int256 debt, int256 other) private {
        require(debt > 0 && other <= 0 && msg.sender == StepContext.venue());
        StepContext.pay(StepContext.tokenIn(), msg.sender, uint256(debt));
    }
}

contract RoleMock {}

contract RejectNative {
    receive() external payable {
        revert();
    }
}

contract ForwardNative {
    address payable public immutable destination;

    constructor(address payable dest) {
        destination = dest;
    }

    receive() external payable {
        (bool ok,) = destination.call{value: msg.value}("");
        require(ok);
    }
}
