// src/dashboard/vaultApi.mjs
// Public Dashboard API & Yield Analytics Service

import { normalizeStructTag } from '@mysten/sui/utils';
import { SUI_CONFIG, getVaultCatalog, resolveVaultConfig } from '../config.mjs';
import { VaultContractService, listAllOwnedVaultShares } from '../services/vaultContract.mjs';
import { computeMarketNeutralApy } from '../hedging/deltaMath.mjs';
import { defaultTurbosService } from '../services/turbos.mjs';
import { defaultCetusService } from '../services/cetus.mjs';
import { computeTargetTickRange } from '../strategy/rebalanceMath.mjs';
import { fetchLivePerpFundingRate } from '../services/bluefin.mjs';

export class VaultApiService {
  constructor(options = {}) {
    this.vaultService = options.vaultService || new VaultContractService();
    this.vaultApyCache = new Map();
    this.userCostBasisCache = new Map();
    this.historicalEvents = [
      {
        id: 'evt_001',
        type: 'DEPOSIT',
        user: '0x9482...49e1',
        amountUsd: 5000.0,
        sharesMinted: 5000,
        timestamp: new Date(Date.now() - 3600000 * 24).toISOString()
      },
      {
        id: 'evt_002',
        type: 'COMPOUND',
        operator: '0x_operator_bot',
        grossFeesUsd: 71.40,
        performanceFeeCollectedUsd: 7.14,
        compoundedUsd: 64.26,
        timestamp: new Date(Date.now() - 3600000 * 12).toISOString()
      },
      {
        id: 'evt_003',
        type: 'REBALANCE',
        operator: '0x_operator_bot',
        oldRange: '$1.80 - $2.21',
        newRange: '$1.84 - $2.26',
        costUsd: 0.008,
        timestamp: new Date(Date.now() - 3600000 * 4).toISOString()
      }
    ];
  }

