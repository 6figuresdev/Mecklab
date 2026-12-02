// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/interfaces/IPayable.sol";
import {MeckToken} from "../src/MeckToken.sol";
import {MeckBridge} from "../src/MeckBridge.sol";

/// Step 2 - once per destination chain (Base Sepolia, Unichain Sepolia).
/// Env: RC (MeckReactive on Lasna), PROXY (this chain's callback proxy), RELAYER (demo relayer address).
///   forge script script/DeployChain.s.sol --rpc-url $BASE_SEPOLIA_RPC --private-key $PRIVATE_KEY --broadcast
contract DeployChain is Script {
    function run() external {
        address rc = vm.envAddress("RC");
        address payable proxy = payable(vm.envAddress("PROXY"));
        address relayer = vm.envAddress("RELAYER");

        vm.startBroadcast();
        MeckToken token = new MeckToken(IPayable(proxy), rc);
        MeckBridge bridge = new MeckBridge(IPayable(proxy), rc, token);
        token.setBridge(address(bridge));
        bridge.setRelayer(relayer);
        vm.stopBroadcast();

        console.log("chain id:", block.chainid);
        console.log("MeckToken :", address(token));
        console.log("MeckBridge:", address(bridge));
    }
}
