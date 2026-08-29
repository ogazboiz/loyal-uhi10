/// TypeScript port of contracts/src/libraries/TenureMath.sol.
/// Same formulas, same constants: the simulation on the landing page runs
/// the exact math the deployed hook runs.

export const BASE_MULT_BPS = 10_000;
export const MAX_MULT_BPS = 30_000;
export const BOOST_PERIOD_DAYS = 30;

/// Fee multiplier in bps for a position with `elapsedDays` of tenure.
export function multiplierBps(elapsedDays: number): number {
    if (elapsedDays <= 0) return BASE_MULT_BPS;
    const capped = Math.min(elapsedDays, BOOST_PERIOD_DAYS);
    return BASE_MULT_BPS + Math.floor((capped * (MAX_MULT_BPS - BASE_MULT_BPS)) / BOOST_PERIOD_DAYS);
}

/// Fee-forfeiture fraction (bps of the withdrawn share of unclaimed fees)
/// for an exit at `elapsedDays` of tenure. 100% at day 0, 0% at day 30.
export function forfeitBps(elapsedDays: number): number {
    if (elapsedDays <= 0) return 10_000;
    if (elapsedDays >= BOOST_PERIOD_DAYS) return 0;
    return Math.floor((10_000 * (BOOST_PERIOD_DAYS - elapsedDays)) / BOOST_PERIOD_DAYS);
}

export function multiplierX(elapsedDays: number): number {
    return multiplierBps(elapsedDays) / 10_000;
}

/// Tenure color: dim parchment at 1.00x warming to saturated gold at 3.00x.
/// Matches the CSS token scale.
export function tenureColor(elapsedDays: number): string {
    const t = Math.min(1, Math.max(0, elapsedDays / BOOST_PERIOD_DAYS));
    const stops: [number, number, number][] = [
        [0x6b, 0x5b, 0x33],
        [0x97, 0x80, 0x3f],
        [0xc4, 0xa0, 0x44],
        [0xe4, 0xbd, 0x4a],
        [0xf5, 0xd2, 0x5a],
    ];
    const pos = t * (stops.length - 1);
    const i = Math.min(stops.length - 2, Math.floor(pos));
    const f = pos - i;
    const mix = (a: number, b: number) => Math.round(a + (b - a) * f);
    const [r, g, b] = [0, 1, 2].map((c) => mix(stops[i][c], stops[i + 1][c])) as [number, number, number];
    return `rgb(${r}, ${g}, ${b})`;
}
