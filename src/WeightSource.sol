// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {FixedNet} from "./FixedNet.sol";

contract WeightSource {
    error UnauthorizedPublisher();
    error StaleVersion();

    event WeightsUpdated(bytes model);

    address public immutable publisher;
    uint32 public modelVersion;

    constructor(address publisher_) {
        if (publisher_ == address(0)) revert UnauthorizedPublisher();
        publisher = publisher_;
    }

    function publish(bytes calldata model) external {
        if (msg.sender != publisher) revert UnauthorizedPublisher();
        (uint32 version,,) = FixedNet.inspect(model);
        if (version <= modelVersion) revert StaleVersion();
        modelVersion = version;
        emit WeightsUpdated(model);
    }
}
