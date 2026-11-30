# BluSky-Sui Independent Security Audit

**Audit Date:** 2026-11-30  
**Scope (strictly limited to):**
- `move/sources/vault.move`
- `src/ptb/cetusRebalanceBuilder.mjs`
- `src/ptb/rebalanceBuilder.mjs`
- `src/strategy/rebalanceMath.mjs`

**Focus Areas:** Adversarial invariants including share dilution / rounding dust, `absorb_pro_rata_idle` edge cases, hot-potato custody, `migrate_version` / upgrade safety, `u64` / `u128` overflow/underflow, and PTB slippage / flash-swap ordering.

---

## Executive Summary

| ID | Severity | Title | Primary Location(s) |
|---|---|---|---|
| **C-1** | **Critical** | Permissionless fee & reward theft via public `borrow_position` | `move/sources/vault.move:1100-1102`, `src/ptb/cetusRebalanceBuilder.mjs:405-414` |
| **C-2** | **Critical** | Idle `deposit()` ratio-skew theft, `u64` cast overflow DoS, & div-by-zero | `move/sources/vault.move:245-302` |
| **C-3** | **Critical** | Uncollected CLMM fees/rewards omitted from active deposit/withdraw (yield sandwich theft & LP forfeiture) | `move/sources/vault.move:721-1014` |
| **C-4** | **Critical** | Hot-potato custody gaps allow full vault drain via `OperatorCap` (rebalance & legacy active entrypoints) | `move/sources/vault.move:485-714` |
| **H-1** | **High** | Upgrade safety: `assert_version` bypass, `migrate_version` downgrade, ungated admin setters | `move/sources/vault.move:201-205`, `move/sources/vault.move:1018-1048` |
| **H-2** | **High** | Unsigned `u32` tick comparison aborts valid ranges straddling tick `0` | `move/sources/vault.move:448`, `move/sources/vault.move:551` |
| **H-3** | **High** | `u128` multiplication & `u64` narrowing overflows in `absorb_pro_rata_idle` & active share/liquidity math | `move/sources/vault.move:209-239`, `move/sources/vault.move:767-978` |
| **H-4** | **High** | `absorb_pro_rata_idle` out-of-range DoS & broken `minShares` slippage calculation in zap-deposit | `src/strategy/rebalanceMath.mjs:519-541`, `732-764`, `src/ptb/cetusRebalanceBuilder.mjs:731-791`, `src/ptb/rebalanceBuilder.mjs:498-553` |
| **H-5** | **High** | Missing `minOut` on Cetus `flash_swap`, hardcoded repay amount, off-by-one fallback limits, zero rebalance min-outs | `src/ptb/cetusRebalanceBuilder.mjs:60-115`, `964-1002`, `src/ptb/rebalanceBuilder.mjs:70-146` |
| **M-1** | **Medium** | Rebalance/withdraw swap ordering & stale pool-liquidity / concurrent deposit-withdraw race | `src/ptb/cetusRebalanceBuilder.mjs:458-555`, `src/ptb/rebalanceBuilder.mjs:295-412`, `src/strategy/rebalanceMath.mjs:489-585` |
| **M-2** | **Medium** | External pool rewards swept to operator wallet, ended Turbos rewarders skipped, missing Turbos perf fee | `src/ptb/cetusRebalanceBuilder.mjs:480-516`, `src/ptb/rebalanceBuilder.mjs:327-373` |
| **M-3** | **Medium** | `exitInUsdc` zero-balance/slippage mismatch & overly tight per-token withdrawal guards | `src/ptb/cetusRebalanceBuilder.mjs:939-1011`, `src/ptb/rebalanceBuilder.mjs:701-762` |
| **M-4** | **Medium** | `rebalanceMath.mjs` precision loss (`BigInt` → `Number`), `probeLiq` truncation, out-of-range NaN | `src/strategy/rebalanceMath.mjs:181-214`, `472-585` |
| **L-1** | **Low** | Small-share / idle-heavy withdrawal DoS (`assert!(liq_to_remove > 0)`) | `move/sources/vault.move:825-826`, `978-979` |
| **L-2** | **Low** | Missing guards (`fee_treasury != @0x0`, `harvest_and_compound` at `total_shares == 0`, Turbos `positionLiquidity` default `'0'`, hardcoded 9/6 decimals) | `move/sources/vault.move:153-190`, `378-434`, `src/ptb/rebalanceBuilder.mjs:295-296`, `src/strategy/rebalanceMath.mjs:341-351` |

