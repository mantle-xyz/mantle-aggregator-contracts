// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAdapterRegistryManagement} from "./interfaces/IAdapterRegistryManagement.sol";

/// @notice Non-upgradeable, append-only registry for M5 protocol adapters.
/// @dev Admission metadata is immutable. Only availability and the guardian can change.
contract AdapterRegistry is IAdapterRegistryManagement {
    uint256 public constant MIN_GOVERNANCE_DELAY = 48 hours;

    address public immutable governance;
    address public guardian;
    uint256 public adapterCount;
    mapping(uint16 adapterId => AdapterEntry) private _adapters;

    constructor(address timelock, address guardian_) {
        if (timelock.code.length == 0 || TimelockController(payable(timelock)).getMinDelay() < MIN_GOVERNANCE_DELAY) {
            revert InvalidGovernance();
        }
        if (guardian_ == address(0)) revert InvalidGuardian();
        governance = timelock;
        guardian = guardian_;
        emit GuardianChanged(address(0), guardian_);
    }

    function registerAdapter(
        address executor,
        address quoter,
        QuoteMode quoteMode,
        uint32 quoteGasLimit,
        bytes32 revision
    ) external returns (uint16 adapterId) {
        _requireGovernance();
        if (executor.code.length == 0) revert InvalidExecutor();
        if (quoter.code.length == 0) revert InvalidQuoter();
        if (quoteMode == QuoteMode.NONE) revert InvalidQuoteMode();
        if (quoteGasLimit == 0) revert InvalidQuoteGasLimit();
        if (revision == bytes32(0)) revert InvalidRevision();
        if (adapterCount == type(uint16).max) revert AdapterIdExhausted();

        adapterId = uint16(++adapterCount);
        bytes32 executorCodehash = executor.codehash;
        bytes32 quoterCodehash = quoter.codehash;
        _adapters[adapterId] = AdapterEntry({
            executor: executor,
            quoter: quoter,
            quoteMode: quoteMode,
            quoteGasLimit: quoteGasLimit,
            enabled: true,
            executorCodehash: executorCodehash,
            quoterCodehash: quoterCodehash,
            revision: revision
        });
        emit AdapterRegistered(
            adapterId, executor, quoter, quoteMode, quoteGasLimit, executorCodehash, quoterCodehash, revision
        );
    }

    function getAdapter(uint16 adapterId) external view returns (AdapterEntry memory) {
        return _adapter(adapterId);
    }

    function disableAdapter(uint16 adapterId) external {
        // Governance observes the same delay floor even on emergency actions, as in M5.
        if (msg.sender == governance) _requireGovernance();
        else if (msg.sender != guardian) revert Unauthorized();
        _adapter(adapterId).enabled = false;
        emit AdapterEnabled(adapterId, false);
    }

    function enableAdapter(uint16 adapterId) external {
        _requireGovernance();
        _adapter(adapterId).enabled = true;
        emit AdapterEnabled(adapterId, true);
    }

    function setGuardian(address newGuardian) external {
        _requireGovernance();
        if (newGuardian == address(0)) revert InvalidGuardian();
        address previousGuardian = guardian;
        guardian = newGuardian;
        emit GuardianChanged(previousGuardian, newGuardian);
    }

    function _adapter(uint16 adapterId) private view returns (AdapterEntry storage entry) {
        entry = _adapters[adapterId];
        if (entry.executor == address(0)) revert AdapterNotFound(adapterId);
    }

    function _requireGovernance() private view {
        if (msg.sender != governance) revert Unauthorized();
        if (TimelockController(payable(governance)).getMinDelay() < MIN_GOVERNANCE_DELAY) {
            revert InvalidGovernance();
        }
    }
}
