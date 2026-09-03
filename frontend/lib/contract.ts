import {createPublicClient, defineChain, http} from "viem";

/// Deployed LoyaltyHook (custody edition) on Unichain Sepolia.
/// Source of truth: contracts/deployments/1301.json.
export const LOYALTY_HOOK = "0xBF76140A09717e84F51b664EF8f7A8E432404F44" as const;
export const POOL_MANAGER = "0x00B036B58a818B1BC34d502D3fE730Db729e62AC" as const;
export const EXPLORER = "https://sepolia.uniscan.xyz";

export const unichainSepolia = defineChain({
    id: 1301,
    name: "Unichain Sepolia",
    nativeCurrency: {decimals: 18, name: "Ether", symbol: "ETH"},
    rpcUrls: {default: {http: ["https://unichain-sepolia-rpc.publicnode.com"]}},
});

export const client = createPublicClient({chain: unichainSepolia, transport: http()});

/// Demo pool state (script/DeployDemoPool.s.sol — deployments/demo-1301.json).
export const DEMO_TOKEN0 = "0x2551088289D58a14b5d480d717B8e78BA72F920A" as const; // SILVER
export const DEMO_TOKEN1 = "0xbfbb6aecD5B26bc7276a8aA0dD2b954a3AceE711" as const; // GOLD

export const PM_ABI = [
    {
        type: "function",
        name: "balanceOf",
        inputs: [{name: "owner", type: "address"}, {name: "id", type: "uint256"}],
        outputs: [{type: "uint256"}],
        stateMutability: "view",
    },
] as const;

export const HOOK_ABI = [
    {type: "function", name: "BOOST_PERIOD_BLOCKS", inputs: [], outputs: [{type: "uint256"}], stateMutability: "view"},
    {type: "function", name: "HOOK_FEE_PIPS", inputs: [], outputs: [{type: "uint24"}], stateMutability: "view"},
] as const;