---

## Critical Findings

### C-1. Permissionless Fee & Reward Theft via Public `borrow_position`
- **Locations:** `move/sources/vault.move:1100-1102`, `src/ptb/cetusRebalanceBuilder.mjs:405-414`
- **Root Cause:** `vault::borrow_position` is `public`, requires no capability (`OperatorCap` / `VaultAdminCap`), skips `assert_version`, and returns `&Pos`:
  ```move
  public fun borrow_position<CoinA, CoinB, Pos: key + store>(vault: &Vault<CoinA, CoinB>): &Pos {
      dof::borrow(&vault.id, PositionKey {})
  }
  ```
- **Adversarial Invariant Violation:** As demonstrated by `src/ptb/cetusRebalanceBuilder.mjs:405-414`, `cetusclmm::pool::collect_fee` and `cetusclmm::pool::collect_reward` take an **immutable** `&CetusPosition` (Cetus tracks owed balances inside the pool's internal table keyed by position ID). Any unprivileged user can call `vault::borrow_position` → `cetus_pool::collect_fee` / `collect_reward` in a single PTB and steal 100% of all accrued trading fees and reward emissions directly to their own wallet—bypassing both LP compounding and treasury performance fees.
- **Remediation:**
  - Never expose `&Pos` publicly. Since Sui compatible upgrades prohibit deleting an existing `public` function signature, replace its body with `abort EWrongVersion` (or a dedicated disabled-function error) in the next package version and require version migration (see **H-1**).
  - Add an on-chain `harvest_cetus_fees` (and reward collector) inside `vault.move` that borrows `CetusPosition` internally, calls `cetus_pool::collect_fee`, and routes the proceeds directly through performance-fee deduction and compounding.

### C-2. Idle `deposit()` Ratio-Skew Theft, `u64` Cast Overflow DoS, and Division-by-Zero
- **Location:** `move/sources/vault.move:245-302`
- **Root Cause & Violated Invariants:**
  1. **Excess Coin Absorption & Front-Run Ratio-Skew Theft (`L269-L283`):** `deposit()` computes `shares_to_mint = min(share_a, share_b)` (or ignores the other coin entirely when one balance is `0`), has no `min_shares` slippage guard, and joins 100% of both `coin_a` and `coin_b` into the vault without refunding the excess.
     - *Uninitialized vault attack:* An attacker front-runs a victim's `(100 SUI, 100 USDC)` deposit with `(1000 SUI, 1000 micro-USDC)` (`total_shares ≈ 10^12`; `MINIMUM_LIQUIDITY = 1000` is a negligible `10^-9` fraction). The victim receives `min(share_a, share_b) = 10^11` shares (`~9.1%` ownership), while their entire `100 USDC` is absorbed. The attacker immediately calls `withdraw()` and extracts `~90.9 USDC` of the victim's funds plus their original `1000 SUI`.
     - *Single-sided idle vault:* Whenever `cur_val_a > 0 && cur_val_b == 0` (e.g., after closing an out-of-range position or a single-sided first deposit), any user depositing both coins has 100% of `coin_b` donated to existing LPs with zero share credit.
  2. **`u64` Narrowing Overflow DoS Before `min()` (`L271-L273`):** Both `share_a` and `share_b` are cast `as u64` *before* comparing `share_a < share_b`. Initializing with `(10^12 MIST, 1 micro-USDC)` sets `total_shares ≈ 10^12, cur_val_b = 1`; any subsequent deposit with `amount_b >= 18.45 USDC` makes `share_b > u64::MAX`, permanently aborting deposits even though `share_a` fits in `u64`.
  3. **Division by Zero (`L276-L278`):** If `vault.total_shares > 0` while `cur_val_a == 0 && cur_val_b == 0`, the `else` branch divides by `cur_val_b == 0`, bricking idle deposits.
  4. **Incomparable Raw Sum & `u64` Overflow (`L265`):** `amount_a + amount_b` adds raw units across different decimals/prices, overflows `u64` on large supplies, and bloats `total_shares` close to `u64::MAX`.
- **Remediation:**
  - Compute `share_a`/`share_b` in `u256`, take `min` *before* checking `<= u64::MAX`, and **refund excess unused `CoinA`/`CoinB`** proportional to `shares_to_mint / total_shares` (rounding required input up).
  - Add a `min_shares: u64` parameter; explicitly reject deposits when `total_shares > 0 && cur_val_a == 0 && cur_val_b == 0`; require both `amount_a > 0 && amount_b > 0` (or `isqrt(amount_a * amount_b)` / operator-seeded initial ratio) on first deposit; enforce strict single-sided deposit rejection when the other side is zero.

### C-3. Uncollected CLMM Fees & Rewards Excluded from Active Deposit / Withdraw Valuation
- **Location:** `move/sources/vault.move:721-1014`
- **Root Cause:** `deposit_cetus_active`, `withdraw_cetus_active`, `deposit_turbos_active`, and `withdraw_turbos_active` price shares strictly from `delta_liq / liq_before` plus idle `vault.balance_a/b`, without first collecting accrued trading fees or reward emissions sitting inside the CLMM position.
- **Adversarial Invariant Violation:**
  1. **Fee-Harvest Sandwiching (Yield Theft):** Because active deposits/withdrawals are permissionless, an attacker can monitor uncollected fees on the vault's CLMM position (or front-run an operator's `harvest_and_compound` / rebalance tx), deposit massive liquidity via `deposit_*_active` (paying zero pro-rata share for uncollected fees), let the harvest compound those historical fees into `vault.balance_a/b`, and immediately call `withdraw_*_active` to extract up to `>99%` of existing LPs' accrued trading fees.
  2. **Withdrawer Yield Forfeiture:** Honest LPs calling `withdraw_*_active` forfeit 100% of their share of all uncollected fees and rewards accrued since the last harvest.
