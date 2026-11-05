// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Test-only two-owner wallet for RPC end-to-end tests. This is not a Safe implementation.
contract E2ERoleWallet {
    address public immutable FIRST;
    address public immutable SECOND;
    uint256 public nonce;
    mapping(bytes32 => uint8) private approvals;

    constructor(address first, address second) {
        require(first != address(0) && second != address(0) && first != second, "invalid owners");
        FIRST = first;
        SECOND = second;
    }

    function operation(address target, bytes calldata data) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), nonce, target, keccak256(data)));
    }

    function approve(address target, bytes calldata data) external {
        require(msg.sender == FIRST || msg.sender == SECOND, "not owner");
        approvals[operation(target, data)] |= msg.sender == FIRST ? 1 : 2;
    }

    function execute(address target, bytes calldata data) external {
        require(msg.sender == FIRST || msg.sender == SECOND, "not owner");
        bytes32 id = operation(target, data);
        require(approvals[id] == 3, "two approvals required");
        delete approvals[id];
        ++nonce;
        (bool ok, bytes memory result) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        }
    }
}

/// @notice Test-only native recipient for late settlement rollback scenarios.
contract E2ERejectNative {
    receive() external payable {
        revert("native rejected");
    }
}
