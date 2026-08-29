"use client";

import {useEffect, useState} from "react";
import {client, HOOK_ABI, LOYALTY_HOOK, EXPLORER} from "@/lib/contract";

/// Hyperliquid-pattern stats strip: values read live from the verified
/// hook on Unichain Sepolia, not typed into the page. Static truths
/// (tests, coverage) sit beside them, labeled as such.
export function LiveStats() {
    const [boostBlocks, setBoostBlocks] = useState<bigint | null>(null);
    const [feePips, setFeePips] = useState<number | null>(null);

    useEffect(() => {
        let cancelled = false;
        (async () => {
            try {
                const [boost, fee] = await Promise.all([
                    client.readContract({address: LOYALTY_HOOK, abi: HOOK_ABI, functionName: "BOOST_PERIOD_BLOCKS"}),
                    client.readContract({address: LOYALTY_HOOK, abi: HOOK_ABI, functionName: "HOOK_FEE_PIPS"}),
                ]);
                if (cancelled) return;
                setBoostBlocks(boost as bigint);
                setFeePips(Number(fee));
            } catch {
                // RPC hiccup: leave the dashes, the page stays honest.
            }
        })();
        return () => {
            cancelled = true;
        };
    }, []);

    const boostDays = boostBlocks !== null ? Number(boostBlocks) / 43_200 : null; // 2s blocks
    const items: {label: string; value: string; live: boolean}[] = [
        {label: "Boost period", value: boostDays !== null ? `${boostDays.toFixed(0)} days` : "—", live: true},
        {label: "Hook fee", value: feePips !== null ? `${(feePips / 10_000).toFixed(2)}%` : "—", live: true},
        {label: "Max multiplier", value: "3.00x", live: false},
        {label: "Tests", value: "63/63", live: false},
        {label: "Line coverage", value: "99.5%", live: false},
    ];

    return (
        <div className="card overflow-hidden">
            <div className="grid grid-cols-2 divide-x divide-[var(--line)] sm:grid-cols-5">
                {items.map((it) => (
                    <div key={it.label} className="px-4 py-4 sm:px-5">
                        <div className="flex items-center gap-1.5 text-[10px] uppercase tracking-[0.16em] text-[var(--faint)]">
                            {it.live && <span className="inline-block h-1 w-1 rounded-full bg-[var(--gold-4)]" />}
                            {it.label}
                        </div>
                        <div className="num mt-1 text-lg text-[var(--ink)]">{it.value}</div>
                    </div>
                ))}
            </div>
            <div className="border-t border-[var(--line)] px-4 py-2.5 sm:px-5">
                <a
                    href={`${EXPLORER}/address/${LOYALTY_HOOK}#code`}
                    target="_blank"
                    rel="noreferrer"
                    className="pressable num text-[11px] text-[var(--muted)] transition-colors hover:text-[var(--gold-4)]"
                >
                    {LOYALTY_HOOK} · source-verified on Unichain Sepolia ↗
                </a>
            </div>
        </div>
    );
}