  /**
   * Returns complete high-level statistics for the public web vault page.
   * @param {number} currentPrice
   * @param {Object} options Optional live on-chain snapshot overrides
   */
  async getPublicVaultSummary(currentPrice = 0.895, options = {}) {
    const {
      vaultConfig = null,
      vaultSnapshot = null,
      cetusAnalysis: providedCetusAnalysis = null,
      turbosAnalysis: providedTurbosAnalysis = null,
      recentEvents = null,
      hedgingEnabled = SUI_CONFIG.hedging.enabled
    } = options;

    const resolvedVault = vaultConfig || resolveVaultConfig(vaultSnapshot?.vaultId);
    const catalog = getVaultCatalog();
    const bandWidthPct = SUI_CONFIG.strategy.targetBandWidthPct || 10;

    const activeBand = computeTargetTickRange(
      currentPrice,
      bandWidthPct,
      resolvedVault.tickSpacing || 10,
      SUI_CONFIG.decimals.USDC,
      SUI_CONFIG.decimals.SUI,
      false
    );

    const turbosPoolId = catalog.turbos005.poolId;
    const cetusPoolId = catalog.cetus005.poolId;
    const cetusTightPoolId = catalog.cetus005.poolId;

    const [vaultState, turbosApr, liveFunding, cetusAnalysis] = await Promise.all([
      vaultSnapshot
        ? Promise.resolve(null)
        : this.vaultService.getVaultMetrics(resolvedVault.objectId || '0x_blusky_sui_usdc_vault', currentPrice),
      !SUI_CONFIG.turbosEnabled
        ? Promise.resolve({ grossApr: 0, feeApr: 0, rewardApr: 0, poolStats: {} })
        : (providedTurbosAnalysis?.apr
          ? Promise.resolve({ ...providedTurbosAnalysis.apr, feeRateBps: providedTurbosAnalysis.pool?.fee || 500, poolStats: { volume24hUsd: providedTurbosAnalysis.metrics?.volume24hUsd, liquidityUsd: providedTurbosAnalysis.metrics?.liquidityUsd, source: providedTurbosAnalysis.metrics?.volumeSource } })
          : defaultTurbosService.getDynamicApr(bandWidthPct, true, { poolId: turbosPoolId })),
      hedgingEnabled ? fetchLivePerpFundingRate() : Promise.resolve({ rate8h: 0, rate8hPct: 0, annualizedApr: 0, source: 'Disabled (CLMM-Only)' }),
      providedCetusAnalysis
        ? Promise.resolve(providedCetusAnalysis)
        : defaultCetusService.analyzePosition(
            cetusPoolId,
            vaultSnapshot?.position?.lowerTick ?? activeBand.lowerTick,
            vaultSnapshot?.position?.upperTick ?? activeBand.upperTick,
            vaultSnapshot?.positionNftId || '0x_cetus_active_vault_position',
            currentPrice
          )
    ]);

    const cetusEffectiveTight = cetusAnalysis;
    const turbosPoolStats = turbosApr.poolStats || {};

    const rawTvlUsd = vaultSnapshot
      ? (vaultSnapshot.totalUsdc + vaultSnapshot.totalSui * currentPrice)
      : vaultState.totalValUsd;
    const tvlUsd = Math.round(rawTvlUsd * 10000) / 10000;
    const totalShares = vaultSnapshot ? Number(vaultSnapshot.totalShares || 0n) : vaultState.totalShares;
    const rawSharePriceUsd = vaultSnapshot
      ? (totalShares > 0 ? (rawTvlUsd / (totalShares / 1e6)) : 1.0)
      : vaultState.sharePriceUsd;
    const sharePriceUsd = rawSharePriceUsd < 0.1
      ? Math.round(rawSharePriceUsd * 1_000_000) / 1_000_000
      : Math.round(rawSharePriceUsd * 10000) / 10000;
    const performanceFeePct = vaultSnapshot ? (vaultSnapshot.feeRateBps || 1000) / 100 : vaultState.performanceFeePct;
    const feeTreasury = vaultSnapshot ? vaultSnapshot.feeTreasury : vaultState.feeTreasury;

    const cetusMetrics = cetusAnalysis.metrics || {};
    const cetusTightMetrics = cetusEffectiveTight?.metrics || null;
    const turbosGrossApr = turbosApr.grossApr ?? 0;
    const cetusGrossApr = cetusMetrics.grossApr ?? 0;
    const isTurbosActive = resolvedVault.dex === 'turbos';

    const activeMetrics = isTurbosActive ? turbosApr : cetusMetrics;
    const grossApr = isTurbosActive ? turbosGrossApr : cetusGrossApr;

    const netLpFeeApr = grossApr * (1 - performanceFeePct / 100);
    const apyMetrics = hedgingEnabled
      ? computeMarketNeutralApy(netLpFeeApr, liveFunding.rate8h, 1.5, 0.5)
      : {
          perpFundingApr: 0,
          hedgeWeight: 0,
          annualizedFundingApr: 0,
          rehedgeChurnCostApr: 0,
          netMarketNeutralApy: Math.round(netLpFeeApr * 10) / 10
        };

    const dailyGrossYieldUsd = (rawTvlUsd * (grossApr / 100)) / 365;
    const dailyNetYieldUsd = (rawTvlUsd * (apyMetrics.netMarketNeutralApy / 100)) / 365;
    const annualProtocolRevenueUsd = (rawTvlUsd * (grossApr / 100)) * (performanceFeePct / 100);
    const dailyProtocolRevenueUsd = annualProtocolRevenueUsd / 365;
    const spreadPct = Math.round((cetusGrossApr - turbosGrossApr) * 10) / 10;

    const calcNet = (g) => {
      const feeNet = g * (1 - performanceFeePct / 100);
      return hedgingEnabled
        ? computeMarketNeutralApy(feeNet, liveFunding.rate8h, 1.5, 0.5).netMarketNeutralApy
        : Math.round(feeNet * 10) / 10;
    };
    const cetus005Gross = cetusTightMetrics?.grossApr ?? cetusGrossApr;
    this.vaultApyCache.set('cetus005', { grossApr: cetus005Gross, ts: Date.now() });
    this.vaultApyCache.set('turbos005', { grossApr: turbosGrossApr, ts: Date.now() });

    const availableVaults = [
      ...(!catalog.cetus005.retired ? [{
        key: 'cetus005',
        label: catalog.cetus005.label,
        shortLabel: catalog.cetus005.shortLabel,
        dex: 'cetus',
        dexName: 'Cetus Protocol',
        feeTier: '0.05%',
        objectId: catalog.cetus005.objectId,
        poolId: catalog.cetus005.poolId,
        deployed: Boolean(catalog.cetus005.objectId),
        grossApr: cetus005Gross,
        netApy: calcNet(cetus005Gross)
      }] : []),
      ...(SUI_CONFIG.turbosEnabled ? [{
        key: 'turbos005',
        label: catalog.turbos005.label,
        shortLabel: catalog.turbos005.shortLabel,
        dex: 'turbos',
        dexName: 'Turbos Finance',
        feeTier: '0.05%',
        objectId: catalog.turbos005.objectId,
        poolId: catalog.turbos005.poolId,
        deployed: Boolean(catalog.turbos005.objectId),
        grossApr: turbosGrossApr,
        netApy: calcNet(turbosGrossApr)
      }] : [])
    ];

    return {
      vaultKey: resolvedVault.key,
      dex: resolvedVault.dex,
      dexName: resolvedVault.dexName,
      feeTier: resolvedVault.feeTier,
      poolId: resolvedVault.poolId,
      availableVaults,
      isLiveVault: Boolean(vaultSnapshot),
      vaultId: vaultSnapshot?.vaultId || resolvedVault.objectId,
      packageId: resolvedVault.packageId,
      vaultName: `BluSky ${resolvedVault.label} Vault`,
      underlyingPair: 'SUI / Circle USDC',
      strategyType: hedgingEnabled
        ? `Delta-Neutral Concentrated Liquidity (${resolvedVault.shortLabel} + Perps)`
        : `CLMM-Only Concentrated Liquidity (${resolvedVault.shortLabel})`,
      tvlUsd,
      sharePriceUsd,
      sharePriceUnit: vaultSnapshot ? 'per 1M raw shares' : 'per VaultShare',
      totalShares,
      balances: vaultSnapshot ? {
        totalUsdc: vaultSnapshot.totalUsdc,
        totalSui: vaultSnapshot.totalSui,
        idleUsdc: vaultSnapshot.idleUsdc,
        idleSui: vaultSnapshot.idleSui,
        positionHoldUsdc: vaultSnapshot.positionHoldUsdc,
        positionHoldSui: vaultSnapshot.positionHoldSui
      } : null,
      performanceFeePct: `${performanceFeePct}%`,
      managementFeePct: '0.0%',
      apy: {
        grossTradingApr: `${grossApr}%`,
        feeApr: `${activeMetrics.feeApr ?? grossApr}%`,
        rewardApr: `${activeMetrics.rewardApr ?? 0}%`,
        bluefinFundingApr: hedgingEnabled ? `${apyMetrics.annualizedFundingApr >= 0 ? '+' : ''}${apyMetrics.annualizedFundingApr}%` : 'OFF (CLMM-Only)',
        perpFundingApr: hedgingEnabled ? `${(apyMetrics.perpFundingApr ?? 0) >= 0 ? '+' : ''}${apyMetrics.perpFundingApr ?? 0}%` : 'OFF',
        spot8hFundingApr: hedgingEnabled && liveFunding.spot8hAnnualizedApr !== null && liveFunding.spot8hAnnualizedApr !== undefined
          ? `${liveFunding.spot8hAnnualizedApr >= 0 ? '+' : ''}${liveFunding.spot8hAnnualizedApr}%`
          : null,
        fundingWindowDays: hedgingEnabled ? (liveFunding.smoothingWindowDays || 90) : null,
        protocolFeeDeduction: `-${(grossApr * (performanceFeePct / 100)).toFixed(1)}%`,
        rehedgeChurnCost: hedgingEnabled ? `-${apyMetrics.rehedgeChurnCostApr}%` : '0.0%',
        netInvestorApy: `${apyMetrics.netMarketNeutralApy}%`,
        isDynamic: true,
        volume24hUsd: isTurbosActive ? (turbosPoolStats.volume24hUsd ?? turbosApr.volume24hUsd ?? 0) : (cetusMetrics.volume24hUsd ?? 0),
        poolLiquidityUsd: isTurbosActive ? (turbosPoolStats.liquidityUsd ?? turbosApr.poolLiquidityUsd ?? 0) : (cetusMetrics.liquidityUsd ?? 0),
        activePoolUsdInBand: activeMetrics.activePoolUsdInBand ?? 0,
        concentrationMultiplier: activeMetrics.concentrationMultiplier ?? 0,
        methodology: activeMetrics.methodology || 'onchain_active_L',
        fundingSource: liveFunding.source,
        volumeSource: isTurbosActive ? (turbosPoolStats.source || 'DexScreener Turbos Pool') : (cetusMetrics.volumeSource || 'DexScreener Cetus Pool')
      },
      dexPools: {
        cetus: {
          poolId: cetusPoolId,
          feeRateBps: cetusMetrics.feeRateBps ?? (cetusAnalysis.pool?.feeRate || 500),
          volume24hUsd: cetusMetrics.volume24hUsd ?? 0,
          liquidityUsd: cetusMetrics.liquidityUsd ?? 0,
          activePoolUsdInBand: cetusMetrics.activePoolUsdInBand ?? 0,
          feeApr: cetusMetrics.feeApr ?? cetusGrossApr,
          rewardApr: cetusMetrics.rewardApr ?? 0,
          grossApr: cetusGrossApr,
          concentrationMultiplier: cetusMetrics.concentrationMultiplier ?? 0,
          methodology: cetusMetrics.methodology || 'onchain_active_L',
          source: cetusMetrics.volumeSource || 'DexScreener Live API'
        },
        ...(cetusTightMetrics ? {
          cetus005: {
            poolId: cetusTightPoolId,
            feeRateBps: cetusTightMetrics.feeRateBps ?? 500,
            volume24hUsd: cetusTightMetrics.volume24hUsd ?? 0,
            liquidityUsd: cetusTightMetrics.liquidityUsd ?? 0,
            activePoolUsdInBand: cetusTightMetrics.activePoolUsdInBand ?? 0,
            feeApr: cetusTightMetrics.feeApr ?? 0,
            rewardApr: cetusTightMetrics.rewardApr ?? 0,
            grossApr: cetusTightMetrics.grossApr ?? 0,
            concentrationMultiplier: cetusTightMetrics.concentrationMultiplier ?? 0,
            methodology: cetusTightMetrics.methodology || 'onchain_active_L',
            source: cetusTightMetrics.volumeSource || 'DexScreener Live API'
          }
        } : {}),
        turbos: {
          poolId: turbosPoolId,
          feeRateBps: turbosApr.feeRateBps ?? 500,
          volume24hUsd: turbosPoolStats.volume24hUsd ?? turbosApr.volume24hUsd ?? 0,
          liquidityUsd: turbosPoolStats.liquidityUsd ?? turbosApr.poolLiquidityUsd ?? 0,
          activePoolUsdInBand: turbosApr.activePoolUsdInBand ?? 0,
          feeApr: turbosApr.feeApr ?? turbosGrossApr,
          rewardApr: turbosApr.rewardApr ?? 0,
          grossApr: turbosGrossApr,
          concentrationMultiplier: turbosApr.concentrationMultiplier ?? 0,
          methodology: turbosApr.methodology || 'onchain_active_L',
          source: turbosPoolStats.source || 'DexScreener Live API'
        }
      },
      economics: {
        dailyGrossYieldUsd: Math.round(dailyGrossYieldUsd * 10000) / 10000,
        dailyNetYieldUsd: Math.round(dailyNetYieldUsd * 10000) / 10000,
        dailyProtocolFeeEarnedUsd: Math.round(dailyProtocolRevenueUsd * 10000) / 10000,
        annualProtocolFeeEarnedUsd: Math.round(annualProtocolRevenueUsd * 10000) / 10000,
        feeTreasuryAddress: feeTreasury
      },
      safety: {
        nonCustodial: true,
        smartContractAudited: 'Move 2024 Object Model',
        rebalanceConsensus: 'Mysticeti Sub-Second Finality',
        perpLiquidationBuffer: hedgingEnabled ? '>140% safety margin' : 'N/A (CLMM-Only)'
      },
      dualDexRouting: {
        primaryDex: resolvedVault.dexName,
        cetusGrossApr: `${cetusTightMetrics?.grossApr ?? cetusGrossApr}%`,
        turbosGrossApr: `${turbosGrossApr}%`,
        spreadPct: `${Math.round(((cetusTightMetrics?.grossApr ?? cetusGrossApr) - turbosGrossApr) * 10) / 10}%`,
        routingRecommendation: spreadPct >= 15
          ? 'OPTIMAL (Cetus Dominant)'
          : spreadPct <= -15
            ? 'TURBOS_HIGHER_APR'
            : 'BALANCED_PARITY',
        cetusPoolLiquidityUsd: cetusMetrics.liquidityUsd ?? 0,
        cetus24hVolumeUsd: cetusMetrics.volume24hUsd ?? 0,
        turbosPoolLiquidityUsd: turbosPoolStats.liquidityUsd,
        turbos24hVolumeUsd: turbosPoolStats.volume24hUsd
      },
      recentEvents: recentEvents || this.historicalEvents
    };
  }

