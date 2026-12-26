// src/ptb/dnTurbosVaultBuilder.mjs
// Atomic Programmable Transaction Block (PTB) Builder & Live Telemetry Reader
// for BluSky-Sui 100% On-Chain Delta-Neutral Turbos + NAVI Vault (`blusky_dn_vault::dn_turbos`)

import { Transaction, coinWithBalance } from '@mysten/sui/transactions';
import { SuiGrpcClient } from '@mysten/sui/grpc';
import { SUI_CONFIG } from '../config.mjs';
import { TurbosService, TURBOS_MAINNET_CONTRACTS } from '../services/turbos.mjs';
import { NAVI_MAINNET_CONFIG, defaultNaviService } from '../services/navi.mjs';
import { tickToU32 } from './cetusRebalanceBuilder.mjs';
import {
  calculateRangeMetrics,
  getPositionTokenAmounts,
  computeTargetTickRange
} from '../strategy/rebalanceMath.mjs';

const RAY_BIG = 1_000_000_000_000_000_000_000_000_000n;
const DEFAULT_TURBOS_FEE_TYPE = `${TURBOS_MAINNET_CONTRACTS.PackageIdOriginal}::fee500bps::FEE500BPS`;

export const DN_TURBOS_VAULT_CONFIG = {
  packageId: process.env.DN_VAULT_PACKAGE_ID || '',
  callPackageId: process.env.DN_VAULT_CALL_PACKAGE_ID || process.env.DN_VAULT_PACKAGE_ID || '',
  vaultObjectId: process.env.DN_TURBOS_VAULT_OBJECT_ID || '',
  adminCapId: process.env.DN_TURBOS_VAULT_ADMIN_CAP || '',
  operatorCapId: process.env.DN_TURBOS_VAULT_OPERATOR_CAP || '',
  upgradeCapId: process.env.DN_VAULT_UPGRADE_CAP || '',
  turbosPoolId: process.env.DN_TURBOS_POOL_ID || SUI_CONFIG.pools.turbos_sui_usdc,
  turbosPositionsId: TURBOS_MAINNET_CONTRACTS.Positions,
  turbosVersionedId: TURBOS_MAINNET_CONTRACTS.Versioned,
  feeType: process.env.DN_TURBOS_FEE_TYPE || DEFAULT_TURBOS_FEE_TYPE,
  quoteCoinType: NAVI_MAINNET_CONFIG.assets.USDC.coinType,
  baseCoinType: NAVI_MAINNET_CONFIG.assets.SUI.coinType
};

export function getDnTurbosVaultConfig() {
  return {
    packageId: process.env.DN_VAULT_PACKAGE_ID || DN_TURBOS_VAULT_CONFIG.packageId,
    callPackageId: process.env.DN_VAULT_CALL_PACKAGE_ID || process.env.DN_VAULT_PACKAGE_ID || DN_TURBOS_VAULT_CONFIG.callPackageId,
    vaultObjectId: process.env.DN_TURBOS_VAULT_OBJECT_ID || DN_TURBOS_VAULT_CONFIG.vaultObjectId,
    adminCapId: process.env.DN_TURBOS_VAULT_ADMIN_CAP || DN_TURBOS_VAULT_CONFIG.adminCapId,
    operatorCapId: process.env.DN_TURBOS_VAULT_OPERATOR_CAP || DN_TURBOS_VAULT_CONFIG.operatorCapId,
    upgradeCapId: process.env.DN_VAULT_UPGRADE_CAP || DN_TURBOS_VAULT_CONFIG.upgradeCapId,
    turbosPoolId: process.env.DN_TURBOS_POOL_ID || DN_TURBOS_VAULT_CONFIG.turbosPoolId,
    turbosPositionsId: DN_TURBOS_VAULT_CONFIG.turbosPositionsId,
    turbosVersionedId: DN_TURBOS_VAULT_CONFIG.turbosVersionedId,
    feeType: process.env.DN_TURBOS_FEE_TYPE || DN_TURBOS_VAULT_CONFIG.feeType,
    quoteCoinType: DN_TURBOS_VAULT_CONFIG.quoteCoinType,
    baseCoinType: DN_TURBOS_VAULT_CONFIG.baseCoinType
  };
}

function u32ToSignedTick(raw) {
  const n = Number(raw || 0);
  return n > 2147483647 ? n - 4294967296 : n;
}

export class DnTurbosVaultPtbBuilder {
  constructor(options = {}) {
    this.turbosService = options.turbosService || new TurbosService(SUI_CONFIG.network, SUI_CONFIG.rpcUrl);
    this.naviService = options.naviService || defaultNaviService;
    this.grpcClient = options.grpcClient || this.turbosService?.getGrpcClient?.() || new SuiGrpcClient({
      network: SUI_CONFIG.isTestnet ? 'testnet' : 'mainnet',
      baseUrl: SUI_CONFIG.rpcUrl
    });
  }

