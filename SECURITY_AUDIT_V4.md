# BluSky Sui — Move v4 Security Audit Report

**Date:** December 20, 2026  
**Scope:**
- **Delta-Neutral Vault (`blusky_dn_vault`):** `move_dn/sources/dn_core.move`, `move_dn/sources/dn_cetus.move` (plus parity review for `move_dn/sources/dn_turbos.move`)
- **CLMM-Only Vault (`blusky_vault`):** `move/sources/vault.move`, `src/ptb/cetusRebalanceBuilder.mjs`
- **Model:** Sui object-centric security model (owned, shared, immutable objects, hot-potato receipts, and PTB composability)

---

## Summary of Findings & Remediation Status

| ID | Severity | Module / Function | Audit Area | Status |
| :--- | :--- | :--- | :--- | :--- |
| **F-01** | **CRITICAL** | `vault.move` — `start_rebalance`, `finish_rebalance`, `finish_cetus_rebalance`, `finish_turbos_rebalance` | 7-Step PTB Rebalance | **Fixed & Verified** (`start_cetus_rebalance` + `finish_cetus_rebalance_checked` + `set_rebalance_value_guard`) |
| **F-02** | **HIGH** | `dn_cetus.move` & `dn_turbos.move` — `emergency_deleverage`, `swap_quote_for_base_bounded` | NAVI Hedge Leg | **Fixed & Verified** (spot-oracle guard + oracle `sqrt_price_limit` + `assert_emergency_completion`) |
| **F-03** | **HIGH** | `dn_cetus.move` & `dn_turbos.move` — `rehedge_delta`, `rebalance_range`, `swap_exact_base_to_quote`; `dn_core.move` | Rebalance & NAVI Hedge | **Fixed & Verified** (oracle `sqrt_price_limit` + 60s on-chain `assert_and_touch_operator_cooldown`) |
| **F-04** | **HIGH** | `dn_cetus.move` & `dn_turbos.move` — `withdraw_usdc`, `withdraw_in_kind`, `emergency_deleverage`; `dn_core.move` | NAVI Hedge & Pause-Bypass Redemption | **Fixed & Verified** (`withdraw_in_kind` + `compute_nav_snapshot_saturating` + ceil debt unnorm) |
| **F-05** | **MEDIUM** | `vault.move` — `compound_fee_balances`, `harvest_and_compound`, `harvest_rebalance_fees`, `compound_*_fees`; `dn_core.move` | `harvest_and_compound()` | **Fixed & Verified** (single-use `RebalanceFeesHarvestedKey` + strict-custody block + floor rounding + dust guard) |
| **F-06** | **MEDIUM** | `dn_cetus.move` — `deposit_usdc` | Share Accounting & Deposit Path | **Fixed & Verified** (10 micro-USDC lower-boundary cushion) |
| **F-07** | **LOW** | `dn_core.move` — `split_share`; `dn_cetus.move` & `dn_turbos.move` — `claim_navi_reward_to_treasury`, `rebalance_range` | Object & Ordering Hygiene | **Fixed & Verified** (`share.shares > amount` + treasury claim helper + borrow-before-withdraw order) |

**Verification:** `sui move test --path move_dn` (**51/51 passed**, 0 warnings) · `sui move test --path move` (**57/57 passed**, 0 warnings) — **108/108 Move tests passing**.

---

## Detailed Findings

### F-01 — `[CRITICAL]` `OperatorCap` Can Drain ~100% of `blusky_vault` Funds During 7-Step Atomic PTB Rebalance

- **Location:** `move/sources/vault.move:904-1037` (`start_rebalance`, `finish_rebalance`, `finish_cetus_rebalance`, `finish_turbos_rebalance`), `src/ptb/cetusRebalanceBuilder.mjs:465-580`
- **Root Cause:** `start_rebalance` transfers by-value custody of the shared vault's `CetusPosition` NFT and all idle `Coin<CoinA>` / `Coin<CoinB>` out of the vault in exchange for a hot-potato `RebalanceReceipt<CoinA, CoinB>` that stores **only `vault_id: ID`** — with zero snapshot of pre-rebalance liquidity, asset balances, or pool price. In `finish_cetus_rebalance`:
  - `min_new_liquidity` is caller-supplied (can be `1`),
  - `return_a` and `return_b` can be zero coins, and
  - when `strict_rebalance_custody == false` (the default on `create_vault`), `finish_rebalance` accepts `option::none()` plus 1 micro-unit of `return_a`.
  - Off-chain swap slippage bounds and Cetus reward recipients are supplied entirely by the PTB builder, with no on-chain post-condition check.