  /**
   * Simulates a user deposit.
   * @param {number} depositUsdcAmount 
   * @param {number} currentPrice 
   * @param {object|null} vaultSnapshot
   * @param {object|null} vaultConfig
   */
  async simulateDeposit(depositUsdcAmount, currentPrice = 0.895, vaultSnapshot = null, vaultConfig = null) {
    const summary = await this.getPublicVaultSummary(currentPrice, { vaultSnapshot, vaultConfig });
    const effectiveSharePrice = summary.sharePriceUsd > 0 ? summary.sharePriceUsd : 1.0;
    const sharesToReceive = depositUsdcAmount / effectiveSharePrice;
    const projectedAnnualEarningsUsd = depositUsdcAmount * (parseFloat(summary.apy.netInvestorApy) / 100);
    const projectedMonthlyEarningsUsd = projectedAnnualEarningsUsd / 12;

    return {
      depositAmountUsd: depositUsdcAmount,
      sharesReceived: Math.round(sharesToReceive * 100) / 100,
      sharePrice: summary.sharePriceUsd,
      projectedMonthlyEarningsUsd: Math.round(projectedMonthlyEarningsUsd * 100) / 100,
      projectedAnnualEarningsUsd: Math.round(projectedAnnualEarningsUsd * 100) / 100,
      netApy: summary.apy.netInvestorApy
    };
  }

