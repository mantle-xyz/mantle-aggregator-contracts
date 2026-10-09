// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

abstract contract RouterGovernance is Initializable, ReentrancyGuardTransient {
    uint256 public constant MIN_GOVERNANCE_DELAY = 48 hours;

    /// @custom:storage-location erc7201:mantle.aggregator.m5.governance
    struct GovernanceStorage {
        address governance;
        address operator;
        address guardian;
        bool swapPaused;
        bool ordersPaused;
    }
    bytes32 private constant GOVERNANCE_SLOT = 0x72ced92b9363b5673e27625c5b34044d9eddbff0fc7fe623c2bcdbe7a290b600;
    error Unauthorized();
    error InvalidGovernance();
    error EntryPaused();
    event RolesSet(address indexed operator, address indexed guardian);
    event EntryPauseSet(bool indexed orderEntry, bool paused);

    function _governanceStorage() private pure returns (GovernanceStorage storage s) {
        bytes32 slot = GOVERNANCE_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    function _initializeGovernance(address timelock, address operator_, address guardian_) internal onlyInitializing {
        if (
            timelock.code.length == 0 || TimelockController(payable(timelock)).getMinDelay() < MIN_GOVERNANCE_DELAY
                || operator_ == address(0) || guardian_ == address(0)
        ) revert InvalidGovernance();
        GovernanceStorage storage s = _governanceStorage();
        s.governance = timelock;
        s.operator = operator_;
        s.guardian = guardian_;
        // Initial Engine and fee configuration are scheduled through the same timelock.
        s.swapPaused = true;
        s.ordersPaused = true;
        emit RolesSet(operator_, guardian_);
    }

    function governance() public view returns (address) {
        return _governanceStorage().governance;
    }

    function operator() public view returns (address) {
        return _governanceStorage().operator;
    }

    function guardian() public view returns (address) {
        return _governanceStorage().guardian;
    }

    function entryPaused(bool orderEntry) public view returns (bool) {
        return orderEntry ? _governanceStorage().ordersPaused : _governanceStorage().swapPaused;
    }

    function _requireGovernance() internal view {
        if (msg.sender != governance()) revert Unauthorized();
        if (TimelockController(payable(msg.sender)).getMinDelay() < MIN_GOVERNANCE_DELAY) revert InvalidGovernance();
    }

    function _requireEmergency() internal view {
        if (msg.sender == governance()) _requireGovernance();
        else if (msg.sender != guardian()) revert Unauthorized();
    }

    function setRoles(address operator_, address guardian_) external nonReentrant {
        _requireGovernance();
        if (operator_ == address(0) || guardian_ == address(0)) revert InvalidGovernance();
        _governanceStorage().operator = operator_;
        _governanceStorage().guardian = guardian_;
        emit RolesSet(operator_, guardian_);
    }

    function setEntryPaused(bool orderEntry, bool paused) external nonReentrant {
        if (paused) _requireEmergency();
        else if (msg.sender != operator()) _requireGovernance();
        GovernanceStorage storage s = _governanceStorage();
        if (orderEntry) s.ordersPaused = paused;
        else s.swapPaused = paused;
        emit EntryPauseSet(orderEntry, paused);
    }
}
