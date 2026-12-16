# BluSky-Sui — Public Move Security Audit Proposal (Capped Revenue-Share)

**Protocol:** BluSky-Sui ([app.bluskysui.xyz](https://app.bluskysui.xyz)) — 100% On-Chain Delta-Neutral CLMM Vaults on Sui  
**Stack:** Move 2024 · NAVI Protocol + Cetus CLMM (0.05%) + Turbos CLMM (0.05%)  
**Status:** Live Sui Mainnet Pilot (Move v3, `$2,500` safety caps, `90/90` unit tests passing)  
**Goal:** Engage a respected independent Sui Move security researcher or boutique audit firm for a **public, signed security audit report** (commit-pinned + fix review) compensated via a **verifiable on-chain capped share of protocol fee revenue**.

---

## 1. Audit Scope & Codebase Size

The codebase is intentionally compact, modular, and cleanly separated between a single DEX-agnostic core (`dn_core.move`) and two structurally symmetric DEX adapters (`dn_cetus.move`, `dn_turbos.move`).

| Priority | File | nSLOC | Total Lines | Description |
| :--- | :--- | ---: | ---: | :--- |
| **Primary (Required)** | `move_dn/sources/dn_core.move` | **943** | 1,136 | NAVI `AccountCap` wrapper, Pyth oracle freshness & spot-vs-oracle guard, 4-leg NAV math, ERC-4626-style share mint/burn, safety invariants, admin/operator caps |
| **Primary (Required)** | `move_dn/sources/dn_cetus.move` | **1,644** | 1,910 | Cetus `Pool<USDC, SUI>` zero-swap deposit, flash-swap unwind withdraw, collateral-first re-hedge, atomic rewarder-clean rebalance, permissionless `emergency_deleverage` |
| **Primary (Required)** | `move_dn/sources/dn_turbos.move` | **1,916** | 2,194 | Turbos `Pool<SUI, USDC, FEE500BPS>` adapter (symmetric to `dn_cetus`, reversed coin order + `math_tick`/`math_liquidity` sizing + `collect_turbos_reward` pre-burn) |
| **Primary Subtotal (Full)** | **`blusky_dn_vault` (3 modules)** | **4,503** | **5,240** | *~3,200 unique logical nSLOC due to direct symmetry between `dn_cetus` & `dn_turbos`* |
| *Phased Option (Phase 1)* | *`dn_core.move` + `dn_cetus.move`* | *2,587* | *3,046* | *Compact initial scope (~45% smaller) to unlock `dn_cetus005` caps first; `dn_turbos` follows in Phase 2* |
| *Optional Add-On* | `move/sources/vault.move` | *1,430* | *1,756* | Automated CLMM-only dual-DEX vaults (`cetus005` + `turbos005`, `51/51` tests) |

**Live Mainnet Proofs (already deployed & tested end-to-end):**
- Package v3 (`callPackageId`): `0x1a600f15d49d737997c5150726585a77a7df840ef5fcebefe1a7edab1fb1cdf1` (Anchor: `0xa7c9f7f6...26abe7`)
- Live `DnCetusVault`: `0x81034d8241192e0e9747ad4dfa660560b2536877502c16df183c42679b9baf51`
- Live `DnTurbosVault`: `0x9ecc1b37900f8abba193ed84ddcfc627a942eef0a28a50a4a884c94e63e35bcf`
- Automated Move test suites: **39/39 passing** (`move_dn`) + **51/51 passing** (`move`), zero compiler warnings.

---

## 2. Proposed Capped Revenue-Share Terms

BluSky-Sui charges a **10.0% performance fee** strictly on harvested CLMM trading yield (`0%` deposit/exit/management fees), claimed on-chain to our public Sui treasury `@bluskysui` (`0xa81ad397...a8f6db`). We propose **1.3x–1.5x risk-adjusted upside** over a standard cash audit fee to make the revenue share genuinely attractive:

| Term | Option A: Pure Capped Rev-Share | Option B: Hybrid (Low Retainer + Capped Rev-Share) |
| :--- | :--- | :--- |
| **Upfront Cash** | **$0** | **$1,500 – $3,000 USDC** *(at kickoff)* |
| **Protocol Revenue Share** | **40% – 50%** of all claimed protocol performance fees | **30%** of all claimed protocol performance fees |
| **Total Payout Cap** | **1.5x agreed base valuation** *(e.g., $15,000 – $22,500 USDC max)* | **1.25x remaining balance** *(e.g., $12,000 – $18,000 USDC total max)* |
| **Settlement & Verification** | Bi-weekly/monthly USDC payouts verifiable on-chain from `@bluskysui` — or **enforced trustlessly via a lightweight Sui Move fee-splitter** | Same on-chain transparent tracking / optional Move fee-splitter |
| **Early Cash Buyout Clause** | If BluSky-Sui closes ecosystem partner co-funding, accelerator/seed capital, or elects early buyout before hitting the cap, the remaining unpaid **base** balance is paid immediately in full USDC | Same early buyout clause |
| **Deliverables** | Public commit-pinned PDF/Markdown audit report + 1 post-fix mitigation review pass + public attribution on `app.bluskysui.xyz` | Same deliverables |

*Illustrative payback velocity:* At `$1M` combined DN TVL earning `~70%` gross LP APR, protocol fees (`10%`) generate `~$70,000/yr` (`~$5,833/mo`). At a 40% rev-share, a `$15,000` cap pays off in **~6.4 months** (or **~3.2 months** at `$2M` TVL), with early lump-sum settlement if partner co-funding or accelerator capital closes sooner.

---

## 3. High-Priority Security Invariants for Review

To maximize auditor efficiency from Day 1, key invariants already enforced in code and covered by unit tests include:
1. **Share Inflation & Rounding:** `MINIMUM_LIQUIDITY` dead shares on initial mint; `mint_shares_from_nav_delta` charges borrow/swap friction to depositor; withdrawals round `debt_to_repay` UP and `coll_to_withdraw` DOWN.
2. **Oracle & Flash-Loan Safety:** Mandatory NAVI Pyth freshness + `assert_spot_oracle_within_bounds` (`<= 1.5%`, tested for both `is_base_coin_a = false` on Cetus and `true` on Turbos).
3. **Solvency & No User Lockout:** `withdraw_usdc` remains active even while `paused == true`; `HF >= 1.50x` on deposits/rebalances; `emergency_deleverage` permissionless when `HF < 1.25x`.
4. **Bounded Operator Risk:** `assert_operator_nav_preserved` (`<= 0.50%` max NAV drop per `rehedge_delta`/`rebalance_range`), epoch-revocable `DnOperatorCap`, and strict object-ID pinning for all NAVI, Cetus, and Turbos shared objects.
5. **DEX Rewarder Cleanliness:** `collect_cetus_reward` and `collect_turbos_reward` route all DEX emissions directly to `fee_treasury` (never to operator) so position close/burn never reverts.

---

## 4. Ready-to-Send Outreach Message (Direct Email / X / Sui Discord)

> **Subject:** Sui Move Audit Inquiry (Capped Rev-Share / Hybrid) — BluSky-Sui Live Mainnet Delta-Neutral Vaults
>
> Hi [Name / Team],
>
> I'm building **BluSky-Sui** (`https://app.bluskysui.xyz`), a 100% on-chain self-funded delta-neutral CLMM vault protocol on Sui Mainnet combining **NAVI Protocol + Cetus 0.05% + Turbos 0.05%** (pure USDC in/out, zero-swap borrow-hedged deposits, flash-swap withdrawals/re-hedging, permissionless emergency deleverage).
>
> Our Move 2024 package (`blusky_dn_vault`) is live on Mainnet under `$2,500` pilot caps with **4,503 nSLOC across 3 modules** (`dn_core`, `dn_cetus`, `dn_turbos` — ~3,200 unique logical nSLOC, or **2,587 nSLOC** for a phased `dn_core + dn_cetus` first pass) and **39/39 passing Move unit tests** (plus 51/51 on our CLMM-only vault).
>
> Before raising TVL caps publicly, we're looking for a credible public Move audit (report + 1 fix review) structured as a **capped on-chain revenue share** — e.g., **40%–50% of protocol performance fees up to a 1.5x cap** (verifiable on-chain from `@bluskysui` or via a Move fee-splitter, with an early cash buyout clause if ecosystem co-funding or accelerator capital closes first). We're also open to a small upfront retainer + capped rev-share hybrid.
>
> Would you be open to taking a quick look at the repo and 1-page scope sheet to see if there's a fit? Happy to share GitHub access and live Mainnet package IDs right away.
>
> Best,  
> [Your Name] · BluSky-Sui (`@bluskysui`)
