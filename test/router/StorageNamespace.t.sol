// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouterTestBase, FeeProduct} from "../helpers/RouterTestBase.sol";

/// @notice Check actual proxy writes against ERC-7201, including nested fee mappings.
contract RouterStorageNamespaceTest is RouterTestBase {
    function namespace(string memory name) private pure returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(uint256(keccak256(bytes(name))) - 1))) & ~uint256(0xff));
    }

    function testRouterNamespaceLocations() public {
        uint256 slot = uint256(namespace("mantle.aggregator.router"));
        assertEq(address(uint160(uint256(vm.load(address(router), bytes32(slot))))), address(wrapped));
        assertEq(address(uint160(uint256(vm.load(address(router), bytes32(slot + 1))))), address(registry));
        uint256 packed = uint256(vm.load(address(router), bytes32(slot + 2)));
        assertEq(address(uint160(packed)), address(engine));
        assertEq(uint64(packed >> 160), 2);
        slot = uint256(namespace("mantle.aggregator.governance"));
        assertEq(address(uint160(uint256(vm.load(address(router), bytes32(slot))))), address(timelock));
        assertEq(address(uint160(uint256(vm.load(address(router), bytes32(slot + 1))))), operator_);
        pause();
        packed = uint256(vm.load(address(router), bytes32(slot + 2)));
        assertEq(address(uint160(packed)), guardian_);
        assertEq(uint8(packed >> 160), 1);
        slot = uint256(namespace("mantle.aggregator.fees"));
        bytes32 current = keccak256(abi.encode(uint8(FeeProduct.SPOT), slot + 1));
        assertEq(vm.load(address(router), current), spotHash);
        bytes32 policy = keccak256(abi.encode(spotHash, slot));
        packed = uint256(vm.load(address(router), policy));
        assertEq(uint8(packed), uint8(FeeProduct.SPOT));
        assertEq(address(uint160(packed >> 24)), treasury);
        // exists/enabled follow the nested FeePolicy struct in a new slot.
        assertEq(uint16(uint256(vm.load(address(router), bytes32(uint256(policy) + 1)))), 0x0101);
    }
}
