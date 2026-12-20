// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {SyncrateEngineV2} from "../src/SyncrateEngineV2.sol";

interface IEngineSupplyCapAdmin {
    function MAX_CANONICAL_SUPPLY() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function increaseGlobalSupplyCap(uint256 newCap) external;
}

/// @notice Owner-signed activation of the independently verified implementation.
///         Does not process payouts, change fees or alter redemption availability.
contract ActivateEngineV2 is Script {
    address constant ENGINE = 0x37c0078D297243A22ac247cd93f1cafed9Dbe461;
    address constant TOKEN = 0x10C5E0643bCc6C915Cad0335f70A96c1532766eb;
    address constant ADMIN = 0x9C8671eC3e032BbDb0A9B7577468763dc553DA40;
    address constant LEGACY = 0xD5c82eB3BdFb66f459F3216e53D0ED0A2B1115Ed;
    address constant IMPLEMENTATION = 0x59b248b35553654afe46dc4B561C86Bc2BD1638D;
    bytes32 constant LEGACY_HASH = 0x3c43fe3befe2d0ccea250e628a9d33ac0caeff744b04cb68bdb66d7a7addcb80;
    bytes32 constant IMPLEMENTATION_HASH = 0xb86762fed803fb1b16e542218f60851f4091f1ff5685ef4e0a103dff7d654b74;
    bytes32 constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    function run() external {
        require(block.chainid == 8453, "Base mainnet only");
        require(
            address(uint160(uint256(vm.load(ENGINE, IMPLEMENTATION_SLOT)))) == LEGACY,
            "Engine changed; review before retry"
        );
        require(LEGACY.codehash == LEGACY_HASH, "Legacy runtime changed");
        require(IMPLEMENTATION.codehash == IMPLEMENTATION_HASH, "Implementation runtime mismatch");
        require(SyncrateEngineV2(IMPLEMENTATION).proxiableUUID() == IMPLEMENTATION_SLOT, "Implementation slot mismatch");
        SyncrateEngineV2 engine = SyncrateEngineV2(ENGINE);
        IEngineSupplyCapAdmin gold = IEngineSupplyCapAdmin(TOKEN);
        require(address(engine.sgldToken()) == TOKEN, "Unexpected SGLD token");
        require(engine.hasRole(engine.UPGRADER_ROLE(), ADMIN), "Upgrade authority changed");
        require(gold.hasRole(bytes32(0), ADMIN), "Token authority changed");
        require(engine.reserveCap() == 293e18, "Engine inventory changed");
        uint256 tokenCap = gold.MAX_CANONICAL_SUPPLY();
        require(tokenCap == 193e18 || tokenCap == 293e18, "Token cap changed; review before retry");
        uint256 supply = gold.totalSupply();
        bytes32 beforeState = stateDigest(engine);

        vm.startBroadcast(ADMIN);
        engine.upgradeToAndCall(IMPLEMENTATION, "");
        if (tokenCap == 193e18) gold.increaseGlobalSupplyCap(293e18);
        vm.stopBroadcast();

        require(
            address(uint160(uint256(vm.load(ENGINE, IMPLEMENTATION_SLOT)))) == IMPLEMENTATION, "Proxy upgrade failed"
        );
        require(stateDigest(engine) == beforeState, "Existing engine state changed");
        require(gold.totalSupply() == supply, "Unexpected token supply change");
        require(gold.MAX_CANONICAL_SUPPLY() == 293e18, "Token cap increase failed");
        require(engine.effectiveReserveCap() == 293e18, "Effective cap mismatch");
        require(engine.queueScanIndex() == 0, "Unexpected scan cursor");
        if (engine.nextQueueIndex() < engine.getQueueLength()) {
            require(!engine.isQueueEntryProcessed(engine.nextQueueIndex()), "Unexpected head payment status");
        }
    }

    function stateDigest(SyncrateEngineV2 engine) internal view returns (bytes32) {
        bytes32 settings = keccak256(
            abi.encode(
                address(engine.sgldToken()),
                address(engine.goldPriceFeed()),
                engine.reserveCap(),
                engine.redeemFeeBps(),
                engine.oracleStalenessThreshold(),
                engine.totalReserved(),
                engine.paused(),
                engine.nextQueueIndex(),
                engine.getQueueLength(),
                engine.hasRole(engine.UPGRADER_ROLE(), ADMIN),
                engine.hasRole(engine.RESERVE_MANAGER_ROLE(), ADMIN),
                engine.hasRole(engine.DEFAULT_ADMIN_ROLE(), ADMIN)
            )
        );
        for (uint256 i; i < engine.getQueueLength(); ++i) {
            (address account, address stablecoin, uint256 amountOwed) = engine.redemptionQueue(i);
            settings = keccak256(abi.encode(settings, i, account, stablecoin, amountOwed));
        }
        return settings;
    }
}
