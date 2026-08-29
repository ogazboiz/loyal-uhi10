import {Vessels} from "@/components/Vessels";
import {CurvePlot} from "@/components/CurvePlot";
import {LiveStats} from "@/components/LiveStats";
import {VerifyPanel} from "@/components/VerifyPanel";
import {TenureSlider} from "@/components/TenureSlider";
import {EXPLORER, LOYALTY_HOOK} from "@/lib/contract";

const REPO = "https://github.com/HACK3R-CRYPTO/loyal-uhi10";

export default function Page() {
    return (
        <div className="mx-auto max-w-6xl px-5 sm:px-8">
            <Nav />
            <Hero />
            <section className="mt-10">
                <LiveStats />
            </section>
            <Mechanism />
            <Curves />
            <AuditStory />
            <Footer />
        </div>
    );
}

// ---------------------------------------------------------------------------

function Nav() {
    return (
        <nav className="flex items-center justify-between py-6">
            <a href="#" className="pressable flex items-center gap-2.5">
                <Mark />
                <span className="display text-[17px] font-semibold tracking-tight">LOYAL</span>
            </a>
            <div className="flex items-center gap-5 text-[13px] text-[var(--muted)]">
                <a href="#mechanism" className="pressable hidden transition-colors hover:text-[var(--ink)] sm:inline">
                    Mechanism
                </a>
                <a href="#proof" className="pressable hidden transition-colors hover:text-[var(--ink)] sm:inline">
                    Proof
                </a>
                <a
                    href={REPO}
                    target="_blank"
                    rel="noreferrer"
                    className="pressable transition-colors hover:text-[var(--ink)]"
                >
                    GitHub
                </a>
                <span className="num rounded-full border border-[var(--line-strong)] px-2.5 py-1 text-[10px] uppercase tracking-[0.14em] text-[var(--ink-dim)]">
                    Unichain Sepolia
                </span>
            </div>
        </nav>
    );
}

function Mark() {
    return (
        <span
            className="inline-flex h-6 w-6 items-center justify-center rounded-md"
            style={{
                background: "linear-gradient(160deg, var(--gold-5), var(--gold-2))",
                boxShadow: "inset 0 1px 0 rgba(255,250,230,0.4), 0 1px 2px rgba(0,0,0,0.5)",
            }}
        >
            {/* A vessel, filling. */}
            <svg width="13" height="13" viewBox="0 0 24 24" fill="none">
                <path d="M7 3v10a5 5 0 0010 0V3" stroke="#14100a" strokeWidth="2.4" strokeLinecap="round" />
                <path d="M8.5 12h7" stroke="#14100a" strokeWidth="2.4" strokeLinecap="round" />
            </svg>
        </span>
    );
}

// ---------------------------------------------------------------------------

function Hero() {
    return (
        <header className="mt-8 grid items-center gap-10 lg:mt-14 lg:grid-cols-[0.94fr_1.06fr] lg:gap-12">
            <div className="rise">
                <p className="num text-[11px] uppercase tracking-[0.22em] text-[var(--gold-3)]">
                    Uniswap v4 hook · UHI10
                </p>
                <h1 className="display mt-5 text-[42px] font-semibold leading-[1.04] sm:text-[54px]">
                    Loyalty is
                    <br />
                    <span className="gold-text">an asset now.</span>
                </h1>
                <p className="mt-6 max-w-[42ch] text-[15px] leading-relaxed text-[var(--ink-dim)]">
                    LOYAL pays LPs by tenure. Fees ramp from 1.00x to 3.00x over 30 days of staying put. Quit
                    early and you forfeit your unclaimed winnings to the LPs who stayed.
                </p>
                <p className="mt-3 max-w-[44ch] text-[13px] leading-relaxed text-[var(--muted)]">
                    Real custody: the hook skims 0.10% of every swap as ERC-6909 claims and distributes it
                    tenure-weighted. Same-block extraction earns exactly zero.
                </p>
                <div className="mt-8 flex flex-wrap items-center gap-3">
                    <a
                        href={`${EXPLORER}/address/${LOYALTY_HOOK}#code`}
                        target="_blank"
                        rel="noreferrer"
                        className="pressable btn-gold rounded-xl px-5 py-3 text-[14px] font-medium"
                    >
                        Read the verified hook ↗
                    </a>
                    <a href="#mechanism" className="pressable btn-ghost rounded-xl px-5 py-3 text-[14px]">
                        How it works
                    </a>
                </div>
                <p className="num mt-7 text-[11px] tracking-wide text-[var(--faint)]">
                    63/63 tests · adversarially audited · exercised on the live v4 PoolManager
                </p>
            </div>

            <div className="rise" style={{animationDelay: "90ms"}}>
                <Vessels />
                <p className="mt-2.5 px-1 text-[11px] leading-relaxed text-[var(--faint)]">
                    Simulation runs the deployed hook&apos;s exact formulas (TenureMath, ported line for line).
                    Scenario: equal deposits, equal volume, one LP exits every 6 days.
                </p>
            </div>
        </header>
    );
}