- **Attack Sequence (Single Atomic PTB by Compromised `OperatorCap`):**
  1. Call `vault::start_rebalance` to extract `CetusPosition` and all vault `Coin<CoinA>` / `Coin<CoinB>` with `RebalanceReceipt`.
  2. Call `cetus_pool::remove_liquidity` for 100% of liquidity, `collect_fee`, `collect_reward`, and `close_position`.
  3. Open a dust `CetusPosition` on the pinned pool with `liquidity == 1`.
  4. Call `vault::finish_cetus_rebalance(..., new_pos, coin::zero(), coin::zero(), lower, upper, /*min_new_liquidity=*/1, ts)`.
  5. Transfer the remaining ~99.9999% of withdrawn principal, fees, and rewards to an attacker address in the same PTB.
- **Remediation:** Store pre-rebalance value snapshot (via dynamic field on `vault.id` for Sui upgrade compatibility with `RebalanceReceipt`), enforce `post_value >= pre_value * (10000 - max_rebalance_loss_bps) / 10000` in typed completion entrypoints (`finish_cetus_rebalance_checked` / upgraded `start_cetus_rebalance`), and default `strict_rebalance_custody = true` on new vaults.

---

### F-02 — `[HIGH]` `dn_cetus::emergency_deleverage` Lacks Spot-vs-Oracle Check + Hardcodes `MIN_SQRT_PRICE_X64` (Permissionless Flash-Loan Sandwich, Up to 3% NAV × N)

- **Location:** `move_dn/sources/dn_cetus.move:1360-1536` (`emergency_deleverage`), `move_dn/sources/dn_cetus.move:1808-1844` (`swap_quote_for_base_bounded`)
- **Root Cause:** Unlike every other swap-bearing entrypoint in `dn_cetus.move`, `emergency_deleverage` never calls `dn_core::assert_spot_oracle_within_bounds`, passes hardcoded `MIN_SQRT_PRICE_X64` into `cetus_pool::flash_swap`, is permissionless (and active even when paused), accepts caller-chosen `deleverage_bps` (`2500..=10000`), allows up to `MAX_EMERGENCY_NAV_DROP_BPS = 300` (3.0% total NAV drop) per call, and has no cooldown or completion check.
- **Attack Sequence (Single Atomic PTB Whenever `HF < 1.25`):**
  1. Attacker flash-borrows USDC and swaps on the Cetus pool to push spot SUI price +5–10% above NAVI's Pyth oracle.
  2. Attacker calls `dn_cetus::emergency_deleverage(..., deleverage_bps = 2500)`. `swap_quote_for_base_bounded` swaps vault USDC for SUI at the manipulated pool price with no `sqrt_price_limit`, losing up to 2.99% of total vault NAV to the pool while still passing `assert_emergency_result`.
  3. Attacker swaps SUI back on Cetus, capturing the arbitrage profit and repaying the flash loan.
  4. If `hf_after` remains `< 1.25`, the attacker repeats steps 1–3 inside the same PTB (`~3% × N` extraction).
- **Remediation:**
  1. Add `dn_core::assert_spot_oracle_within_bounds` at the top of `emergency_deleverage` (with a bounded emergency tolerance `max(max_oracle_spot_diff_bps, 250)`).
  2. Pass an oracle-anchored `sqrt_price_limit` into `swap_quote_for_base_bounded` instead of `MIN_SQRT_PRICE_X64`.
  3. Require `deleverage_bps == MAX_DELEVERAGE_BPS || hf_after >= emergency_hf_threshold_ray` to prevent repeated 25% partial-slice extraction in a single PTB.

---

### F-03 — `[HIGH]` Unbounded Internal `flash_swap` Price Limits (`MIN/MAX_SQRT_PRICE_X64`) + Zero Cooldown on `rehedge_delta` / `rebalance_range`

