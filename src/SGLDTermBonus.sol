// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ISGLDStakeSource {
    function sgld() external view returns (address);
    function epochCount() external view returns (uint256);
    function positions(uint256 id)
        external
        view
        returns (address owner, uint256 principal, uint256 openedAt, uint256 maturesAt, bool withdrawn);
    function epochs(uint256 id)
        external
        view
        returns (
            uint256 start,
            uint256 end,
            uint256 positionCount,
            uint256 cursor,
            uint256 totalWeight,
            uint256 funded,
            uint256 claimed,
            bool finalized
        );
}

/// @notice Separately funded, noncompounding 13% APR top-up for existing 90-day stakes.
/// @dev Existing sySGLD, principal, exits and base reward claims are unchanged.
///      The 15% base target is a funding policy of the immutable staking contract;
///      this contract cannot enforce its funding. No fixed combined return is guaranteed.
contract SGLDTermBonus is AccessControlDefaultAdminRules, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    address public constant STAKING = 0xA6df4a9d12A5E60E82DD773010775C4DCae26744;
    address public constant SGLD = 0x10C5E0643bCc6C915Cad0335f70A96c1532766eb;
    bytes32 public constant STAKING_CODE_HASH = 0x9764839a90688bdc47d88d00c459a42183faa21b0ed53bd07a1251d50ae978df;
    bytes32 public constant FUNDER_ROLE = keccak256("FUNDER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    uint256 public constant BONUS_APR_BPS = 1300;
    uint256 public constant YEAR_SECONDS = 365 days;
    uint256 public constant MAX_PROCESS_BATCH = 100;
    uint256 public constant MAX_CLAIM_BATCH = 32;
    uint256 public rewardReserve;

    struct BonusEpoch {
        uint256 start;
        uint256 end;
        uint256 positionCount;
        uint256 cursor;
        uint256 totalWeight;
        uint256 funded;
        uint256 claimed;
        bool initialized;
        bool finalized;
    }
    mapping(uint256 => BonusEpoch) public epochs;
    mapping(uint256 => mapping(uint256 => uint256)) public claimedRewards;
    error InvalidConfiguration();
    error InvalidEpoch();
    error EpochExists();
    error NotFinalized();
    error AlreadyFinalized();
    error InvalidBatch();
    error FundingExceedsTarget();
    error NoEligibleWeight();
    error NotPositionOwner();
    error PositionLocked();
    error ZeroAmount();
    error UnsupportedTransfer();
    error Insolvent();
    event EpochInitialized(uint256 indexed epochId, uint256 start, uint256 end, uint256 positionCount);
    event EpochProgress(uint256 indexed epochId, uint256 cursor, uint256 totalWeight, bool finalized);
    event BonusFunded(uint256 indexed epochId, address indexed funder, uint256 amount, uint256 cumulativeFunding);
    event BonusClaimed(address indexed owner, uint256 indexed positionId, uint256 indexed epochId, uint256 amount);

    constructor(address admin, address funder, address pauser) AccessControlDefaultAdminRules(2 days, admin) {
        if (
            block.chainid != 8453 || STAKING.codehash != STAKING_CODE_HASH || ISGLDStakeSource(STAKING).sgld() != SGLD
                || funder == address(0) || pauser == address(0)
        ) revert InvalidConfiguration();
        _grantRole(FUNDER_ROLE, funder);
        _grantRole(PAUSER_ROLE, pauser);
        _pause();
    }

    /// @notice Mirror one finalized BASE epoch, retaining the same period/position snapshot.
    function initializeEpoch(uint256 id) external onlyRole(FUNDER_ROLE) {
        if (epochs[id].initialized) revert EpochExists();
        if (id >= ISGLDStakeSource(STAKING).epochCount()) revert InvalidEpoch();
        (uint256 start, uint256 end, uint256 count,,,,, bool finalized) = ISGLDStakeSource(STAKING).epochs(id);
        if (!finalized || end <= start || end > block.timestamp || end - start > 90 days) revert InvalidEpoch();
        epochs[id] = BonusEpoch(start, end, count, 0, 0, 0, 0, true, count == 0);
        emit EpochInitialized(id, start, end, count);
    }

    function processEpoch(uint256 id, uint256 maxPositions) external {
        BonusEpoch storage e = epochs[id];
        if (!e.initialized) revert InvalidEpoch();
        if (e.finalized) revert AlreadyFinalized();
        if (maxPositions == 0 || maxPositions > MAX_PROCESS_BATCH) revert InvalidBatch();
        uint256 stop = Math.min(e.cursor + maxPositions, e.positionCount);
        for (uint256 i = e.cursor; i < stop; ++i) {
            e.totalWeight += _weight(i, e);
        }
        e.cursor = stop;
        e.finalized = stop == e.positionCount;
        emit EpochProgress(id, stop, e.totalWeight, e.finalized);
    }

    function targetFunding(uint256 id) public view returns (uint256) {
        BonusEpoch storage e = epochs[id];
        if (!e.initialized) revert InvalidEpoch();
        if (!e.finalized) revert NotFinalized();
        return Math.mulDiv(e.totalWeight, BONUS_APR_BPS, 10_000 * YEAR_SECONDS);
    }

    /// @notice Additive funding, capped at 13% APR on actual eligible principal-time.
    function fundEpoch(uint256 id, uint256 amount) external onlyRole(FUNDER_ROLE) whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _solvent();
        uint256 target = targetFunding(id);
        BonusEpoch storage e = epochs[id];
        if (e.totalWeight == 0) revert NoEligibleWeight();
        if (amount > target - e.funded) revert FundingExceedsTarget();
        e.funded += amount;
        rewardReserve += amount;
        IERC20 token = IERC20(SGLD);
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != beforeBalance + amount) revert UnsupportedTransfer();
        _solvent();
        emit BonusFunded(id, msg.sender, amount, e.funded);
    }

    /// @notice Funded entitlement before maturity; claimed amounts remain recorded separately.
    function earned(uint256 positionId, uint256 epochId) public view returns (uint256) {
        BonusEpoch storage e = epochs[epochId];
        if (!e.initialized || !e.finalized || e.totalWeight == 0 || positionId >= e.positionCount) return 0;
        return Math.mulDiv(e.funded, _weight(positionId, e), e.totalWeight);
    }

    function claimable(uint256 positionId, uint256 epochId) public view returns (uint256) {
        (,,, uint256 maturity,) = ISGLDStakeSource(STAKING).positions(positionId);
        if (block.timestamp < maturity) return 0;
        return earned(positionId, epochId) - claimedRewards[positionId][epochId];
    }

    function claim(uint256 positionId, uint256[] calldata epochIds) external nonReentrant returns (uint256 amount) {
        (address owner,,, uint256 maturity,) = ISGLDStakeSource(STAKING).positions(positionId);
        if (owner != msg.sender) revert NotPositionOwner();
        if (block.timestamp < maturity) revert PositionLocked();
        if (epochIds.length == 0 || epochIds.length > MAX_CLAIM_BATCH) revert InvalidBatch();
        _solvent();
        for (uint256 i; i < epochIds.length; ++i) {
            uint256 id = epochIds[i];
            if (!epochs[id].initialized || !epochs[id].finalized) revert NotFinalized();
            uint256 pending = claimable(positionId, id);
            if (pending == 0) continue;
            claimedRewards[positionId][id] += pending;
            epochs[id].claimed += pending;
            rewardReserve -= pending;
            amount += pending;
            emit BonusClaimed(msg.sender, positionId, id, pending);
        }
        if (amount != 0) {
            IERC20 token = IERC20(SGLD);
            uint256 beforeVault = token.balanceOf(address(this));
            uint256 beforeOwner = token.balanceOf(msg.sender);
            token.safeTransfer(msg.sender, amount);
            if (
                token.balanceOf(address(this)) != beforeVault - amount
                    || token.balanceOf(msg.sender) != beforeOwner + amount
            ) revert UnsupportedTransfer();
        }
        _solvent();
    }

    function pauseFunding() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpauseFunding() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _weight(uint256 id, BonusEpoch storage e) private view returns (uint256) {
        (, uint256 principal, uint256 opened, uint256 maturity,) = ISGLDStakeSource(STAKING).positions(id);
        if (maturity < opened || maturity - opened != 90 days) return 0;
        uint256 left = Math.max(opened, e.start);
        uint256 right = Math.min(maturity, e.end);
        return right > left ? principal * (right - left) : 0;
    }

    function _solvent() private view {
        if (IERC20(SGLD).balanceOf(address(this)) < rewardReserve) revert Insolvent();
    }
}