  _resolvePackages(overrides = {}) {
    const cfg = getDnTurbosVaultConfig();
    const packageId = overrides.packageId || cfg.packageId;
    const callPackageId = overrides.callPackageId || cfg.callPackageId || packageId;
    if (!callPackageId) {
      throw new Error('DN_VAULT_PACKAGE_ID is not configured');
    }
    return {
      packageId,
      callPackageId,
      quoteCoinType: overrides.quoteCoinType || cfg.quoteCoinType,
      baseCoinType: overrides.baseCoinType || cfg.baseCoinType,
      feeType: overrides.feeType || cfg.feeType,
      turbosPoolId: overrides.turbosPoolId || cfg.turbosPoolId,
      turbosPositionsId: overrides.turbosPositionsId || cfg.turbosPositionsId,
      turbosVersionedId: overrides.turbosVersionedId || cfg.turbosVersionedId,
      navi: this.naviService.config
    };
  }

  /**
   * Lists all owned `DnVaultShare<USDC, SUI>` objects for `userAddress` matching `vaultId`.
   */
  async listUserShares(userAddress, vaultId = getDnTurbosVaultConfig().vaultObjectId) {
    const cfg = getDnTurbosVaultConfig();
    if (!cfg.packageId || !userAddress || !vaultId) return [];
    const shareType = `${cfg.packageId}::dn_core::DnVaultShare<${cfg.quoteCoinType}, ${cfg.baseCoinType}>`;
    const items = [];
    let cursor = null;
    do {
      const page = await this.grpcClient.listOwnedObjects({
        owner: userAddress,
        type: shareType,
        ...(cursor ? { cursor } : {}),
        include: { json: true }
      });
      for (const o of (page?.objects || page?.data || [])) {
        if (o?.json?.vault_id === vaultId && BigInt(o.json?.shares || '0') > 0n) {
          items.push({ objectId: o.objectId, shares: String(o.json.shares) });
        }
      }
      cursor = page?.hasNextPage && page?.cursor ? page.cursor : null;
    } while (cursor);
    return items;
  }

