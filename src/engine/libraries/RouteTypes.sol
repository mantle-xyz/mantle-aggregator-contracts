// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IAdapterRegistry} from "../../interfaces/IAdapterRegistry.sol";

library RouteTypes {
    uint8 internal constant FORMAT_VERSION = 1;
    uint8 internal constant SWAP = 0;
    uint8 internal constant JIT_SWAP = 1;
    uint8 internal constant SINGLE = 0;
    uint8 internal constant MERGE_INTO = 1;
    uint8 internal constant ALL = 0;
    uint8 internal constant BPS = 1;
    uint8 internal constant REMAINDER = 2;

    struct Candidate {
        uint16 adapterId;
        bytes data;
        IAdapterRegistry.AdapterEntry entry;
    }

    struct Input {
        uint8 mode;
        uint8 slot;
        uint8 amountMode;
        uint16 bps;
        uint8[] members;
    }

    struct Instruction {
        uint8 opcode;
        uint8 outputSlot;
        Input input;
        Candidate[] candidates; // baseline is index 0
        uint16 minImprovementBps;
    }

    struct Program {
        address[] tokens;
        uint8[] slotTokens;
        Instruction[] instructions;
    }

    struct BalanceSlot {
        uint256 baseAmount;
        uint256 consumed;
        bool ready;
        bool closed;
    }
}
