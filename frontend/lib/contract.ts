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

export const HOOK_ABI = [
    {type: "function", name: "BOOST_PERIOD_BLOCKS", inputs: [], outputs: [{type: "uint256"}], stateMutability: "view"},
    {type: "function", name: "HOOK_FEE_PIPS", inputs: [], outputs: [{type: "uint24"}], stateMutability: "view"},
] as const;
