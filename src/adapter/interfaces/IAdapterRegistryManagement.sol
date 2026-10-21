// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAdapterRegistry} from "../../interfaces/IAdapterRegistry.sol";

/// @notice Management surface for the append-only adapter registry.
/// @dev The router read interface remains independent of registry administration.
interface IAdapterRegistryManagement is IAdapterRegistry {
    error Unauthorized();
    error InvalidGovernance();
    error InvalidGuardian();
    error InvalidExecutor();
    error InvalidQuoter();
    error InvalidQuoteMode();
    error InvalidQuoteGasLimit();
    error InvalidRevision();
    error AdapterNotFound(uint16 adapterId);
    error AdapterIdExhausted();

    event AdapterRegistered(
        uint16 indexed adapterId,
        address indexed executor,
        address indexed quoter,
        QuoteMode quoteMode,
        uint32 quoteGasLimit,
        bytes32 executorCodehash,
        bytes32 quoterCodehash,
        bytes32 revision
    );
    event AdapterEnabled(uint16 indexed adapterId, bool enabled);
    event GuardianChanged(address indexed previousGuardian, address indexed newGuardian);

    function governance() external view returns (address);
    function MIN_GOVERNANCE_DELAY() external view returns (uint256);
    function guardian() external view returns (address);
    function adapterCount() external view returns (uint256);

    /// @notice Set initial governance and guardian through an atomic proxy deployment.
    function initialize(address timelock, address guardian) external;

    /// @notice Register a new immutable adapter identity under the next ID.
    /// @dev IDs start at one; disabled entries are never replaced or reused.
    function registerAdapter(
        address executor,
        address quoter,
        QuoteMode quoteMode,
        uint32 quoteGasLimit,
        bytes32 revision
    ) external returns (uint16 adapterId);

    /// @notice Guardian or governance may disable an existing adapter.
    function disableAdapter(uint16 adapterId) external;

    /// @notice Only delayed governance may restore an existing adapter.
    function enableAdapter(uint16 adapterId) external;

    /// @notice Only delayed governance may replace the nonzero guardian.
    function setGuardian(address newGuardian) external;
}
