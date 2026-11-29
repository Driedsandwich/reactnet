// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

// Minimal, faucet-free transfer source for the recorded hackathon demo.
contract DemoToken {
    event Transfer(address indexed from, address indexed to, uint256 amount);

    mapping(address account => uint256 amount) public balanceOf;

    constructor(address holder) {
        uint256 supply = 1 << 48;
        balanceOf[holder] = supply;
        emit Transfer(address(0), holder, supply);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(to != address(0), "Zero recipient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }
}
