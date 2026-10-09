// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Registry integration boundary only; its implementation is outside the router subsystem.
interface IAdapterRegistry {
    enum QuoteMode {
        NONE,
        STATIC,
        SANDBOX_CALL
    }

    struct AdapterEntry {
        address executor;
        address quoter;
        QuoteMode quoteMode;
        uint32 quoteGasLimit;
        bool enabled;
        bytes32 executorCodehash;
        bytes32 quoterCodehash;
        bytes32 revision;
    }
    /// @dev Missing entries must revert or return a disabled/empty entry. IDs are append-only.
    function getAdapter(uint16 adapterId) external view returns (AdapterEntry memory);
}
