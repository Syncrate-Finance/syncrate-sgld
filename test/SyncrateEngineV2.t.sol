// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;
import {Test} from "forge-std/Test.sol";
import {SyncrateEngine} from "../src/SyncrateEngine.sol";
import {SyncrateEngineV2} from "../src/SyncrateEngineV2.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract QueueLegacyHarness is SyncrateEngine {
    function seed(address user, address token, uint256 amount) external {
        redemptionQueue.push(RedemptionRequest(user, token, amount));
    }
}

contract BufferToken is ERC20 {
    address public hookEngine;
    bool public hookEnabled;
    bool public reentrySucceeded;
    bool public blocked;
    constructor() ERC20("Test USD", "USD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function faucet(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function configure(address engine, bool hook, bool blockTransfer) external {
        hookEngine = engine;
        hookEnabled = hook;
        blocked = blockTransfer;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from == hookEngine && from != address(0)) {
            require(!blocked, "blocked transfer");
            if (hookEnabled) {
                (reentrySucceeded,) = hookEngine.call(abi.encodeCall(SyncrateEngineV2.processQueue, (100)));
            }
        }
        super._update(from, to, amount);
    }
}

contract CappedGold is ERC20 {
    uint256 public MAX_CANONICAL_SUPPLY = 193e18;
    constructor() ERC20("Gold", "SGLD") {}

    function increaseGlobalSupplyCap(uint256 value) external {
        require(value > MAX_CANONICAL_SUPPLY);
        MAX_CANONICAL_SUPPLY = value;
    }

    function mint(address to, uint256 value) external {
        require(totalSupply() + value <= MAX_CANONICAL_SUPPLY, "token cap");
        _mint(to, value);
    }

    function burnFrom(address user, uint256 value) external {
        _spendAllowance(user, msg.sender, value);
        _burn(user, value);
    }
}

contract GoldFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 2000e8, block.timestamp, block.timestamp, 1);
    }
}

