# BluSky-Sui: Automated Dual-DEX CLMM & On-Chain Delta-Neutral Vaults on Sui

**Live Mainnet App:** [https://app.bluskysui.xyz](https://app.bluskysui.xyz) · **Security & Audits:** [https://app.bluskysui.xyz/#security](https://app.bluskysui.xyz/#security)

BluSky-Sui is a non-custodial concentrated liquidity and **100% on-chain delta-neutral yield protocol** built natively for the **Sui Network**. Using **Programmable Transaction Blocks (PTBs)**, **Mysticeti sub-second finality**, and the **Move 2024 object model**, BluSky-Sui manages active `0.05%` SUI/USDC positions across **Cetus Protocol** and **Turbos Finance**, offering both **CLMM-Only Vaults** and **Self-Funded NAVI Protocol Borrow-Hedged Delta-Neutral Vaults** with zero off-chain perp counterparty risk.

> **Security Status:** **`blusky_dn_vault` v6** (`0x63585b...dcd4`, `CURRENT_VERSION = 6` — all v1–v5 bytecode permanently locked out on-chain, plus on-chain multi-address allowlist / Private Vault Mode) is live on Sui Mainnet with **111/111** passing Move unit & adversarial tests (**54/54** in `move_dn`, **57/57** in `move`, 0 warnings). Two internal pre-audit security reviews have been completed and fully remediated: [SECURITY_AUDIT_V4.md](SECURITY_AUDIT_V4.md) (Dec 2026 — 7/7 fixed) and [SECURITY_AUDIT_INDEPENDENT.md](SECURITY_AUDIT_INDEPENDENT.md) (Nov 2026 Pre-Audit Adversarial Review — 15/15 fixed). An **independent third-party security audit** is scheduled prior to opening public access and lifting TVL caps.

---

## 🎯 Core Architecture

### 1. 100% On-Chain NAVI Protocol Delta-Neutral Vaults (`dn_cetus005` + `dn_turbos005`)
- **Self-Funded Borrow Hedge (Zero Swap on Deposit):** Users deposit pure Native Circle USDC (`deposit_usdc`). Each shared vault owns an internal **NAVI Protocol `AccountCap`**, atomically supplying ~67% of the deposit as USDC collateral on NAVI (earning supply APY), borrowing the exact matching SUI spot delta (~33% notional), and pairing it with the remaining ~33% USDC directly into a Cetus `0.05%` or Turbos `0.05%` CLMM position — requiring **zero external operator margin** and scaling natively with TVL.
- **Pure USDC & Pause-Safe Exits:** Users hold transferable `DnVaultShare<QuoteCoin, BaseCoin>` objects and can redeem anytime via:
  - `withdraw_usdc`: Atomically removes pro-rata CLMM liquidity, settles NAVI SUI debt via flash-swap if needed, withdraws pro-rata NAVI USDC collateral, and returns **100% Native USDC** in a single PTB.
  - `withdraw_in_kind`: Pause-safe, zero-swap pro-rata exit that works even if the vault is paused, spot-depegged, or during sharp SUI spikes.
- **On-Chain Risk & MEV Guards (`dn_core` + `dn_cetus` + `dn_turbos`):**
  - **Oracle-Verified 4-Leg NAV:** Prices NAVI collateral, NAVI SUI debt, CLMM LP inventory, and idle balances against fresh NAVI/Pyth oracle feeds, with spot-vs-oracle divergence guards and oracle-anchored `sqrt_price_limit` caps on every internal `flash_swap`.
  - **Health Factor & Liquidation Backstop:** Enforces `HF >= 1.50x` on deposits/rebalances, bounds operator NAV impact to `<= 0.50%` with a 60s on-chain operator cooldown, and exposes permissionless `emergency_deleverage` whenever `HF < 1.25x`.
  - **Anti-Whipsaw Keeper:** Manages wide `±22%` bands with `10%` edge triggers + 30-minute confirmation waits, HF-aware routing, and anti-whipsaw rehedging (`>= 22%` LP drift, `>= 6%` Vault NAV delta, `>= 2.0 SUI`, 60m cooldown).

### 2. Automated Dual-DEX CLMM-Only Vaults (`cetus005` + `turbos005`)
- **Single-Signer Permissionless Zap-In & Exit:** Any wallet can deposit single-sided USDC (`deposit_cetus_active` / `deposit_turbos_active`) to mint transferable `VaultShare<CoinA, CoinB>` objects priced directly from on-chain CLMM liquidity deltas, and redeem via **Pro-Rata (`USDC + SUI`)** or **1-Click `100% USDC (Auto-Swap)`** Zap-Out.
- **Value-Guarded Atomic PTB Rebalancing:** Auto-compounds trading fees (**90%** to LP NAV, **10%** performance fee to treasury), exits out-of-range liquidity, executes slippage-bounded ratio swaps, and opens + locks a new centered `±18%` CLMM position inside one atomic PTB. `cetus005` enforces on-chain `set_rebalance_value_guard` (`start_cetus_rebalance` + `finish_cetus_rebalance_checked`, requiring `>= 98%` pre/post value preservation).

---

## 🌐 Live Sui Mainnet Deployment

| Component | Package / Object ID |
| :--- | :--- |
| **`blusky_dn_vault` Original Type Pkg (`DN_VAULT_PACKAGE_ID`)** | `0xa7c9f7f6dc248fabaf34b592c438c7573ca98775a2b5f3441b81d3322d26abe7` |
| **`blusky_dn_vault` v6 Call Pkg (`DN_VAULT_CALL_PACKAGE_ID`)** | `0x63585b58b771bfce2cd2177834798695a9ee3a780c3fa334dbf3068fb171dcd4` |
| **DN Cetus `0.05%` Vault (`dn_cetus005`)** | `0x81034d8241192e0e9747ad4dfa660560b2536877502c16df183c42679b9baf51` |
| **DN Turbos `0.05%` Vault (`dn_turbos005`, Retired & Paused)** | `0x9ecc1b37900f8abba193ed84ddcfc627a942eef0a28a50a4a884c94e63e35bcf` |
| **`blusky_vault` Original Type Pkg (`VAULT_PACKAGE_ID`, Legacy)** | `0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a` |
| **`blusky_vault` v8 Call Pkg (`VAULT_CALL_PACKAGE_ID`, Legacy)** | `0x7fa707f85da96d39f6cb06cacd176b75093e484db8e8bf9317e09e5a1648bd5f` |
| **CLMM Cetus `0.05%` Vault (`cetus005`)** | `0xa6ef82cd00e4cbea40bcdbbe2d557590d73dc0c332478ac43ba6e13ea80441ae` |
| **CLMM Turbos `0.05%` Vault (`turbos005`)** | `0x08c282087feee1850d6b66c0ceb2e6ad0885a58413d1bd561df19fd851aaac27` |
| **Protocol Fee Treasury (`@bluskysui` / `bluskysui.sui`)** | `0xa81ad397c3aadae2ddcfde5cef96aa21d4f445c918f8d819c5ea757aafa8f6db` |

---

## 📁 Repository Structure

- [SECURITY_AUDIT_V4.md](SECURITY_AUDIT_V4.md): Pass 2 internal Move v4/v7 security review (Dec 20, 2026 — 7/7 fixed & verified).
- [SECURITY_AUDIT_INDEPENDENT.md](SECURITY_AUDIT_INDEPENDENT.md): Pass 1 pre-audit adversarial review of CLMM vault & PTB builders (Nov 30, 2026 — 15/15 fixed in v5–v7).
- [CLMM_AUTOMATION_PLAN.md](CLMM_AUTOMATION_PLAN.md): Architectural specification, math, and execution roadmap.
- `move_dn/`:
  - `move_dn/Move.toml` & `move_dn/Published.toml`: `blusky_dn_vault` Move 2024 package config and Mainnet (`version = 4`) manifest.
  - `move_dn/sources/dn_core.move`: DEX-agnostic NAVI Protocol engine, Pyth/NAVI oracle NAV accounting, oracle-anchored `sqrt_price_limit` math, share mint/burn, operator cooldown, and HF/TVL invariants.
  - `move_dn/sources/dn_cetus.move` & `move_dn/sources/dn_turbos.move`: Cetus & Turbos CLMM + NAVI Delta-Neutral shared vault modules (`deposit_usdc`, `withdraw_usdc`, `withdraw_in_kind`, `rehedge_delta`, `rebalance_range`, `emergency_deleverage`, `harvest_and_supply_fees`).
  - `move_dn/tests/`: 51 unit & adversarial security tests (`dn_vault_tests.move`, `dn_turbos_tests.move`).
- `move/`:
  - `move/Move.toml` & `move/Published.toml`: `blusky_vault` Move 2024 package config and Mainnet (`version = 7`) / Testnet manifests.
  - `move/sources/vault.move`: Shared CLMM `Vault`, `VaultShare`, value-guarded Cetus rebalance (`start_cetus_rebalance` / `finish_cetus_rebalance_checked`), strict custody, and permissionless Cetus/Turbos active LP functions.
  - `move/tests/vault_tests.move`: 57 unit & adversarial security tests.
- `public/index.html`: Live web dApp UI (Wallet Standard + Slush multi-account picker, 4-vault selector, NAVI Health Factor & delta-neutral telemetry, Zap-In/Zap-Out controls, and Security & Audits modal).
- `src/`:
  - `src/start_production.mjs`: Production supervisor running the web server + autonomous keeper together.
  - `src/server.mjs`: Dashboard REST API (`/api/status`, `/api/vault/deposit/*`, `/api/vault/withdraw/*`, `/api/dn-vault/*`) and PTB preparation.
  - `src/services/monitor.mjs`: Autonomous CLMM + NAVI Delta-Neutral monitoring, re-hedging, and atomic rebalance keeper.
  - `src/ptb/dnVaultBuilder.mjs` & `src/ptb/dnTurbosVaultBuilder.mjs`: Atomic NAVI + Cetus / Turbos Delta-Neutral deposit, withdraw, re-hedge, rebalance, and emergency deleverage PTB builders.
  - `src/ptb/cetusRebalanceBuilder.mjs` & `src/ptb/rebalanceBuilder.mjs`: Atomic Cetus & Turbos CLMM rebalance, Zap-In, and 100% USDC Zap-Out PTB builders.
  - `src/services/navi.mjs`, `src/services/cetus.mjs`, `src/services/turbos.mjs`: On-chain NAVI Protocol, Cetus, and Turbos live state adapters.
  - `src/strategy/rebalanceMath.mjs`: CLMM tick math, dynamic APR estimation, and Q64.64 `sqrtPriceLimit` slippage bounds.
  - `src/compat/suiClientHook.mjs`: Node 24 ESM compatibility hook bridging legacy `@mysten/sui` v1 exports for Cetus SDK.

---

## 🛠️ Quickstart

### 1. Install dependencies & configure `.env`
```bash
npm install
cp .env.example .env
```

### 2. Run Commands
```bash
# Launch production supervisor (web dashboard + autonomous keeper)
npm run start:prod

# Launch only the web dashboard locally (http://localhost:3000)
npm run web

# Run continuous monitor daemon (or single cycle)
npm run monitor
npm run monitor:once

# Run Move 2024 unit & adversarial test suites (108/108 tests)
sui move test --path move_dn
sui move test --path move

# Simulate CLMM rebalance drift
npm run simulate:drift
```
