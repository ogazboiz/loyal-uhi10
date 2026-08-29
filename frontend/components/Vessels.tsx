"use client";

import {useEffect, useRef, useState} from "react";
import {BOOST_PERIOD_DAYS, forfeitBps, multiplierX, tenureColor} from "@/lib/tenure";

/// The signature piece. Two vessels run the same 30 simulated days on the
/// same pool volume, using the exact formulas the deployed hook runs.
///
///   LOYAL (right)  never exits. Its liquid rises and warms from dim
///                  parchment to saturated gold as the multiplier ramps
///                  1.00x -> 3.00x.
///
///   MERC (left)    rage-quits every 6 days. Each exit forfeits most of
///                  its unclaimed fees, and the droplets visibly arc into
///                  the loyal vessel: forfeits fund the loyalty pool, and
///                  the only tenured LP captures them.
///
/// Counters and the event ticker are DOM (crisp text); the vessels and
/// droplets are canvas. Reduced motion renders the final frame statically.

const LOOP_MS = 22_000;
const MERC_EXIT_EVERY = 6; // days
const DAILY_BASE_FEE = 0.1; // abstract units/day at 1.00x

type Droplet = {t: number; delay: number};

type SimState = {
    day: number;
    loyalFees: number;
    mercKept: number;
    mercPending: number;
    mercStintStart: number;
    lastProcessedDay: number;
    droplets: Droplet[];
};

function freshSim(): SimState {
    return {day: 0, loyalFees: 0, mercKept: 0, mercPending: 0, mercStintStart: 0, lastProcessedDay: 0, droplets: []};
}

/// Advance the simulation to `day`, accruing fees in small steps and
/// processing merc exits on their schedule. Deterministic given `day`.
function advance(s: SimState, day: number, onEvent: (msg: string) => void) {
    const STEP = 0.02;
    while (s.lastProcessedDay < day) {
        const d = Math.min(s.lastProcessedDay + STEP, day);
        const dt = d - s.lastProcessedDay;
        s.loyalFees += multiplierX(d) * DAILY_BASE_FEE * dt;
        s.mercPending += multiplierX(d - s.mercStintStart) * DAILY_BASE_FEE * dt;

        const stint = d - s.mercStintStart;
        if (stint >= MERC_EXIT_EVERY && d < BOOST_PERIOD_DAYS - 0.5) {
            const fBps = forfeitBps(stint);
            const forfeited = (s.mercPending * fBps) / 10_000;
            const kept = s.mercPending - forfeited;
            s.mercKept += kept;
            s.loyalFees += forfeited; // sole tenured LP captures the pool
            s.mercPending = 0;
            s.mercStintStart = d;
            for (let i = 0; i < 7; i++) s.droplets.push({t: 0, delay: i * 55});
            onEvent(
                `day ${Math.round(d)} — merc exited · forfeited ${(fBps / 100).toFixed(0)}% of fees → loyal vessel`,
            );
        }
        s.lastProcessedDay = d;
    }
    s.day = day;
}

// ---------------------------------------------------------------------------
// Canvas drawing
// ---------------------------------------------------------------------------

type VesselGeom = {x: number; y: number; w: number; h: number};

function vesselPath(ctx: CanvasRenderingContext2D, g: VesselGeom) {
    const r = g.w / 2;
    ctx.beginPath();
    ctx.moveTo(g.x, g.y);
    ctx.lineTo(g.x, g.y + g.h - r);
    ctx.arc(g.x + r, g.y + g.h - r, r, Math.PI, 0, true);
    ctx.lineTo(g.x + g.w, g.y);
}

function drawVessel(
    ctx: CanvasRenderingContext2D,
    g: VesselGeom,
    level: number, // 0..1
    color: string,
    time: number,
    bubbleRate: number,
) {
    // Liquid, clipped to the vessel.
    ctx.save();
    vesselPath(ctx, g);
    ctx.clip();
    const surfaceY = g.y + g.h * (1 - level);
    ctx.fillStyle = color;
    ctx.beginPath();
    ctx.moveTo(g.x - 2, surfaceY);
    // Gentle two-wave surface.
    for (let px = 0; px <= g.w + 4; px += 4) {
        const wave = Math.sin(time * 0.0016 + px * 0.05) * 1.6 + Math.sin(time * 0.0009 + px * 0.11) * 0.9;
        ctx.lineTo(g.x - 2 + px, surfaceY + wave);
    }
    ctx.lineTo(g.x + g.w + 2, g.y + g.h + 2);
    ctx.lineTo(g.x - 2, g.y + g.h + 2);
    ctx.closePath();
    ctx.fill();

    // Surface sheen.
    ctx.fillStyle = "rgba(255, 250, 230, 0.14)";
    ctx.fillRect(g.x, surfaceY - 1, g.w, 2);

    // Bubbles rising, density follows the multiplier.
    if (level > 0.04 && bubbleRate > 0) {
        const n = Math.round(bubbleRate * 6);
        for (let i = 0; i < n; i++) {
            const seed = i * 733.1;
            const bx = g.x + ((seed * 7919) % g.w);
            const cycle = 2600 + ((seed * 13) % 1700);
            const p = ((time + seed * 31) % cycle) / cycle;
            const by = g.y + g.h - 6 - p * (g.h * level - 12);
            if (by < surfaceY + 4) continue;
            ctx.globalAlpha = 0.28 * (1 - p);
            ctx.beginPath();
            ctx.arc(bx, by, 1.4 + (i % 3) * 0.5, 0, Math.PI * 2);
            ctx.fillStyle = "#fff6d8";
            ctx.fill();
            ctx.globalAlpha = 1;
        }
    }
    ctx.restore();

    // Vessel outline above everything inside it.
    vesselPath(ctx, g);
    ctx.strokeStyle = "rgba(237, 232, 220, 0.22)";
    ctx.lineWidth = 1.5;
    ctx.stroke();

    // Lip ticks.
    ctx.strokeStyle = "rgba(237, 232, 220, 0.12)";
    ctx.beginPath();
    ctx.moveTo(g.x - 5, g.y);
    ctx.lineTo(g.x + 5, g.y);
    ctx.moveTo(g.x + g.w - 5, g.y);
    ctx.lineTo(g.x + g.w + 5, g.y);
    ctx.stroke();
}