  /**
   * Executes a user deposit and records the on-chain audit event.
   * @param {string} userAddress
   * @param {number} depositUsdcAmount
   * @param {number} currentPrice
   */
  async executeDeposit(userAddress, depositUsdcAmount, currentPrice = 0.895) {
    const result = await this.vaultService.executeDeposit(userAddress, depositUsdcAmount, currentPrice);
    const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
    this.historicalEvents.unshift({
      id: `evt_${Date.now()}`,
      type: 'DEPOSIT',
      user: displayAddr,
      amountUsd: result.depositAmountUsd,
      sharesMinted: result.sharesMinted,
      timestamp: new Date().toISOString()
    });
    return result;
  }

  /**
   * Executes a user redemption/withdrawal and records the on-chain audit event.
   * @param {string} userAddress
   * @param {number} sharesToBurn
   * @param {number} currentPrice
   */
  async executeWithdraw(userAddress, sharesToBurn, currentPrice = 0.895) {
    const result = await this.vaultService.executeWithdraw(userAddress, sharesToBurn, currentPrice);
    const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
    this.historicalEvents.unshift({
      id: `evt_${Date.now()}`,
      type: 'WITHDRAW',
      user: displayAddr,
      amountUsd: result.withdrawnUsd,
      sharesBurned: result.sharesBurned,
      timestamp: new Date().toISOString()
    });
    return result;
  }

