// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";

contract RouterAccessManager is AccessManager {
    uint64 public constant UPGRADER_ROLE = 1;
    uint64 public constant CONFIG_ROLE = 2;
    uint64 public constant GUARDIAN_ROLE = 3;
    uint64 public constant RESUMER_ROLE = 4;

    uint32 public immutable MINIMUM_SETBACK;

    error MinimumSetbackTooShort(uint32 supplied);

    constructor(address initialAdmin, uint32 minimumSetback_) AccessManager(initialAdmin) {
        if (minimumSetback_ < 10 minutes) revert MinimumSetbackTooShort(minimumSetback_);
        MINIMUM_SETBACK = minimumSetback_;
    }

    function minSetback() public view override returns (uint32) {
        return MINIMUM_SETBACK;
    }
}
