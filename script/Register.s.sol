// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script} from "forge-std/Script.sol";
import {MeckReactive} from "../src/MeckReactive.sol";

/// Step 3 - on Lasna. Registers one chain's token + bridge (run once per chain) and subscribes to their events.
/// Env: RC, CHAIN_ID, TOKEN, BRIDGE.
contract Register is Script {
    function run() external {
        vm.startBroadcast();
        MeckReactive(payable(vm.envAddress("RC"))).register(
            vm.envUint("CHAIN_ID"), vm.envAddress("TOKEN"), vm.envAddress("BRIDGE")
        );
        vm.stopBroadcast();
    }
}