  /**
   * Reads live on-chain state of a `DnTurbosVault<USDC, SUI, FEE500BPS>` combining Turbos LP + NAVI AccountCap.
   */
  async getVaultSnapshot(vaultId = getDnTurbosVaultConfig().vaultObjectId) {
    if (!vaultId) return null;
    const res = await this.grpcClient.getObject({
      objectId: vaultId,
      include: { json: true }
    });
    const obj = res?.object;
    const j = obj?.json;
    if (!j || !j.core) return null;

    const core = j.core;
    const turbosPoolId = j.turbos_pool_id;
    const turbosPositionsId = j.turbos_positions_id || TURBOS_MAINNET_CONTRACTS.Positions;
    const turbosVersionedId = j.turbos_versioned_id || TURBOS_MAINNET_CONTRACTS.Versioned;
    const naviAccountOwner = core.navi_account_cap?.owner || core.navi_account_cap?.id;
    const hasPosition = Boolean(j.position && typeof j.position === 'object');
    const positionNftId = hasPosition ? (j.position.id || null) : null;
    const innerPositionId = hasPosition ? (j.position.position_id || null) : null;
    const lowerTick = u32ToSignedTick(j.lower_tick);
    const upperTick = u32ToSignedTick(j.upper_tick);

    // Fetch pool, NAVI rates, and inner Turbos Position object (holds live liquidity & owed fees) in parallel
    const [pool, naviRates, innerPosRes] = await Promise.all([
      this.turbosService.getPool(turbosPoolId),
      this.naviService.fetchLivePoolRates(),
      innerPositionId
        ? this.grpcClient.getObject({ objectId: innerPositionId, include: { json: true } }).catch(() => null)
        : Promise.resolve(null)
    ]);

    const innerPosJson = innerPosRes?.object?.json || null;
    const positionLiquidity = innerPosJson?.liquidity ? BigInt(innerPosJson.liquidity) : 0n;

    let naviPos = {
      accountOwner: naviAccountOwner,
      usdcCollateralRaw: 0n,
      usdcCollateral: 0,
      suiDebtRaw: 0n,
      suiDebt: 0,
      healthFactorRay: '0',
      healthFactor: Infinity
    };
    if (naviAccountOwner) {
      try {
        naviPos = await this.naviService.readAccountPosition(naviAccountOwner, naviAccountOwner);
      } catch (err) {
        naviPos.readError = err.message;
      }
    }

    const currentPrice = Number(pool?.currentPrice || naviRates?.sui?.oraclePrice || 0);
    let lpUsdc = 0;
    let lpSui = 0;
    let rangeMetrics = null;

    // On Turbos Pool<SUI (9 dec), USDC (6 dec), FEE500BPS>: CoinA = SUI, CoinB = USDC!
    if (hasPosition && positionLiquidity > 0n && pool?.sqrtPriceX64) {
      const amounts = getPositionTokenAmounts(
        positionLiquidity.toString(),
        pool.sqrtPriceX64,
        lowerTick,
        upperTick,
        false
      );
      lpSui = Number(amounts.amountA || 0n) / 1e9;
      lpUsdc = Number(amounts.amountB || 0n) / 1e6;
      const dnRangeDriftPct = Number(SUI_CONFIG.dnVault?.rangeDriftThresholdPct || 10);
      rangeMetrics = calculateRangeMetrics(
        currentPrice,
        lowerTick,
        upperTick,
        dnRangeDriftPct,
        pool.decimalsA ?? 9,
        pool.decimalsB ?? 6,
        true
      );
    }

    const balNum = (v) => Number(typeof v === 'object' && v !== null ? (v.value ?? 0) : (v ?? 0));
    const idleUsdc = balNum(core.idle_quote) / 1e6;
    const idleSui = balNum(core.idle_base) / 1e9;
    const accruedFeeUsdc = balNum(core.accrued_fee_quote) / 1e6;
    const accruedFeeSui = balNum(core.accrued_fee_base) / 1e9;

    const totalSpotSui = lpSui + idleSui;
    const shortSui = naviPos.suiDebt;
    const netDeltaSui = totalSpotSui - shortSui;
    const netDeltaUsd = netDeltaSui * currentPrice;
    const deltaDriftPct = totalSpotSui > 0
      ? (Math.abs(netDeltaSui) / totalSpotSui) * 100
      : (shortSui > 0 ? 100 : 0);

    const lpValueUsd = lpUsdc + lpSui * currentPrice;
    const grossAssetsUsd = naviPos.usdcCollateral + lpValueUsd + idleUsdc + idleSui * currentPrice;
    const debtUsd = shortSui * currentPrice;
    const navUsd = Math.max(0, grossAssetsUsd - debtUsd);
    const totalShares = BigInt(core.total_shares || '0');
    const navPerShareUsd = totalShares > 0n ? navUsd / (Number(totalShares) / 1e6) : 1.0;

    const minHf = Number(BigInt(core.min_health_factor_ray || (15n * RAY_BIG / 10n)) / 1_000_000_000_000_000_000_000_000n) / 1000;
    const emergencyHf = Number(BigInt(core.emergency_hf_threshold_ray || (125n * RAY_BIG / 100n)) / 1_000_000_000_000_000_000_000_000n) / 1000;
    const targetLtvBps = Number(core.target_ltv_bps || 5000);
    const maxTvlUsdc = Number(core.max_tvl_quote || 0) / 1e6;

    const dnCfgTuning = SUI_CONFIG.dnVault || {};
    const targetBandWidthPct = Number(dnCfgTuning.targetBandWidthPct || 22);
    const rangeDriftThresholdPct = Number(dnCfgTuning.rangeDriftThresholdPct || 10);
    const rebalanceConfirmMinutes = Number(dnCfgTuning.rebalanceConfirmMinutes || 30);
    const rehedgeDriftPct = Number(dnCfgTuning.rehedgeDriftPct || 22.0);
    const rehedgeMinNavDeltaPct = Number(dnCfgTuning.rehedgeMinNavDeltaPct || 6.0);
    const rehedgeMinSui = Number(dnCfgTuning.rehedgeMinSui || 2.0);
    const rehedgeUrgentDriftPct = Number(dnCfgTuning.rehedgeUrgentDriftPct || 35.0);
    const rehedgeUrgentHf = Number(dnCfgTuning.rehedgeUrgentHf || 1.58);
    const rehedgeCooldownMinutes = Number(dnCfgTuning.rehedgeCooldownMinutes || 240);
    const rehedgeConfirmMinutes = Number(dnCfgTuning.rehedgeConfirmMinutes ?? 30);
    const rehedgeUrgentCooldownMinutes = Number(dnCfgTuning.rehedgeUrgentCooldownMinutes || 20);
    const netDeltaNavPct = navUsd > 0 ? (Math.abs(netDeltaUsd) / navUsd) * 100 : 0;

    const currentHf = naviPos.healthFactor;
    const hasDebt = debtUsd > 0 && naviPos.usdcCollateral > 0 && Number.isFinite(currentHf);
    const effectiveLt = hasDebt ? (currentHf * debtUsd) / naviPos.usdcCollateral : 0.85;
    let projectedPostRehedgeHf = currentHf;
    if (hasDebt && Math.abs(netDeltaUsd) > 0) {
      if (netDeltaSui > 0) {
        // Net long SUI: rehedge_delta swaps SUI->USDC, supplies collateral, borrows SUI (lowers HF)
        projectedPostRehedgeHf = ((naviPos.usdcCollateral + netDeltaUsd) * effectiveLt) / (debtUsd + netDeltaUsd);
      } else {
        // Net short SUI: rehedge_delta withdraws collateral, buys SUI, repays debt (raises HF)
        const newDebt = debtUsd - Math.abs(netDeltaUsd);
        const newColl = Math.max(0, naviPos.usdcCollateral - Math.abs(netDeltaUsd));
        projectedPostRehedgeHf = newDebt > 1e-6 ? (newColl * effectiveLt) / newDebt : Infinity;
      }
    }

    const hfSafeFloor = minHf + 0.03; // 1.53x cushion above on-chain 1.50x min_health_factor guard
    const shouldEmergencyDeleverage = Number.isFinite(currentHf) && currentHf < emergencyHf;
    const isRangeRebalanceNeeded = Boolean(rangeMetrics?.isDriftTriggered);
    // Require meaningful NAV-level delta exposure (>= rehedgeMinNavDeltaPct) to stop buy-high/sell-low micro-whipsaws
    const isRegularDrift = deltaDriftPct >= rehedgeDriftPct
      && netDeltaNavPct >= rehedgeMinNavDeltaPct
      && Math.abs(netDeltaSui) >= rehedgeMinSui;
    const isUrgentDrift = deltaDriftPct >= rehedgeUrgentDriftPct
      && netDeltaNavPct >= Math.max(rehedgeMinNavDeltaPct, 10.0)
      && Math.abs(netDeltaSui) >= rehedgeMinSui;
    // Urgent HF rehedge ONLY applies when netDeltaSui < 0 (repaying SUI debt RAISES HF).
    // When netDeltaSui > 0, borrowing more SUI lowers HF and can abort with EHealthFactorTooLow (114).
    const isUrgentHfRecoveryViaRehedge = Number.isFinite(currentHf)
      && currentHf < rehedgeUrgentHf
      && netDeltaSui <= -rehedgeMinSui;

    const wantsDeltaAction = !shouldEmergencyDeleverage
      && hasPosition
      && (isRegularDrift || isUrgentDrift || isUrgentHfRecoveryViaRehedge);
    const rehedgeWouldBreachHf = netDeltaSui > 0
      && Number.isFinite(projectedPostRehedgeHf)
      && projectedPostRehedgeHf < hfSafeFloor;
    const hfNeedsRebalanceReset = !shouldEmergencyDeleverage
      && hasPosition
      && Number.isFinite(currentHf)
      && currentHf < hfSafeFloor
      && (!Number.isFinite(projectedPostRehedgeHf) || projectedPostRehedgeHf < hfSafeFloor);

    const shouldRebalanceForHf = (wantsDeltaAction && rehedgeWouldBreachHf) || hfNeedsRebalanceReset;
    const shouldRebalance = !shouldEmergencyDeleverage && hasPosition && (isRangeRebalanceNeeded || shouldRebalanceForHf);
    const isUrgentRehedge = !shouldRebalance && wantsDeltaAction && (isUrgentDrift || isUrgentHfRecoveryViaRehedge);
    const shouldRehedge = !shouldRebalance && wantsDeltaAction;

    const collWeight = navUsd > 0 ? naviPos.usdcCollateral / navUsd : 0.6667;
    const debtWeight = navUsd > 0 ? debtUsd / navUsd : 0.3333;
    const lpWeight = navUsd > 0 ? lpValueUsd / navUsd : 0.6667;
    const naviCarryApyPct = (naviRates.usdc.supplyApyPct * collWeight) - (naviRates.sui.borrowApyPct * debtWeight);

    // Extract feeType from vault Move type `...::dn_turbos::DnTurbosVault<Quote, Base, Fee>`
    const feeTypeMatch = obj?.type?.match(/DnTurbosVault<[^,]+,\s*[^,]+,\s*([^>]+)>/);
    const feeType = feeTypeMatch ? feeTypeMatch[1].trim() : (pool?.feeType || getDnTurbosVaultConfig().feeType);

    return {
      vaultId,
      packageId: obj.type?.split('::')[0] || getDnTurbosVaultConfig().packageId,
      dex: 'turbos',
      mode: 'DELTA_NEUTRAL_NAVI',
      version: Number(core.version || 2),
      paused: Boolean(core.paused),
      turbosPoolId,
      turbosPositionsId,
      turbosVersionedId,
      feeType,
      naviAccountOwner,
      hasPosition,
      positionId: positionNftId,
      innerPositionId,
      positionLiquidity: positionLiquidity.toString(),
      innerPosition: innerPosJson ? {
        nftId: positionNftId,
        positionId: innerPositionId,
        poolId: turbosPoolId,
        lowerTick,
        upperTick,
        liquidity: positionLiquidity.toString(),
        tokensOwedA: String(innerPosJson.tokens_owed_a ?? '0'),
        tokensOwedB: String(innerPosJson.tokens_owed_b ?? '0'),
        feeGrowthInsideA: String(innerPosJson.fee_growth_inside_a ?? '0'),
        feeGrowthInsideB: String(innerPosJson.fee_growth_inside_b ?? '0')
      } : null,
      lowerTick,
      upperTick,
      rangeMetrics,
      currentPrice,
      totalShares: totalShares.toString(),
      navUsd: Math.round(navUsd * 10000) / 10000,
      navPerShareUsd: Math.round(navPerShareUsd * 1000000) / 1000000,
      grossAssetsUsd: Math.round(grossAssetsUsd * 10000) / 10000,
      maxTvlUsdc,
      targetLtvBps,
      performanceFeeBps: Number(core.performance_fee_bps || 1000),
      operatorEpoch: Number(core.operator_epoch || 1),
      rehedgeCount: Number(j.rehedge_count || 0),
      rebalanceCount: Number(j.rebalance_count || 0),
      legs: {
        naviUsdcCollateral: Math.round(naviPos.usdcCollateral * 10000) / 10000,
        naviSuiDebt: Math.round(shortSui * 10000) / 10000,
        naviDebtUsd: Math.round(debtUsd * 10000) / 10000,
        lpUsdc: Math.round(lpUsdc * 10000) / 10000,
        lpSui: Math.round(lpSui * 10000) / 10000,
        lpValueUsd: Math.round(lpValueUsd * 10000) / 10000,
        idleUsdc: Math.round(idleUsdc * 10000) / 10000,
        idleSui: Math.round(idleSui * 10000) / 10000,
        accruedFeeUsdc: Math.round(accruedFeeUsdc * 10000) / 10000,
        accruedFeeSui: Math.round(accruedFeeSui * 10000) / 10000
      },
      delta: {
        spotSui: Math.round(totalSpotSui * 10000) / 10000,
        shortSui: Math.round(shortSui * 10000) / 10000,
        netDeltaSui: Math.round(netDeltaSui * 10000) / 10000,
        netDeltaUsd: Math.round(netDeltaUsd * 10000) / 10000,
        netDeltaNavPct: Math.round(netDeltaNavPct * 100) / 100,
        deltaDriftPct: Math.round(deltaDriftPct * 100) / 100
      },
      health: {
        healthFactor: Number.isFinite(naviPos.healthFactor) ? Math.round(naviPos.healthFactor * 1000) / 1000 : null,
        projectedPostRehedgeHf: Number.isFinite(projectedPostRehedgeHf) ? Math.round(projectedPostRehedgeHf * 1000) / 1000 : null,
        healthFactorRay: naviPos.healthFactorRay,
        minHealthFactor: minHf,
        emergencyHfThreshold: emergencyHf,
        isCritical: shouldEmergencyDeleverage
      },
      naviRates: {
        usdcSupplyApyPct: naviRates.usdc.supplyApyPct,
        suiBorrowApyPct: naviRates.sui.borrowApyPct,
        netCarryApyPct: Math.round(naviCarryApyPct * 100) / 100,
        lpWeight: Math.round(lpWeight * 1000) / 1000
      },
      actions: {
        shouldEmergencyDeleverage,
        shouldRebalance,
        isRangeRebalanceNeeded,
        shouldRebalanceForHf,
        rehedgeWouldBreachHf,
        shouldRehedge,
        isUrgentRehedge
      },
      rehedgeConfig: {
        targetBandWidthPct,
        rangeDriftThresholdPct,
        rebalanceConfirmMinutes,
        driftPct: rehedgeDriftPct,
        minNavDeltaPct: rehedgeMinNavDeltaPct,
        minSui: rehedgeMinSui,
        urgentDriftPct: rehedgeUrgentDriftPct,
        urgentHf: rehedgeUrgentHf,
        cooldownMinutes: rehedgeCooldownMinutes,
        confirmMinutes: rehedgeConfirmMinutes,
        urgentCooldownMinutes: rehedgeUrgentCooldownMinutes
      },
      pool
    };
  }