- **Remediation:** Atomically collect accrued trading fees (deducting `fee_rate_bps` to `fee_treasury` and joining the remainder into `vault.balance_a/b`) at the start of `deposit_cetus_active`, `withdraw_cetus_active`, `deposit_turbos_active`, and `withdraw_turbos_active`—*before* `absorb_pro_rata_idle` or `idle_out_a/b` is computed.

### C-4. Hot-Potato Custody Gaps Allow Full Vault Drain via `OperatorCap`
- **Location:** `move/sources/vault.move:485-714`
- **Root Cause:** The three hot-potato structs (`RebalanceReceipt`, `DepositLiquidityReceipt`, `WithdrawLiquidityReceipt`) guarantee the `finish_*` function runs in the same PTB, but enforce no economic, liquidity, or pool-identity conservation invariants:
  1. **`start_rebalance` / `finish_rebalance` (`L485-L568`):** `start_rebalance` hands out owned `Option<Pos>` and 100% of `balance_a`/`balance_b`. `finish_rebalance` accepts `option::none<Pos>()`, `coin::zero<CoinA>()`, `coin::zero<CoinB>()`, and an unconstrained generic `Pos: key + store`. A compromised bot wallet holding `OperatorCap` can remove 100% liquidity, send all funds to itself, and close the receipt with empty coins and `option::none()` (or substitute an arbitrary fake `Pos` type, breaking active deposit/withdraw).
  2. **Legacy `start/finish_deposit_liquidity` & `start/finish_withdraw_liquidity` (`L574-L714`):** `ExpectedPosKey` checks only that `object::id(&pos)` matches—it does **not** check `pos.liquidity`. Holding `OperatorCap`, a caller can extract `pos`, strip 100% of its liquidity, return the emptied NFT with the same ID, and pass an arbitrary caller-chosen `shares_to_mint` to `finish_deposit_liquidity` (which also bypasses `MINIMUM_LIQUIDITY` if called when `total_shares == 0`).
  3. **No Operator Revocation/Rotation:** Although `OperatorUpdatedEvent` (`L62-L65`) is declared, there is no admin mechanism to revoke or rotate a compromised `OperatorCap`.
- **Remediation:**
  - Permanently disable the unused legacy `start/finish_{deposit,withdraw}_liquidity` functions in the next upgrade (have them abort immediately).
  - Restrict `Vault` to an immutable/admin-pinned `pool_id` and concrete DEX position type, and move rebalance logic into protocol-specific Move functions (`rebalance_cetus` / `rebalance_turbos`) that never release owned custody of coins or Position NFTs outside the module and enforce post-rebalance value/slippage invariants (e.g., oracle/spot TWAP bounds + minimum returned value).
  - Add an `operator_epoch: u64` on `Vault` and `OperatorCap` with an admin-only `rotate_operator` function so compromised bot keys can be revoked immediately.

---

## High Findings