contract SyncrateEngineV2Test is Test {
    QueueLegacyHarness legacy;
    SyncrateEngineV2 engine;
    BufferToken usd;
    BufferToken other;
    CappedGold gold;
    GoldFeed feed;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new BufferToken();
        other = new BufferToken();
        gold = new CappedGold();
        feed = new GoldFeed();
        legacy = QueueLegacyHarness(
            address(
                new ERC1967Proxy(
                    address(new QueueLegacyHarness()),
                    abi.encodeCall(
                        SyncrateEngine.initialize, (address(this), address(this), address(gold), address(feed), 1 days)
                    )
                )
            )
        );
        legacy.updateReserveCap(293e18);
        legacy.setCollateralToken(address(usd), true);
        legacy.setCollateralToken(address(other), true);
    }

    function upgrade() internal {
        legacy.upgradeToAndCall(address(new SyncrateEngineV2()), "");
        engine = SyncrateEngineV2(address(legacy));
    }

    function testActualTwoCapCauseAndExistingMintBeyond193AfterTokenIncrease() public {
        upgrade();
        assertEq(engine.reserveCap(), 293e18);
        assertEq(engine.effectiveReserveCap(), 193e18);
        vm.expectRevert(abi.encodeWithSelector(SyncrateEngineV2.TokenSupplyCapTooLow.selector, 300e18, 193e18));
        engine.updateReserveCap(300e18);
        usd.faucet(address(this), 400_000e6);
        usd.approve(address(engine), type(uint256).max);
        vm.expectRevert("token cap");
        engine.mint(400_000e6, address(usd));
        assertEq(usd.balanceOf(address(this)), 400_000e6);
        gold.increaseGlobalSupplyCap(293e18);
        engine.mint(400_000e6, address(usd));
        assertEq(gold.totalSupply(), 200e18);
        assertEq(engine.effectiveReserveCap(), 293e18);
        vm.prank(alice);
        vm.expectRevert();
        engine.updateReserveCap(293e18);
        engine.updateReserveCap(250e18);
        assertEq(engine.reserveCap(), 250e18);
    }

    function testSkipThenFundLargeRequestWithoutRepayingSmallerOne() public {
        legacy.seed(alice, address(usd), 1000);
        legacy.seed(bob, address(usd), 10);
        usd.faucet(address(legacy), 10);
        upgrade();
        engine.processQueue(100);
        assertEq(usd.balanceOf(bob), 10);
        assertEq(usd.balanceOf(alice), 0);
        assertFalse(engine.isQueueEntryProcessed(0));
        assertTrue(engine.isQueueEntryProcessed(1));
        assertEq(engine.nextQueueIndex(), 0);
        usd.faucet(address(engine), 1000);
        engine.processQueue(100);
        assertEq(usd.balanceOf(alice), 1000);
        assertEq(usd.balanceOf(bob), 10);
        assertEq(engine.nextQueueIndex(), 2);
        vm.expectRevert(SyncrateEngine.SyncrateEngine__QueueEmpty.selector);
        engine.processQueue(1);
    }

    function testCursorProgressesWithOneInspectionBudgetAndWraps() public {
        legacy.seed(alice, address(usd), 100);
        legacy.seed(alice, address(usd), 100);
        legacy.seed(bob, address(usd), 1);
        usd.faucet(address(legacy), 1);
        upgrade();
        engine.processQueue(1);
        assertEq(engine.queueScanIndex(), 1);
        engine.processQueue(1);
        assertEq(engine.queueScanIndex(), 2);
        engine.processQueue(1);
        assertEq(usd.balanceOf(bob), 1);
        assertEq(engine.queueScanIndex(), 0);
        usd.faucet(address(engine), 200);
        engine.processQueue(100);
        assertEq(usd.balanceOf(alice), 200);
        assertEq(usd.balanceOf(bob), 1);
        assertEq(engine.nextQueueIndex(), 3);
    }

    function testUnfundedUSDCDoesNotBlockOtherCollateralAndNewEntries() public {
        legacy.seed(alice, address(usd), 100);
        legacy.seed(bob, address(other), 5);
        other.faucet(address(legacy), 5);
        upgrade();
        engine.processQueue(100);
        assertEq(other.balanceOf(bob), 5);
        assertFalse(engine.isQueueEntryProcessed(0));
        gold.mint(alice, 1e18);
        vm.startPrank(alice);
        gold.approve(address(engine), 1e18);
        engine.redeem(1e18, address(usd));
        vm.stopPrank();
        assertEq(engine.getQueueLength(), 4);
        usd.faucet(address(engine), 2000e6 + 100);
        engine.processQueue(100);
        assertEq(usd.balanceOf(alice), 1995e6 + 100);
        assertEq(engine.nextQueueIndex(), 4);
    }

    function testUpgradeKeepsLegacyPaidPrefixRolesSettingsAndReservations() public {
        legacy.seed(alice, address(usd), 3);
        legacy.seed(bob, address(usd), 9);
        usd.faucet(address(legacy), 3);
        legacy.processQueue(1);
        legacy.reserveCapacity(bytes32(uint256(5)), 2e18);
        legacy.setRedeemFee(30);
        upgrade();
        assertEq(engine.nextQueueIndex(), 1);
        assertEq(engine.getQueueLength(), 2);
        assertTrue(engine.isQueueEntryProcessed(0));
        assertFalse(engine.isQueueEntryProcessed(1));
        assertEq(engine.totalReserved(), 2e18);
        assertEq(engine.reservedCapacity(bytes32(uint256(5))), 2e18);
        assertEq(engine.redeemFeeBps(), 30);
        assertEq(address(engine.sgldToken()), address(gold));
        assertEq(address(engine.goldPriceFeed()), address(feed));
        assertTrue(engine.hasRole(engine.UPGRADER_ROLE(), address(this)));
        assertTrue(engine.isAllowedCollateral(address(usd)));
        usd.faucet(address(engine), 9);
        engine.processQueue(100);
        assertEq(usd.balanceOf(alice), 3);
        assertEq(usd.balanceOf(bob), 9);
    }

    function testPauseLimitsAndRecipientTransferFailureKeepClaims() public {
        legacy.seed(alice, address(usd), 3);
        upgrade();
        vm.expectRevert(SyncrateEngineV2.InvalidQueueScanLimit.selector);
        engine.processQueue(0);
        vm.expectRevert(SyncrateEngineV2.InvalidQueueScanLimit.selector);
        engine.processQueue(101);
        vm.expectRevert(SyncrateEngineV2.InvalidQueueIndex.selector);
        engine.isQueueEntryProcessed(1);
        engine.pause();
        vm.expectRevert();
        engine.processQueue(1);
        engine.unpause();
        usd.faucet(address(engine), 3);
        usd.configure(address(engine), false, true);
        vm.expectRevert("blocked transfer");
        engine.processQueue(1);
        assertFalse(engine.isQueueEntryProcessed(0));
        assertEq(engine.nextQueueIndex(), 0);
        assertEq(usd.balanceOf(address(engine)), 3);
        usd.configure(address(engine), false, false);
        engine.processQueue(1);
        assertEq(usd.balanceOf(alice), 3);
    }

    function testReentrantQueueProcessingCannotPayTwice() public {
        legacy.seed(alice, address(usd), 3);
        legacy.seed(bob, address(usd), 5);
        upgrade();
        usd.faucet(address(engine), 8);
        usd.configure(address(engine), true, false);
        engine.processQueue(100);
        assertFalse(usd.reentrySucceeded());
        assertEq(usd.balanceOf(alice), 3);
        assertEq(usd.balanceOf(bob), 5);
    }

    function testFuzzSkippedEntriesAreEventuallyPaidExactlyOnce(uint96 a, uint96 b, uint96 c) public {
        uint256 x = bound(uint256(a), 1, 1e12);
        uint256 y = bound(uint256(b), 1, 1e12);
        uint256 z = bound(uint256(c), 1, 1e12);
        legacy.seed(alice, address(usd), x);
        legacy.seed(bob, address(usd), y);
        legacy.seed(alice, address(usd), z);
        usd.faucet(address(legacy), y);
        upgrade();
        for (uint256 i; i < 6; ++i) {
            if (engine.nextQueueIndex() < 3) engine.processQueue(1);
        }
        usd.faucet(address(engine), x + z);
        for (uint256 i; i < 10; ++i) {
            if (engine.nextQueueIndex() < 3) engine.processQueue(2);
        }
        assertEq(engine.nextQueueIndex(), 3);
        assertEq(usd.balanceOf(alice), x + z);
        assertEq(usd.balanceOf(bob), y);
        assertEq(usd.balanceOf(address(engine)), 0);
    }
}
