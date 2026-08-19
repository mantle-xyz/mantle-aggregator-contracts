// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

library RouteResultCodec {
    uint8 internal constant NOT_ATTEMPTED = 0;
    uint8 internal constant ATTEMPT_FAILED = 1;

    function setFailureCode(uint256 failureState, uint8 candidateIndex, uint8 code) internal pure returns (uint256) {
        return failureState | (uint256(code) << (uint256(candidateIndex) * 2));
    }

    function encode(uint8 successfulIndex, uint256 failureState) internal pure returns (uint256) {
        return uint256(successfulIndex) | (failureState << 8);
    }

    function executedIndex(uint256 routeResult) internal pure returns (uint8) {
        // The encoding reserves the low eight bits exclusively for the index.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint8(routeResult);
    }

    function failureCode(uint256 routeResult, uint8 candidateIndex) internal pure returns (uint8) {
        return uint8((routeResult >> (8 + uint256(candidateIndex) * 2)) & 0x03);
    }
}
