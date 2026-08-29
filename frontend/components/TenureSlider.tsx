"use client";

import {useState} from "react";
import {BOOST_PERIOD_DAYS, forfeitBps, multiplierX, tenureColor} from "@/lib/tenure";

/// Drag a day, read your deal. Same formulas as the deployed hook.
export function TenureSlider() {
    const [day, setDay] = useState(9);
    const mult = multiplierX(day);
    const forfeit = forfeitBps(day) / 100;
    const color = tenureColor(day);

    return (
        <div className="card mt-4 px-5 py-4">
            <div className="flex items-center justify-between">
                <span className="text-[11px] uppercase tracking-[0.16em] text-[var(--faint)]">
                    Drag your tenure
                </span>
                <span className="num text-[11px] text-[var(--ink-dim)]">
                    day {day} of {BOOST_PERIOD_DAYS}
                </span>
            </div>
            <input
                type="range"
                min={0}
                max={BOOST_PERIOD_DAYS}
                step={1}
                value={day}
                onChange={(e) => setDay(Number(e.target.value))}
                className="mt-3 w-full accent-[var(--gold-4)]"
                aria-label="Days of tenure"
            />
            <div className="mt-3 grid grid-cols-2 gap-4">
                <div>
                    <div className="text-[10px] uppercase tracking-[0.14em] text-[var(--faint)]">Your fee share</div>
                    <div className="num mt-0.5 text-2xl" style={{color}}>
                        {mult.toFixed(2)}x
                    </div>
                </div>
                <div>
                    <div className="text-[10px] uppercase tracking-[0.14em] text-[var(--faint)]">
                        If you quit today
                    </div>
                    <div className="num mt-0.5 text-2xl text-[var(--ink-dim)]">
                        {forfeit.toFixed(0)}%{" "}
                        <span className="text-[12px] text-[var(--faint)]">of fees forfeited</span>
                    </div>
                </div>
            </div>
        </div>
    );
}