### H-1. Package Upgrade & Version-Gating Vulnerabilities
- **Locations:** `move/sources/vault.move:201-205`, `move/sources/vault.move:1018-1048`
- **Root Cause:**
  1. **Unversioned Vault Bypass (`L201-L205`):** `assert_version` only checks the version *if* `df::exists(&vault.id, VersionKey {})`. Legacy vaults without `VersionKey` silently pass `assert_version` while simultaneously remaining callable through older published package versions on Sui.
  2. **Version Downgrade in `migrate_version` (`L1037-L1048`):** `*v = CURRENT_VERSION` has no monotonicity assertion (`*v < CURRENT_VERSION`). After upgrading to v5 to patch a critical bug (like **C-1** or **C-4**), calling v4's `migrate_version` resets `VersionKey` back from `5` to `4`, re-enabling every deprecated v4 entrypoint. It also lacks `assert!(!vault.is_rebalancing, ERebalanceInProgress)`.
  3. **Ungated Admin Setters (`L1018-L1035`):** `set_fee_rate` and `set_treasury` never call `assert_version(vault)`, so older package versions can bypass stricter fee caps or timelocks introduced in future upgrades.
- **Remediation:**
  - Make `assert_version` fail closed: `assert!(df::exists(&vault.id, VersionKey {}), EWrongVersion);` and check `== CURRENT_VERSION`.
  - Enforce monotonic upgrades in `migrate_version`: `assert!(*v < CURRENT_VERSION, EWrongVersion);` and `assert!(!vault.is_rebalancing, ERebalanceInProgress);`.
  - Add `assert_version(vault)` to `set_fee_rate` and `set_treasury`.

### H-2. Two's-Complement Signed `u32` Tick Comparison Fails Across Tick `0`
- **Locations:** `move/sources/vault.move:448`, `move/sources/vault.move:551`, `src/ptb/cetusRebalanceBuilder.mjs:20-23`, `src/ptb/rebalanceBuilder.mjs:158`
- **Root Cause:** Both builders encode signed ticks as two's-complement `u32` (`-1200` → `4294966096`, `+1200` → `1200`), while `record_rebalance` and `finish_rebalance` assert unsigned ordering:
  ```move
  assert!(new_lower_tick < new_upper_tick, EInvalidTicks);
  ```
- **Impact:** Any valid tick band straddling `0` (`lower < 0 <= upper`, e.g., stablecoin pairs, LST/SUI pairs, or any pool near raw price `1.0`) fails `4294966096 < 1200` and aborts with `EInvalidTicks`, blocking all rebalances. Conversely, invalid inverted ticks (`lower >= 0 > upper`) pass the check in `record_rebalance`.
- **Remediation:** Compare using sign-bit-flipped ordering `(new_lower_tick ^ 0x8000_0000) < (new_upper_tick ^ 0x8000_0000)` (or `integer_mate::i32::lt`), and read authoritative ticks directly from the Cetus/Turbos Position rather than trusting caller-supplied `u32` arguments.

### H-3. `u128` Multiplication & `u64` Narrowing Overflows in `absorb_pro_rata_idle` and Active Share/Liquidity Math
- **Locations:** `move/sources/vault.move:209-239`, `767-771`, `825`, `913-917`, `978`
- **Root Cause:**
  1. `absorb_pro_rata_idle`: `(((delta_liq * (idle_a as u128)) + liq_before - 1) / liq_before) as u64` multiplies `u128` (`delta_liq`) by `u64` (`idle_a`) inside `u128`, adds `liq_before - 1` inside `u128`, and performs an unchecked `as u64` cast. When `delta_liq * idle_a > u128::MAX` or the quotient exceeds `u64::MAX`, execution aborts. It also assumes `liq_before > 0` without asserting it inside the helper.
  2. `deposit_*_active`: `((delta_liq * (vault.total_shares as u128)) / liq_before) as u64` and `vault.total_shares + shares_to_mint` can overflow `u128` or `u64`.
  3. `withdraw_*_active`: `((shares as u128) * liq_before) / (total_shares_before as u128)` multiplies `u64` (`shares`) by `u128` (`liq_before`) in `u128`. In high-liquidity or high-decimal pools where `shares * liq_before > 3.4e38`, large withdrawals abort until manually fragmented.
- **Remediation:** Promote all `mul_div` and `mul_div_ceil` calculations to `u256`, explicitly validate `<= 18446744073709551615u256` before casting to `u64`, assert `liq_before > 0` inside `absorb_pro_rata_idle`, and check `shares_to_mint <= U64_MAX - vault.total_shares`.

