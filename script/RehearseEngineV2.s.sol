// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SyncrateEngineV2} from "../src/SyncrateEngineV2.sol";

interface IAdjustableGold {
    function MAX_CANONICAL_SUPPLY() external view returns (uint256);
    function increaseGlobalSupplyCap(uint256 newCap) external;
    function totalSupply() external view returns (uint256);
}

/// @notice Local fork rehearsal only. No broadcast or signing cheatcodes are used.
contract RehearseEngineV2 is Test {
    address constant ENGINE = 0x37c0078D297243A22ac247cd93f1cafed9Dbe461;
    address constant TOKEN = 0x10C5E0643bCc6C915Cad0335f70A96c1532766eb;
    address constant ADMIN = 0x9C8671eC3e032BbDb0A9B7577468763dc553DA40;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    uint256 constant SNAPSHOT = 72731734;
    bytes32 constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    function run() external {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), SNAPSHOT);
        assertEq(block.chainid, 8453);
        assertEq(
            address(uint160(uint256(vm.load(ENGINE, IMPLEMENTATION_SLOT)))), 0xD5c82eB3BdFb66f459F3216e53D0ED0A2B1115Ed
        );
        SyncrateEngineV2 engine = SyncrateEngineV2(ENGINE);
        uint256 length = engine.getQueueLength();
        uint256 head = engine.nextQueueIndex();
        assertEq(length, 52);
        assertEq(head, 1);
        bytes32 queueBefore = queueDigest(engine);
        bytes32 settingsBefore = settingsDigest(engine);

        SyncrateEngineV2 implementation = new SyncrateEngineV2();
        vm.prank(ADMIN);
        engine.upgradeToAndCall(address(implementation), "");
        assertEq(queueDigest(engine), queueBefore);
        assertEq(settingsDigest(engine), settingsBefore);
        assertEq(engine.queueScanIndex(), 0);
        assertTrue(engine.isQueueEntryProcessed(0));
        for (uint256 i = head; i < length; ++i) {
            assertFalse(engine.isQueueEntryProcessed(i));
        }
        assertEq(engine.reserveCap(), 293e18);
        assertEq(engine.effectiveReserveCap(), 193e18);

        // Funding is synthetic and exists only in this fork.
        deal(USDC, ENGINE, 300e6);
        uint256 balanceBefore = IERC20(USDC).balanceOf(ENGINE);
        engine.processQueue(100);
        assertFalse(engine.isQueueEntryProcessed(head));
        assertTrue(engine.isQueueEntryProcessed(2));
        assertEq(engine.nextQueueIndex(), head);
        assertEq(queueDigest(engine), queueBefore);
        uint256 paid;
        uint256 entriesPaid;
        for (uint256 i = head; i < length; ++i) {
            if (!engine.isQueueEntryProcessed(i)) continue;
            (, address collateral, uint256 amount) = engine.redemptionQueue(i);
            assertEq(collateral, USDC);
            paid += amount;
            ++entriesPaid;
        }
        assertGt(entriesPaid, 0);
        assertEq(balanceBefore - IERC20(USDC).balanceOf(ENGINE), paid);
        uint256 remaining = IERC20(USDC).balanceOf(ENGINE);
        // A complete second pass must not repeat any payment.
        engine.processQueue(100);
        assertEq(IERC20(USDC).balanceOf(ENGINE), remaining);
        assertEq(queueDigest(engine), queueBefore);

        IAdjustableGold gold = IAdjustableGold(TOKEN);
        uint256 supply = gold.totalSupply();
        vm.prank(ADMIN);
        gold.increaseGlobalSupplyCap(293e18);
        assertEq(gold.MAX_CANONICAL_SUPPLY(), 293e18);
        assertEq(gold.totalSupply(), supply);
        assertEq(engine.effectiveReserveCap(), 293e18);
        console2.log("Fork rehearsal passed at Base block", SNAPSHOT);
        console2.log("Previously blocked queue entries paid on fork", entriesPaid);
        console2.log("Synthetic USDC paid (6 decimals)", paid);
    }

    function queueDigest(SyncrateEngineV2 engine) internal view returns (bytes32 digest) {
        for (uint256 i; i < engine.getQueueLength(); ++i) {
            (address account, address collateral, uint256 amount) = engine.redemptionQueue(i);
            digest = keccak256(abi.encode(digest, i, account, collateral, amount));
        }
    }

    function settingsDigest(SyncrateEngineV2 engine) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                address(engine.sgldToken()),
                address(engine.goldPriceFeed()),
                engine.reserveCap(),
                engine.redeemFeeBps(),
                engine.oracleStalenessThreshold(),
                engine.totalReserved(),
                engine.paused(),
                engine.hasRole(engine.DEFAULT_ADMIN_ROLE(), ADMIN),
                engine.hasRole(engine.RESERVE_MANAGER_ROLE(), ADMIN),
                engine.hasRole(engine.UPGRADER_ROLE(), ADMIN),
                engine.isAllowedCollateral(USDC)
            )
        );
    }
}
