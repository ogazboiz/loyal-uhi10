"use client";

import {forfeitBps, multiplierX, BOOST_PERIOD_DAYS} from "@/lib/tenure";

/// The two functions that define LOYAL, plotted from the same TypeScript
/// port that drives the simulation. Gold ramp = fee multiplier. Fading
/// line = exit forfeiture. They cross the story: as your boost grows,
/// your exit cost shrinks.
export function CurvePlot() {
    const W = 520;
    const H = 240;
    const PAD_L = 44;
    const PAD_R = 44;
    const PAD_T = 18;
    const PAD_B = 34;
    const plotW = W - PAD_L - PAD_R;
    const plotH = H - PAD_T - PAD_B;

    const xFor = (day: number) => PAD_L + (day / BOOST_PERIOD_DAYS) * plotW;
    // Left axis: multiplier 1.0 .. 3.0
    const yMult = (m: number) => PAD_T + (1 - (m - 1) / 2) * plotH;
    // Right axis: forfeit 0 .. 100%
    const yForf = (bps: number) => PAD_T + (1 - bps / 10_000) * plotH;

    const multPts: string[] = [];
    const forfPts: string[] = [];
    for (let d = 0; d <= BOOST_PERIOD_DAYS; d += 0.5) {
        multPts.push(`${xFor(d).toFixed(1)},${yMult(multiplierX(d)).toFixed(1)}`);
        forfPts.push(`${xFor(d).toFixed(1)},${yForf(forfeitBps(d)).toFixed(1)}`);
    }

    return (
        <svg viewBox={`0 0 ${W} ${H}`} className="w-full" role="img" aria-label="Multiplier and forfeiture curves over 30 days">
            {/* grid */}
            {[0, 0.5, 1].map((t) => (
                <line
                    key={t}
                    x1={PAD_L}
                    x2={W - PAD_R}
                    y1={PAD_T + t * plotH}
                    y2={PAD_T + t * plotH}
                    stroke="rgba(237,232,220,0.07)"
                    strokeWidth="1"
                />
            ))}
            {/* left axis labels: multiplier */}
            {[
                [3, "3.00x"],
                [2, "2.00x"],
                [1, "1.00x"],
            ].map(([m, label]) => (
                <text
                    key={label}
                    x={PAD_L - 8}
                    y={yMult(m as number) + 4}
                    textAnchor="end"
                    fontSize="10"
                    fill="var(--gold-3)"
                    fontFamily="var(--font-geist-mono)"
                >
                    {label}
                </text>
            ))}
            {/* right axis labels: forfeit */}
            {[
                [10_000, "100%"],
                [5_000, "50%"],
                [0, "0%"],
            ].map(([b, label]) => (
                <text
                    key={label}
                    x={W - PAD_R + 8}
                    y={yForf(b as number) + 4}
                    textAnchor="start"
                    fontSize="10"
                    fill="var(--muted)"
                    fontFamily="var(--font-geist-mono)"
                >
                    {label}
                </text>
            ))}
            {/* x labels */}
            {[0, 15, 30].map((d) => (
                <text
                    key={d}
                    x={xFor(d)}
                    y={H - 12}
                    textAnchor="middle"
                    fontSize="10"
                    fill="var(--faint)"
                    fontFamily="var(--font-geist-mono)"
                >
                    day {d}
                </text>
            ))}
            {/* forfeiture: fades away as tenure builds */}
            <polyline
                points={forfPts.join(" ")}
                fill="none"
                stroke="rgba(237,232,220,0.30)"
                strokeWidth="1.5"
                strokeDasharray="4 4"
            />
            {/* multiplier: the gold ramp */}
            <polyline points={multPts.join(" ")} fill="none" stroke="var(--gold-4)" strokeWidth="2.5" />
            {/* labels on lines */}
            <text x={xFor(20)} y={yMult(multiplierX(20)) - 10} fontSize="10" fill="var(--gold-5)" fontFamily="var(--font-geist-mono)">
                fee multiplier
            </text>
            <text x={xFor(16.5)} y={yForf(forfeitBps(16.5)) + 16} fontSize="10" fill="var(--muted)" fontFamily="var(--font-geist-mono)">
                exit forfeiture
            </text>
        </svg>
    );
}