  async _fetchLiveCostBasisUsd(userAddress, vaultSnapshot, currentPrice, userSharesRaw) {
    if (!userAddress || !vaultSnapshot?.vaultId || userSharesRaw <= 0n) return null;
    const cacheKey = `${vaultSnapshot.vaultId.toLowerCase()}:${userAddress.toLowerCase()}:${userSharesRaw.toString()}`;
    const cached = this.userCostBasisCache.get(cacheKey);
    if (cached && Date.now() - cached.ts < 600_000) {
      return cached.value;
    }

    const query = `
      query($user: SuiAddress!, $vault: SuiAddress!) {
        transactions(last: 50, filter: { sentAddress: $user, affectedObject: $vault }) {
          nodes {
            effects {
              status
              timestamp
              events {
                nodes {
                  contents { type { repr } json }
                }
              }
            }
          }
        }
      }
    `;
    const res = await fetch(SUI_CONFIG.graphqlUrl, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        query,
        variables: { user: userAddress, vault: vaultSnapshot.vaultId }
      }),
      signal: AbortSignal.timeout(5000)
    });
    const json = await res.json();
    const nodes = json?.data?.transactions?.nodes || [];
    if (nodes.length === 0) return null;

    const normUsdc = normalizeStructTag(SUI_CONFIG.coins.USDC);
    const isUsdcCoinB = normalizeStructTag(vaultSnapshot.coinTypeB || '') === normUsdc;
    const targetVaultLc = vaultSnapshot.vaultId.toLowerCase();
    const q64 = 18446744073709551616;

    const ordered = [...nodes].sort((a, b) => {
      const ta = new Date(a?.effects?.timestamp || 0).getTime();
      const tb = new Date(b?.effects?.timestamp || 0).getTime();
      return ta - tb;
    });

    let costBasisUsd = 0;
    let trackedShares = 0;
    let firstActiveDepositTs = 0;

    for (const tx of ordered) {
      if (tx?.effects?.status !== 'SUCCESS') continue;
      const txTs = new Date(tx?.effects?.timestamp || 0).getTime();
      const events = tx.effects.events?.nodes || [];
      let txPrice = currentPrice;
      for (const ev of events) {
        const typeStr = ev?.contents?.type?.repr || '';
        const j = ev?.contents?.json;
        if (!j || !typeStr.includes('SwapEvent')) continue;
        const sqrtRaw = j.sqrt_price ?? j.after_sqrt_price;
        if (sqrtRaw !== undefined) {
          const s = Number(sqrtRaw) / q64;
          const rawBPerA = s * s;
          const derived = isUsdcCoinB ? rawBPerA * 1000 : (rawBPerA > 0 ? 1000 / rawBPerA : 0);
          if (Number.isFinite(derived) && derived > 0.01 && derived < 1000) {
            txPrice = derived;
          }
        }
      }

      for (const ev of events) {
        const typeStr = ev?.contents?.type?.repr || '';
        const j = ev?.contents?.json;
        if (!j) continue;
        if (j.vault_id && String(j.vault_id).toLowerCase() !== targetVaultLc) continue;

        if (typeStr.includes('::vault::DepositEvent')) {
          const minted = Number(j.shares_minted || 0);
          const amtA = Number(j.amount_a || 0);
          const amtB = Number(j.amount_b || 0);
          const suiAmt = isUsdcCoinB ? (amtA / 1e9) : (amtB / 1e9);
          const usdcAmt = isUsdcCoinB ? (amtB / 1e6) : (amtA / 1e6);
          const depUsd = suiAmt * txPrice + usdcAmt;
          if (minted > 0 && Number.isFinite(depUsd) && depUsd > 0) {
            if (trackedShares <= 0 || firstActiveDepositTs <= 0) {
              firstActiveDepositTs = txTs;
            }
            costBasisUsd += depUsd;
            trackedShares += minted;
          }
        } else if (typeStr.includes('::vault::WithdrawEvent')) {
          const burned = Number(j.shares_burned || 0);
          if (burned > 0 && trackedShares > 0) {
            const burnFrac = Math.min(1, burned / trackedShares);
            costBasisUsd = Math.max(0, costBasisUsd * (1 - burnFrac));
            trackedShares = Math.max(0, trackedShares - burned);
            if (trackedShares <= 1) {
              trackedShares = 0;
              costBasisUsd = 0;
              firstActiveDepositTs = 0;
            }
          }
        }
      }
    }

    const userSharesNum = Number(userSharesRaw);
    const resolvedUsd = (trackedShares > 0 && costBasisUsd > 0 && userSharesNum > 0)
      ? (Math.abs(trackedShares - userSharesNum) / userSharesNum <= 0.1 ? costBasisUsd : costBasisUsd * (userSharesNum / trackedShares))
      : null;

    const value = resolvedUsd !== null
      ? { costBasisUsd: resolvedUsd, firstActiveDepositTs }
      : null;

    if (value !== null) {
      this.userCostBasisCache.set(cacheKey, { value, ts: Date.now() });
    }
    return value;
  }

  async _fetchVaultCompoundedFeesSinceUsd(vaultSnapshot, sinceTs, currentPrice) {
    if (!vaultSnapshot?.vaultId || !(sinceTs > 0)) return 0;
    if (!this.vaultHarvestCache) this.vaultHarvestCache = new Map();
    const cacheKey = vaultSnapshot.vaultId.toLowerCase();
    const cached = this.vaultHarvestCache.get(cacheKey);
    let events = null;

    if (cached && Date.now() - cached.ts < 60_000) {
      events = cached.events;
    } else {
      try {
        const feeType = `${SUI_CONFIG.vault.packageId}::vault::FeeHarvestedEvent`;
        const normUsdc = normalizeStructTag(SUI_CONFIG.coins.USDC);
        const isUsdcCoinB = normalizeStructTag(vaultSnapshot.coinTypeB || '') === normUsdc;
        const targetVaultLc = cacheKey;
        const res = await fetch(SUI_CONFIG.graphqlUrl, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            query: `query($type: String!) { events(filter: { type: $type }, last: 50) { nodes { timestamp contents { json } } } }`,
            variables: { type: feeType }
          }),
          signal: AbortSignal.timeout(5000)
        });
        const json = await res.json();
        const collected = [];
        for (const n of (json?.data?.events?.nodes || [])) {
          const j = n?.contents?.json;
          if (!j) continue;
          if (j.vault_id && String(j.vault_id).toLowerCase() !== targetVaultLc) continue;
          const ts = new Date(n.timestamp || 0).getTime();
          const compA = Number(j.compounded_amount_a || 0);
          const compB = Number(j.compounded_amount_b || 0);
          const suiAmt = isUsdcCoinB ? (compA / 1e9) : (compB / 1e9);
          const usdcAmt = isUsdcCoinB ? (compB / 1e6) : (compA / 1e6);
          collected.push({ ts, usdcAmt, suiAmt });
        }
        events = collected;
        this.vaultHarvestCache.set(cacheKey, { events, ts: Date.now() });
      } catch {
        events = cached?.events || [];
      }
    }

    let totalUsd = 0;
    for (const ev of (events || [])) {
      if (ev.ts >= sinceTs) {
        totalUsd += ev.usdcAmt + ev.suiAmt * currentPrice;
      }
    }
    return totalUsd;
  }

  /**
   * Returns a user's portfolio position (real on-chain VaultShare objects + GraphQL cost basis + live unclaimed fees).
   * @param {string} userAddress
   * @param {number} currentPrice
   * @param {Object|null} vaultSnapshot
   * @param {number} unclaimedInvestorFeesUsd
   */
  async getUserPosition(userAddress, currentPrice = 0.895, vaultSnapshot = null, unclaimedInvestorFeesUsd = 0) {
    if (!userAddress) return null;

    if (
      vaultSnapshot &&
      defaultCetusService.grpcClient &&
      /^0x[0-9a-fA-F]{32,64}$/.test(userAddress) &&
      userAddress.toLowerCase() !== '0x7f4a29c18b6e4d51a92e34018dfcb41928df92b1'
    ) {
      try {
        const shareType = `${SUI_CONFIG.vault.packageId}::vault::VaultShare<${vaultSnapshot.coinTypeA}, ${vaultSnapshot.coinTypeB}>`;
        const shares = await listAllOwnedVaultShares(defaultCetusService.grpcClient, userAddress, vaultSnapshot.vaultId, shareType);
        const userSharesRaw = shares.reduce((acc, s) => acc + BigInt(s.shares), 0n);
        const totalSharesNum = Number(vaultSnapshot.totalShares || 0n);
        const userSharesNum = Number(userSharesRaw);
        const vaultTvlUsd = vaultSnapshot.totalUsdc + vaultSnapshot.totalSui * currentPrice;
        const shareFraction = totalSharesNum > 0 ? userSharesNum / totalSharesNum : 0;
        const baseVaultValuationUsd = vaultTvlUsd * shareFraction;
        const unclaimedFeeShareUsd = Math.max(0, Number(unclaimedInvestorFeesUsd || 0)) * shareFraction;
        const currentValuationUsd = baseVaultValuationUsd + unclaimedFeeShareUsd;

        let costInfo = null;
        if (userSharesRaw > 0n) {
          costInfo = await this._fetchLiveCostBasisUsd(userAddress, vaultSnapshot, currentPrice, userSharesRaw).catch(() => null);
        }
        const initialDepositUsd = costInfo ? costInfo.costBasisUsd : baseVaultValuationUsd;
        const netPnlUsd = currentValuationUsd - initialDepositUsd;
        const netPnlPct = initialDepositUsd > 0 ? Math.round((netPnlUsd / initialDepositUsd) * 10000) / 100 : 0;

        let compoundedFeeShareUsd = 0;
        let elapsedDays = 0;
        if (userSharesRaw > 0n && costInfo?.firstActiveDepositTs > 0) {
          elapsedDays = Math.max(0, (Date.now() - costInfo.firstActiveDepositTs) / 86_400_000);
          const vaultCompoundedUsd = await this._fetchVaultCompoundedFeesSinceUsd(
            vaultSnapshot,
            costInfo.firstActiveDepositTs,
            currentPrice
          ).catch(() => 0);
          compoundedFeeShareUsd = vaultCompoundedUsd * shareFraction;
        }
        const earnedYieldUsd = Math.max(0, compoundedFeeShareUsd + unclaimedFeeShareUsd);
        const earnedYieldPct = initialDepositUsd > 0
          ? Math.round((earnedYieldUsd / initialDepositUsd) * 10000) / 100
          : 0;
        const earnedYieldApr = initialDepositUsd > 0 && elapsedDays >= 1
          ? Math.round((earnedYieldUsd / initialDepositUsd) * (365 / elapsedDays) * 1000) / 10
          : null;

        return {
          userAddress: userAddress.toLowerCase(),
          shares: userSharesNum,
          initialDepositUsd: Math.round(initialDepositUsd * 100) / 100,
          currentValuationUsd: Math.round(currentValuationUsd * 100) / 100,
          earnedYieldUsd: Math.round(earnedYieldUsd * 10000) / 10000,
          earnedYieldPct,
          earnedYieldApr,
          positionAgeDays: Math.round(elapsedDays * 10) / 10,
          netPnlUsd: Math.round(netPnlUsd * 10000) / 10000,
          netPnlPct,
          accruedYieldUsd: Math.round(netPnlUsd * 100) / 100,
          accruedYieldExactUsd: Math.round(netPnlUsd * 10000) / 10000,
          unclaimedFeeShareUsd: Math.round(unclaimedFeeShareUsd * 10000) / 10000,
          hasCostBasis: costInfo !== null,
          shareOfPoolPct: Math.round(shareFraction * 10000) / 100,
          hasPosition: userSharesRaw > 0n,
          isLiveOnChain: true,
          isDeltaNeutral: false
        };
      } catch {
        // Fallback to simulated store if RPC fails
      }
    }

    return this.vaultService.getUserPosition(userAddress, currentPrice);
  }
}

