// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

contract MockERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address account => uint256) public balanceOf;
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    uint16 public feeBps;
    bool public decrementAllowance = true;
    bool public returnFalse;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function setFeeBps(uint16 feeBps_) external {
        feeBps = feeBps_;
    }

    function setDecrementAllowance(bool enabled) external {
        decrementAllowance = enabled;
    }

    function setReturnFalse(bool enabled) external {
        returnFalse = enabled;
    }

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
        totalSupply += amount;
        emit Transfer(address(0), recipient, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (returnFalse) return false;
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        if (returnFalse) return false;
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address owner, address recipient, uint256 amount) external returns (bool) {
        if (returnFalse) return false;
        uint256 allowed = allowance[owner][msg.sender];
        require(allowed >= amount, "ALLOWANCE");
        if (decrementAllowance && allowed != type(uint256).max) {
            allowance[owner][msg.sender] = allowed - amount;
            emit Approval(owner, msg.sender, allowed - amount);
        }
        _transfer(owner, recipient, amount);
        return true;
    }

    function _transfer(address owner, address recipient, uint256 amount) private {
        require(balanceOf[owner] >= amount, "BALANCE");
        balanceOf[owner] -= amount;
        uint256 fee = amount * feeBps / 10_000;
        uint256 received = amount - fee;
        balanceOf[recipient] += received;
        totalSupply -= fee;
        emit Transfer(owner, recipient, received);
        if (fee != 0) emit Transfer(owner, address(0), fee);
    }
}
