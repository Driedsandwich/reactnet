// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractCallback} from "reactive-lib/abstract-base/AbstractCallback.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

contract Vault is AbstractCallback {
    error InvalidConfiguration();
    error UnauthorizedOwner();
    error VaultFrozen();
    error TooEarly(uint256 unlockAt);
    error WithdrawalFailed();
    error BillingReserve();

    event Frozen(bytes32 indexed originTx, int256 score, uint256 unlockAt);
    event Unfrozen();

    address public immutable owner;
    uint256 public immutable delaySeconds;
    uint256 public immutable billingReserve;
    bool public frozen;
    uint256 public unlockAt;
    mapping(bytes32 originTx => bool processed) public processed;

    constructor(address proxy, address reactiveDeployer, address owner_, uint256 delaySeconds_, uint256 billingReserve_)
        payable
        AbstractCallback(proxy)
    {
        if (
            proxy == address(0) || reactiveDeployer == address(0) || owner_ == address(0) || delaySeconds_ == 0
                || delaySeconds_ > 365 days || billingReserve_ == 0
        ) revert InvalidConfiguration();
        rvm_id = reactiveDeployer;
        owner = owner_;
        delaySeconds = delaySeconds_;
        billingReserve = billingReserve_;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert UnauthorizedOwner();
        _;
    }

    function freeze(address rvmId, int256 score, bytes32 originTx) external authorizedSenderOnly rvmIdOnly(rvmId) {
        if (processed[originTx]) return;
        processed[originTx] = true;
        if (!frozen) {
            frozen = true;
            unlockAt = block.timestamp + delaySeconds;
        }
        emit Frozen(originTx, score, unlockAt);
    }

    function unfreeze() external onlyOwner {
        if (!frozen) return;
        if (block.timestamp < unlockAt) revert TooEarly(unlockAt);
        frozen = false;
        emit Unfrozen();
    }

    function withdraw(address token, address payable to, uint256 amount) external onlyOwner {
        if (frozen) revert VaultFrozen();
        if (to == address(0)) revert WithdrawalFailed();
        if (token == address(0)) {
            uint256 balance = address(this).balance;
            if (amount > balance || balance - amount < billingReserve) revert BillingReserve();
            (bool sent,) = to.call{value: amount}("");
            if (!sent) revert WithdrawalFailed();
        } else {
            if (token.code.length == 0) revert WithdrawalFailed();
            (bool sent, bytes memory data) = token.call(abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
            if (!sent || (data.length != 0 && (data.length != 32 || !abi.decode(data, (bool))))) {
                revert WithdrawalFailed();
            }
        }
    }
}
