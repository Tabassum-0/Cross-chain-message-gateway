// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Token bucket: holds up to `capacity` messages and refills fully over `window` seconds.
library RateLimiter {
    uint256 internal constant SCALE = 1e18;

    struct Config {
        uint32 capacity; // 0 = everything blocked (fail closed)
        uint32 window;
    }

    struct Bucket {
        uint128 level; // tokens * SCALE
        uint64 last; // 0 = never used, treated as full
    }

    error RateLimitExceeded();
    error InvalidRateLimit();

    function validate(Config memory c) internal pure {
        if (c.window == 0) revert InvalidRateLimit();
    }

    function available(Bucket storage b, Config memory c) internal view returns (uint256) {
        uint256 max = uint256(c.capacity) * SCALE;
        if (b.last == 0) return max;
        uint256 level = b.level + (block.timestamp - b.last) * max / c.window;
        return level < max ? level : max;
    }

    function consume(Bucket storage b, Config memory c) internal {
        uint256 level = available(b, c);
        if (level < SCALE) revert RateLimitExceeded();
        b.level = uint128(level - SCALE);
        b.last = uint64(block.timestamp);
    }

    /// @dev Settle accrued refill under the old config before changing it.
    function sync(Bucket storage b, Config memory c) internal {
        if (b.last == 0) return;
        b.level = uint128(available(b, c));
        b.last = uint64(block.timestamp);
    }
}
