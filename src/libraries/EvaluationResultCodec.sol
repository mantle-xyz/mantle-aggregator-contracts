// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

library EvaluationResultCodec {
    uint8 internal constant NOT_EVALUATED = 0;
    uint8 internal constant ADAPTER_DISABLED = 1;
    uint8 internal constant QUOTE_CALL_FAILED = 2;
    uint8 internal constant QUOTE_RETURNED = 3;

    /// @dev Sets the two-bit evaluation code for one calldata Candidate index.
    function setCode(uint256 evaluationState, uint8 candidateIndex, uint8 code) internal pure returns (uint256) {
        return evaluationState | (uint256(code) << (uint256(candidateIndex) * 2));
    }

    /// @dev Packs the selected Candidate into the low byte and moves evaluation codes above it.
    function encode(uint8 selectedIndex, uint256 evaluationState) internal pure returns (uint256) {
        return uint256(selectedIndex) | (evaluationState << 8);
    }
}