- **Location:** `move_dn/sources/dn_cetus.move:889-950` (`rehedge_delta`), `1132-1140` (`rebalance_range`), `1778-1800` (`swap_exact_base_to_quote`), `move_dn/sources/dn_core.move:864-875` (`assert_operator_nav_preserved`)
- **Root Cause:** Every internal Cetus `flash_swap` passes `MIN_SQRT_PRICE_X64` or `MAX_SQRT_PRICE_X64`. Because `assert_spot_oracle_within_bounds` permits up to `150 bps` (1.50%) divergence from NAVI's oracle and a rebalance/rehedge swap typically moves only ~15–30% of total NAV:
  1. A public MEV sandwich can displace the Cetus pool by up to `1.49%` right before a keeper transaction, extracting `~0.22%–0.45%` of total vault NAV while passing `assert_operator_nav_preserved` (`<= 50 bps`).
  2. With no on-chain timestamp cooldown on `rehedge_delta` / `rebalance_range`, a compromised `DnOperatorCap` can chain `(push pool 1.49% -> call rebalance_range/rehedge_delta -> back-run)` $N$ times inside one single PTB, compounding the `0.5%` allowed drop into $1 - 0.995^N$ (~39% NAV drain in 100 calls).
- **Remediation:**
  1. Compute an oracle-anchored `sqrt_price_limit` (oracle price ± bounded slippage bps) for every internal `flash_swap` in `dn_cetus.move` (and `dn_turbos.move`).
  2. Track `last_operator_action_ms` and configurable `min_operator_cooldown_ms` (default 60s) via upgrade-safe dynamic fields on `DnCoreState` and enforce it on `rehedge_delta` and `rebalance_range`.

---

### F-04 — `[HIGH]` Pause-Bypass Redemption Lockout & SUI-Spike Insolvency Deadlock

- **Location:** `move_dn/sources/dn_cetus.move:649-775` (`withdraw_usdc`), `1390-1415` (`emergency_deleverage`), `move_dn/sources/dn_core.move:620-637` (`compute_nav_snapshot`)
- **Root Cause (3 Coupled Failure Modes):**
  1. `withdraw_usdc` skips `assert_not_paused`, **but** unconditionally enforces `assert_spot_oracle_within_bounds(..., 150 bps)` and forces a 100% auto-swapped USDC exit via Cetus `flash_swap`. If the admin pauses the vault due to Cetus illiquidity, pause, or >1.5% spot-oracle divergence, all pause-bypass withdrawals abort.
  2. On a severe SUI rally where LP SUI drops toward `0` and the user's pro-rata USDC slice (`rem_q + coll_to_withdraw`) cannot cover `pay_q`, `withdraw_usdc` aborts with `EInsufficientQuoteForSwap`.
  3. If a rapid SUI spike causes `gross_assets_usd9 < navi_debt_usd9`, `compute_nav_snapshot` aborts with `EVaultInsolvent` **even inside `emergency_deleverage`**, disabling the emergency unwind backstop. Additionally, `navi_pool::unnormal_amount` rounds down, which can under-estimate raw debt by 1 unit for `<9`-decimal base assets.
- **Remediation:**
  1. Add a pause-safe `withdraw_in_kind` entrypoint that requires zero Cetus `flash_swap` and skips `assert_spot_oracle_within_bounds` while paused: the user supplies `repay_base: Coin<BaseCoin>`, repays exact pro-rata NAVI debt (rounded up), withdraws pro-rata NAVI collateral + LP `(QuoteCoin, BaseCoin)`, and receives any unused `repay_base` back.
  2. Add `compute_nav_snapshot_saturating` (clamping `nav_usd9 = 0` if `gross < debt`) for `emergency_deleverage`, and round `navi_debt_base_raw` up when unnormalizing from NAVI's 9-decimal ray/normalized units.

---

### F-05 — `[MEDIUM]` Unverified Arbitrary Coins in `harvest_and_compound` / `harvest_rebalance_fees` + Permissionless Fee-Rounding Griefing

- **Location:** `move/sources/vault.move:292-335` (`compound_fee_balances`), `722-845` (`harvest_and_compound`, `harvest_rebalance_fees`, `compound_cetus_fees`, `compound_turbos_fees`); `move_dn/sources/dn_core.move:755-775` (`absorb_harvested_fees`)
- **Root Cause:**
  1. `harvest_rebalance_fees` accepts arbitrary `Coin<CoinA>` / `Coin<CoinB>` using only `&RebalanceReceipt` without verifying fee origin or preventing repeated calls per receipt — allowing principal to be passed through and re-taxed 10% per call (`harvest_and_compound` shares the same unverified-coin pattern).
  2. `vault::compound_fee_balances` uses `mul_div_ceil_u256` on permissionless `compound_cetus_fees` / `compound_turbos_fees`, enabling 100% fee-skimming griefing on `1..9` raw units. Conversely, `dn_core::absorb_harvested_fees` uses floor division on permissionless `harvest_and_supply_fees`, enabling 0% treasury fee dodging on `1..9` raw units.