// ---------------------------------------------------------------------------

const STEPS: {n: string; title: string; body: string}[] = [
    {
        n: "01",
        title: "Deposit through the hook",
        body: "Add liquidity to any LOYAL pool. The hook records your deposit block. Your fee weight starts at 1.00x, the same as everyone else's first day.",
    },
    {
        n: "02",
        title: "Tenure ramps your share",
        body: "Every swap pays a 0.10% hook fee, held by the hook as ERC-6909 claims. It splits by liquidity times multiplier, and your multiplier climbs linearly to 3.00x over 30 days.",
    },
    {
        n: "03",
        title: "Early exits forfeit winnings",
        body: "Withdraw before your capital matures and you forfeit up to 100% of that capital's unclaimed fees, scaling down with tenure. Recently added liquidity always pays its own schedule: merging into an old position launders nothing.",
    },
    {
        n: "04",
        title: "Forfeits pay the patient",
        body: "Forfeited fees flow to a loyalty pool distributed only across tenure above 1.00x. Mercenary capital cannot touch it, by construction. Claim any time; full exits auto-claim.",
    },
];

function Mechanism() {
    return (
        <section id="mechanism" className="mt-24">
            <p className="num text-[11px] uppercase tracking-[0.22em] text-[var(--gold-3)]">Mechanism</p>
            <h2 className="display mt-3 max-w-[24ch] text-3xl font-semibold leading-tight sm:text-4xl">
                Four rules. No emissions, no lockups, no governance.
            </h2>
            <div className="mt-10 space-y-0">
                {STEPS.map((s, i) => (
                    <div
                        key={s.n}
                        className={`grid gap-4 border-t border-[var(--line)] py-7 sm:grid-cols-[80px_1fr] ${
                            i % 2 === 1 ? "sm:pl-14" : ""
                        }`}
                    >
                        <span className="num text-[13px] text-[var(--gold-3)]">{s.n}</span>
                        <div className="max-w-[62ch]">
                            <h3 className="display text-lg font-semibold">{s.title}</h3>
                            <p className="mt-1.5 text-[14px] leading-relaxed text-[var(--ink-dim)]">{s.body}</p>
                        </div>
                    </div>
                ))}
            </div>
        </section>
    );
}

// ---------------------------------------------------------------------------

const SOLIDITY = `function multiplierBps(
    uint256 depositBlock,
    uint256 currentBlock,
    uint256 boostPeriodBlocks
) internal pure returns (uint256) {
    if (currentBlock <= depositBlock || boostPeriodBlocks == 0)
        return BASE_MULT_BPS;                      // 1.00x
    uint256 elapsed = currentBlock - depositBlock;
    uint256 capped  = elapsed >= boostPeriodBlocks
        ? boostPeriodBlocks : elapsed;
    uint256 gain = (capped * (MAX_MULT_BPS - BASE_MULT_BPS))
        / boostPeriodBlocks;
    return BASE_MULT_BPS + gain;                   // up to 3.00x
}`;