  /**
   * Builds PTB for `dn_turbos::create_vault<USDC, SUI, FEE500BPS>` and transfers caps.
   */
  buildCreateVaultTx({
    sender,
    adminRecipient = sender,
    operatorRecipient = sender,
    maxTvlUsdc = 500,
    performanceFeeBps = 1000,
    feeTreasury = SUI_CONFIG.feeTreasuryAddress,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, turbosPoolId, feeType });
    const tx = new Transaction();
    tx.setSender(sender);

    const maxTvlRaw = BigInt(Math.round(Number(maxTvlUsdc) * 1e6));
    const [adminCap, operatorCap] = tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::create_vault`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.pure.u8(p.navi.assets.USDC.assetId),
        tx.pure.u8(p.navi.assets.SUI.assetId),
        tx.pure.u8(p.navi.assets.USDC.oracleId),
        tx.pure.u8(p.navi.assets.SUI.oracleId),
        tx.pure.u8(p.navi.assets.USDC.decimals),
        tx.pure.u8(p.navi.assets.SUI.decimals),
        tx.pure.u64(maxTvlRaw),
        tx.pure.u64(performanceFeeBps),
        tx.pure.address(feeTreasury)
      ]
    });
    tx.transferObjects([adminCap], tx.pure.address(adminRecipient));
    tx.transferObjects([operatorCap], tx.pure.address(operatorRecipient));
    return tx;
  }

  /**
   * Builds PTB for `dn_turbos::open_initial_position<USDC, SUI, FEE500BPS>` (Operator seed + first Turbos range).
   */
  async buildOpenInitialPositionTx({
    sender,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    operatorCapId = getDnTurbosVaultConfig().operatorCapId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    lowerTick,
    upperTick,
    seedUsdcAmount,
    minSharesOut = 1n,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, turbosPoolId, feeType });
    const tx = new Transaction();
    tx.setSender(sender);

    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    const seedRaw = BigInt(Math.round(Number(seedUsdcAmount) * 1e6));
    const seedCoin = coinWithBalance({ type: p.quoteCoinType, balance: seedRaw });

    const [share] = tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::open_initial_position`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(operatorCapId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x5'),
        tx.object('0x6'),
        tx.pure.u32(tickToU32(lowerTick)),
        tx.pure.u32(tickToU32(upperTick)),
        seedCoin,
        tx.pure.u64(BigInt(minSharesOut))
      ]
    });
    tx.transferObjects([share], tx.pure.address(sender));
    return tx;
  }

  /**
   * Builds permissionless user PTB for `dn_turbos::deposit_usdc<USDC, SUI, FEE500BPS>`.
   */
  async buildDepositUsdcTx({
    userAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    amountUsdc,
    slippagePct = 1.0,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const depositRaw = BigInt(Math.round(Number(amountUsdc) * 1e6));
    if (depositRaw < 1_000_000n) {
      throw new Error('Minimum Delta-Neutral deposit is 1.00 USDC');
    }

    const snap = await this.getVaultSnapshot(vaultId);
    if (!snap || !snap.hasPosition) {
      throw new Error('Turbos Delta-Neutral vault is not initialized with an active position yet');
    }

    const p = this._resolvePackages({
      packageId,
      callPackageId,
      turbosPoolId: snap.turbosPoolId || turbosPoolId,
      turbosPositionsId: snap.turbosPositionsId,
      turbosVersionedId: snap.turbosVersionedId,
      feeType: snap.feeType || feeType
    });

    const totalShares = BigInt(snap.totalShares || '0');
    const estShares = (totalShares > 0n && snap.navUsd > 0)
      ? BigInt(Math.floor((Number(amountUsdc) / snap.navUsd) * Number(totalShares)))
      : depositRaw;
    const slipFactor = Math.max(0.5, 1 - Number(slippagePct) / 100);
    const minSharesOut = BigInt(Math.max(1, Math.floor(Number(estShares) * slipFactor)));

    const tx = new Transaction();
    tx.setSender(userAddress);
    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    const depCoin = coinWithBalance({ type: p.quoteCoinType, balance: depositRaw });
    const [share] = tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::deposit_usdc`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x5'),
        tx.object('0x6'),
        depCoin,
        tx.pure.u64(minSharesOut)
      ]
    });
    tx.transferObjects([share], tx.pure.address(userAddress));

    return {
      tx,
      requiresOperatorCosign: false,
      summary: {
        action: 'dn_deposit_usdc',
        dex: 'turbos',
        vaultKey: 'dn_turbos005',
        vaultId,
        depositUsdc: Number(amountUsdc),
        estSharesOut: estShares.toString(),
        minSharesOut: minSharesOut.toString(),
        navPerShareUsd: snap.navPerShareUsd,
        healthFactorBefore: snap.health.healthFactor
      },
      steps: [
        'Refresh NAVI SUI & USDC oracle feeds (update_single_price_v3)',
        'Deposit ~67% USDC as NAVI collateral & borrow matching SUI at ~50% LTV (zero swap)',
        'Pair borrowed SUI + remaining USDC into Turbos CLMM & mint DnVaultShare'
      ]
    };
  }

  /**
   * Builds permissionless user PTB for `dn_turbos::withdraw_usdc<USDC, SUI, FEE500BPS>`.
   */
  async buildWithdrawUsdcTx({
    userAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    sharePct = 100,
    sharesToBurn = null,
    slippagePct = 1.0,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const [snap, userShares] = await Promise.all([
      this.getVaultSnapshot(vaultId),
      this.listUserShares(userAddress, vaultId)
    ]);
    if (!snap || !snap.hasPosition) {
      throw new Error('Turbos Delta-Neutral vault is not initialized');
    }
    if (userShares.length === 0) {
      throw new Error('No DnVaultShare objects found in connected wallet for this vault');
    }

    const p = this._resolvePackages({
      packageId,
      callPackageId,
      turbosPoolId: snap.turbosPoolId || turbosPoolId,
      turbosPositionsId: snap.turbosPositionsId,
      turbosVersionedId: snap.turbosVersionedId,
      feeType: snap.feeType || feeType
    });

    const totalOwned = userShares.reduce((acc, s) => acc + BigInt(s.shares), 0n);
    let burnAmount = sharesToBurn !== null
      ? BigInt(sharesToBurn)
      : (totalOwned * BigInt(Math.round(Math.max(1, Math.min(100, Number(sharePct))) * 100))) / 10_000n;
    if (burnAmount > totalOwned) burnAmount = totalOwned;
    if (burnAmount <= 0n) throw new Error('Withdrawal share amount must be > 0');

    const totalShares = BigInt(snap.totalShares || '1');
    const estUsdcOut = totalShares > 0n ? (Number(burnAmount) / Number(totalShares)) * snap.navUsd : 0;
    const minUsdcOutRaw = BigInt(Math.max(1, Math.floor(estUsdcOut * (1 - Number(slippagePct) / 100) * 1e6)));

    const tx = new Transaction();
    tx.setSender(userAddress);
    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    const primaryShare = tx.object(userShares[0].objectId);
    for (let i = 1; i < userShares.length; i++) {
      tx.moveCall({
        target: `${p.callPackageId}::dn_core::join_share`,
        typeArguments: [p.quoteCoinType, p.baseCoinType],
        arguments: [primaryShare, tx.object(userShares[i].objectId)]
      });
    }

    let redeemShareArg = primaryShare;
    if (burnAmount < totalOwned) {
      [redeemShareArg] = tx.moveCall({
        target: `${p.callPackageId}::dn_core::split_share`,
        typeArguments: [p.quoteCoinType, p.baseCoinType],
        arguments: [primaryShare, tx.pure.u64(burnAmount)]
      });
    }

    const [usdcOut] = tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::withdraw_usdc`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x5'),
        tx.object('0x6'),
        redeemShareArg,
        tx.pure.u64(minUsdcOutRaw)
      ]
    });
    tx.transferObjects([usdcOut], tx.pure.address(userAddress));

    return {
      tx,
      requiresOperatorCosign: false,
      summary: {
        action: 'dn_withdraw_usdc',
        dex: 'turbos',
        vaultKey: 'dn_turbos005',
        vaultId,
        sharesBurned: burnAmount.toString(),
        totalOwnedShares: totalOwned.toString(),
        estUsdcOut: Math.round(estUsdcOut * 10000) / 10000,
        minUsdcOut: Number(minUsdcOutRaw) / 1e6,
        healthFactorBefore: snap.health.healthFactor
      },
      steps: [
        'Refresh NAVI SUI & USDC oracle feeds (update_single_price_v3)',
        'Remove pro-rata Turbos LP, repay pro-rata NAVI SUI debt, withdraw pro-rata NAVI USDC collateral',
        'Settle any delta difference atomically via Turbos flash_swap & return pure USDC'
      ]
    };
  }

  /**
   * Builds Operator PTB for `dn_turbos::rehedge_delta<USDC, SUI, FEE500BPS>`.
   */
  async buildRehedgeDeltaTx({
    operatorAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    operatorCapId = getDnTurbosVaultConfig().operatorCapId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, turbosPoolId, feeType });
    const tx = new Transaction();
    tx.setSender(operatorAddress);
    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::rehedge_delta`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(operatorCapId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x5'),
        tx.object('0x6')
      ]
    });
    return tx;
  }

  /**
   * Builds Operator PTB for `collect_turbos_reward` (all pool rewarder indices) + atomic `dn_turbos::rebalance_range`.
   */
  async buildRebalanceRangeTx({
    operatorAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    operatorCapId = getDnTurbosVaultConfig().operatorCapId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    newLowerTick = null,
    newUpperTick = null,
    targetLpQuoteRaw = null,
    bandWidthPct = SUI_CONFIG.dnVault?.targetBandWidthPct || 22,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const snap = await this.getVaultSnapshot(vaultId);
    if (!snap) throw new Error('Unable to fetch Turbos DN vault snapshot');

    const p = this._resolvePackages({
      packageId,
      callPackageId,
      turbosPoolId: snap.turbosPoolId || turbosPoolId,
      turbosPositionsId: snap.turbosPositionsId,
      turbosVersionedId: snap.turbosVersionedId,
      feeType: snap.feeType || feeType
    });

    let lt = newLowerTick;
    let ut = newUpperTick;
    if (lt === null || ut === null) {
      const range = computeTargetTickRange(
        snap.currentPrice,
        bandWidthPct,
        snap.pool?.tickSpacing || 10,
        9,
        6,
        true
      );
      lt = range.lowerTick;
      ut = range.upperTick;
    }

    const l = (snap.targetLtvBps || 5000) / 10_000;
    const lpFrac = (l / (l + 1)) * 0.99;
    const lpQuoteRaw = targetLpQuoteRaw !== null
      ? BigInt(targetLpQuoteRaw)
      : BigInt(Math.max(100_000, Math.floor(snap.navUsd * lpFrac * 1e6)));

    const tx = new Transaction();
    tx.setSender(operatorAddress);
    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    // Collect EVERY configured Turbos rewarder (including ended campaigns) before burning the old NFT
    // so `turbos_clmm::position_manager::burn` cleanliness invariant always passes!
    const rewarderDetails = Array.isArray(snap.pool?.rewarderDetails) ? snap.pool.rewarderDetails : [];
    const rewardCoins = [];
    for (const r of rewarderDetails) {
      if (!r?.vault || !r?.coinType) continue;
      rewardCoins.push(r.coinType);
      tx.moveCall({
        target: `${p.callPackageId}::dn_turbos::collect_turbos_reward`,
        typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType, r.coinType],
        arguments: [
          tx.object(vaultId),
          tx.object(operatorCapId),
          tx.object(p.turbosPoolId),
          tx.object(p.turbosPositionsId),
          tx.object(p.turbosVersionedId),
          tx.object(r.vault),
          tx.pure.u64(BigInt(r.index ?? 0)),
          tx.object('0x6')
        ]
      });
    }

    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::rebalance_range`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(operatorCapId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x5'),
        tx.object('0x6'),
        tx.pure.u32(tickToU32(lt)),
        tx.pure.u32(tickToU32(ut)),
        tx.pure.u64(lpQuoteRaw)
      ]
    });
    return { tx, lowerTick: lt, upperTick: ut, targetLpQuoteRaw: lpQuoteRaw.toString(), rewardCoins };
  }

  /**
   * Builds permissionless PTB for `dn_turbos::emergency_deleverage<USDC, SUI, FEE500BPS>` (when HF < 1.25).
   */
  async buildEmergencyDeleverageTx({
    callerAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    deleverageBps = 5000,
    includePythVaa = false,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, turbosPoolId, feeType });
    const tx = new Transaction();
    tx.setSender(callerAddress);
    await this.naviService.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa });

    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::emergency_deleverage`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x6'),
        tx.pure.u64(BigInt(deleverageBps))
      ]
    });
    return tx;
  }

  /**
   * Builds permissionless PTB for `dn_turbos::harvest_and_supply_fees<USDC, SUI, FEE500BPS>`.
   */
  buildHarvestFeesTx({
    callerAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    turbosPoolId = getDnTurbosVaultConfig().turbosPoolId,
    feeType = getDnTurbosVaultConfig().feeType,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, turbosPoolId, feeType });
    const tx = new Transaction();
    tx.setSender(callerAddress);

    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::harvest_and_supply_fees`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(p.turbosPoolId),
        tx.object(p.turbosPositionsId),
        tx.object(p.turbosVersionedId),
        tx.object(p.navi.storageId),
        tx.object(p.navi.priceOracleId),
        tx.object(p.navi.assets.USDC.poolId),
        tx.object(p.navi.assets.SUI.poolId),
        tx.object(p.navi.incentiveV2Id),
        tx.object(p.navi.incentiveV3Id),
        tx.object('0x6')
      ]
    });
    return tx;
  }

  buildMigrateVersionTx({
    adminAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    adminCapId = getDnTurbosVaultConfig().adminCapId,
    feeType = getDnTurbosVaultConfig().feeType,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, feeType });
    const tx = new Transaction();
    tx.setSender(adminAddress);
    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::migrate_version`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [tx.object(vaultId), tx.object(adminCapId)]
    });
    return tx;
  }

  buildSetMaxTvlTx({
    adminAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    adminCapId = getDnTurbosVaultConfig().adminCapId,
    feeType = getDnTurbosVaultConfig().feeType,
    maxTvlUsdc,
    packageId,
    callPackageId
  }) {
    const capNum = Number(maxTvlUsdc);
    if (!Number.isFinite(capNum) || capNum <= 0) {
      throw new Error('maxTvlUsdc must be a positive number');
    }
    const p = this._resolvePackages({ packageId, callPackageId, feeType });
    const tx = new Transaction();
    tx.setSender(adminAddress);
    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::set_max_tvl_quote`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(adminCapId),
        tx.pure.u64(BigInt(Math.round(capNum * 1e6)))
      ]
    });
    return tx;
  }

  buildSetPausedTx({
    adminAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    adminCapId = getDnTurbosVaultConfig().adminCapId,
    feeType = getDnTurbosVaultConfig().feeType,
    paused,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, feeType });
    const tx = new Transaction();
    tx.setSender(adminAddress);
    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::set_paused`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(adminCapId),
        tx.pure.bool(Boolean(paused))
      ]
    });
    return tx;
  }

  buildClaimProtocolFeesTx({
    adminAddress,
    vaultId = getDnTurbosVaultConfig().vaultObjectId,
    adminCapId = getDnTurbosVaultConfig().adminCapId,
    feeType = getDnTurbosVaultConfig().feeType,
    packageId,
    callPackageId
  }) {
    const p = this._resolvePackages({ packageId, callPackageId, feeType });
    const tx = new Transaction();
    tx.setSender(adminAddress);
    tx.moveCall({
      target: `${p.callPackageId}::dn_turbos::claim_protocol_fees`,
      typeArguments: [p.quoteCoinType, p.baseCoinType, p.feeType],
      arguments: [
        tx.object(vaultId),
        tx.object(adminCapId)
      ]
    });
    return tx;
  }
}

export const defaultDnTurbosVaultBuilder = new DnTurbosVaultPtbBuilder();
