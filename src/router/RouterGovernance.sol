// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

abstract contract RouterGovernance is Initializable, ReentrancyGuardTransient {
    /// @custom:storage-location erc7201:mantle.aggregator.governance
    struct GovernanceStorage {
        address governance;
        address operator;
        address guardian;
        bool swapPaused;
        // Appended to preserve existing namespaced storage offsets.
        uint256 minimumGovernanceDelay;
    }
    bytes32 private constant GOVERNANCE_SLOT = 0x085207670290df59a4c6fc587afcd78e0c400ebee70d958f9479b3122ccfb800;
    error Unauthorized();
    error InvalidGovernance();
    error EntryPaused();
    event RolesSet(address indexed operator, address indexed guardian);
    event PauseSet(bool paused);
    error UpgradeRequiresPause();

    function _governanceStorage() private pure returns (GovernanceStorage storage s) {
        bytes32 slot = GOVERNANCE_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    function _initializeGovernance(address timelock, address operator_, address guardian_) internal onlyInitializing {
        if (timelock.code.length == 0) revert InvalidGovernance();
        uint256 delay = TimelockController(payable(timelock)).getMinDelay();
        if (delay == 0 || delay > type(uint32).max) revert InvalidGovernance();
        _validateRoles(timelock, operator_, guardian_);
        GovernanceStorage storage s = _governanceStorage();
        s.governance = timelock;
        s.minimumGovernanceDelay = delay;
        s.operator = operator_;
        s.guardian = guardian_;
        // Initial Engine and fee configuration are scheduled through the same timelock.
        s.swapPaused = true;
        emit RolesSet(operator_, guardian_);
    }

    /// @notice Deployment-time delay floor, captured from the configured Timelock.
    function MIN_GOVERNANCE_DELAY() public view returns (uint256) {
        return _governanceStorage().minimumGovernanceDelay;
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

    function paused() public view returns (bool) {
        return _governanceStorage().swapPaused;
    }

    /// @notice Reports the active Router execution context, including funding and final payout.
    function executionActive() public view returns (bool) {
        return _reentrancyGuardEntered();
    }

    function _requireGovernance() internal view {
        if (msg.sender != governance()) revert Unauthorized();
        if (
            MIN_GOVERNANCE_DELAY() == 0
                || TimelockController(payable(msg.sender)).getMinDelay() < MIN_GOVERNANCE_DELAY()
        ) revert InvalidGovernance();
    }

    function _requireEmergency() internal view {
        if (msg.sender == governance()) _requireGovernance();
        else if (msg.sender != guardian()) revert Unauthorized();
    }

    function setRoles(address operator_, address guardian_) external nonReentrant {
        _requireGovernance();
        GovernanceStorage storage s = _governanceStorage();
        _validateRoles(s.governance, operator_, guardian_);
        s.operator = operator_;
        s.guardian = guardian_;
        emit RolesSet(operator_, guardian_);
    }

    /// @dev Basic account checks, not proof of multisig owners or threshold. Guardian may be an EOA.
    function _validateRoles(address timelock, address operator_, address guardian_) private view {
        if (
            operator_ == address(0) || operator_ == address(this) || operator_ == timelock || guardian_ == address(0)
                || guardian_ == address(this) || guardian_ == timelock
        ) revert InvalidGovernance();
        uint256 codeLength = operator_.code.length;
        // An EIP-7702 delegation still permits transactions authorized by a single EOA key.
        if (codeLength == 0 || (codeLength == 23 && bytes3(operator_.code) == 0xef0100)) {
            revert InvalidGovernance();
        }
    }

    function setPaused(bool pause_) external nonReentrant {
        if (pause_) _requireEmergency();
        else if (msg.sender != operator()) _requireGovernance();
        GovernanceStorage storage s = _governanceStorage();
        s.swapPaused = pause_;
        emit PauseSet(pause_);
    }
}
