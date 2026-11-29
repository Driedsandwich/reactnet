// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {FixedNet} from "../src/FixedNet.sol";

contract FixedNetTest is Test {
    function testMatches40PythonVectorsAndFloatTolerance() external view {
        bytes memory model = vm.parseJsonBytes(vm.readFile("config/model.json"), ".packed");
        bytes[] memory vectors = vm.parseJsonBytesArray(vm.readFile("test/fixtures/reference.json"), ".vectors");
        assertEq(vectors.length, 40);
        for (uint256 i; i < vectors.length; ++i) {
            (
                uint16[10] memory x,
                int256 referenceScore,
                int256 roundedFloat,
                int256 expectedBase,
                int256[10] memory expected
            ) = abi.decode(vectors[i], (uint16[10], int256, int256, int256, int256[10]));
            (int256 score, int256 baseline, int256[10] memory contributions) = FixedNet.infer(model, x);
            assertEq(score, referenceScore);
            assertApproxEqAbs(score, roundedFloat, 16);
            assertEq(baseline, expectedBase);
            for (uint256 j; j < 10; ++j) {
                assertEq(contributions[j], expected[j]);
                baseline += contributions[j];
            }
            assertEq(baseline, score);
        }
    }
}