function Curves() {
    return (
        <section className="mt-24">
            <p className="num text-[11px] uppercase tracking-[0.22em] text-[var(--gold-3)]">The math</p>
            <h2 className="display mt-3 max-w-[26ch] text-3xl font-semibold leading-tight sm:text-4xl">
                Two lines you can verify on-chain.
            </h2>
            <div className="mt-10 grid gap-4 lg:grid-cols-[1.1fr_0.9fr]">
                <div>
                    <div className="card-strong p-6">
                        <CurvePlot />
                    </div>
                    <TenureSlider />
                </div>
                <div className="card-strong flex flex-col p-6">
                    <div className="num mb-3 text-[10px] uppercase tracking-[0.16em] text-[var(--faint)]">
                        TenureMath.sol · deployed byte-for-byte
                    </div>
                    <pre className="num flex-1 overflow-x-auto text-[11.5px] leading-[1.7] text-[var(--ink-dim)]">
                        {SOLIDITY}
                    </pre>
                    <a
                        href={`${REPO}/blob/main/contracts/src/libraries/TenureMath.sol`}
                        target="_blank"
                        rel="noreferrer"
                        className="pressable num mt-4 text-[11px] text-[var(--muted)] transition-colors hover:text-[var(--gold-4)]"
                    >
                        full library + 16 unit tests ↗
                    </a>
                </div>
            </div>
        </section>
    );
}

// ---------------------------------------------------------------------------

const FINDINGS: [string, string][] = [
    ["Cross-pool key collision", "position keys are pool-scoped"],
    ["JIT-merge extraction", "recent liquidity always pays its own schedule"],
    ["Banked-tenure dilution", "tenure credit normalizes at the 30-day cliff"],
    ["Loyalty-pool skim by fresh capital", "distribution gated to tenure above 1.00x"],
    ["Phantom fee accounting", "replaced wholesale by real ERC-6909 custody"],
    ["Silent fee deletion on exit", "full exits auto-claim, everything is an event"],
];

function AuditStory() {
    return (
        <section id="proof" className="mt-24">
            <p className="num text-[11px] uppercase tracking-[0.22em] text-[var(--gold-3)]">Proof</p>
            <h2 className="display mt-3 max-w-[26ch] text-3xl font-semibold leading-tight sm:text-4xl">
                Attacked before it was submitted.
            </h2>
            <p className="mt-4 max-w-[58ch] text-[14px] leading-relaxed text-[var(--ink-dim)]">
                Three adversarial reviews ran against the first implementation: state consistency, economic
                attack, spec conformance. They found six real ways to cheat the mechanism. Every one is fixed
                and locked with a regression test, then the whole hook was exercised end-to-end against the
                live v4 PoolManager.
            </p>
            <div className="mt-8 grid gap-x-10 gap-y-0 sm:grid-cols-2">
                {FINDINGS.map(([attack, fix]) => (
                    <div key={attack} className="border-t border-[var(--line)] py-4">
                        <div className="text-[13.5px] text-[var(--ink)]">{attack}</div>
                        <div className="mt-0.5 text-[12px] text-[var(--muted)]">↳ {fix}</div>
                    </div>
                ))}
            </div>
            <div className="mt-10">
                <VerifyPanel />
            </div>
            <div className="hairline-gold mt-10" />
            <div className="num mt-4 flex flex-wrap gap-x-8 gap-y-2 text-[11px] text-[var(--faint)]">
                <span>63/63 tests</span>
                <span>99.5% line coverage</span>
                <span>5 end-to-end tests on the real PoolManager</span>
                <span>CREATE2-mined permission bits</span>
            </div>
        </section>
    );
}

// ---------------------------------------------------------------------------

function Footer() {
    return (
        <footer className="mt-24 border-t border-[var(--line)] py-8">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="flex items-center gap-2 text-[12px] text-[var(--faint)]">
                    <Mark />
                    <span>LOYAL · UHI10 Hookathon · Sustainable Liquidity track</span>
                </div>
                <div className="flex gap-5 text-[12px] text-[var(--muted)]">
                    <a
                        href={`${EXPLORER}/address/${LOYALTY_HOOK}#code`}
                        target="_blank"
                        rel="noreferrer"
                        className="pressable transition-colors hover:text-[var(--ink)]"
                    >
                        Contract
                    </a>
                    <a href={REPO} target="_blank" rel="noreferrer" className="pressable transition-colors hover:text-[var(--ink)]">
                        Source
                    </a>
                    <a
                        href={`${REPO}/blob/main/SPEC.md`}
                        target="_blank"
                        rel="noreferrer"
                        className="pressable transition-colors hover:text-[var(--ink)]"
                    >
                        Spec
                    </a>
                </div>
            </div>
        </footer>
    );
}