### H-4. `absorb_pro_rata_idle` Out-of-Range Deposit DoS & Broken `minShares` Formula in Zap-Deposit
- **Locations:** `move/sources/vault.move:209-239`, `src/strategy/rebalanceMath.mjs:519-541`, `732-764`, `src/ptb/cetusRebalanceBuilder.mjs:731-791`, `src/ptb/rebalanceBuilder.mjs:498-553`
- **Root Cause:**
  1. **Out-of-Range + Non-Zero Idle = Guaranteed Deposit Abort:** When the active position is out-of-range (e.g., 100% CoinA, `posB == 0`) while `vault.balance_b > 0` (even 1 base unit of idle dust), `computeCetusFlashSwapAndAddPlan` (`rebalanceMath.mjs:530-540`) swaps **100%** of CoinB into CoinA (`estB = 0`), and `computeDepositLpAllocation` (`rebalanceMath.mjs:753`) evaluates `capB = 1` because `posB === 0`. The PTB arrives at `deposit_*_active` with `balB == 0`, while `absorb_pro_rata_idle` requires `need_idle_b >= 1`, aborting with `EInsufficientLiquidity`.
  2. **Idle-Heavy Floor DoS:** `rebalanceMath.mjs:754` floors `effectiveLpFrac` at `0.05`. Whenever `idle / (pos + idle) > 0.95` (e.g., after a large fee harvest on a small position), `absorb_pro_rata_idle` requires more than the remaining `95%` of user coins and aborts.
  3. **Wrong Denominator & Numerator in `minShares`:** Both `cetusRebalanceBuilder.mjs:743-749` and `rebalanceBuilder.mjs:509-515` estimate minted shares as `totalShares * expectedLpValueInB / vaultTvlInB`:
     - On-chain `shares_to_mint` is `totalShares * (delta_liq / liq_before) = totalShares * (addedLpValueInB / vaultPosInB)`—NOT divided by `vaultTvlInB`. When idle reserves are substantial, `minShares` is understated by `vaultPosInB / vaultTvlInB`, severely weakening slippage protection and misreporting `summary.sharesToMint`.
     - Simultaneously, `expectedLpValueInB` uses total `postSwapValueInB` rather than the actual LP value deployable from the limiting coin; when swaps are capped by `maxDxInBand` in shallow pools, `minShares` is overstated and causes guaranteed `ESlippageExceeded` aborts.
- **Remediation:**
  - Reserve exact `need_idle_a` / `need_idle_b` *before* sizing the swap (explicitly handling `posA == 0 || posB == 0` when `idleA > 0 || idleB > 0`), and remove the `0.05` floor on `effectiveLpFrac`.
  - Compute `expectedDeltaLiq` directly from the planned fixed coin input via `estLiquidityAndcoinAmountFromOneAmounts`, and derive `expectedShares = totalShares * expectedDeltaLiq / liqBefore`.

### H-5. Missing `minOut` on Cetus `flash_swap`, Hardcoded Repayment, Off-by-One Fallback Limits, & Zero Rebalance Slippage Bounds
- **Locations:** `src/ptb/cetusRebalanceBuilder.mjs:60-115`, `964-1002`, `src/ptb/rebalanceBuilder.mjs:70-146`, `315-316`
- **Root Cause:**
  1. **Unchecked `minSwapOutRaw` on Cetus:** `computeCetusFlashSwapAndAddPlan` and `computeSingleSwapSlippageBounds` compute `minSwapOutRaw`, but `cetusRebalanceBuilder.mjs` completely ignores it in both `_appendFlashSwapMoves` and `buildActiveWithdrawPtb`. Relying solely on `sqrtPriceLimit` allows MEV searchers to sandwich trades right up to the worst-case boundary (or abuse JIT liquidity removal) without failing a minimum-output check.
  2. **Hardcoded Flash-Swap Repayment:** `_appendFlashSwapMoves` (`L97-L101`) splits static `amtRaw` and `buildActiveWithdrawPtb` (`L991`) calls `balance::withdraw_all` instead of querying `cetus_pool::swap_pay_amount(&flashReceipt)`. Any partial fill or 1-unit input rounding causes `repay_flash_swap` to abort.
  3. **Off-by-One Fallback `sqrtPriceLimit` Constants:** Both `cetusRebalanceBuilder.mjs:78` and `rebalanceBuilder.mjs:71` default to `'4295048016'` and `'79226673515401279992447579055'` (inclusive `MIN`/`MAX`), whereas Cetus/Turbos require strictly interior limits (`MIN + 1` / `MAX - 1`, as used in `rebalanceMath.mjs:623-624`)—and falling back to full-range limits removes all price-limit protection.
  4. **Zero Min-Amounts in Turbos Rebalance:** `rebalanceBuilder.mjs:144-145` (`mint_with_return_`) and `L315-L316` (`decrease_liquidity_with_return_`) pass `0n, 0n` for `amount_a_min` / `amount_b_min`, and `minOutRaw` (`L72`) defaults to `0n`.
