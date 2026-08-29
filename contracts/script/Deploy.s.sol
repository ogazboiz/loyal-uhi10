// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

import {LoyaltyHook} from "../src/LoyaltyHook.sol";

/// @title Deploy
/// @notice Deploys LoyaltyHook via CREATE2 so the hook address encodes the
///         required permission bits (SPEC §4 declares
///         beforeAdd/afterAdd/beforeRemove/afterRemove/afterSwap = true).
/// @dev Environment variables consumed:
///        POOL_MANAGER            deployed v4 PoolManager on the target chain
///        BOOST_PERIOD_BLOCKS     from SPEC §3.2 (Unichain Sepolia default: 1_296_000)
///        DEPLOYER_PRIVATE_KEY    the wallet paying gas
contract Deploy is Script {
    // Standard CREATE2 factory that ships with every EVM chain.
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function run() external {
        address poolManagerAddr = vm.envAddress("POOL_MANAGER");
        uint256 boostBlocks = vm.envUint("BOOST_PERIOD_BLOCKS");
        uint24 hookFeePips = uint24(vm.envUint("HOOK_FEE_PIPS"));
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");

        // Encode the permission bits the hook requires (SPEC §4 + getHookPermissions).
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG |
                Hooks.AFTER_ADD_LIQUIDITY_FLAG |
                Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG |
                Hooks.AFTER_REMOVE_LIQUIDITY_FLAG |
                Hooks.AFTER_SWAP_FLAG |
                Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        // Mine a salt so that CREATE2 gives us an address with those flags.
        (address predicted, bytes32 salt) = HookMiner.find(
            CREATE2_DEPLOYER,
            flags,
            type(LoyaltyHook).creationCode,
            abi.encode(IPoolManager(poolManagerAddr), boostBlocks, hookFeePips)
        );

        vm.startBroadcast(pk);
        LoyaltyHook hook = new LoyaltyHook{salt: salt}(IPoolManager(poolManagerAddr), boostBlocks, hookFeePips);
        vm.stopBroadcast();

        require(address(hook) == predicted, "Deploy: hook address mismatch");

        console2.log("LoyaltyHook deployed:", address(hook));
        console2.log("PoolManager:", poolManagerAddr);
        console2.log("BOOST_PERIOD_BLOCKS:", boostBlocks);
        console2.log("HOOK_FEE_PIPS:", hookFeePips);

        // Write deployment record for the frontend to pick up.
        string memory json = string.concat(
            "{\n",
            '  "chainId": ', vm.toString(block.chainid), ",\n",
            '  "hook": "', vm.toString(address(hook)), '",\n',
            '  "poolManager": "', vm.toString(poolManagerAddr), '",\n',
            '  "boostPeriodBlocks": ', vm.toString(boostBlocks), ",\n",
            '  "hookFeePips": ', vm.toString(hookFeePips), "\n",
            "}\n"
        );
        vm.writeFile(string.concat("deployments/", vm.toString(block.chainid), ".json"), json);
    }
}
