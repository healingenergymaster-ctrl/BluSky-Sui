# BluSky-Sui — Public Move Security Audit Proposal (Capped Revenue-Share)

**Protocol:** BluSky-Sui ([app.bluskysui.xyz](https://app.bluskysui.xyz) · [Security & Audits](https://app.bluskysui.xyz/#security)) — 100% On-Chain Delta-Neutral CLMM Vaults on Sui  
**Stack:** Move 2024 · NAVI Protocol + Cetus CLMM (0.05%)  
**Status:** Live Sui Mainnet Pilot (**`blusky_dn_vault` v6**, `CURRENT_VERSION = 6` with v1–v5 permanently locked out on-chain + on-chain multi-address allowlist mode, **54/54** `move_dn` tests passing, 0 warnings)  
**Pre-Audit Prep:** Two internal security reviews completed and 100% remediated ([SECURITY_AUDIT_V4.md](SECURITY_AUDIT_V4.md) — 7/7 fixed; [SECURITY_AUDIT_INDEPENDENT.md](SECURITY_AUDIT_INDEPENDENT.md) — 15/15 fixed)  
**Goal:** Engage a respected independent Sui Move security researcher or boutique audit firm for a **public, signed security audit report** (commit-pinned + fix review) compensated via a **verifiable on-chain capped share of protocol fee revenue**.

---

## 1. Audit Scope & Codebase Size (Cetus-Only · 3,088 nSLOC)

Following Turbos Finance's Dec 28, 2026 wind-down announcement (frontend sunset Feb 26, 2027), BluSky-Sui has drained, hidden, and paused its Turbos vaults on-chain. Our active audit scope is now a compact, focused **2-module Cetus + NAVI Delta-Neutral codebase (~3,088 nSLOC — ~42% smaller than before)**:

| Scope | File | nSLOC | Total Lines | Description |
| :--- | :--- | ---: | ---: | :--- |
| **In Scope (Primary)** | `move_dn/sources/dn_core.move` | **1,169** | 1,412 | NAVI `AccountCap` wrapper, Pyth oracle freshness & spot-vs-oracle guard, oracle-anchored `sqrt_price_limit` math, 4-leg NAV accounting, ERC-4626-style share mint/burn, 60s operator cooldown, safety invariants, admin/operator caps |
| **In Scope (Primary)** | `move_dn/sources/dn_cetus.move` | **1,919** | 2,212 | Cetus `Pool<USDC, SUI>` zero-swap deposit, flash-swap `withdraw_usdc`, pause-safe `withdraw_in_kind`, collateral-first re-hedge, atomic rewarder-clean rebalance, permissionless `emergency_deleverage` |
| **Primary Audit Total** | **`blusky_dn_vault` v4 (Cetus-Only)** | **3,088** | **3,624** | **Focused ~1-week audit scope covering 100% of active Delta-Neutral TVL** |
| *Out of Scope (Retired)* | *`move_dn/sources/dn_turbos.move`* | *2,208* | *2,509* | *Retired — drained to $0 & paused on-chain (`set_paused(true)`) due to Turbos Finance Feb 26, 2027 sunset* |
| *Optional Add-On* | `move/sources/vault.move` (v7) | *1,613* | *1,994* | Automated CLMM-only vault (`cetus005`, value-guarded & strict-custody rebalances, `57/57` tests) |

**Live Mainnet Proofs (already deployed & tested end-to-end):**
- **`blusky_dn_vault` v6 (`callPackageId`):** `0x63585b58b771bfce2cd2177834798695a9ee3a780c3fa334dbf3068fb171dcd4` (Original Type Anchor: `0xa7c9f7f6dc248fabaf34b592c438c7573ca98775a2b5f3441b81d3322d26abe7` — `assert_version` enforced from v1; v1–v5 verified aborted with `EWrongVersion` on Mainnet)
- **Live Active `DnCetusVault` (`dn_cetus005`, `version = 6`, Private Allowlist Mode):** `0x81034d8241192e0e9747ad4dfa660560b2536877502c16df183c42679b9baf51`
- **Retired `DnTurbosVault` (`dn_turbos005`, `version = 6`, paused on-chain):** `0x9ecc1b37900f8abba193ed84ddcfc627a942eef0a28a50a4a884c94e63e35bcf`
- **`blusky_vault` v7 (`callPackageId`):** `0x1b5a912a94e43257b4e31427f5500e2746a900c1903eba2bee849dbd565bc7ad` (Anchor: `0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a`)
- **Security & Audits Page:** `https://app.bluskysui.xyz/#security`
- **Automated Move test suites:** **108/108 passing** (**51/51** in `move_dn` + **57/57** in `move`, zero compiler warnings).

---

## 2. Proposed Capped Revenue-Share Terms

BluSky-Sui charges a **10.0% performance fee** strictly on harvested CLMM trading yield (`0%` deposit/exit/management fees), claimed on-chain to our public Sui treasury `@bluskysui` (`0xa81ad397...a8f6db`). We propose **1.3x–1.5x risk-adjusted upside** over a standard cash audit fee to make the revenue share genuinely attractive:

| Term | Option A: Pure Capped Rev-Share | Option B: Hybrid (Low Retainer + Capped Rev-Share) |
| :--- | :--- | :--- |
| **Upfront Cash** | **$0** | **$1,500 – $3,000 USDC** *(at kickoff)* |
| **Protocol Revenue Share** | **40% – 50%** of all claimed protocol performance fees | **30%** of all claimed protocol performance fees |
| **Total Payout Cap** | **1.5x agreed base valuation** *(e.g., $10,500 USDC max on a $7,000 1-week scope)* | **1.25x remaining balance** *(e.g., $8,750 – $10,500 USDC total max)* |
| **Settlement & Verification** | Bi-weekly/monthly USDC payouts verifiable on-chain from `@bluskysui` — or **enforced trustlessly via a lightweight Sui Move fee-splitter** | Same on-chain transparent tracking / optional Move fee-splitter |
| **Early Cash Buyout Clause** | If BluSky-Sui closes ecosystem partner co-funding, accelerator/seed capital, or elects early buyout before hitting the cap, the remaining unpaid **base** balance is paid immediately in full USDC | Same early buyout clause |
| **Deliverables** | Public commit-pinned PDF/Markdown audit report + 1 post-fix mitigation review pass + public attribution on `app.bluskysui.xyz` | Same deliverables |

*Illustrative payback velocity:* At `$1M` DN TVL earning a conservative `50%–70%` gross yield, protocol fees (`10%`) generate `~$50,000–$70,000/yr` (`~$4,167–$5,833/mo`). At a 40%–50% rev-share, a `$10,500` cap pays off in **~3.6–6.3 months** (or **~2–3 months** at `$2M` TVL), with early lump-sum settlement if partner co-funding or accelerator capital closes sooner.

---

## 3. High-Priority Security Invariants for Review

To maximize auditor efficiency from Day 1, key invariants already enforced in code and covered by unit tests include:
1. **Share Inflation & Rounding:** `MINIMUM_LIQUIDITY` dead shares on initial mint; `mint_shares_from_nav_delta` charges borrow/swap friction to depositor; withdrawals round `debt_to_repay` UP and `coll_to_withdraw` DOWN; zero-mint (`shares == 0`) guard.
2. **Oracle & Flash-Loan Safety:** Mandatory NAVI Pyth freshness + `assert_spot_oracle_within_bounds` (`<= 1.5%`, tested for both `is_base_coin_a = false` on Cetus and `true` on Turbos) + oracle-anchored `sqrt_price_limit` caps on every internal `flash_swap`.
3. **Solvency & No User Lockout:** Both `withdraw_usdc` and zero-swap `withdraw_in_kind` remain active even while `paused == true`; `HF >= 1.50x` on deposits/rebalances; `emergency_deleverage` permissionless when `HF < 1.25x`.
4. **Bounded Operator Risk:** `assert_operator_nav_preserved` (`<= 0.50%` max NAV drop per `rehedge_delta`/`rebalance_range`), mandatory 60-second on-chain operator cooldown, epoch-revocable `DnOperatorCap`, and strict object-ID pinning for all NAVI, Cetus, and Turbos shared objects.
5. **DEX Rewarder Cleanliness:** `collect_cetus_reward` and `collect_turbos_reward` route all DEX emissions directly to `fee_treasury` (never to operator) so position close/burn never reverts.

---

## 4. Ready-to-Send Outreach Message (Direct Email / X / Sui Discord)

> **Subject:** Sui Move Audit Inquiry (Capped Rev-Share / Hybrid) — BluSky-Sui Live Mainnet Delta-Neutral Vaults
>
> Hi [Name / Team],
>
> I'm building **BluSky-Sui** (`https://app.bluskysui.xyz`), a 100% on-chain self-funded delta-neutral CLMM vault protocol on Sui Mainnet combining **NAVI Protocol + Cetus 0.05%** (pure USDC in/out, zero-swap borrow-hedged deposits, flash-swap withdrawals/re-hedging, permissionless emergency deleverage).
>
> Our Move 2024 package (`blusky_dn_vault` v4) is live on Mainnet under `$2,500` pilot caps with a compact **3,088 nSLOC Cetus-only scope** across 2 modules (`dn_core.move` + `dn_cetus.move`; `dn_turbos.move` is retired and paused following Turbos Finance's Feb 2027 sunset) and **51/51 passing Move unit & adversarial tests** (plus 57/57 on our CLMM-only `blusky_vault` v7 — **108/108 total**, 0 warnings). Full scope, live Mainnet package IDs, and our completed internal pre-audit reviews are posted at `https://app.bluskysui.xyz/#security`.
>
> Before raising TVL caps publicly, we're looking for a credible public Move audit (report + 1 fix review) structured as a **capped on-chain revenue share** — e.g., **40%–50% of protocol performance fees up to a 1.5x cap** (verifiable on-chain from `@bluskysui` or via a Move fee-splitter, with an early cash buyout clause if ecosystem co-funding or accelerator capital closes first). We're also open to a small upfront retainer + capped rev-share hybrid.
>
> Would you be open to taking a quick look at the repo and 1-page scope sheet to see if there's a fit? Happy to share GitHub access and live Mainnet package IDs right away.
>
> Best,  
> [Your Name] · BluSky-Sui (`@bluskysui`)
