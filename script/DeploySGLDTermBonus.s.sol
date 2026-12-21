// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {Script} from "forge-std/Script.sol";
import {SGLDTermBonus} from "../src/SGLDTermBonus.sol";

/// @notice Standalone distributor deployment; no funding, activation or old-contract role changes.
contract DeploySGLDTermBonus is Script {
    address public constant ADMIN = 0x9C8671eC3e032BbDb0A9B7577468763dc553DA40;
    address public constant TREASURY = 0x42f0E74872c77939422f3c6cEb9D62984BaE5b69;

    function run() external returns (SGLDTermBonus bonus) {
        require(block.chainid == 8453 && msg.sender == ADMIN, "Unexpected network or deployer");
        require(TREASURY.code.length != 0, "Treasury Safe missing");
        vm.startBroadcast(ADMIN);
        bonus = new SGLDTermBonus(ADMIN, TREASURY, ADMIN);
        vm.stopBroadcast();
        require(bonus.paused() && bonus.rewardReserve() == 0, "Deployment must remain paused and empty");
        require(
            bonus.defaultAdmin() == ADMIN && bonus.hasRole(bonus.FUNDER_ROLE(), TREASURY)
                && bonus.hasRole(bonus.PAUSER_ROLE(), ADMIN),
            "Unexpected deployment roles"
        );
        require(!bonus.hasRole(bonus.FUNDER_ROLE(), ADMIN), "Admin is not the selected funding wallet");
    }
}