- **Remediation:**
  - Split repayment using `cetus_pool::swap_pay_amount(&flashReceipt)`.
  - Enforce `minSwapOutRaw` on-chain for Cetus swaps (e.g., via a helper Move assertion in `vault.move` or a wrapper module), fail fast if `sqrtPriceLimit` or `minSwapOutRaw` is missing instead of falling back to `MIN`/`MAX`/`0n`, and pass bounded minimum amounts to Turbos `decrease_liquidity_with_return_` and `mint_with_return_`.

---

## Medium Findings

### M-1. Rebalance & Withdraw Swap Ordering, Stale Pool Depth, & Concurrent User-Tx Races
- **Locations:** `src/ptb/cetusRebalanceBuilder.mjs:133-140`, `458-555`, `src/ptb/rebalanceBuilder.mjs:295-412`, `547-550`, `src/strategy/rebalanceMath.mjs:489-585`
- **Root Cause:**
  1. **Removing Liquidity Before Swapping in the Same Pool:** In both builders' `buildAtomicRebalancePtb` (and `exitInUsdc` withdrawals), liquidity is removed from the pool *before* executing the swap against that same pool. On in-range drift rebalances (`driftThresholdPct`), this reduces pool active `L` to `L - posLiq`, yet `computeCetusFlashSwapAndAddPlan` models impact using pre-removal `poolLiquidity` (and assumes constant `L` with no tick crossings). This underestimates price impact and shifts the post-swap ratio.
  2. **Stale-Balance Griefing via Permissionless Active Ops:** Because anyone can call `deposit_*_active` or `withdraw_*_active` between operator quote and rebalance execution, any concurrent withdrawal shrinks `balA`/`balB` below the PTB's hardcoded `swapPlan.swapAmountRaw`, aborting `balance::split` / `coin::split`.
  3. **Zero-Buffer Full-Balance Fix on Cetus Rebalance:** When `redeployFixAmount` is `null` (default in `cetusRebalanceBuilder.mjs:379`), `_appendAddLiquidityAndRepayMoves` fixes 100% of one balance with zero safety margin—any 1-tick adverse move aborts `balance::split` on the opposite coin.
  4. **Unbuffered `desiredRawA/B` in Turbos Zap-Deposit:** `rebalanceBuilder.mjs:547-548` multiplies unbuffered `estimatedPostSwapA/B` by `effectiveLpFrac` (up to `0.985`), while swap slippage tolerance is `>= 1.5%`, causing `increase_liquidity_with_return_` to abort when realized swap output is `< 98.5%` of estimate.
- **Remediation:**
  - Subtract `posLiq` from `poolLiquidity` when modeling in-range removal-then-swap impact (or quote via on-chain/SDK multi-tick simulation).
  - Size rebalance swaps and LP fix amounts dynamically on-chain from actual balances (or enforce swap amount capping on-chain via `min(bal, swapAmount)`), and apply the swap slippage buffer to `desiredRawA/B` in Turbos zap-deposits.

