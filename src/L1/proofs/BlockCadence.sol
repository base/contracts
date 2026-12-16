// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import { FixedPointMathLib } from "lib/solady/src/utils/FixedPointMathLib.sol";
import { IProtocolVersions } from "interfaces/L1/IProtocolVersions.sol";

/// @title BlockCadence
/// @notice Slow/fast L2 block interval validation, cadence selection, and deterministic L2 timestamp
///         derivation across the fast-block speedup upgrade.
library BlockCadence {
    /// @notice When the block interval or intermediate block interval is invalid.
    error InvalidBlockInterval(uint256 slowBlockInterval, uint256 slowIntermediateBlockInterval);

    /// @notice When the slow- and fast-block intervals do not yield the same intermediate root count.
    error MismatchedIntermediateRootCount(uint256 slowCount, uint256 fastCount);

    /// @notice Thrown when the configured L2 block time is zero.
    error InvalidL2BlockTime();

    /// @notice Thrown when the configured fast-cadence blocks per second is zero.
    error InvalidFastBlocksPerSecond();

    /// @notice Thrown when an L2 block precedes the configured genesis block.
    error L2BlockBeforeGenesis(uint256 blockNumber, uint256 genesisBlockNumber);

    /// @notice Thrown when an L2 block timestamp cannot be represented as a uint64.
    error L2TimestampOverflow(uint256 blockNumber);

    /// @notice Reverts unless both interval pairs are positive, divisible, and yield the same
    ///         intermediate root count.
    function validateIntervals(
        uint256 slowBlockInterval,
        uint256 slowIntermediateBlockInterval,
        uint256 fastBlockInterval,
        uint256 fastIntermediateBlockInterval
    )
        internal
        pure
        returns (uint256)
    {
        if (
            slowBlockInterval == 0 || slowIntermediateBlockInterval == 0
                || slowBlockInterval % slowIntermediateBlockInterval != 0
        ) {
            revert InvalidBlockInterval(slowBlockInterval, slowIntermediateBlockInterval);
        }
        if (
            fastBlockInterval == 0 || fastIntermediateBlockInterval == 0
                || fastBlockInterval % fastIntermediateBlockInterval != 0
        ) {
            revert InvalidBlockInterval(fastBlockInterval, fastIntermediateBlockInterval);
        }

        // The intermediate root count fixes the CWIA `extraData` layout, which is frozen for the
        // lifetime of this implementation. Both interval pairs must therefore agree on it.
        uint256 slowCount = slowBlockInterval / slowIntermediateBlockInterval;
        uint256 fastCount = fastBlockInterval / fastIntermediateBlockInterval;
        if (slowCount != fastCount) revert MismatchedIntermediateRootCount(slowCount, fastCount);

        return slowCount;
    }

    /// @notice Reverts unless the slow block time and fast blocks-per-second rate are non-zero.
    function validateSchedule(uint64 blockTime, uint256 fastBlocksPerSecond) internal pure {
        if (blockTime == 0) revert InvalidL2BlockTime();
        if (fastBlocksPerSecond == 0) revert InvalidFastBlocksPerSecond();
    }

    /// @notice Returns the first L2 block number produced at the fast cadence, or `type(uint256).max`
    ///         when the speedup is not scheduled.
    function firstFastBlock(
        IProtocolVersions protocolVersions,
        uint256 fastBlockUpgradeIndex,
        uint256 genesisBlockNumber,
        uint64 genesisTimestamp,
        uint64 blockTime
    )
        internal
        view
        returns (uint256)
    {
        uint64[] memory schedule = protocolVersions.getSchedule();
        if (schedule.length <= fastBlockUpgradeIndex) return type(uint256).max;

        uint64 fastActivationTimestamp = schedule[fastBlockUpgradeIndex];
        if (fastActivationTimestamp == 0) return type(uint256).max;

        if (fastActivationTimestamp <= genesisTimestamp) {
            return genesisBlockNumber;
        }

        return genesisBlockNumber + FixedPointMathLib.divUp(fastActivationTimestamp - genesisTimestamp, blockTime);
    }

    /// @notice Selects the proposal intervals governing a game, from its starting block number and an
    ///         already-resolved speedup activation block.
    function intervalsAt(
        uint256 startingBlock,
        uint256 firstFastBlock_,
        uint256 slowBlockInterval,
        uint256 slowIntermediateBlockInterval,
        uint256 fastBlockInterval,
        uint256 fastIntermediateBlockInterval
    )
        internal
        pure
        returns (uint256, uint256)
    {
        if (startingBlock < firstFastBlock_) return (slowBlockInterval, slowIntermediateBlockInterval);
        return (fastBlockInterval, fastIntermediateBlockInterval);
    }

    /// @notice Derives an L2 block timestamp: the slow cadence before the speedup, whole-second groups after it.
    function l2Timestamp(
        uint256 claimBlock,
        uint256 firstFastBlock_,
        uint256 genesisBlockNumber,
        uint64 genesisTimestamp,
        uint64 blockTime,
        uint256 fastBlocksPerSecond
    )
        internal
        pure
        returns (uint64)
    {
        if (claimBlock < genesisBlockNumber) {
            revert L2BlockBeforeGenesis(claimBlock, genesisBlockNumber);
        }

        if (claimBlock < firstFastBlock_) {
            return _slowL2Timestamp(claimBlock, genesisBlockNumber, genesisTimestamp, blockTime);
        }

        uint256 claimTimestamp = uint256(
            _slowL2Timestamp(firstFastBlock_, genesisBlockNumber, genesisTimestamp, blockTime)
        ) + (claimBlock - firstFastBlock_) / fastBlocksPerSecond;
        if (claimTimestamp > type(uint64).max) revert L2TimestampOverflow(claimBlock);
        return uint64(claimTimestamp);
    }

    /// @notice Derives an L2 block timestamp using the slow block cadence.
    function _slowL2Timestamp(
        uint256 claimBlock,
        uint256 genesisBlockNumber,
        uint64 genesisTimestamp,
        uint64 blockTime
    )
        private
        pure
        returns (uint64)
    {
        uint256 blocksSinceGenesis = claimBlock - genesisBlockNumber;
        uint256 maxBlocks = (type(uint64).max - genesisTimestamp) / blockTime;
        if (blocksSinceGenesis > maxBlocks) revert L2TimestampOverflow(claimBlock);
        return genesisTimestamp + uint64(blocksSinceGenesis * uint256(blockTime));
    }
}
