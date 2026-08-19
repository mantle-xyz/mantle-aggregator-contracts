// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MantleAggregatorRouter} from "../src/MantleAggregatorRouter.sol";
import {RouterAccessManager} from "../src/RouterAccessManager.sol";
import {PropAMMAdapter} from "../src/adapters/PropAMMAdapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";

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
        address propFactory;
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
        uint32 minimumSetback = _minimumSetback();

        vm.startBroadcast(deployerKey);

        deployment.manager = new RouterAccessManager(deployer, minimumSetback);
        deployment.implementation = new MantleAggregatorRouter();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(deployment.implementation),
            abi.encodeCall(MantleAggregatorRouter.initialize, (address(deployment.manager)))
        );
        deployment.router = MantleAggregatorRouter(address(proxy));
        deployment.propAdapter = new PropAMMAdapter(address(deployment.router), dependencies.propFactory);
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
        _writeManifest(deployment, dependencies, accounts, minimumSetback);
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
        require(deployment.router.adapterEnabled(address(deployment.propAdapter)), "PROP_DISABLED");
        require(deployment.router.adapterEnabled(address(deployment.v3Adapter)), "V3_DISABLED");
        require(deployment.propAdapter.ROUTER() == address(deployment.router), "PROP_ROUTER");
        require(deployment.propAdapter.FACTORY() == dependencies.propFactory, "PROP_FACTORY");
        require(deployment.v3Adapter.ROUTER() == address(deployment.router), "V3_ROUTER");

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
        vm.serializeAddress(objectKey, "propFactory", dependencies.propFactory);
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
            propFactory: vm.envAddress("PROP_FACTORY"),
            v3Factory: vm.envAddress("V3_FACTORY"),
            quoterV2: vm.envAddress("V3_QUOTER_V2"),
            swapRouter: vm.envAddress("V3_SWAP_ROUTER")
        });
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
