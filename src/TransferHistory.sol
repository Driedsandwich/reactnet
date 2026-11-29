// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

library TransferHistory {
    uint256 internal constant WINDOW = 12;
    uint256 internal constant DEPTH = 4;
    uint16 internal constant SCALE = 1024;

    struct Sample {
        address recipient;
        uint64 height;
        uint8 order;
        address token;
    }

    struct Chain {
        uint64 height;
        uint32 logIndex;
        uint8 length;
        uint8 next;
        Sample[4] entries;
    }

    struct History {
        Chain[3] chains;
        // Two bits per entry, with zero representing an empty entry.
        uint8 recentChains;
    }

    function observe(
        History storage history,
        uint256 chain,
        uint64 height,
        uint32 logIndex,
        address recipient,
        address token,
        uint256 amount
    ) internal returns (bool accepted, uint16[10] memory x) {
        Chain storage recent = history.chains[chain];
        uint256 length = recent.length;
        if (length != 0 && (height < recent.height || (height == recent.height && logIndex <= recent.logIndex))) {
            return (false, x);
        }

        uint8 order = amountOrder(amount);
        x[0] = uint16(uint256(order) * SCALE / 64);
        x[3] = SCALE;
        x[4] = SCALE;
        uint256 next = recent.next;
        address newerRecipient;
        uint256 count;
        uint256 changes;
        for (uint256 offset; offset < length; ++offset) {
            Sample memory previous = recent.entries[(next + DEPTH - 1 - offset) % DEPTH];
            uint256 gap = height - previous.height;
            if (offset == 0) {
                if (recipient == previous.recipient) x[2] = SCALE;
                if (token != previous.token) x[7] = SCALE;
                if (gap < WINDOW) x[5] = uint16((WINDOW - gap) * SCALE / WINDOW);
            }
            if (previous.recipient == recipient) x[3] = 0;
            if (previous.token == token && x[4] != 0) {
                x[4] = 0;
                if (order > previous.order) {
                    uint256 jump = order - previous.order;
                    x[1] = uint16((jump < 16 ? jump : 16) * SCALE / 16);
                }
            }
            if (gap <= WINDOW) {
                if (count != 0 && newerRecipient != previous.recipient) ++changes;
                newerRecipient = previous.recipient;
                ++count;
            }
        }
        x[6] = uint16(count * SCALE / DEPTH);
        x[8] = uint16(changes * SCALE / (DEPTH - 1));

        uint8 recentChains = history.recentChains;
        for (uint256 i; i < DEPTH; ++i) {
            uint256 priorChain = (recentChains >> (i * 2)) & 3;
            if (priorChain != 0 && priorChain != chain + 1) x[9] += SCALE / uint16(DEPTH);
        }
        history.recentChains = (recentChains << 2) | uint8(chain + 1);
        recent.entries[next] = Sample(recipient, height, order, token);
        recent.next = uint8((next + 1) % DEPTH);
        if (length < DEPTH) recent.length = uint8(length + 1);
        recent.height = height;
        recent.logIndex = logIndex;
        return (true, x);
    }

    function amountOrder(uint256 amount) private pure returns (uint8 result) {
        // floor(log2(raw amount)), saturated at 64. The caller has rejected zero.
        if (amount >= (uint256(1) << 64)) return 64;
        if (amount >= (uint256(1) << 32)) {
            amount >>= 32;
            result += 32;
        }
        if (amount >= (uint256(1) << 16)) {
            amount >>= 16;
            result += 16;
        }
        if (amount >= (uint256(1) << 8)) {
            amount >>= 8;
            result += 8;
        }
        if (amount >= (uint256(1) << 4)) {
            amount >>= 4;
            result += 4;
        }
        if (amount >= (uint256(1) << 2)) {
            amount >>= 2;
            result += 2;
        }
        if (amount >= 2) ++result;
    }
}
