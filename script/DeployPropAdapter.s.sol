// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

import {MantleAggregatorRouter} from "../src/MantleAggregatorRouter.sol";
import {RouterAccessManager} from "../src/RouterAccessManager.sol";
import {PropAMMAdapter} from "../src/adapters/PropAMMAdapter.sol";
import {IMantlePropAmmVenue} from "../src/interfaces/IPropAMM.sol";

/// @title Incremental Prop AMM Adapter deployment
/// @notice Binds one additional Adapter to an already-deployed Router and routes
///         it through the Router's AccessManager.
/// @dev Exists because `PropAMMAdapter.PROP_VENUE` is immutable: a second Venue
///      needs a second Adapter, and the full Deploy script would stand up a new
///      Router alongside it. Split into two broadcasts because CONFIG_ROLE
///      carries an execution delay — `run` deploys and schedules, `enable` is
///      replayed once the delay has elapsed and consumes the scheduled
///      operation. Nothing here writes the deployment manifest: the manifest is
///      one file per Router and rewriting all of its fields from a script that
///      only knows about one Adapter is how fields get silently dropped.
///
///      A Venue that is itself replaced leaves its Adapter pointing at an
///      address nobody quotes any more, so `RETIRE_ADAPTER` schedules that one
///      off in the same broadcast. Both operations then share one delay window
///      rather than serialising two, which matters because the window is the
///      whole cost of the change.
contract DeployPropAdapter is Script {
    error DeployerLacksConfigRole(address deployer);
    error RouterAuthorityMismatch(address routerAuthority);
    error AdapterAlreadyEnabled(address adapter);
    error RetiredAdapterNotEnabled(address adapter);

    /// @notice Deploys the Adapter and schedules the Router call that enables it.
    /// @dev Prints the Adapter address and the timestamp the enable becomes
    ///      callable. Both are operator input to the second step. Set the
    ///      optional `RETIRE_ADAPTER` to schedule a superseded Adapter off in
    ///      the same window.
    /// @return adapter Newly deployed Adapter.
    function run() external returns (PropAMMAdapter adapter) {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        MantleAggregatorRouter router = MantleAggregatorRouter(payable(vm.envAddress("ROUTER_PROXY")));
        address propVenue = vm.envAddress("PROP_VENUE");
        address retire = vm.envOr("RETIRE_ADAPTER", address(0));

        RouterAccessManager manager = _manager(router);
        address propFactory = _validatePropVenue(propVenue);
        (bool isMember, uint32 executionDelay) = manager.hasRole(manager.CONFIG_ROLE(), deployer);
        if (!isMember) revert DeployerLacksConfigRole(deployer);
        // Scheduling a disable for something already disabled would leave an
        // operation nobody can execute, and the second step would then revert
        // on a stale schedule rather than on the real mistake.
        if (retire != address(0) && !router.adapterEnabled(retire)) revert RetiredAdapterNotEnabled(retire);

        vm.startBroadcast(deployerKey);
        adapter = new PropAMMAdapter(address(router), propVenue);
        // `when = 0` means the earliest the manager allows, which is the role's
        // own execution delay. Scheduling in the same broadcast as the deploy
        // keeps the two from drifting apart across operator sessions.
        (bytes32 operationId,) = manager.schedule(
            address(router),
            abi.encodeCall(MantleAggregatorRouter.setAdapterEnabled, (address(adapter), true)),
            0
        );
        bytes32 retireOperationId;
        if (retire != address(0)) {
            (retireOperationId,) = manager.schedule(
                address(router), abi.encodeCall(MantleAggregatorRouter.setAdapterEnabled, (retire, false)), 0
            );
        }
        vm.stopBroadcast();

        require(adapter.ROUTER() == address(router), "ADAPTER_ROUTER");
        require(adapter.PROP_VENUE() == propVenue, "ADAPTER_PROP_VENUE");

        console.log("propAdapter", address(adapter));
        console.log("propVenue", propVenue);
        console.log("propFactory", propFactory);
        console.log("executionDelaySeconds", executionDelay);
        console.log("enableReadyAt", manager.getSchedule(operationId));
        console.logBytes32(operationId);
        if (retire != address(0)) {
            console.log("retireAdapter", retire);
            console.log("retireReadyAt", manager.getSchedule(retireOperationId));
            console.logBytes32(retireOperationId);
        }
    }

    /// @notice Executes the scheduled enable once its delay has elapsed.
    /// @dev Calls the Router directly rather than `manager.execute`: the
    ///      `restricted` modifier consumes the scheduled operation on the way
    ///      through, so this is the same authorization path a human operator
    ///      would take from a wallet.
    function enable() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        MantleAggregatorRouter router = MantleAggregatorRouter(payable(vm.envAddress("ROUTER_PROXY")));
        address adapter = vm.envAddress("PROP_ADAPTER");
        address retire = vm.envOr("RETIRE_ADAPTER", address(0));

        _manager(router);
        require(adapter.code.length != 0, "ADAPTER_CODE");
        require(PropAMMAdapter(adapter).ROUTER() == address(router), "ADAPTER_ROUTER");
        require(PropAMMAdapter(adapter).PROP_VENUE() != address(0), "ADAPTER_PROP_VENUE");
        // Re-running after a successful enable would consume a scheduled
        // operation that no longer exists and revert with an opaque manager
        // error; say what actually happened instead.
        if (router.adapterEnabled(adapter)) revert AdapterAlreadyEnabled(adapter);

        vm.startBroadcast(deployerKey);
        router.setAdapterEnabled(adapter, true);
        if (retire != address(0)) {
            router.setAdapterEnabled(retire, false);
        }
        vm.stopBroadcast();

        require(router.adapterEnabled(adapter), "ADAPTER_DISABLED");
        console.log("enabled", adapter);
        if (retire != address(0)) {
            require(!router.adapterEnabled(retire), "RETIRE_STILL_ENABLED");
            console.log("retired", retire);
        }
    }

    /// @dev Resolves the Router's manager and rejects a Router whose authority
    ///      is not one, which is the cheap way to catch a wrong ROUTER_PROXY
    ///      before anything is broadcast.
    function _manager(MantleAggregatorRouter router) private view returns (RouterAccessManager manager) {
        require(address(router).code.length != 0, "ROUTER_CODE");
        address authority = IAccessManaged(address(router)).authority();
        if (authority.code.length == 0) revert RouterAuthorityMismatch(authority);
        manager = RouterAccessManager(authority);
        require(manager.CONFIG_ROLE() == 2, "MANAGER_SHAPE");
    }

    /// @dev Same gate the full deployment applies: a Venue that cannot name a
    ///      deployed Factory is not a Venue this Adapter should be bound to,
    ///      and the binding is immutable.
    function _validatePropVenue(address propVenue) private view returns (address factoryAddress) {
        require(propVenue != address(0) && propVenue.code.length != 0, "PROP_VENUE");
        try IMantlePropAmmVenue(propVenue).factory() returns (address value) {
            factoryAddress = value;
        } catch {
            revert("PROP_VENUE_FACTORY");
        }
        require(factoryAddress != address(0) && factoryAddress.code.length != 0, "PROP_FACTORY");
    }
}