- **Remediation:**
  1. Track a single-use `RebalanceFeesHarvestedKey` dynamic field on `vault.id` cleared in `finish_*_rebalance` so `harvest_rebalance_fees` can run at most once per rebalance (and deprecate arbitrary-coin `harvest_and_compound` when `strict_rebalance_custody` is enabled).
  2. Switch `vault::compound_fee_balances` to floor division and enforce a minimum gross harvest threshold (`>= 100` raw units) on permissionless harvest entrypoints in both `vault.move` and `dn_cetus.move` / `dn_turbos.move`.

---

### F-06 — `[MEDIUM]` `dn_cetus::deposit_usdc` Out-of-Range Lower-Boundary DoS (`balance::split` on Emptied `dep_bal`)

- **Location:** `move_dn/sources/dn_cetus.move:438-525` (`deposit_usdc`)
- **Root Cause:** When the active position is right at the lower tick boundary (`lp_q_usd9 == 0 && lp_b_usd9 > 0`), `compute_deposit_split` returns `(coll_quote = deposit_raw, lp_quote = 0)`, moving 100% of `dep_bal` into NAVI. If `add_liquidity_fix_coin(..., borrow_b_raw, false, clock)` rounds `pay_q` up to `>= 1` micro-USDC, `balance::split(&mut dep_bal, pay_q)` aborts with `ENotEnough`.
- **Remediation:** Reserve a small quote cushion (e.g., `10` micro-USDC) in `dep_bal` before `navi_deposit_quote` whenever `lp_q_usd9 == 0 && lp_b_usd9 > 0`; any unused cushion is already deposited into NAVI at line 529.

---

### F-07 — `[LOW]` Secondary Object & Ordering Hygiene

1. **`dn_core::split_share` (`dn_core.move:245`):** Checks `share.shares >= amount` instead of `>`, allowing creation of unburnable 0-share zombie `DnVaultShare` objects. Fix: change `>=` to `>`.
2. **`dn_cetus::claim_navi_reward` (`dn_cetus.move:1645-1664`):** Returns `Coin<RewardCoin>` to the `DnAdminCap` caller instead of routing directly to `core.fee_treasury` (unlike `collect_cetus_reward`). Add `claim_navi_reward_to_treasury` (keeping existing signature upgrade-compatible) or verify recipient consistency.
3. **`dn_cetus::rebalance_range` (`dn_cetus.move:1221-1251`):** Withdraws `need_q` from NAVI before borrowing `need_b`, transiently reducing HF before LP deployment. Reorder so `navi_borrow_base` / LP deployment happens before withdrawing collateral when headroom is tight.

---

## Verified-Safe Invariants

| Audit Area | Invariant Verified | Source Reference |
| :--- | :--- | :--- |
| **First-depositor inflation** | `open_initial_position` is operator-only, burns `MINIMUM_LIQUIDITY = 1_000` dead shares, enforces `>= 1.00 USDC` min deposit; `donate_yield_quote` cannot steal from depositors. | `dn_core.move:704-712`, `vault.move:488-493` |
| **Mint vs. burn rounding** | `mint_shares_from_nav_delta` rounds **down** (`mul_div_down`) on exact `nav_after - nav_before`; `withdraw_usdc` rounds removed LP/coll/idle **down** and `debt_to_repay` **up** (`mul_div_up`). | `dn_core.move:712-725`, `dn_cetus.move:700-706` |
| **Fee-sniping & NAV isolation** | `deposit_usdc` and `withdraw_usdc` harvest LP fees before snapshotting NAV; `accrued_fee_*` is excluded from `compute_nav_snapshot`. | `dn_cetus.move:425`, `dn_core.move:600-635` |
| **Object & capability pinning** | All 4 NAVI shared objects + Cetus `GlobalConfig` & `Pool` IDs are pinned on-chain; `DnOperatorCap` / `OperatorCap` are epoch-revocable; legacy `vault::borrow_position` & `start/finish_deposit/withdraw_liquidity` hard-abort `EDeprecatedFunction`. | `dn_core.move:305-324`, `vault.move:1101-1144` |
| **Oracle freshness & overflow** | `read_verified_prices` enforces `valid && price > 0`; `assert_spot_oracle_within_bounds` uses overflow-safe `u256` math. | `dn_core.move:403-455` |
