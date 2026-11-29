// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

library FixedNet {
    uint256 internal constant INPUTS = 10;
    int256 internal constant SCALE = 1024;
    uint256 internal constant HEADER = 9;
    uint256 internal constant ROW = (INPUTS + 2) * 2;
    int256 internal constant LIMIT = 16 * SCALE;

    error InvalidModel();

    // Header is version (u32), width (u8), threshold (i16), output bias (i16).
    // Each hidden row contains the bias, ten input weights and one output weight.
    // All multi-byte fields are big-endian.
    function inspect(bytes memory model) internal pure returns (uint32 version, uint256 width, int256 threshold) {
        if (model.length < HEADER) revert InvalidModel();
        version = uint32(
            uint256(uint8(model[0])) << 24 | uint256(uint8(model[1])) << 16 | uint256(uint8(model[2])) << 8
                | uint256(uint8(model[3]))
        );
        width = uint8(model[4]);
        if (version == 0 || width == 0 || width > 16 || model.length != HEADER + width * ROW) revert InvalidModel();
        threshold = read(model, 5);
        for (uint256 i = 5; i < model.length; i += 2) {
            int256 value = read(model, i);
            if (value < -LIMIT || value > LIMIT) revert InvalidModel();
        }
    }

    function infer(bytes memory model, uint16[10] memory inputs)
        internal
        pure
        returns (int256 score, int256 baseline, int256[10] memory contribution)
    {
        score = read(model, 7);
        // Each feature accumulator contains the sum of active-path weight products.
        int256[10] memory products;
        for (uint256 offset = HEADER; offset < model.length; offset += ROW) {
            int256 hidden = read(model, offset) * SCALE;
            for (uint256 j; j < INPUTS; ++j) {
                hidden += read(model, offset + 2 + j * 2) * int256(uint256(inputs[j]));
            }
            if (hidden < SCALE) continue; // ReLU after truncating to fixed-point units.
            int256 outputWeight = read(model, offset + ROW - 2);
            score += (hidden / SCALE) * outputWeight / SCALE;
            for (uint256 j; j < INPUTS; ++j) {
                products[j] += read(model, offset + 2 + j * 2) * outputWeight;
            }
        }
        baseline = score;
        for (uint256 j; j < INPUTS; ++j) {
            contribution[j] = products[j] * int256(uint256(inputs[j])) / (SCALE * SCALE);
            baseline -= contribution[j];
        }
    }

    function read(bytes memory model, uint256 offset) private pure returns (int256 value) {
        // End the load at the second byte of this field so it stays inside the allocation.
        assembly ("memory-safe") {
            value := signextend(1, mload(add(add(model, offset), 2)))
        }
    }
}
