// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MantleAggregatorRouter} from "../src/MantleAggregatorRouter.sol";
import {RouterAccessManager} from "../src/RouterAccessManager.sol";
import {PropAMMAdapter} from "../src/adapters/PropAMMAdapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {IMantlePropAmmVenue} from "../src/interfaces/IPropAMM.sol";
import {IUniswapV3PeripheryImmutableState} from "../src/interfaces/IUniswapV3.sol";

contract Deploy is Script {
    uint32 private constant UPGRADER_DELAY = 1 hours;
    uint32 private constant CONFIG_DELAY = 10 minutes;
    uint32 private constant GUARDIAN_DELAY = 0;
    uint32 private constant RESUMER_DELAY = 10 minutes;
    uint32 private constant TARGET_ADMIN_DELAY = 1 hours;

    struct Accounts {
        address admin;
        address upgrader;
        address config;
        address guardian;
        address resumer;
    }

    struct ProtocolDependencies {
        address wrappedNative;
        address propVenue;
        address v3Factory;
        address quoterV2;
        address swapRouter;
    }

    struct Deployment {
        RouterAccessManager manager;
        MantleAggregatorRouter implementation;
        MantleAggregatorRouter router;
        PropAMMAdapter propAdapter;
        UniswapV3Adapter v3Adapter;
    }

    function run() external returns (Deployment memory deployment) {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        Accounts memory accounts = _accounts();
        _validateAccounts(accounts);
        ProtocolDependencies memory dependencies = _dependencies();
        _validateWrappedNative(dependencies.wrappedNative);
        address propFactory = _validatePropVenue(dependencies.propVenue);
        _validateV3Dependencies(dependencies.v3Factory, dependencies.quoterV2, dependencies.swapRouter);
        uint32 minimumSetback = _minimumSetback();

        vm.startBroadcast(deployerKey);

        deployment.manager = new RouterAccessManager(deployer, minimumSetback);
        deployment.implementation = new MantleAggregatorRouter();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(deployment.implementation),
            abi.encodeCall(MantleAggregatorRouter.initialize, (address(deployment.manager), dependencies.wrappedNative))
        );
        deployment.router = MantleAggregatorRouter(payable(address(proxy)));
        deployment.propAdapter = new PropAMMAdapter(address(deployment.router), dependencies.propVenue);
        deployment.v3Adapter = new UniswapV3Adapter(
            address(deployment.router), dependencies.v3Factory, dependencies.quoterV2, dependencies.swapRouter
        );

        deployment.router.setAdapterEnabled(address(deployment.propAdapter), true);
        deployment.router.setAdapterEnabled(address(deployment.v3Adapter), true);

        _configureRoles(deployment.manager, deployment.router, accounts);
        deployment.manager.setTargetAdminDelay(address(deployment.router), TARGET_ADMIN_DELAY);

        deployment.manager.grantRole(deployment.manager.ADMIN_ROLE(), accounts.admin, 0);
        if (accounts.admin != deployer) {
            deployment.manager.renounceRole(deployment.manager.ADMIN_ROLE(), deployer);
        }

        vm.stopBroadcast();

        _verify(deployment, dependencies, accounts);
        _writeManifest(deployment, dependencies, propFactory, accounts, minimumSetback);
    }

    function _configureRoles(RouterAccessManager manager, MantleAggregatorRouter router, Accounts memory accounts)
        private
    {
        manager.labelRole(manager.UPGRADER_ROLE(), "UPGRADER");
        manager.labelRole(manager.CONFIG_ROLE(), "CONFIG");
        manager.labelRole(manager.GUARDIAN_ROLE(), "GUARDIAN");
        manager.labelRole(manager.RESUMER_ROLE(), "RESUMER");

        manager.grantRole(manager.UPGRADER_ROLE(), accounts.upgrader, UPGRADER_DELAY);
        manager.grantRole(manager.CONFIG_ROLE(), accounts.config, CONFIG_DELAY);
        manager.grantRole(manager.GUARDIAN_ROLE(), accounts.guardian, GUARDIAN_DELAY);
        manager.grantRole(manager.RESUMER_ROLE(), accounts.resumer, RESUMER_DELAY);

        bytes4[] memory upgraderSelectors = new bytes4[](3);
        upgraderSelectors[0] = bytes4(keccak256("upgradeToAndCall(address,bytes)"));
        upgraderSelectors[1] = MantleAggregatorRouter.rescueRouterAsset.selector;
        upgraderSelectors[2] = MantleAggregatorRouter.rescueAdapterAsset.selector;
        manager.setTargetFunctionRole(address(router), upgraderSelectors, manager.UPGRADER_ROLE());

        bytes4[] memory configSelectors = new bytes4[](1);
        configSelectors[0] = MantleAggregatorRouter.setAdapterEnabled.selector;
        manager.setTargetFunctionRole(address(router), configSelectors, manager.CONFIG_ROLE());

        bytes4[] memory guardianSelectors = new bytes4[](1);
        guardianSelectors[0] = MantleAggregatorRouter.pause.selector;
        manager.setTargetFunctionRole(address(router), guardianSelectors, manager.GUARDIAN_ROLE());

        bytes4[] memory resumerSelectors = new bytes4[](1);
        resumerSelectors[0] = MantleAggregatorRouter.unpause.selector;
        manager.setTargetFunctionRole(address(router), resumerSelectors, manager.RESUMER_ROLE());
    }

    function _verify(Deployment memory deployment, ProtocolDependencies memory dependencies, Accounts memory accounts)
        private
        view
    {
        require(deployment.router.authority() == address(deployment.manager), "AUTHORITY");
        require(deployment.router.WMNT() == dependencies.wrappedNative, "ROUTER_WRAPPED_NATIVE");
        require(deployment.router.adapterEnabled(address(deployment.propAdapter)), "PROP_DISABLED");
        require(deployment.router.adapterEnabled(address(deployment.v3Adapter)), "V3_DISABLED");
        require(deployment.propAdapter.ROUTER() == address(deployment.router), "PROP_ROUTER");
        require(deployment.propAdapter.PROP_VENUE() == dependencies.propVenue, "PROP_VENUE");
        require(deployment.v3Adapter.ROUTER() == address(deployment.router), "V3_ROUTER");
        require(deployment.v3Adapter.V3_FACTORY() == dependencies.v3Factory, "V3_FACTORY");
        require(deployment.v3Adapter.QUOTER_V2() == dependencies.quoterV2, "V3_QUOTER_V2");
        require(deployment.v3Adapter.SWAP_ROUTER() == dependencies.swapRouter, "V3_SWAP_ROUTER");

        require(
            deployment.manager
                .getTargetFunctionRole(address(deployment.router), MantleAggregatorRouter.setAdapterEnabled.selector)
            == deployment.manager.CONFIG_ROLE(),
            "CONFIG_SELECTOR"
        );
        require(
            deployment.manager.getTargetFunctionRole(address(deployment.router), MantleAggregatorRouter.pause.selector)
                == deployment.manager.GUARDIAN_ROLE(),
            "PAUSE_SELECTOR"
        );
        require(
            deployment.manager
                .getTargetFunctionRole(address(deployment.router), MantleAggregatorRouter.unpause.selector)
                == deployment.manager.RESUMER_ROLE(),
            "UNPAUSE_SELECTOR"
        );

        (bool adminEnabled,) = deployment.manager.hasRole(deployment.manager.ADMIN_ROLE(), accounts.admin);
        require(adminEnabled, "ADMIN_ROLE");
    }

    function _writeManifest(
        Deployment memory deployment,
        ProtocolDependencies memory dependencies,
        address propFactory,
        Accounts memory accounts,
        uint32 minimumSetback
    ) private {
        string memory objectKey = "deployment";
        vm.serializeUint(objectKey, "chainId", block.chainid);
        vm.serializeUint(objectKey, "deployedAt", block.timestamp);
        vm.serializeString(objectKey, "openzeppelinVersion", "5.3.0");
        vm.serializeString(objectKey, "solcVersion", "0.8.26");
        vm.serializeString(objectKey, "evmVersion", "cancun");
        vm.serializeUint(objectKey, "hardMaxCandidates", deployment.router.HARD_MAX_CANDIDATES());
        vm.serializeUint(objectKey, "hardMaxAttempts", deployment.router.HARD_MAX_ATTEMPTS());
        vm.serializeUint(objectKey, "minimumSetbackSeconds", minimumSetback);
        vm.serializeUint(objectKey, "requestedTargetAdminDelaySeconds", TARGET_ADMIN_DELAY);
        vm.serializeUint(
            objectKey,
            "observedTargetAdminDelaySeconds",
            deployment.manager.getTargetAdminDelay(address(deployment.router))
        );
        vm.serializeAddress(objectKey, "accessManager", address(deployment.manager));
        vm.serializeAddress(objectKey, "routerImplementation", address(deployment.implementation));
        vm.serializeAddress(objectKey, "routerProxy", address(deployment.router));
        vm.serializeAddress(objectKey, "propAdapter", address(deployment.propAdapter));
        vm.serializeAddress(objectKey, "v3Adapter", address(deployment.v3Adapter));
        vm.serializeAddress(objectKey, "wrappedNative", dependencies.wrappedNative);
        vm.serializeAddress(objectKey, "nativeSentinel", deployment.router.NATIVE_SENTINEL());
        vm.serializeAddress(objectKey, "propVenue", dependencies.propVenue);
        vm.serializeAddress(objectKey, "propFactory", propFactory);
        vm.serializeAddress(objectKey, "v3Factory", dependencies.v3Factory);
        vm.serializeAddress(objectKey, "quoterV2", dependencies.quoterV2);
        vm.serializeAddress(objectKey, "swapRouter", dependencies.swapRouter);
        vm.serializeAddress(objectKey, "admin", accounts.admin);
        vm.serializeAddress(objectKey, "upgrader", accounts.upgrader);
        vm.serializeAddress(objectKey, "config", accounts.config);
        vm.serializeAddress(objectKey, "guardian", accounts.guardian);
        string memory json = vm.serializeAddress(objectKey, "resumer", accounts.resumer);

        string memory path = string.concat(
            "deployments/", vm.toString(block.chainid), "-", vm.toString(address(deployment.router)), ".json"
        );
        vm.writeJson(json, path);
    }

    function _accounts() private view returns (Accounts memory) {
        return Accounts({
            admin: vm.envAddress("ADMIN"),
            upgrader: vm.envAddress("UPGRADER"),
            config: vm.envAddress("CONFIG"),
            guardian: vm.envAddress("GUARDIAN"),
            resumer: vm.envAddress("RESUMER")
        });
    }

    function _dependencies() private view returns (ProtocolDependencies memory) {
        return ProtocolDependencies({
            wrappedNative: vm.envAddress("WRAPPED_NATIVE"),
            propVenue: vm.envAddress("PROP_VENUE"),
            v3Factory: vm.envAddress("V3_FACTORY"),
            quoterV2: vm.envAddress("V3_QUOTER_V2"),
            swapRouter: vm.envAddress("V3_SWAP_ROUTER")
        });
    }

    /// @dev Validates the configured Prop Venue and returns its immutable Factory.
    /// @dev The wrapped native token is bound once in `initialize` and has no setter, so a
    /// mistake here is only correctable by redeploying the Proxy. Probing `deposit` and
    /// `withdraw` selectors would be a heuristic, not a proof of WETH9 semantics, so this
    /// deliberately checks only what it can actually establish and treats the configured
    /// address as trusted operator input pinned per chain.
    function _validateWrappedNative(address wrappedNative) internal view {
        require(wrappedNative != address(0) && wrappedNative.code.length != 0, "WRAPPED_NATIVE");
    }

    function _validatePropVenue(address propVenue) internal view returns (address factoryAddress) {
        require(propVenue != address(0) && propVenue.code.length != 0, "PROP_VENUE");
        try IMantlePropAmmVenue(propVenue).factory() returns (address value) {
            factoryAddress = value;
        } catch {
            revert("PROP_VENUE_FACTORY");
        }
        require(factoryAddress != address(0) && factoryAddress.code.length != 0, "PROP_FACTORY");
    }

    /// @dev Validates one V3 Factory, QuoterV2, and SwapRouter deployment suite.
    function _validateV3Dependencies(address v3Factory, address quoterV2, address swapRouter) internal view {
        require(v3Factory != address(0) && v3Factory.code.length != 0, "V3_FACTORY");
        require(quoterV2 != address(0) && quoterV2.code.length != 0, "V3_QUOTER_V2");
        require(swapRouter != address(0) && swapRouter.code.length != 0, "V3_SWAP_ROUTER");
        _validateV3PeripheryFactory(quoterV2, v3Factory, "V3_QUOTER_FACTORY");
        _validateV3PeripheryFactory(swapRouter, v3Factory, "V3_ROUTER_FACTORY");
    }

    /// @dev Validates the Factory exposed by one V3 periphery dependency.
    function _validateV3PeripheryFactory(address dependency, address expectedFactory, string memory reason)
        private
        view
    {
        try IUniswapV3PeripheryImmutableState(dependency).factory() returns (address actualFactory) {
            require(actualFactory == expectedFactory, reason);
        } catch {
            revert(reason);
        }
    }

    function _validateAccounts(Accounts memory accounts) private pure {
        require(accounts.admin != address(0), "ZERO_ADMIN");
        require(accounts.upgrader != address(0), "ZERO_UPGRADER");
        require(accounts.config != address(0), "ZERO_CONFIG");
        require(accounts.guardian != address(0), "ZERO_GUARDIAN");
        require(accounts.resumer != address(0), "ZERO_RESUMER");
    }

    function _minimumSetback() private view returns (uint32) {
        uint256 value = vm.envOr("MINIMUM_SETBACK_SECONDS", uint256(10 minutes));
        require(value <= type(uint32).max, "MINIMUM_SETBACK_OVERFLOW");
        // The explicit bound above proves this conversion is lossless.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(value);
    }
}
