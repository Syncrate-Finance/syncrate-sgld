// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SyncrateEngine} from "./SyncrateEngine.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface ICanonicalSupplyCap {
    function MAX_CANONICAL_SUPPLY() external view returns (uint256);
}

/// @notice Bounded, oldest-first scanning that retains underfunded requests for later retry.
/// @dev All inherited storage and queue IDs are preserved. New state is appended only.
contract SyncrateEngineV2 is SyncrateEngine, ReentrancyGuard {
    using SafeERC20 for IERC20;

    mapping(uint256 => bool) private _queueEntryPaid;
    uint256 public queueScanIndex;
    uint256 public constant MAX_QUEUE_SCAN = 100;

    error TokenSupplyCapTooLow(uint256 requested, uint256 tokenCap);
    error InvalidQueueScanLimit();
    error InvalidQueueIndex();
    event ReserveCapUpdated(uint256 previousCap, uint256 newCap, uint256 tokenCap);
    event QueueEntryPaid(uint256 indexed index, address indexed account, address indexed token, uint256 amount);
    event QueueEntryDeferred(uint256 indexed index, address indexed token, uint256 amountOwed, uint256 available);
    event QueueScanCompleted(uint256 startIndex, uint256 nextIndex, uint256 inspected, uint256 paid);

    /// @notice Token inventory authorization stays with the token administrator.
    ///         Raise the token cap first; an engine-only increase cannot override it.
    function updateReserveCap(uint256 newReserveCap) external override onlyRole(RESERVE_MANAGER_ROLE) {
        uint256 tokenCap = ICanonicalSupplyCap(address(sgldToken)).MAX_CANONICAL_SUPPLY();
        if (newReserveCap > tokenCap) revert TokenSupplyCapTooLow(newReserveCap, tokenCap);
        uint256 previous = reserveCap;
        reserveCap = newReserveCap;
        emit ReserveCapUpdated(previous, newReserveCap, tokenCap);
    }

    function effectiveReserveCap() public view returns (uint256) {
        uint256 tokenCap = ICanonicalSupplyCap(address(sgldToken)).MAX_CANONICAL_SUPPLY();
        return tokenCap < reserveCap ? tokenCap : reserveCap;
    }

    /// @notice Includes legacy entries already processed before this upgrade.
    function isQueueEntryProcessed(uint256 index) public view returns (bool) {
        if (index >= redemptionQueue.length) revert InvalidQueueIndex();
        return index < nextQueueIndex || _queueEntryPaid[index];
    }

    /// @notice At most maxIterations positions are inspected or pruned. Unpaid entries
    ///         are never deleted; the scan cursor wraps to revisit them in later calls.
    /// @dev nextQueueIndex is a lower bound on outstanding entries. Paid holes may
    ///      await bounded pruning; clients must use isQueueEntryProcessed per ID.
    ///      Per-entry events replace the legacy contiguous-range QueueProcessed event.
    function processQueue(uint256 maxIterations) external override whenNotPaused nonReentrant {
        if (maxIterations == 0 || maxIterations > MAX_QUEUE_SCAN) revert InvalidQueueScanLimit();
        uint256 length = redemptionQueue.length;
        uint256 head = nextQueueIndex;
        if (head >= length) revert SyncrateEngine__QueueEmpty();

        uint256 cursor = queueScanIndex;
        if (cursor < head || cursor >= length) cursor = head;
        uint256 start = cursor;
        uint256 budget = length - head;
        if (budget > maxIterations) budget = maxIterations;
        uint256 inspected;
        uint256 paid;

        while (head < length && inspected < budget) {
            ++inspected;
            // Pruning consumes the same bounded budget as inspecting a request.
            if (_queueEntryPaid[head]) {
                ++head;
                if (cursor < head) cursor = head;
                continue;
            }
            if (cursor >= length) cursor = head;
            uint256 index = cursor++;
            if (_queueEntryPaid[index]) continue;
            RedemptionRequest memory request = redemptionQueue[index];
            uint256 available = IERC20(request.stablecoin).balanceOf(address(this));
            if (available < request.amountOwed) {
                emit QueueEntryDeferred(index, request.stablecoin, request.amountOwed, available);
                continue;
            }

            // Mark before transferring. A failed transfer reverts this transaction,
            // including its marks, and never silently erases a recipient's claim.
            _queueEntryPaid[index] = true;
            if (index == head) ++head;
            ++paid;
            IERC20(request.stablecoin).safeTransfer(request.account, request.amountOwed);
            emit QueueEntryPaid(index, request.account, request.stablecoin, request.amountOwed);
        }

        nextQueueIndex = head;
        queueScanIndex = cursor >= length ? head : cursor;
        emit QueueScanCompleted(start, queueScanIndex, inspected, paid);
    }
}
