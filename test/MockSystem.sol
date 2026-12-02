// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/interfaces/ISystemContract.sol";

/// @dev Test double for Reactive's system contract. It is etched at 0x8888...8888 so the reactive
///      contract's hard-coded SYSTEM address resolves to it. It records subscriptions and callback
///      requests; the test then "delivers" callbacks the way the real relayer + proxy would.
contract MockSystem {
    struct Recorded {
        address sender;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Recorded[] public callbacks;
    uint256 public subscriptions;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        subscriptions++;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        callbacks.push(Recorded(msg.sender, c.chainId, c.recipient, c.gasLimit, c.payload));
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function count() external view returns (uint256) {
        return callbacks.length;
    }

    function get(uint256 i) external view returns (Recorded memory) {
        return callbacks[i];
    }

    receive() external payable {}
}

/// @dev Gas-measurement double: same surface as MockSystem but a callback request only emits an event,
///      so a test measures MeckReactive's own logic rather than the mock's storage writes.
///      Real callback-request cost must still be measured on Lasna.
contract LeanMockSystem {
    event CallbackRequested(uint256 chainId, address recipient, uint64 gasLimit, bytes payload);

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        emit CallbackRequested(c.chainId, c.recipient, c.gasLimit, c.payload);
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}
}
