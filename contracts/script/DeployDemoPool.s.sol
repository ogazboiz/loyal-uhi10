// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Simple mintable token for the live demo pool.
contract DemoToken is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        _mint(msg.sender, 1_000_000_000e18);
    }
}

/// @title DeployDemoPool
/// @notice Stands up the complete live demo state on Unichain Sepolia:
///         two demo tokens, the canonical v4 test routers, a pool wired to
///         the deployed LoyaltyHook, seeded liquidity, and a batch of real
///         swaps so the hook holds REAL collected fees that anyone can read
///         from the chain.
/// @dev Env: DEPLOYER_PRIVATE_KEY, POOL_MANAGER, LOYALTY_HOOK.
contract DeployDemoPool is Script {
    using PoolIdLibrary for PoolKey;

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 constant MIN_SQRT_PRICE_LIMIT = 4295128740; // TickMath.MIN_SQRT_PRICE + 1
    uint160 constant MAX_SQRT_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341; // MAX - 1

    function run() external {
        IPoolManager manager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address hook = vm.envAddress("LOYALTY_HOOK");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");

        vm.startBroadcast(pk);

        // 1. Demo tokens (sorted into currency0/currency1 by address).
        DemoToken a = new DemoToken("Loyal Demo Gold", "GOLD");
        DemoToken b = new DemoToken("Loyal Demo Silver", "SILVER");
        (address t0, address t1) = address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));

        // 2. Canonical v4 test routers.
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(manager);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);

        DemoToken(t0).approve(address(lpRouter), type(uint256).max);
        DemoToken(t1).approve(address(lpRouter), type(uint256).max);
        DemoToken(t0).approve(address(swapRouter), type(uint256).max);
        DemoToken(t1).approve(address(swapRouter), type(uint256).max);

        // 3. The pool, wired to LoyaltyHook.
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(hook)
        });
        manager.initialize(key, SQRT_PRICE_1_1);

        // 4. Seed liquidity (the "loyal" position starts here and stays).
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 5_000e18, salt: 0}),
            ""
        );

        // 5. Real swaps in both directions: the hook skims 0.10% of each
        //    output as ERC-6909 claims. After this loop it holds REAL fees.
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        for (uint256 i = 0; i < 5; i++) {
            swapRouter.swap(
                key,
                SwapParams({zeroForOne: true, amountSpecified: -int256(40e18), sqrtPriceLimitX96: MIN_SQRT_PRICE_LIMIT}),
                settings,
                ""
            );
            swapRouter.swap(
                key,
                SwapParams({zeroForOne: false, amountSpecified: -int256(40e18), sqrtPriceLimitX96: MAX_SQRT_PRICE_LIMIT}),
                settings,
                ""
            );
        }

        vm.stopBroadcast();

        PoolId poolId = key.toId();
        console2.log("token0 (", DemoToken(t0).symbol(), "):", t0);
        console2.log("token1 (", DemoToken(t1).symbol(), "):", t1);
        console2.log("lpRouter:", address(lpRouter));
        console2.log("swapRouter:", address(swapRouter));
        console2.log("poolId:");
        console2.logBytes32(PoolId.unwrap(poolId));

        string memory json = string.concat(
            "{\n",
            '  "chainId": ', vm.toString(block.chainid), ",\n",
            '  "hook": "', vm.toString(hook), '",\n',
            '  "token0": "', vm.toString(t0), '",\n',
            '  "token1": "', vm.toString(t1), '",\n',
            '  "lpRouter": "', vm.toString(address(lpRouter)), '",\n',
            '  "swapRouter": "', vm.toString(address(swapRouter)), '",\n',
            '  "poolId": "', vm.toString(PoolId.unwrap(poolId)), '",\n',
            '  "fee": 3000,\n',
            '  "tickSpacing": 60\n',
            "}\n"
        );
        vm.writeFile("deployments/demo-1301.json", json);
    }
}
