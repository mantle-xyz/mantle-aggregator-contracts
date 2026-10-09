// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

library RouteBuilder {
    function candidate(uint16 id, address venue, uint8 payment) internal pure returns (bytes memory) {
        bytes memory data = abi.encode(venue, payment);
        return abi.encodePacked(id, uint16(data.length), data);
    }

    function single(uint8 opcode, uint8 source, uint8 mode, uint16 bps, uint8 output, bytes memory payload)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(opcode, uint8(0), output, uint16(payload.length), source, mode, bps, payload);
    }

    function merge(
        uint8 opcode,
        uint8 merged,
        uint8 mode,
        uint16 bps,
        bytes memory members,
        uint8 output,
        bytes memory payload
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            opcode, uint8(1), output, uint16(payload.length), merged, mode, bps, uint8(members.length), members, payload
        );
    }

    function route(address[] memory tokens, bytes memory slotTokens, bytes[] memory instructions)
        internal
        pure
        returns (bytes memory data)
    {
        data = abi.encodePacked(uint8(1), uint8(tokens.length), uint8(slotTokens.length), uint16(instructions.length));
        for (uint256 i; i < tokens.length; ++i) {
            data = bytes.concat(data, bytes20(tokens[i]));
        }
        data = bytes.concat(data, slotTokens);
        for (uint256 i; i < instructions.length; ++i) {
            data = bytes.concat(data, instructions[i]);
        }
    }
}