/// Forfeit droplets arc from the merc vessel to the loyal vessel.
function drawDroplets(
    ctx: CanvasRenderingContext2D,
    droplets: Droplet[],
    from: VesselGeom,
    to: VesselGeom,
    toLevel: number,
    dtMs: number,
) {
    const sx = from.x + from.w / 2;
    const sy = from.y + 8;
    const ex = to.x + to.w / 2;
    const ey = to.y + to.h * (1 - toLevel);
    const apex = Math.min(sy, ey) - 70;

    for (let i = droplets.length - 1; i >= 0; i--) {
        const d = droplets[i];
        if (d.delay > 0) {
            d.delay -= dtMs;
            continue;
        }
        d.t += dtMs / 950;
        if (d.t >= 1) {
            droplets.splice(i, 1);
            continue;
        }
        const t = d.t;
        const x = (1 - t) * (1 - t) * sx + 2 * (1 - t) * t * ((sx + ex) / 2) + t * t * ex;
        const y = (1 - t) * (1 - t) * sy + 2 * (1 - t) * t * apex + t * t * ey;
        ctx.globalAlpha = 0.9 - t * 0.25;
        ctx.beginPath();
        ctx.arc(x, y, 2.6 - t, 0, Math.PI * 2);
        ctx.fillStyle = "#f5d25a";
        ctx.fill();
        ctx.globalAlpha = 1;
    }
}

// ---------------------------------------------------------------------------
// Component
// ---------------------------------------------------------------------------

