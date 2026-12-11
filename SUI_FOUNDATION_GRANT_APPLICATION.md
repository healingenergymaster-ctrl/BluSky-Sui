# Sui Foundation Developer Grant & Security Audit Support Application

**Project Name:** BluSky-Sui  
**Live Mainnet dApp:** [https://app.bluskysui.xyz](https://app.bluskysui.xyz)  
**Category:** DeFi Infrastructure / 100% On-Chain Delta-Neutral & Automated CLMM Yield Vaults  
**Requested Support:** $75,000 USD Milestone-Based Grant *(or Sui Foundation Security Audit Subsidy / Co-Funded Tier-1 Move Audit + Mainnet Scaling Support)*  
**Project Status:** Live Sui Mainnet Production Pilot (`blusky_dn_vault` Move v3 + `blusky_vault` Move v4 — 4 Live Vaults across NAVI, Cetus, and Turbos)  
**Primary Ecosystem Partners:** NAVI Protocol, Cetus Protocol, Turbos Finance  

---

## 1. Executive Summary

Concentrated Liquidity Market Makers (CLMMs) on Sui consistently generate some of the highest organic fee yields in DeFi, yet two structural barriers limit broader USDC depositor adoption: **directional SUI price exposure / impermanent loss** and **out-of-range capital dormancy** when tight liquidity bands drift out of bounds.

**BluSky-Sui** solves both problems **100% on-chain on Sui** with zero CEX custody and zero perpetual-exchange sunset risk. Its flagship product — **`blusky_dn_vault` (Move v3)** — is a **self-funded, single-sided Native Circle USDC delta-neutral vault engine** built on a DEX-agnostic core (`dn_core.move`) with live adapters for both **Cetus Protocol (`0.05%`)** (`dn_cetus.move`) and **Turbos Finance (`0.05%`)** (`dn_turbos.move`), hedged natively via **NAVI Protocol**:

- Users deposit **100% Native Circle USDC** and exit in **100% Native Circle USDC** in a single permissionless transaction.
- Each vault owns an isolated **NAVI `AccountCap`** directly inside its shared Move object: on every deposit, it supplies ~67% of USDC as NAVI collateral, borrows the exact matching SUI spot delta at ~50% LTV, and pairs it directly into the active Cetus or Turbos CLMM range with **zero swap slippage on deposit**.
- Alongside the two live Delta-Neutral vaults (`DN Cetus 0.05%` and `DN Turbos 0.05%`), BluSky-Sui also operates two live automated CLMM-only vaults (`Cetus 0.05%` and `Turbos 0.05%`, `blusky_vault` Move v4) with single-tx USDC Zap-In and 1-Click 100% USDC Zap-Out.

The full 4-vault protocol is **live on Sui Mainnet today** at [app.bluskysui.xyz](https://app.bluskysui.xyz) backed by **90/90 passing Move unit tests** (`39` in `blusky_dn_vault` + `51` in `blusky_vault`), active TVL caps (`$2,500` pilot caps per DN vault), and autonomous keepers ahead of an independent Tier-1 Move security audit and uncapped public scaling.

---

## 2. Live Sui Mainnet Deployments & Verifiable On-Chain Proofs

### A. Flagship 100% On-Chain Delta-Neutral Package (`blusky_dn_vault`, Move v3)

| Role | On-Chain Address / ID | Explorer |
| :--- | :--- | :--- |
| **Original Package (`DN_VAULT_PACKAGE_ID`)** | `0xa7c9f7f6dc248fabaf34b592c438c7573ca98775a2b5f3441b81d3322d26abe7` | [SuiVision v1 Anchor ↗](https://suivision.xyz/package/0xa7c9f7f6dc248fabaf34b592c438c7573ca98775a2b5f3441b81d3322d26abe7) |
| **Upgraded Call Package (Move v3: `dn_core` + `dn_cetus` + `dn_turbos`)** | `0x1a600f15d49d737997c5150726585a77a7df840ef5fcebefe1a7edab1fb1cdf1` | [SuiVision v3 Package ↗](https://suivision.xyz/package/0x1a600f15d49d737997c5150726585a77a7df840ef5fcebefe1a7edab1fb1cdf1) |
| **Live NAVI + Cetus 0.05% DN Vault (`dn_cetus005`)** | `0x81034d8241192e0e9747ad4dfa660560b2536877502c16df183c42679b9baf51` | [SuiVision Vault ↗](https://suivision.xyz/object/0x81034d8241192e0e9747ad4dfa660560b2536877502c16df183c42679b9baf51) |
| **Live NAVI + Turbos 0.05% DN Vault (`dn_turbos005`)** | `0x9ecc1b37900f8abba193ed84ddcfc627a942eef0a28a50a4a884c94e63e35bcf` | [SuiVision Vault ↗](https://suivision.xyz/object/0x9ecc1b37900f8abba193ed84ddcfc627a942eef0a28a50a4a884c94e63e35bcf) |
| **Protocol Fee Treasury (`@bluskysui` / `bluskysui.sui`)** | `0xa81ad397c3aadae2ddcfde5cef96aa21d4f445c918f8d819c5ea757aafa8f6db` | [SuiVision Account ↗](https://suivision.xyz/account/0xa81ad397c3aadae2ddcfde5cef96aa21d4f445c918f8d819c5ea757aafa8f6db) |
| **Mainnet `UpgradeCap` (`blusky_dn_vault`)** | `0xb59b6782bc1c6c3074583ad6170e35084b6d0ce8b43fd821124342835939f25d` | [SuiVision Object ↗](https://suivision.xyz/object/0xb59b6782bc1c6c3074583ad6170e35084b6d0ce8b43fd821124342835939f25d) |

### B. Automated CLMM-Only Vault Package (`blusky_vault`, Move v4)

| Role | On-Chain Address / ID | Explorer |
| :--- | :--- | :--- |
| **Original Package (`VAULT_PACKAGE_ID`)** | `0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a` | [SuiVision v1 Anchor ↗](https://suivision.xyz/package/0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a) |
| **Upgraded Call Package (Move v4)** | `0x0e6405f42a9e91d3af5b3f8ddcb6ee66558afaba471233d3e61662fb17c40209` | [SuiVision v4 Package ↗](https://suivision.xyz/package/0x0e6405f42a9e91d3af5b3f8ddcb6ee66558afaba471233d3e61662fb17c40209) |
| **Cetus 0.05% CLMM Vault (`cetus005`)** | `0xa6ef82cd00e4cbea40bcdbbe2d557590d73dc0c332478ac43ba6e13ea80441ae` | [SuiVision Vault ↗](https://suivision.xyz/object/0xa6ef82cd00e4cbea40bcdbbe2d557590d73dc0c332478ac43ba6e13ea80441ae) |
| **Turbos 0.05% CLMM Vault (`turbos005`)** | `0x08c282087feee1850d6b66c0ceb2e6ad0885a58413d1bd561df19fd851aaac27` | [SuiVision Vault ↗](https://suivision.xyz/object/0x08c282087feee1850d6b66c0ceb2e6ad0885a58413d1bd561df19fd851aaac27) |

### C. Verifiable Live Mainnet Transactions

| Action | Digest | Explorer |
| :--- | :--- | :--- |
| **`blusky_dn_vault` v3 Upgrade (Adds `dn_turbos` + Collateral-First Flash-Swap Re-Hedge)** | `4f5AReuWxuDGdiyUa2qfopnPgMUYGM4UZPgMNNqzL8Tq` | [View Tx ↗](https://suivision.xyz/txblock/4f5AReuWxuDGdiyUa2qfopnPgMUYGM4UZPgMNNqzL8Tq) |
| **Create `DnTurbosVault` (NAVI + Turbos 0.05%)** | `FA87AWhusjZmsVRHBv91YdgP1bsWrA3H2fFZz9KGgBwk` | [View Tx ↗](https://suivision.xyz/txblock/FA87AWhusjZmsVRHBv91YdgP1bsWrA3H2fFZz9KGgBwk) |
| **Zero-Swap Seed `DnTurbosVault::open_initial_position` (0.00% swap loss, 1.858x HF)** | `G5jdB3edKsyugELZhdnVwLN28CkmCMRk2FYHkP8foymM` | [View Tx ↗](https://suivision.xyz/txblock/G5jdB3edKsyugELZhdnVwLN28CkmCMRk2FYHkP8foymM) |
| **`blusky_vault` Move v4 Security Hardening Upgrade** | `AfPXqgLXUL7wZm6MWnX23iDk3YhzkMNjvgZjjzd8bLVM` | [View Tx ↗](https://suivision.xyz/txblock/AfPXqgLXUL7wZm6MWnX23iDk3YhzkMNjvgZjjzd8bLVM) |
| **Mainnet `migrate_version` (`cetus005` + `turbos005` -> v4)** | `C4mmjKo3KFzoyc7PbmxVWu73v6hyVPeq9CJLNtYEstCF` | [View Tx ↗](https://suivision.xyz/txblock/C4mmjKo3KFzoyc7PbmxVWu73v6hyVPeq9CJLNtYEstCF) |

---

## 3. Why Sui? Technical Architecture & On-Chain Guarantees

BluSky-Sui exploits three Sui-native primitives that cannot be replicated cleanly on EVM chains:

1. **Zero-Swap Self-Funded Delta-Neutral Deposits (Atomic PTB + Move Hot Potatoes):**
   - On every user deposit (`deposit_usdc`), a single atomic PTB refreshes NAVI's Pyth oracle feeds, verifies pool spot-vs-oracle alignment (`<= 1.5%`, defeating single-block flash-loan manipulation), harvests pending CLMM fees (preventing fee sniping), deposits ~67% USDC as NAVI collateral, borrows the exact matching SUI delta at ~50% LTV, adds liquidity directly into Cetus (via `AddLiquidityReceipt`) or Turbos (via on-chain `math_tick` + `math_liquidity`), verifies post-condition `HF >= 1.50x` and `NAV <= max_tvl_quote`, and mints `DnVaultShare<USDC, SUI>` strictly proportional to `nav_after - nav_before`.
2. **Flash-Swap Unwind & Collateral-First Re-Hedging (Zero Custody Gap):**
   - **Withdrawals (`withdraw_usdc`)** stay permanently open even if deposits are paused (`paused == true`) so users can never be locked out. After SUI rallies (where LP holds fewer SUI than borrowed), the contract executes an atomic Cetus or Turbos **`flash_swap` → repay NAVI SUI debt → withdraw NAVI USDC collateral → `repay_flash_swap`** in one Move call.
   - **Delta Re-Hedging (`rehedge_delta`)** uses collateral-first `flash_swap` ordering (swaps excess SUI → supplies USDC collateral into NAVI **before** borrowing SUI) to prevent transient LTV spikes, and enforces a hard on-chain `<= 0.50%` max operator NAV impact cap so even a compromised operator key cannot bleed user funds.
   - **Atomic Rebalance (`rebalance_range`)** collects active DEX rewarders (`collect_cetus_reward` / `collect_turbos_reward` routed strictly to admin `fee_treasury`), closes/burns the out-of-range position, neutralizes only the net delta drift `|rem_sui - navi_debt|`, and opens the re-centered ±10% band in one transaction.
3. **Permissionless Liquidation Backstop (`emergency_deleverage`):**
   - If extreme volatility ever pushes vault Health Factor below `1.25x`, **anyone** (not just the operator) can call `emergency_deleverage(25%..100%)` to unwind CLMM liquidity, pay down NAVI SUI debt, and boost collateral — with on-chain assertions verifying strict HF improvement and `<= 3.0%` bounded NAV impact.

---

## 4. Security Posture & Pre-Audit Readiness

- **Comprehensive Move Test Coverage:** **90/90 passing Move unit tests** across both packages:
  - `blusky_dn_vault` (**39/39 tests** in [dn_vault_tests.move](file:///c:/Projects/BluSky-Sui/move_dn/tests/dn_vault_tests.move) & [dn_turbos_tests.move](file:///c:/Projects/BluSky-Sui/move_dn/tests/dn_turbos_tests.move)): zero-swap deposit, pro-rata withdrawal under steady/rally/crash regimes, dual-direction re-hedging, unclaimed-rewarder close/burn protection, pause/unpause exit guarantee, permissionless emergency deleverage, flash-loan spot-vs-oracle divergence aborts, stale oracle aborts, TVL caps, revoked operator epochs, and spoofed pool/positions guards.
  - `blusky_vault` (**51/51 tests** in [vault_tests.move](file:///c:/Projects/BluSky-Sui/move/tests/vault_tests.move)): idle-dilution protection, active-position guards, hot-potato rebalance custody locks, and version gating.
- **Compact, Clean Audit Surface:** `blusky_dn_vault` is **4,503 nSLOC** total across 3 Move 2024 modules (`dn_core.move`: 943 nSLOC, `dn_cetus.move`: 1,644 nSLOC, `dn_turbos.move`: 1,916 nSLOC), with high structural symmetry between `dn_cetus` and `dn_turbos`.
- **Transparent Pre-Scaling Commitments:** Internal testing is *not* a substitute for an independent Tier-1 Move security audit. Before lifting pilot TVL caps (`$2,500`) for broad public deposits, BluSky-Sui will complete an external Move audit, move `AdminCap` / `UpgradeCap` to a Sui multisig, and publish a public audit report + bug bounty.

---

## 5. Roadmap & Requested Support

We welcome **either** a milestone-based ecosystem grant (**$75,000 USD**) **or** a **Sui Foundation Security Audit Subsidy / Co-Funded Tier-1 Audit** alongside **NAVI Protocol, Cetus Protocol, and Turbos Finance**:

| Milestone | Status | Scope & Deliverables | Target Allocation |
| :--- | :--- | :--- | :--- |
| **M1: Dual-DEX 100% On-Chain Delta-Neutral Core (`dn_core`, `dn_cetus`, `dn_turbos`) + Live Mainnet Pilot** | **Completed ✅** | Live `blusky_dn_vault` Move v3 (`dn_cetus005` + `dn_turbos005`) + `blusky_vault` Move v4 (`cetus005` + `turbos005`), autonomous dual-vault keepers, Wallet Standard web dApp (`app.bluskysui.xyz`), 90/90 Move unit tests. | **$20,000** *(Retroactive / Pilot Verification)* |
| **M2: Independent Tier-1 Move Security Audit & Multisig Launch** | **Next Priority 🎯** | External audit by **MoveBit / OtterSec / Zellic / Verichains** *(eligible for Sui Foundation audit subsidy)*, optional Certora Sui Prover invariants on `dn_core`, public audit report, multisig `AdminCap`/`UpgradeCap`, and HackenProof bug bounty. | **$30,000** *(4–6 Weeks)* |
| **M3: Open-Source TypeScript SDK & Multi-Pool Expansion** | **Planned** | Published `@blusky-sui/sdk` npm package, automated yield routing across Cetus + Turbos pools, additional volatile/USDC pairs (e.g., DEEP/USDC, WAL/USDC), and real-time keeper telemetry API. | **$15,000** *(4–6 Weeks)* |
| **M4: Public TVL Scaling & Ecosystem Integrations** | **Planned** | Uncapped public launch across NAVI, Cetus, and Turbos, DefiLlama TVL adapter listing, and `DnVaultShare` collateral/composability integrations. | **$10,000** *(4 Weeks)* |

---

## 6. Protocol Economics & Sui Ecosystem Synergy

- **Fee Model:** `0%` deposit, management, or exit fee; **10.0% performance fee** strictly on harvested CLMM trading yield (`90%` auto-compounded directly back into vault NAVI collateral), routed transparently on-chain to `@bluskysui`.
- **NAVI Protocol:** Drives sticky, high-HF (`1.50x–1.85x`) Native Circle USDC supply liquidity and organic SUI borrow utilization with a built-in permissionless `emergency_deleverage` liquidation backstop.
- **Cetus Protocol & Turbos Finance:** Keeps tight `±10%` concentrated liquidity continuously centered around live spot price on flagship `0.05%` SUI/USDC pools, tightening spreads and maximizing fee velocity across both DEXs.
- **Composability:** Standard transferable `DnVaultShare<USDC, SUI>` objects represent pure delta-neutral USDC yield positions ready for downstream DeFi integrations across Sui.
