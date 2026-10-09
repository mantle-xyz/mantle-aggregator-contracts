// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {AggregatorRouter} from "../../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../../src/router/RouterEngine.sol";

/// @dev solc does not include ERC-7201 structs in ordinary contract storage-layout output.
/// These test-only probes materialize the actual inherited types for compiler-checked fixtures.
/// They must never be deployed. Namespace addresses are checked separately in StorageNamespace.t.sol.
contract RouterLayoutProbe is AggregatorRouter {
    RouterStorage private routerLayout;
    GovernanceStorage private governanceLayout;
    FeeStorage private feeLayout;
}

contract EngineLayoutProbe is RouterEngine {
    EngineStorage private engineLayout;
}
