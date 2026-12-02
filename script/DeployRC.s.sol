// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {MeckReactive} from "../src/MeckReactive.sol";

/// Step 1 - on Reactive Lasna. Deploys the reactive contract (no subscriptions yet).
///   forge script script/DeployRC.s.sol --rpc-url $LASNA_RPC --private-key $PRIVATE_KEY --broadcast --priority-gas-price 1gwei
contract DeployRC is Script {
    function run() external {
        vm.startBroadcast();
        MeckReactive rc = new MeckReactive();
        vm.stopBroadcast();
        console.log("MeckReactive (Lasna):", address(rc));
    }
}