export function Vessels() {
    const canvasRef = useRef<HTMLCanvasElement | null>(null);
    const loyalFeesRef = useRef<HTMLSpanElement | null>(null);
    const mercFeesRef = useRef<HTMLSpanElement | null>(null);
    const loyalMultRef = useRef<HTMLSpanElement | null>(null);
    const mercMultRef = useRef<HTMLSpanElement | null>(null);
    const dayRef = useRef<HTMLSpanElement | null>(null);
    const ratioRef = useRef<HTMLSpanElement | null>(null);
    const [events, setEvents] = useState<string[]>([]);

    useEffect(() => {
        const canvas = canvasRef.current;
        if (!canvas) return;
        const ctx = canvas.getContext("2d");
        if (!ctx) return;

        const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

        let raf = 0;
        let start = performance.now();
        let last = start;
        let sim = freshSim();
        let visible = true;

        const io = new IntersectionObserver((entries) => {
            visible = entries[0]?.isIntersecting ?? true;
        });
        io.observe(canvas);

        function layout() {
            const rect = canvas!.getBoundingClientRect();
            const dpr = window.devicePixelRatio || 1;
            canvas!.width = Math.floor(rect.width * dpr);
            canvas!.height = Math.floor(rect.height * dpr);
            ctx!.setTransform(dpr, 0, 0, dpr, 0, 0);
            return rect;
        }
        const ro = new ResizeObserver(() => layout());
        ro.observe(canvas);

        function pushEvent(msg: string) {
            setEvents((prev) => [msg, ...prev].slice(0, 3));
        }

        function frame(now: number) {
            const rect = canvas!.getBoundingClientRect();
            if (!visible) {
                last = now;
                raf = requestAnimationFrame(frame);
                return;
            }
            const dtMs = now - last;
            last = now;

            let elapsed = now - start;
            if (elapsed >= LOOP_MS) {
                start = now;
                elapsed = 0;
                sim = freshSim();
                setEvents([]);
            }
            const day = reduced ? BOOST_PERIOD_DAYS : (elapsed / LOOP_MS) * BOOST_PERIOD_DAYS;
            advance(sim, day, pushEvent);

            // Geometry: two vessels with breathing room.
            const w = rect.width;
            const h = rect.height;
            const vw = Math.min(150, w * 0.26);
            const vh = h * 0.68;
            const gap = w * 0.18;
            const cx = w / 2;
            const merc: VesselGeom = {x: cx - gap / 2 - vw, y: h * 0.1, w: vw, h: vh};
            const loyal: VesselGeom = {x: cx + gap / 2, y: h * 0.1, w: vw, h: vh};

            ctx!.clearRect(0, 0, w, h);

            // Transfer channel hint between the vessels.
            ctx!.strokeStyle = "rgba(237, 232, 220, 0.05)";
            ctx!.setLineDash([2, 5]);
            ctx!.beginPath();
            ctx!.moveTo(merc.x + vw + 8, merc.y + 6);
            ctx!.quadraticCurveTo(cx, merc.y - 56, loyal.x - 8, loyal.y + 6);
            ctx!.stroke();
            ctx!.setLineDash([]);

            const mercStint = sim.day - sim.mercStintStart;
            const mercLevel = Math.min(1, mercStint / BOOST_PERIOD_DAYS + 0.06);
            const loyalLevel = Math.min(1, sim.day / BOOST_PERIOD_DAYS);

            drawVessel(ctx!, merc, mercLevel, tenureColor(mercStint), now, multiplierX(mercStint) * 0.5);
            drawVessel(ctx!, loyal, Math.max(0.05, loyalLevel), tenureColor(sim.day), now, multiplierX(sim.day));
            drawDroplets(ctx!, sim.droplets, merc, loyal, Math.max(0.05, loyalLevel), dtMs);

            // DOM counters (no React re-render per frame).
            if (loyalFeesRef.current) loyalFeesRef.current.textContent = sim.loyalFees.toFixed(2);
            if (mercFeesRef.current) mercFeesRef.current.textContent = (sim.mercKept + sim.mercPending).toFixed(2);
            if (loyalMultRef.current) loyalMultRef.current.textContent = multiplierX(sim.day).toFixed(2) + "x";
            if (mercMultRef.current) mercMultRef.current.textContent = multiplierX(mercStint).toFixed(2) + "x";
            if (dayRef.current) dayRef.current.textContent = "day " + Math.floor(sim.day).toString().padStart(2, "0");
            if (ratioRef.current) {
                const denom = sim.mercKept + sim.mercPending;
                ratioRef.current.textContent = denom > 0.01 ? (sim.loyalFees / denom).toFixed(1) + "x" : "—";
            }

            if (reduced) return; // single static frame
            raf = requestAnimationFrame(frame);
        }

        layout();
        raf = requestAnimationFrame(frame);
        return () => {
            cancelAnimationFrame(raf);
            ro.disconnect();
            io.disconnect();
        };
    }, []);

    return (
        <div className="card-strong relative overflow-hidden">
            <div className="flex items-center justify-between border-b border-[var(--line)] px-5 py-3">
                <span className="text-[11px] uppercase tracking-[0.18em] text-[var(--muted)]">
                    Same pool · same volume · 30 days
                </span>
                <span ref={dayRef} className="num text-[11px] text-[var(--ink-dim)]">
                    day 00
                </span>
            </div>

            <canvas ref={canvasRef} className="block h-[300px] w-full sm:h-[340px]" />

            <div className="grid grid-cols-2 border-t border-[var(--line)]">
                <div className="border-r border-[var(--line)] px-5 py-4">
                    <div className="text-[10px] uppercase tracking-[0.16em] text-[var(--faint)]">Mercenary</div>
                    <div className="mt-1 flex items-baseline gap-2">
                        <span ref={mercFeesRef} className="num text-2xl text-[var(--ink-dim)]">
                            0.00
                        </span>
                        <span className="text-[11px] text-[var(--faint)]">fees kept</span>
                    </div>
                    <div className="mt-0.5 text-[11px] text-[var(--faint)]">
                        exits every {MERC_EXIT_EVERY} days · <span ref={mercMultRef} className="num">1.00x</span>
                    </div>
                </div>
                <div className="px-5 py-4">
                    <div className="text-[10px] uppercase tracking-[0.16em] text-[var(--gold-3)]">Loyal</div>
                    <div className="mt-1 flex items-baseline gap-2">
                        <span ref={loyalFeesRef} className="num text-2xl text-[var(--gold-5)]">
                            0.00
                        </span>
                        <span className="text-[11px] text-[var(--muted)]">fees earned</span>
                    </div>
                    <div className="mt-0.5 text-[11px] text-[var(--muted)]">
                        never exits · <span ref={loyalMultRef} className="num">1.00x</span> ·{" "}
                        <span ref={ratioRef} className="num text-[var(--gold-4)]">—</span> ahead
                    </div>
                </div>
            </div>

            <div className="min-h-[64px] border-t border-[var(--line)] px-5 py-3">
                {events.length === 0 ? (
                    <p className="text-[11px] text-[var(--faint)]">
                        Both LPs deposit on day zero. Watch what happens when one keeps quitting.
                    </p>
                ) : (
                    <ul className="space-y-1">
                        {events.map((e, i) => (
                            <li key={e + i} className="num text-[11px] text-[var(--ink-dim)] first:text-[var(--gold-4)]">
                                {e}
                            </li>
                        ))}
                    </ul>
                )}
            </div>
        </div>
    );
}