### M-2. Non-Pair Rewards Swept to Operator Wallet, Ended Turbos Rewarders Skipped, & Missing Turbos Performance Fee
- **Locations:** `src/ptb/cetusRebalanceBuilder.mjs:480-516`, `src/ptb/rebalanceBuilder.mjs:327-373`
- **Root Cause:**
  1. **Operator Sweep of Third-Party Rewards:** In both `cetusRebalanceBuilder.mjs:514-516` and `rebalanceBuilder.mjs:370-372`, pool reward coins whose type is neither `CoinA` nor `CoinB` (e.g., `CETUS`, `TURBOS`) are transferred directly to `ownerAddress` (the operator bot address) instead of swapped into `CoinA`/`CoinB` for vault LPs. Even `CoinA`/`CoinB` rewards bypass `harvest_and_compound`.
  2. **Ended Turbos Rewarders Skipped:** `rebalanceBuilder.mjs:348` skips any rewarder with `emissionsPerSecond <= 0`. Positions still hold unclaimed rewards accrued *before* a campaign ended—skipping collection either causes `position_manager::burn` to abort (blocking rebalance) or destroys unclaimed LP rewards.
  3. **No Performance Fee on Turbos Rebalances:** `rebalanceBuilder.mjs:327-344` joins collected Turbos fees straight into `idleCoinA`/`idleCoinB` without calling `vault::harvest_and_compound`, resulting in 0% protocol fee capture and missing `FeeHarvestedEvent` / `PerformanceFeePaidEvent` emissions.
- **Remediation:** Always collect from all active/historical rewarders on position close regardless of current `emissionsPerSecond`; route third-party rewards through an on-chain swap into `CoinA`/`CoinB` (or a vault-controlled reward treasury) and through `harvest_and_compound`; call `vault::harvest_and_compound` in Turbos rebalances.

### M-3. `exitInUsdc` Withdrawal Edge Cases & Brittle Per-Token Slippage Guards
- **Locations:** `src/ptb/cetusRebalanceBuilder.mjs:939-1011`, `src/ptb/rebalanceBuilder.mjs:701-762`
- **Root Cause:**
  1. **Boundary Crossing Races on `exitInUsdc`:** If `suiEstRaw > 0n` off-chain but spot price moves above `upperTick` before execution (leaving `suiVal == 0`), both Cetus `flash_swap` and Turbos `swap_*_with_return_` abort on zero input. Conversely, if `suiEstRaw == 0n` off-chain but price dips back in-range, the swap step is omitted and the user receives SUI despite requesting USDC.
  2. **Static `minSwapOutRaw` vs Dynamic `suiVal` (Turbos):** `rebalanceBuilder.mjs:730-748` computes `minSwapOutRaw` from off-chain `suiEstRaw` while swapping dynamic `suiVal`. A slight upward price move reduces withdrawn SUI (compensated by more USDC) and falsely aborts on `minSwapOutRaw`, whereas a downward move increases `suiVal` and weakens slippage protection.
  3. **Brittle 3% Per-Token Withdrawal Guard:** Both builders set `minOutA = 0.97 * estOutA` and `minOutB = 0.97 * estOutB` (and `0n` below `10000n`). In narrow CLMM bands (e.g., ±5%), a `<0.3%` spot price move shifts individual coin composition by `>3%`, causing spurious `ESlippageExceeded` reverts during normal market activity.
- **Remediation:** Guard `withdraw_*_active` slippage on minimum liquidity/total value (or widen per-token bounds to account for band concentration width) and handle conditional zero-balance swaps cleanly on-chain in a single atomic helper Move function.

### M-4. `rebalanceMath.mjs` Precision Loss, `probeLiq` Truncation, and Out-of-Range `NaN`
- **Locations:** `src/strategy/rebalanceMath.mjs:181-214`, `472-585`
- **Root Cause:**
  1. **`BigInt` → IEEE-754 `Number` Rounding Up (`L472-L473`, `L522`, `L533`):** Converting `rawCoinA`/`rawCoinB` to JS `Number` loses integer precision above `2^53 - 1` (~9M SUI in MIST). If `Number(rawCoinA)` rounds *up*, `swapAmountRaw = BigInt(Math.floor(amtA))` exceeds the actual `Balance`, aborting `balance::split` / `coin::split`. Same precision issue exists at `cetusRebalanceBuilder.mjs:742` and `rebalanceBuilder.mjs:547-548`.
  2. **`probeLiq = 1e12` Truncation (`L481-L484`, `L519-L541`):** Probing `getCoinAmountFromLiquidity(..., roundUp = false)` with fixed `1e12` truncates `refA` or `refB` to `0` on high-price-ratio / narrow-band pairs, misclassifying an in-range position as out-of-range and triggering a 100% single-sided swap.
  3. **Swap-Ratio Overshoot (`L542-L584`):** `targetA` uses pre-swap `rawPriceBPerA` and `needRatioBToA`, ignoring both `feeDecimal` and the post-swap price shift—consistently overshooting swap sizes in shallower pools.
  4. **Out-of-Range `NaN` / Negative Ratio in `calculateOptimalSwapForRebalance` (`L186`):** If `currentPrice <= targetLowerPrice` or `currentPrice >= targetUpperPrice`, `R` becomes negative or `Infinity`, producing invalid/negative swap amounts; swap fees are also not factored into `swapAmount` despite the comment at `L203`.
