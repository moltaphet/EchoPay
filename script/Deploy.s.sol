// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Script, console2 } from "forge-std/Script.sol";
import { EchoPay } from "../src/EchoPay.sol";

/**
 * @title DeployEchoPay
 * @notice Deploys EchoPay to Arc Testnet (or any EVM chain).
 *
 * Usage:
 *   cast wallet import arc-deployer --interactive   # once
 *   forge script script/Deploy.s.sol:DeployEchoPay \
 *     --rpc-url https://rpc.testnet.arc.network --account arc-deployer --broadcast
 */
contract DeployEchoPay is Script {
    function run() external returns (EchoPay echo) {
        // Prefer an encrypted keystore: `forge script ... --account <name>`.
        // Falls back to PRIVATE_KEY from the environment if it is set.
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));

        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }

        console2.log("Deployer:", msg.sender);
        console2.log("Balance:", msg.sender.balance);
        console2.log("Chain ID:", block.chainid);

        echo = new EchoPay();
        vm.stopBroadcast();

        console2.log("EchoPay deployed at:", address(echo));
        console2.log("Set NEXT_PUBLIC_ECHOPAY_ADDRESS=%s", address(echo));
    }
}
