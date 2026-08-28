// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice WETH9-shaped wrapped native token used by the native MNT tests.
/// @dev Mirrors two on-chain properties of the real WMNT deployment: `deposit` and `withdraw`
/// are backed 1:1 by held native currency, and a plain value transfer is re-wrapped by
/// `receive`. Dropping the second would make the wrapped-native-recipient test pass because
/// the payout reverts, hiding the silent-loss path it exists to close.
contract MockWrappedNative {
    string public constant name = "Mock Wrapped Native";
    string public constant symbol = "MWN";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address account => uint256) public balanceOf;
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    bool public depositReverts;
    bool public withdrawReverts;
    /// @dev Sends back less native currency than requested, to exercise the unwrap delta check.
    uint256 public withdrawShortfall;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);
    event Deposit(address indexed account, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);

    error DepositDisabled();
    error WithdrawDisabled();
    error InsufficientBalance();
    error InsufficientAllowance();

    function setDepositReverts(bool enabled) external {
        depositReverts = enabled;
    }

    function setWithdrawReverts(bool enabled) external {
        withdrawReverts = enabled;
    }

    function setWithdrawShortfall(uint256 shortfall) external {
        withdrawShortfall = shortfall;
    }

    /// @dev Lets an Adapter deliver wrapped native as swap output without routing real value
    /// through it. Tests must `vm.deal` this contract so `withdraw` stays backed, matching the
    /// large native reserve the real deployment holds.
    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
        totalSupply += amount;
        emit Transfer(address(0), recipient, amount);
    }

    function deposit() public payable {
        if (depositReverts) revert DepositDisabled();
        balanceOf[msg.sender] += msg.value;
        totalSupply += msg.value;
        emit Deposit(msg.sender, msg.value);
        emit Transfer(address(0), msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        if (withdrawReverts) revert WithdrawDisabled();
        if (balanceOf[msg.sender] < amount) revert InsufficientBalance();
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        emit Withdrawal(msg.sender, amount);
        emit Transfer(msg.sender, address(0), amount);
        (bool ok,) = msg.sender.call{value: amount - withdrawShortfall}("");
        require(ok, "native transfer failed");
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 currentAllowance = allowance[from][msg.sender];
        if (currentAllowance < amount) revert InsufficientAllowance();
        if (currentAllowance != type(uint256).max) {
            allowance[from][msg.sender] = currentAllowance - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    /// @dev The WETH9 behaviour the Router must defend against: value sent with no calldata
    /// is wrapped and credited to the sender, so the transfer succeeds and delivers nothing.
    receive() external payable {
        deposit();
    }

    function _transfer(address from, address to, uint256 amount) private {
        if (balanceOf[from] < amount) revert InsufficientBalance();
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}
