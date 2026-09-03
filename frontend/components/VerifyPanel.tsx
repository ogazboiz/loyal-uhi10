"use client";

import {useState} from "react";
import {client, HOOK_ABI, LOYALTY_HOOK, EXPLORER, PM_ABI, POOL_MANAGER, DEMO_TOKEN0, DEMO_TOKEN1} from "@/lib/contract";

/// One-click verification. Each check is a REAL RPC call made from the
/// visitor's own browser to Unichain Sepolia — no terminal, no trust in
/// this page. The row shows what is being asked, then the live answer.

type CheckState = "idle" | "running" | "pass" | "fail";

type Check = {
    id: string;
    label: string;
    detail: string;
    run: () => Promise<string>;
    expect: string;
};

const CHECKS: Check[] = [
    {
        id: "code",
        label: "Contract exists on-chain",
        detail: `eth_getCode(${LOYALTY_HOOK.slice(0, 10)}…)`,
        expect: "bytecode present",
        run: async () => {
            const code = await client.getCode({address: LOYALTY_HOOK});
            if (!code || code === "0x") throw new Error("no bytecode");
            return `${((code.length - 2) / 2).toLocaleString()} bytes of bytecode`;
        },
    },
    {
        id: "fee",
        label: "Hook fee is 0.10%",
        detail: "HOOK_FEE_PIPS()",
        expect: "1000",
        run: async () => {
            const v = await client.readContract({address: LOYALTY_HOOK, abi: HOOK_ABI, functionName: "HOOK_FEE_PIPS"});
            if (Number(v) !== 1000) throw new Error(`got ${v}`);
            return `${v} pips = 0.10% per swap`;
        },
    },
    {
        id: "boost",
        label: "Boost period is 30 days",
        detail: "BOOST_PERIOD_BLOCKS()",
        expect: "1296000",
        run: async () => {
            const v = await client.readContract({
                address: LOYALTY_HOOK,
                abi: HOOK_ABI,
                functionName: "BOOST_PERIOD_BLOCKS",
            });
            if (Number(v) !== 1_296_000) throw new Error(`got ${v}`);
            return `${Number(v).toLocaleString()} blocks = 30 days at 2s`;
        },
    },
    {
        id: "fees",
        label: "The hook holds real collected fees",
        detail: "PoolManager.balanceOf(hook, token)",
        expect: "> 0",
        run: async () => {
            const [b0, b1] = await Promise.all([
                client.readContract({
                    address: POOL_MANAGER,
                    abi: PM_ABI,
                    functionName: "balanceOf",
                    args: [LOYALTY_HOOK, BigInt(DEMO_TOKEN0)],
                }),
                client.readContract({
                    address: POOL_MANAGER,
                    abi: PM_ABI,
                    functionName: "balanceOf",
                    args: [LOYALTY_HOOK, BigInt(DEMO_TOKEN1)],
                }),
            ]);
            const f = (v: bigint) => (Number(v) / 1e18).toFixed(4);
            if (b0 === BigInt(0) && b1 === BigInt(0)) throw new Error("no fees yet");
            return `${f(b0 as bigint)} SILVER + ${f(b1 as bigint)} GOLD, skimmed from real swaps`;
        },
    },
];

export function VerifyPanel() {
    const [states, setStates] = useState<Record<string, CheckState>>({});
    const [results, setResults] = useState<Record<string, string>>({});
    const [ran, setRan] = useState(false);

    async function runAll() {
        setRan(true);
        setStates(Object.fromEntries(CHECKS.map((c) => [c.id, "running"])));
        setResults({});
        for (const c of CHECKS) {
            try {
                const out = await c.run();
                setStates((s) => ({...s, [c.id]: "pass"}));
                setResults((r) => ({...r, [c.id]: out}));
            } catch (e) {
                setStates((s) => ({...s, [c.id]: "fail"}));
                setResults((r) => ({...r, [c.id]: e instanceof Error ? e.message : "failed"}));
            }
        }
    }

    return (
        <div className="card-strong overflow-hidden">
            <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line)] px-5 py-4">
                <div>
                    <div className="text-[15px] font-medium text-[var(--ink)]">Don&apos;t trust this page.</div>
                    <div className="mt-0.5 text-[12px] text-[var(--muted)]">
                        Your browser asks the chain directly. We never touch the answer.
                    </div>
                </div>
                <button onClick={runAll} className="btn-gold rounded-xl px-4 py-2.5 text-[13px] font-medium">
                    {ran ? "Run again" : "Run the checks"}
                </button>
            </div>

            <ul className="divide-y divide-[var(--line)]">
                {CHECKS.map((c) => {
                    const st = states[c.id] ?? "idle";
                    return (
                        <li key={c.id} className="flex items-center justify-between gap-4 px-5 py-3.5">
                            <div className="min-w-0">
                                <div className="text-[13.5px] text-[var(--ink)]">{c.label}</div>
                                <div className="num mt-0.5 text-[11px] text-[var(--faint)]">{c.detail}</div>
                            </div>
                            <div className="shrink-0 text-right">
                                {st === "idle" && <span className="num text-[11px] text-[var(--faint)]">waiting</span>}
                                {st === "running" && (
                                    <span className="num text-[11px] text-[var(--ink-dim)]">asking the chain…</span>
                                )}
                                {st === "pass" && (
                                    <span className="num text-[11px] text-[var(--gold-4)]">✓ {results[c.id]}</span>
                                )}
                                {st === "fail" && (
                                    <span className="num text-[11px] text-[var(--ink-dim)]">✕ {results[c.id]}</span>
                                )}
                            </div>
                        </li>
                    );
                })}
                <li className="flex items-center justify-between gap-4 px-5 py-3.5">
                    <div>
                        <div className="text-[13.5px] text-[var(--ink)]">Source code matches the chain</div>
                        <div className="num mt-0.5 text-[11px] text-[var(--faint)]">verified by Uniscan, not by us</div>
                    </div>
                    <a
                        href={`${EXPLORER}/address/${LOYALTY_HOOK}#code`}
                        target="_blank"
                        rel="noreferrer"
                        className="pressable num shrink-0 text-[11px] text-[var(--muted)] transition-colors hover:text-[var(--gold-4)]"
                    >
                        open verified source ↗
                    </a>
                </li>
            </ul>

            <div className="border-t border-[var(--line)] bg-[rgba(237,232,220,0.015)] px-5 py-2.5">
                <span className="num text-[10px] text-[var(--faint)]">
                    RPC: unichain-sepolia-rpc.publicnode.com · chain 1301 · calls run in your browser
                </span>
            </div>
        </div>
    );
}
