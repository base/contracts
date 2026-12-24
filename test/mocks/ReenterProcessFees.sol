// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { BalanceTracker } from "src/L1/BalanceTracker.sol";

contract ReenterProcessFees {
    bool public reentered;
    bool public reentrancySucceeded;
    bytes public reentrancyRevertData;

    receive() external payable {
        reentered = true;
        (reentrancySucceeded, reentrancyRevertData) = msg.sender.call(abi.encodeCall(BalanceTracker.processFees, ()));
    }
}