- **Remediation:** Perform raw balance arithmetic in `BigInt`/`BigNumber` (clamping `swapAmountRaw <= rawCoinA/B`), detect out-of-range states directly via `curSqrtBN <= lowerSqrtBN` / `curSqrtBN >= upperSqrtBN`, solve swap sizing iteratively (or closed-form) against post-swap `sqrtP` and fee rate, and guard `calculateOptimalSwapForRebalance` bounds.

---

## Low / Informational Findings

### L-1. Dust-Share / Idle-Heavy Withdrawal Lockup
- **Locations:** `move/sources/vault.move:825-826`, `978-979`
- **Details:** `withdraw_cetus_active` and `withdraw_turbos_active` assert `liq_to_remove > 0`. If `total_shares` significantly exceeds `liq_before` (common with 9-decimal SUI vs 6-decimal USDC initial share sums, or when most vault TVL is temporarily in idle balances), valid small shares with non-zero `idle_out_a/b` cannot withdraw.
- **Remediation:** Allow `liq_to_remove == 0` when `idle_out_a > 0 || idle_out_b > 0` (skipping the DEX `remove_liquidity` call when `liq_to_remove == 0`), and abort only if `liq_to_remove == 0 && idle_out_a == 0 && idle_out_b == 0`.

### L-2. Additional Hygiene & Edge-Case Guards
1. **Zero-Address Treasury (`move/sources/vault.move:153-190`, `1028-1035`):** Neither `create_vault` nor `set_treasury` asserts `fee_treasury != @0x0`.
2. **`harvest_and_compound` at Zero Shares (`move/sources/vault.move:378-434`):** Compounding into a vault with `total_shares == 0` lets the first depositor capture those pre-existing balances. Assert `vault.total_shares > 0`.
3. **Turbos Rebalance Skips `decrease_liquidity` if `positionLiquidity` Parameter Omitted (`src/ptb/rebalanceBuilder.mjs:295-296`):** `positionLiquidity` defaults to `'0'`, causing `if (liqBig > 0n)` to skip liquidity removal even though the code fetches `livePosLiq` on-chain inside the branch—causing `position_manager::burn` to abort.
4. **Unvalidated USDC Type in `buildZapDepositPtb` (`src/ptb/cetusRebalanceBuilder.mjs:702-710`, `src/ptb/rebalanceBuilder.mjs:469-477`):** If neither `coinTypeA` nor `coinTypeB` equals `SUI_CONFIG.coins.USDC`, both builders assume `coinTypeA` is USDC. Assert `isUsdcCoinA || isUsdcCoinB`.
5. **Hardcoded SUI/USDC Decimals & Zero-Span Guard (`src/strategy/rebalanceMath.mjs:91`, `144`, `341-351`):** `computeUsdPerLiquidityUnit` hardcodes 9/6 decimals (`1000`, `1e9`, `1e6`); `calculateRangeMetrics` divides by `totalSpan = 0` if `lowerTick == upperTick`; `computeTargetTickRange` produces non-positive prices if `bandWidthPct >= 100`.

---

## Recommended Fix Priority

1. **Immediate (Before Any Mainnet TVL):** Patch **C-1** (disable `borrow_position` + move fee harvesting on-chain), **H-1** (monotonic `migrate_version` + fail-closed `assert_version` + admin setter checks), **C-3** (auto-harvest fees before active deposit/withdraw accounting), and **C-4** (disable legacy `start/finish_{deposit,withdraw}_liquidity`, pin pool/position types, enforce on-chain rebalance custody invariants, add `OperatorCap` rotation).
2. **Next Release:** Fix **C-2** (`deposit()` refund + `u256` math + `min_shares`), **H-2** (signed tick comparison), **H-3** (`u256` intermediate math across `vault.move`), **H-4** & **H-5** (on-chain Cetus `minOut` + `swap_pay_amount`, out-of-range idle reservation, exact `minShares` calculation).
3. **Hardening:** Address **M-1** through **L-2** (reward compounding & ended rewarders, Turbos perf fee, post-removal pool depth sizing, `BigInt` math in `rebalanceMath.mjs`).

