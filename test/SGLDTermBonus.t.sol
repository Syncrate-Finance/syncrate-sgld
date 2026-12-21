// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SGLDTermBonus, ISGLDStakeSource} from "../src/SGLDTermBonus.sol";

interface IStakeLive is ISGLDStakeSource {
    function stake(uint256, uint256) external returns (uint256);
    function withdraw(uint256, uint256[] calldata) external;
    function restake(uint256, uint256) external returns (uint256);
    function createEpoch(uint256) external returns (uint256);
    function processEpoch(uint256, uint256) external;
    function fundEpoch(uint256, uint256) external;
    function claimable(uint256, uint256) external view returns (uint256);
    function claim(uint256, uint256[] calldata) external returns (uint256);
    function lastEpochEnd() external view returns (uint256);
    function totalPrincipal() external view returns (uint256);
    function paused() external view returns (bool);
    function pauseDeposits() external;
    function unpauseDeposits() external;
}

/// @notice All balances/signers are synthetic on a disposable local Base fork.
contract SGLDTermBonusTest is Test {
    address constant ADMIN = 0x9C8671eC3e032BbDb0A9B7577468763dc553DA40;
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant TOKEN = 0x10C5E0643bCc6C915Cad0335f70A96c1532766eb;
    IStakeLive constant STAKE = IStakeLive(0xA6df4a9d12A5E60E82DD773010775C4DCae26744);
    SGLDTermBonus bonus;
    uint256 start;

    function setUp() public {
        vm.createSelectFork("https://mainnet.base.org", 72993111);
        assertEq(block.chainid, 8453);
        assertEq(STAKE.totalPrincipal(), 0);
        bonus = new SGLDTermBonus(address(this), address(this), address(this));
        // Close any empty period before the synthetic test positions start.
        start = block.timestamp;
        if (STAKE.lastEpochEnd() < start) {
            vm.prank(ADMIN);
            STAKE.createEpoch(start);
        }
        if (STAKE.paused()) {
            vm.prank(ADMIN);
            STAKE.unpauseDeposits();
        }
    }

    function _stake(address user, uint256 gross, uint256 term) private returns (uint256 id) {
        deal(TOKEN, user, gross);
        vm.startPrank(user);
        IERC20(TOKEN).approve(address(STAKE), gross);
        id = STAKE.stake(gross, term);
        vm.stopPrank();
    }

    function _epoch(uint256 elapsed) private returns (uint256 id) {
        vm.warp(start + elapsed);
        vm.prank(ADMIN);
        id = STAKE.createEpoch(block.timestamp);
        STAKE.processEpoch(id, 100);
        bonus.initializeEpoch(id);
        bonus.processEpoch(id, 100);
    }

    function _fund(uint256 id, uint256 amount) private {
        _prepareFunding(amount);
        bonus.fundEpoch(id, amount);
    }

    function _prepareFunding(uint256 amount) private {
        deal(TOKEN, address(this), amount);
        IERC20(TOKEN).approve(address(bonus), amount);
    }

    function _ids(uint256 id) private pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _net(uint256 gross) private pure returns (uint256) {
        return gross - gross * 25 / 10_000;
    }

    function _conserved(uint256 id) private view {
        (,,,,, uint256 funded, uint256 claimed,,) = bonus.epochs(id);
        assertLe(claimed, funded);
        assertGe(IERC20(TOKEN).balanceOf(address(bonus)), bonus.rewardReserve());
        assertEq(bonus.rewardReserve(), funded - claimed);
    }

    function testStartsPausedAndFundingRequiresAuthorizedWallet() public {
        _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(7 days);
        _prepareFunding(1);
        vm.expectRevert();
        bonus.fundEpoch(id, 1);
        vm.prank(BOB);
        vm.expectRevert();
        bonus.unpauseFunding();
        bonus.unpauseFunding();
        vm.prank(BOB);
        vm.expectRevert();
        bonus.fundEpoch(id, 1);
    }

    function testSelectedWalletFundsBonusWithoutAdminOrTreasuryFundingAuthority() public {
        address funder = 0x6B29377777593010940020f64a7ba0DF80dA29F0;
        address treasury = 0x42f0E74872c77939422f3c6cEb9D62984BaE5b69;
        // Delegated EOAs may have code; funding authorization is the selected address's role.
        vm.etch(funder, hex"ef010063c0c19a282a1b52b07dd5a65b58948a07dae32b");
        bonus = new SGLDTermBonus(ADMIN, funder, ADMIN);
        assertTrue(bonus.paused());
        assertTrue(bonus.hasRole(bonus.FUNDER_ROLE(), funder));
        assertFalse(bonus.hasRole(bonus.FUNDER_ROLE(), ADMIN));
        assertFalse(bonus.hasRole(bonus.FUNDER_ROLE(), treasury));
        assertFalse(bonus.hasRole(bonus.PAUSER_ROLE(), funder));

        uint256 position = _stake(ALICE, 10e18, 90);
        vm.warp(start + 90 days);
        vm.prank(ADMIN);
        uint256 id = STAKE.createEpoch(block.timestamp);
        STAKE.processEpoch(id, 100);
        vm.prank(funder);
        bonus.initializeEpoch(id);
        bonus.processEpoch(id, 100);
        uint256 target = bonus.targetFunding(id);
        deal(TOKEN, funder, target);
        vm.prank(funder);
        IERC20(TOKEN).approve(address(bonus), target);
        vm.prank(funder);
        vm.expectRevert();
        bonus.fundEpoch(id, target);
        vm.prank(ADMIN);
        bonus.unpauseFunding();
        vm.prank(ADMIN);
        vm.expectRevert();
        bonus.fundEpoch(id, target);
        vm.prank(treasury);
        vm.expectRevert();
        bonus.fundEpoch(id, target);
        vm.prank(funder);
        bonus.fundEpoch(id, target);
        assertEq(IERC20(TOKEN).balanceOf(funder), 0);
        assertEq(bonus.rewardReserve(), target);
        vm.prank(ALICE);
        bonus.claim(position, _ids(id));
        assertEq(bonus.rewardReserve(), 0);
    }

    function testActualBaseAndBonusGive15And28PercentAnnualizedTargets() public {
        uint256 a = _stake(ALICE, 10e18, 30);
        uint256 b = _stake(BOB, 20e18, 90);
        uint256 id = _epoch(90 days);
        (,,,, uint256 weight,,,) = STAKE.epochs(id);
        uint256 baseFunding = Math.mulDiv(weight, 1500, 10_000 * 365 days);
        deal(TOKEN, ADMIN, baseFunding);
        vm.startPrank(ADMIN);
        IERC20(TOKEN).approve(address(STAKE), baseFunding);
        STAKE.fundEpoch(id, baseFunding);
        vm.stopPrank();
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        uint256 expectedA = Math.mulDiv(_net(10e18) * 30 days, 1500, 10_000 * 365 days);
        uint256 expectedB = Math.mulDiv(_net(20e18) * 90 days, 2800, 10_000 * 365 days);
        assertApproxEqAbs(STAKE.claimable(a, id), expectedA, 2);
        assertEq(bonus.claimable(a, id), 0);
        assertApproxEqAbs(STAKE.claimable(b, id) + bonus.claimable(b, id), expectedB, 2);
        uint256 beforeBalance = IERC20(TOKEN).balanceOf(BOB);
        vm.startPrank(BOB);
        STAKE.claim(b, _ids(id));
        bonus.claim(b, _ids(id));
        vm.stopPrank();
        assertApproxEqAbs(IERC20(TOKEN).balanceOf(BOB) - beforeBalance, expectedB, 2);
        _conserved(id);
    }

    function testNoEarlyClaimButFundedEarnedAmountVisible() public {
        uint256 idp = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(7 days);
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        assertGt(bonus.earned(idp, id), 0);
        assertEq(bonus.claimable(idp, id), 0);
        vm.prank(ALICE);
        vm.expectRevert(SGLDTermBonus.PositionLocked.selector);
        bonus.claim(idp, _ids(id));
        _conserved(id);
    }

    function testLateFundingAfterPrincipalWithdrawalRemainsClaimable() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        vm.prank(ALICE);
        STAKE.withdraw(p, new uint256[](0));
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        uint256 expected = bonus.claimable(p, id);
        assertGt(expected, 0);
        vm.prank(ALICE);
        assertEq(bonus.claim(p, _ids(id)), expected);
        _conserved(id);
    }

    function testHistoricalBonusSurvivesRestakingAndStopsAtOldMaturity() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        vm.prank(ALICE);
        uint256 next = STAKE.restake(p, 90);
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        assertGt(bonus.earned(p, id), 0);
        assertEq(bonus.earned(next, id), 0);
        vm.prank(ALICE);
        assertGt(bonus.claim(p, _ids(id)), 0);
        _conserved(id);
    }

    function testPartialFundingThenTopUpPaysOnlyIncrement() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        uint256 target = bonus.targetFunding(id);
        bonus.unpauseFunding();
        _fund(id, target / 2);
        vm.prank(ALICE);
        uint256 first = bonus.claim(p, _ids(id));
        _fund(id, target - target / 2);
        assertEq(bonus.claimable(p, id), target - first);
        vm.prank(ALICE);
        bonus.claim(p, _ids(id));
        assertEq(bonus.claimable(p, id), 0);
        _conserved(id);
    }

    function testDuplicateClaimsAndIdsCannotPayTwice() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        uint256 target = bonus.targetFunding(id);
        bonus.unpauseFunding();
        _fund(id, target);
        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = id;
        vm.prank(ALICE);
        assertEq(bonus.claim(p, ids), target);
        vm.prank(ALICE);
        assertEq(bonus.claim(p, _ids(id)), 0);
        _conserved(id);
    }

    function testClaimsAndPrincipalExitRemainAvailableWhilePaused() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        bonus.pauseFunding();
        vm.prank(ADMIN);
        STAKE.pauseDeposits();
        vm.prank(ALICE);
        STAKE.withdraw(p, new uint256[](0));
        vm.prank(ALICE);
        assertGt(bonus.claim(p, _ids(id)), 0);
        _conserved(id);
    }

    function testFundingCannotExceed13PercentTarget() public {
        _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        bonus.unpauseFunding();
        uint256 excess = bonus.targetFunding(id) + 1;
        _prepareFunding(excess);
        vm.expectRevert(SGLDTermBonus.FundingExceedsTarget.selector);
        bonus.fundEpoch(id, excess);
        _fund(id, bonus.targetFunding(id));
        _prepareFunding(1);
        vm.expectRevert(SGLDTermBonus.FundingExceedsTarget.selector);
        bonus.fundEpoch(id, 1);
        _conserved(id);
    }

    function testThirtyDayOnlyEpochHasNoBonusFunding() public {
        _stake(ALICE, 10e18, 30);
        uint256 id = _epoch(30 days);
        assertEq(bonus.targetFunding(id), 0);
        bonus.unpauseFunding();
        _prepareFunding(1);
        vm.expectRevert(SGLDTermBonus.NoEligibleWeight.selector);
        bonus.fundEpoch(id, 1);
    }

    function testNewPositionsDoNotEarnForOldEpoch() public {
        _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(7 days);
        uint256 late = _stake(BOB, 10e18, 90);
        bonus.unpauseFunding();
        _fund(id, bonus.targetFunding(id));
        assertEq(bonus.earned(late, id), 0);
    }

    function testOwnershipAndBatchChecks() public {
        uint256 p = _stake(ALICE, 10e18, 90);
        uint256 id = _epoch(90 days);
        vm.prank(BOB);
        vm.expectRevert(SGLDTermBonus.NotPositionOwner.selector);
        bonus.claim(p, _ids(id));
        vm.prank(ALICE);
        vm.expectRevert(SGLDTermBonus.InvalidBatch.selector);
        bonus.claim(p, new uint256[](33));
        vm.expectRevert(SGLDTermBonus.AlreadyFinalized.selector);
        bonus.processEpoch(id, 1);
        vm.expectRevert(SGLDTermBonus.EpochExists.selector);
        bonus.initializeEpoch(id);
    }

    function testUnfinalizedBaseAndBonusEpochsCannotBeFunded() public {
        _stake(ALICE, 10e18, 90);
        vm.warp(start + 7 days);
        vm.prank(ADMIN);
        uint256 id = STAKE.createEpoch(block.timestamp);
        vm.expectRevert(SGLDTermBonus.InvalidEpoch.selector);
        bonus.initializeEpoch(id);
        STAKE.processEpoch(id, 100);
        bonus.initializeEpoch(id);
        bonus.unpauseFunding();
        _prepareFunding(1);
        vm.expectRevert(SGLDTermBonus.NotFinalized.selector);
        bonus.fundEpoch(id, 1);
        vm.expectRevert(SGLDTermBonus.InvalidBatch.selector);
        bonus.processEpoch(id, 101);
        bonus.processEpoch(id, 1);
        _fund(id, bonus.targetFunding(id));
        _conserved(id);
    }

    function testFuzzTargetUsesNetPrincipalAndActualOverlap(uint64 gross_, uint32 seconds_) public {
        uint256 gross = bound(gross_, 1e18, 20e18);
        uint256 elapsed = bound(seconds_, 1, 90 days);
        uint256 p = _stake(ALICE, gross, 90);
        uint256 id = _epoch(elapsed);
        uint256 expected = Math.mulDiv(_net(gross) * elapsed, 1300, 10_000 * 365 days);
        assertEq(bonus.targetFunding(id), expected);
        if (expected > 0) {
            bonus.unpauseFunding();
            _fund(id, expected);
            vm.warp(start + 90 days);
            vm.prank(ALICE);
            assertEq(bonus.claim(p, _ids(id)), expected);
            _conserved(id);
        }
    }

    function testConstructorRejectsWrongNetworkAndUnreviewedSource() public {
        vm.chainId(1);
        vm.expectRevert(SGLDTermBonus.InvalidConfiguration.selector);
        new SGLDTermBonus(address(this), address(this), address(this));
        vm.chainId(8453);
        vm.etch(address(STAKE), hex"00");
        vm.expectRevert(SGLDTermBonus.InvalidConfiguration.selector);
        new SGLDTermBonus(address(this), address(this), address(this));
    }

    function testFuzzFundingClaimSequenceConservesReserve(uint256 seed) public {
        uint256 a = _stake(ALICE, 10e18, 90);
        uint256 b = _stake(BOB, 20e18, 90);
        uint256 id = _epoch(90 days);
        uint256 target = bonus.targetFunding(id);
        bonus.unpauseFunding();
        uint256 funded;
        uint256 paid;
        for (uint256 i; i < 32; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 topUp = (target - funded) == 0 ? 0 : seed % (target - funded + 1);
            if (topUp > 0) {
                _fund(id, topUp);
                funded += topUp;
            }
            address owner = seed % 2 == 0 ? ALICE : BOB;
            uint256 position = owner == ALICE ? a : b;
            uint256 beforeBalance = IERC20(TOKEN).balanceOf(owner);
            vm.prank(owner);
            uint256 claimed = bonus.claim(position, _ids(id));
            assertEq(IERC20(TOKEN).balanceOf(owner) - beforeBalance, claimed);
            paid += claimed;
            assertEq(bonus.rewardReserve() + paid, funded);
            _conserved(id);
        }
        assertLe(funded, target);
    }
}
