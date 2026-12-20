// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {SyncrateEngine} from "../src/SyncrateEngine.sol";
import {SyncrateEngineV2} from "../src/SyncrateEngineV2.sol";

/// @notice Deploys the implementation only. Does not upgrade the proxy or change caps.
contract DeployEngineV2 is Script {
    address constant ENGINE = 0x37c0078D297243A22ac247cd93f1cafed9Dbe461;
    address constant TOKEN = 0x10C5E0643bCc6C915Cad0335f70A96c1532766eb;
    address constant ADMIN = 0x9C8671eC3e032BbDb0A9B7577468763dc553DA40;
    address constant LEGACY_IMPLEMENTATION = 0xD5c82eB3BdFb66f459F3216e53D0ED0A2B1115Ed;
    bytes32 constant LEGACY_CODE_HASH = 0x3c43fe3befe2d0ccea250e628a9d33ac0caeff744b04cb68bdb66d7a7addcb80;
    bytes32 constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    function run() external returns (SyncrateEngineV2 implementation) {
        require(block.chainid == 8453, "Base mainnet only");
        require(
            address(uint160(uint256(vm.load(ENGINE, IMPLEMENTATION_SLOT)))) == LEGACY_IMPLEMENTATION, "Engine changed"
        );
        require(LEGACY_IMPLEMENTATION.codehash == LEGACY_CODE_HASH, "Legacy runtime changed");
        SyncrateEngine engine = SyncrateEngine(ENGINE);
        require(address(engine.sgldToken()) == TOKEN, "Unexpected SGLD token");
        require(engine.hasRole(engine.UPGRADER_ROLE(), ADMIN), "Upgrade authority changed");
        vm.startBroadcast(ADMIN);
        implementation = new SyncrateEngineV2();
        vm.stopBroadcast();
        require(implementation.proxiableUUID() == IMPLEMENTATION_SLOT, "Unexpected implementation slot");
    }
}
