// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase} from "../helpers/RouterTestBase.sol";

contract ExecutionVersionEncodingTest is RouterTestBase {
    function testPublishedExecutionVersionVector() public pure {
        // Independently generated with Cast's standard ABI encoder. No selector is included.
        bytes32 version = keccak256(
            _wire(
                5000,
                address(0x1111111111111111111111111111111111111111),
                3,
                address(0x2222222222222222222222222222222222222222),
                7
            )
        );
        assertEq(version, 0x9ac989345b7494e9b3ec2d30d2d0e773f54216055ba8cc0f297dacb4130473b6);
    }

    function testProxyGetterMatchesPublishedEncoding() public {
        vm.chainId(5000);
        // Router initialization starts at 1; the fixture's initial Engine binding increments to 2.
        bytes32 expected = keccak256(_wire(block.chainid, address(router), 2, address(engine), 1));
        assertEq(router.executionVersion(), expected);
    }

    function _wire(
        uint256 chainId,
        address routerProxy,
        uint64 routerRevision,
        address engineProxy,
        uint64 engineRevision
    ) private pure returns (bytes memory) {
        // Six head words, then a dynamic string length and its right-padded data word.
        // Build the layout explicitly so this check does not repeat the production abi.encode call.
        return bytes.concat(
            bytes32(uint256(192)),
            bytes32(chainId),
            bytes32(uint256(uint160(routerProxy))),
            bytes32(uint256(routerRevision)),
            bytes32(uint256(uint160(engineProxy))),
            bytes32(uint256(engineRevision)),
            bytes32(uint256(30)),
            bytes32("mantle.aggregator.execution.v1")
        );
    }
}
