// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IAdapterRegistryManagement} from "./interfaces/IAdapterRegistryManagement.sol";

/// @notice UUPS-upgradeable registry with append-only admission of on-chain protocol adapters.
/// @dev Governance must preserve entry identities and storage compatibility across upgrades.
contract AdapterRegistry is Initializable, UUPSUpgradeable, IAdapterRegistryManagement {
    /// @custom:storage-location erc7201:mantle.aggregator.adapter.registry
    struct RegistryStorage {
        address governance;
        address guardian;
        uint256 adapterCount;
        mapping(uint16 adapterId => AdapterEntry) adapters;
        // Appended to preserve existing namespaced storage offsets.
        uint256 minimumGovernanceDelay;
    }

    // keccak256(abi.encode(uint256(keccak256("mantle.aggregator.adapter.registry")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant REGISTRY_SLOT = 0x17ef8dfa248f7b8897c6615b08de0af98a0b3dcdeb91fe43883ce891d7ba8b00;

    constructor() {
        _disableInitializers();
    }

    function _registryStorage() private pure returns (RegistryStorage storage s) {
        bytes32 slot = REGISTRY_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    /// @notice Initialize atomically through ERC1967Proxy construction.
    function initialize(address timelock, address guardian_) external initializer {
        if (timelock.code.length == 0) revert InvalidGovernance();
        uint256 delay = TimelockController(payable(timelock)).getMinDelay();
        if (delay == 0 || delay > type(uint32).max) revert InvalidGovernance();
        if (guardian_ == address(0)) revert InvalidGuardian();
        RegistryStorage storage s = _registryStorage();
        s.governance = timelock;
        s.minimumGovernanceDelay = delay;
        s.guardian = guardian_;
        emit GuardianChanged(address(0), guardian_);
    }

    /// @notice Deployment-time delay floor, captured from the configured Timelock.
    function MIN_GOVERNANCE_DELAY() public view returns (uint256) {
        return _registryStorage().minimumGovernanceDelay;
    }

    function governance() public view returns (address) {
        return _registryStorage().governance;
    }

    function guardian() public view returns (address) {
        return _registryStorage().guardian;
    }

    function adapterCount() public view returns (uint256) {
        return _registryStorage().adapterCount;
    }

    function registerAdapter(
        address executor,
        address quoter,
        QuoteMode quoteMode,
        uint32 quoteGasLimit,
        bytes32 revision
    ) external returns (uint16 adapterId) {
        _requireGovernance();
        if (!_isAdmissibleCode(executor)) revert InvalidExecutor();
        if (!_isAdmissibleCode(quoter)) revert InvalidQuoter();
        if (quoteMode == QuoteMode.NONE) revert InvalidQuoteMode();
        if (quoteGasLimit == 0) revert InvalidQuoteGasLimit();
        if (revision == bytes32(0)) revert InvalidRevision();
        RegistryStorage storage s = _registryStorage();
        if (s.adapterCount == type(uint16).max) revert AdapterIdExhausted();

        adapterId = uint16(++s.adapterCount);
        bytes32 executorCodehash = executor.codehash;
        bytes32 quoterCodehash = quoter.codehash;
        s.adapters[adapterId] = AdapterEntry({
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
        // Governance observes the same delay floor even on emergency actions, as in the router.
        if (msg.sender == governance()) _requireGovernance();
        else if (msg.sender != guardian()) revert Unauthorized();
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
        RegistryStorage storage s = _registryStorage();
        address previousGuardian = s.guardian;
        s.guardian = newGuardian;
        emit GuardianChanged(previousGuardian, newGuardian);
    }

    function _adapter(uint16 adapterId) private view returns (AdapterEntry storage entry) {
        entry = _registryStorage().adapters[adapterId];
        if (entry.executor == address(0)) revert AdapterNotFound(adapterId);
    }

    /// @dev Code present and not an EIP-7702 delegation designator (0xef0100 || target). A delegated account's code hash
    ///      covers only the 23-byte designator, while a call into it runs the target's code, which can change without
    ///      changing the recorded hash; the code-hash binding would no longer pin the code that executes.
    function _isAdmissibleCode(address account) private view returns (bool) {
        uint256 length = account.code.length;
        return length != 0 && !(length == 23 && bytes3(account.code) == 0xef0100);
    }

    function _requireGovernance() internal view {
        address timelock = governance();
        if (msg.sender != timelock) revert Unauthorized();
        if (MIN_GOVERNANCE_DELAY() == 0 || TimelockController(payable(timelock)).getMinDelay() < MIN_GOVERNANCE_DELAY())
        {
            revert InvalidGovernance();
        }
    }

    function _authorizeUpgrade(address) internal view override {
        _requireGovernance();
    }
}
