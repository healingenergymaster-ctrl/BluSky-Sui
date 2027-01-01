// src/services/monitor.mjs
// Dual-DEX Continuous Monitoring Daemon & Automated Rebalancing Orchestrator (Cetus + Turbos)

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { SUI_CONFIG, getVaultCatalog, resolveVaultConfig } from '../config.mjs';
import { CetusService } from './cetus.mjs';
import { TurbosService } from './turbos.mjs';
import { WalletManager } from './wallet.mjs';
import { CetusRebalancePtbBuilder } from '../ptb/cetusRebalanceBuilder.mjs';
import { RebalancePtbBuilder } from '../ptb/rebalanceBuilder.mjs';
import { DnVaultPtbBuilder, getDnVaultConfig } from '../ptb/dnVaultBuilder.mjs';
import { DnTurbosVaultPtbBuilder, getDnTurbosVaultConfig } from '../ptb/dnTurbosVaultBuilder.mjs';
import { HedgingEngine } from '../hedging/hedgingEngine.mjs';
import {
  computeTargetTickRange,
  calculateOptimalSwapForRebalance,
  computeCetusFlashSwapAndAddPlan,
  evaluateEconomicViability
} from '../strategy/rebalanceMath.mjs';

export class PositionMonitor {
  constructor(options = {}) {
    this.primaryDex = options.primaryDex || SUI_CONFIG.yieldRouting.primaryDex || 'cetus';
    this.cetusService = options.cetusService || new CetusService();
    this.turbosService = options.turbosService || new TurbosService();
    this.wallet = options.wallet || new WalletManager();

    // PTB Builders for both protocols + On-Chain Delta-Neutral Vaults (Cetus + Turbos)
    this.cetusPtbBuilder = new CetusRebalancePtbBuilder(this.cetusService);
    this.turbosPtbBuilder = new RebalancePtbBuilder(this.turbosService);
    this.dnVaultBuilder = new DnVaultPtbBuilder({ cetusService: this.cetusService });
    this.dnTurbosVaultBuilder = new DnTurbosVaultPtbBuilder({ turbosService: this.turbosService });
    this.dnVaultStatus = null;
    this.dnTurbosVaultStatus = null;
    this.dnVaults = {};
    this.dnTimers = {
      dn_cetus005: { lastRehedgeAt: 0, lastRebalanceAt: 0, lastHarvestAt: 0, rangeDriftSince: 0, rehedgeDriftSince: 0, consecutiveErrors: 0, backoffUntil: 0, lastErrorMessage: null },
      dn_turbos005: { lastRehedgeAt: 0, lastRebalanceAt: 0, lastHarvestAt: 0, rangeDriftSince: 0, rehedgeDriftSince: 0, consecutiveErrors: 0, backoffUntil: 0, lastErrorMessage: null }
    };
    this.clmmDriftTimers = {};
    this.operatorGasStatus = null;
    this.lastOperatorGasCheckAt = 0;

    // Delta-neutral hedging engine (uses operator wallet for live Bluefin Pro auth)
    this.hedgingEngine = options.hedgingEngine || new HedgingEngine({
      turbosService: this.turbosService
    });

    this.isRunning = false;
    this.timer = null;
    this.cycleCount = 0;
    this.history = [];
    this.liveEvents = [];
    this.vaultStatuses = {};
    this.onEvent = options.onEvent || null;
    this.statusFilePath = options.statusFilePath || path.resolve(
      path.dirname(fileURLToPath(import.meta.url)),
      '../../.monitor-status.json'
    );
    try {
      if (fs.existsSync(this.statusFilePath)) {
        const prev = JSON.parse(fs.readFileSync(this.statusFilePath, 'utf8'));
        const cetusPrev = prev?.dnVaults?.dn_cetus005 || prev?.dnVault || null;
        if (cetusPrev?.lastRehedgeAt) this.dnTimers.dn_cetus005.lastRehedgeAt = new Date(cetusPrev.lastRehedgeAt).getTime() || 0;
        if (cetusPrev?.lastRebalanceAt) this.dnTimers.dn_cetus005.lastRebalanceAt = new Date(cetusPrev.lastRebalanceAt).getTime() || 0;
        if (cetusPrev?.lastHarvestAt) this.dnTimers.dn_cetus005.lastHarvestAt = new Date(cetusPrev.lastHarvestAt).getTime() || 0;
        const turbosPrev = prev?.dnVaults?.dn_turbos005 || null;
        if (turbosPrev?.lastRehedgeAt) this.dnTimers.dn_turbos005.lastRehedgeAt = new Date(turbosPrev.lastRehedgeAt).getTime() || 0;
        if (turbosPrev?.lastRebalanceAt) this.dnTimers.dn_turbos005.lastRebalanceAt = new Date(turbosPrev.lastRebalanceAt).getTime() || 0;
        if (turbosPrev?.lastHarvestAt) this.dnTimers.dn_turbos005.lastHarvestAt = new Date(turbosPrev.lastHarvestAt).getTime() || 0;
      }
    } catch {}
  }

  async _checkOperatorGas(ownerAddress) {
    if (!ownerAddress) return null;
    const now = Date.now();
    if (this.operatorGasStatus && now - this.lastOperatorGasCheckAt < 5 * 60_000) {
      return this.operatorGasStatus;
    }
    try {
      const grpcClient = this.cetusService.getGrpcClient();
      const balRes = await grpcClient.getBalance({ owner: ownerAddress, coinType: '0x2::sui::SUI' });
      const b = balRes?.balance || balRes || {};
      const totalMist = BigInt(b.balance || '0');
      const coinMist = BigInt(b.coinBalance || b.balance || '0');
      const suiBalance = Math.round((Number(totalMist) / 1e9) * 10000) / 10000;
      const coinBalanceSui = Math.round((Number(coinMist) / 1e9) * 10000) / 10000;
      const thresholdSui = Number(SUI_CONFIG.dnVault?.operatorLowGasSui || 2.0);
      const isLowGas = suiBalance < thresholdSui;
      this.operatorGasStatus = {
        address: ownerAddress,
        suiBalance,
        coinBalanceSui,
        thresholdSui,
        isLowGas,
        checkedAt: new Date(now).toISOString()
      };
      this.lastOperatorGasCheckAt = now;
      if (isLowGas) {
        console.warn(`⚠️ [Operator Low Gas] ${ownerAddress.slice(0, 10)}... has ${suiBalance} SUI (< ${thresholdSui} SUI threshold)`);
      }
      return this.operatorGasStatus;
    } catch {
      return this.operatorGasStatus;
    }
  }

  _persistStatus(record, primaryAnalysis, liveVaultSnapshot) {
    try {
      const payload = {
        updatedAt: record.timestamp,
        pid: process.pid,
        cycle: record.cycle,
        network: SUI_CONFIG.network,
        executionMode: SUI_CONFIG.executionMode,
        hedgingEnabled: SUI_CONFIG.hedging.enabled,
        primaryDex: this.primaryDex,
        vaultId: liveVaultSnapshot?.vaultId || SUI_CONFIG.vault.objectId,
        positionNftId: primaryAnalysis?.position?.nftId || null,
        isRebalancing: Boolean(liveVaultSnapshot?.isRebalancing),
        price: record.price,
        lowerPrice: primaryAnalysis?.rangeMetrics?.priceLower,
        upperPrice: primaryAnalysis?.rangeMetrics?.priceUpper,
        lowerTick: primaryAnalysis?.position?.lowerTick,
        upperTick: primaryAnalysis?.position?.upperTick,
        progressPct: record.progressPct,
        nearestBoundaryPct: record.nearestBoundaryPct,
        inRange: record.inRange,
        isDriftTriggered: record.isDriftTriggered,
        feesUsd: record.feesUsd,
        viabilityReason: primaryAnalysis?.viability?.reason || '',
        actionTaken: record.actionTaken,
        lastDigest: record.executionResult?.digest || null,
        yieldRouting: record.yieldRouting,
        hedging: record.hedgeReport ? {
          timestamp: record.hedgeReport.timestamp,
          market: record.hedgeReport.perpStatus?.market,
          spotDeltaSui: record.hedgeReport.spotMetrics?.spotDeltaSui,
          spotDeltaUsd: record.hedgeReport.spotMetrics?.spotDeltaUsd,
          perpShortSizeSui: record.hedgeReport.perpStatus?.shortSizeSui,
          perpShortNotionalUsd: record.hedgeReport.perpStatus?.notionalUsd,
          netDeltaSui: record.hedgeReport.deltaStatus?.netDeltaSui,
          netDeltaUsd: record.hedgeReport.deltaStatus?.netDeltaUsd,
          deltaDriftPct: record.hedgeReport.deltaStatus?.deltaDriftPct,
          adjustmentAction: record.hedgeReport.deltaStatus?.adjustmentAction,
          adjustmentResult: record.hedgeReport.adjustmentResult,
          hedgeCapacity: record.hedgeReport.hedgeCapacity || null,
          accountExists: record.hedgeReport.perpStatus?.accountExists,
          accountNeedsDeposit: record.hedgeReport.perpStatus?.accountNeedsDeposit,
          marginAvailableUsd: record.hedgeReport.perpStatus?.marginAvailableUsd,
          totalAccountValueUsd: record.hedgeReport.perpStatus?.totalAccountValueUsd,
          fundingApr: record.hedgeReport.fundingInfo?.annualizedApr,
          fundingSource: record.hedgeReport.fundingInfo?.source,
          vaultBreakdown: record.hedgeReport.vaultBreakdown
        } : null,
        vaults: this.vaultStatuses,
        dnVault: this.dnVaultStatus,
        dnVaults: this.dnVaults,
        recentEvents: this.liveEvents.slice(0, 10)
      };
      const tmpPath = `${this.statusFilePath}.tmp`;
      fs.writeFileSync(tmpPath, JSON.stringify(payload, null, 2));
      fs.renameSync(tmpPath, this.statusFilePath);
    } catch {
      // Never allow telemetry persistence failure to disrupt monitoring
    }
  }

  /**
   * Switches the active DEX for liquidity management.
   * @param {'cetus' | 'turbos'} dex 
   */
  setPrimaryDex(dex) {
    if (dex === 'cetus' || dex === 'turbos') {
      this.primaryDex = dex;
      console.log(`[Daemon] Active DEX switched to: ${dex.toUpperCase()}`);
    }
  }

  /**
   * Evaluates cross-DEX yield routing spreads between Cetus and Turbos.
   * @param {number} cetusApr 
   * @param {number} turbosApr 
   */
  evaluateYieldRouting(cetusApr, turbosApr) {
    const minSpread = SUI_CONFIG.yieldRouting.minAprSpreadPct || 15.0;
    const spreadPct = Math.round((cetusApr - turbosApr) * 10) / 10;
    const absSpread = Math.abs(spreadPct);

    let recommendation = 'HOLD_CURRENT_DEX';
    let shouldMigrate = false;
    let targetDex = this.primaryDex;

    if (this.primaryDex === 'turbos' && spreadPct >= minSpread) {
      recommendation = `ROTATE_TO_CETUS (Cetus +${spreadPct}% APR spread exceeds ${minSpread}% threshold)`;
      shouldMigrate = true;
      targetDex = 'cetus';
    } else if (this.primaryDex === 'cetus' && (turbosApr - cetusApr) >= minSpread) {
      const turbosAdvantage = Math.round((turbosApr - cetusApr) * 10) / 10;
      recommendation = `ROTATE_TO_TURBOS (Turbos +${turbosAdvantage}% APR spread exceeds ${minSpread}% threshold)`;
      shouldMigrate = true;
      targetDex = 'turbos';
    } else {
      recommendation = `OPTIMAL (${this.primaryDex.toUpperCase()} is yielding competitively; spread ${spreadPct}% is within safe bounds)`;
    }

    return {
      cetusApr,
      turbosApr,
      spreadPct,
      absSpread,
      minSpreadThresholdPct: minSpread,
      recommendation,
      shouldMigrate,
      targetDex
    };
  }

  async _rebalanceLiveVault(vaultCfg, liveVaultSnapshot, analysis, targetRange, ownerAddress) {
    const isTurbos = vaultCfg.dex === 'turbos';
    const builder = isTurbos ? this.turbosPtbBuilder : this.cetusPtbBuilder;
    const dexService = isTurbos ? this.turbosService : this.cetusService;
    const posLiqBig = BigInt(liveVaultSnapshot.position?.liquidity || 0);
    const swapPlan = computeCetusFlashSwapAndAddPlan({
      rawCoinA: liveVaultSnapshot.totalRawA,
      rawCoinB: liveVaultSnapshot.totalRawB,
      poolSqrtPriceX64: analysis.pool.sqrtPriceX64,
      poolLiquidity: analysis.pool.liquidity,
      subtractPoolLiquidity: analysis.rangeMetrics?.inRange ? posLiqBig : 0n,
      lowerTick: targetRange.lowerTick,
      upperTick: targetRange.upperTick,
      feeRateBps: analysis.pool.feeRate || vaultCfg.feeRateBps || 500,
      slippagePct: Math.max(Number(SUI_CONFIG.strategy.maxSlippagePct || 0.5), 1.0)
    });

    const ptbOptions = {
      poolId: analysis.pool.objectId,
      positionNftId: liveVaultSnapshot.positionNftId,
      ownerAddress,
      currentTick: analysis.pool.currentTick,
      newLowerTick: targetRange.lowerTick,
      newUpperTick: targetRange.upperTick,
      swapPlan,
      accruedFeesUsd: analysis.accruedFees?.totalFeesUsd || 0,
      isLiveRebalance: true,
      vaultId: liveVaultSnapshot.vaultId,
      vaultPackageId: vaultCfg.callPackageId || vaultCfg.packageId,
      operatorCapId: vaultCfg.operatorCap,
      coinTypeA: liveVaultSnapshot.coinTypeA,
      coinTypeB: liveVaultSnapshot.coinTypeB
    };

    if (isTurbos) {
      ptbOptions.feeType = analysis.pool.feeType;
      ptbOptions.positionLiquidity = liveVaultSnapshot.position?.liquidity || '0';
      ptbOptions.rewarderDetails = analysis.pool.rewarderDetails || [];
      const posAmtA = BigInt(liveVaultSnapshot.positionAmounts?.amountA || 0n);
      const posAmtB = BigInt(liveVaultSnapshot.positionAmounts?.amountB || 0n);
      ptbOptions.minDecreaseA = posAmtA > 10000n ? (posAmtA * 90n) / 100n : 0n;
      ptbOptions.minDecreaseB = posAmtB > 10000n ? (posAmtB * 90n) / 100n : 0n;
    } else {
      ptbOptions.redeployFixAmount = swapPlan.redeployFixAmount;
      ptbOptions.isFixA = swapPlan.isFixA;
      ptbOptions.rewardCoins = analysis.pool.rewarders || [];
      ptbOptions.rewarderGlobalVaultId = dexService.contracts.rewarderGlobalVaultId;
    }

    const ptbResult = await builder.buildAtomicRebalancePtb(ptbOptions);
    return builder.execute({ ptbResult, signer: this.wallet });
  }

  async _evaluateLiveVault(vaultCfg, ownerAddress, simulatedPrice, timestamp) {
    const isTurbos = vaultCfg.dex === 'turbos';
    const dexService = isTurbos ? this.turbosService : this.cetusService;
    const liveVaultSnapshot = await dexService.getVaultSnapshot(vaultCfg.objectId).catch(() => null);
    if (!liveVaultSnapshot?.positionNftId || !liveVaultSnapshot?.pool || liveVaultSnapshot.isRebalancing) {
      return null;
    }

    const analysis = await dexService.analyzePosition(
      liveVaultSnapshot.pool.objectId,
      liveVaultSnapshot.position.lowerTick,
      liveVaultSnapshot.position.upperTick,
      liveVaultSnapshot.positionNftId,
      simulatedPrice
    );

    const liveFees = await dexService.getVaultAccruedFees(
      liveVaultSnapshot.vaultId,
      analysis.pool,
      vaultCfg.callPackageId || vaultCfg.packageId,
      ownerAddress,
      liveVaultSnapshot.position
    );
    const resolvedFees = liveFees || {
      feeA_Sui: 0,
      feeB_Usdc: 0,
      totalFeesUsd: 0,
      protocolFeeUsd: 0,
      compoundedYieldUsd: 0,
      isSimulated: false
    };
    analysis.accruedFees = resolvedFees;
    analysis.viability = evaluateEconomicViability(
      resolvedFees.totalFeesUsd,
      0.008,
      SUI_CONFIG.strategy.maxCostToFeeRatio,
      SUI_CONFIG.strategy.minFeesBeforeRebalanceUsd,
      !analysis.rangeMetrics.inRange
    );
    analysis.shouldRebalance = analysis.rangeMetrics.isDriftTriggered && analysis.viability.isViable;

    let actionTaken = 'HOLD';
    let executionResult = null;
    let targetRange = null;
    let confirmRemainingSec = 0;

    const nowMs = Date.now();
    const clmmConfirmMs = Math.max(0, Number(SUI_CONFIG.strategy.rebalanceConfirmMinutes ?? 30)) * 60_000;
    const clmmTimer = this.clmmDriftTimers[vaultCfg.key] || (this.clmmDriftTimers[vaultCfg.key] = { driftSince: 0 });

    if (analysis.shouldRebalance) {
      if (clmmConfirmMs > 0) {
        if (!clmmTimer.driftSince) clmmTimer.driftSince = nowMs;
        const heldMs = nowMs - clmmTimer.driftSince;
        if (heldMs < clmmConfirmMs) {
          confirmRemainingSec = Math.ceil((clmmConfirmMs - heldMs) / 1000);
          actionTaken = 'REBALANCE_CONFIRM_WAIT';
        }
      }
      if (actionTaken !== 'REBALANCE_CONFIRM_WAIT') {
        const poolIsCoinASui = analysis.pool.isCoinASui !== undefined
          ? Boolean(analysis.pool.isCoinASui)
          : Boolean(vaultCfg.isCoinASui);
        const decA = analysis.pool.decimalsA || (poolIsCoinASui ? SUI_CONFIG.decimals.SUI : SUI_CONFIG.decimals.USDC);
        const decB = analysis.pool.decimalsB || (poolIsCoinASui ? SUI_CONFIG.decimals.USDC : SUI_CONFIG.decimals.SUI);

        targetRange = computeTargetTickRange(
          analysis.pool.currentPrice,
          SUI_CONFIG.strategy.targetBandWidthPct,
          analysis.pool.tickSpacing || vaultCfg.tickSpacing || 10,
          decA,
          decB,
          poolIsCoinASui
        );
        executionResult = await this._rebalanceLiveVault(vaultCfg, liveVaultSnapshot, analysis, targetRange, ownerAddress);
        actionTaken = executionResult.mode === 'LIVE' ? 'REBALANCED_LIVE' : 'REBALANCED_SIMULATED';
        clmmTimer.driftSince = 0;

        if (executionResult.mode === 'LIVE') {
          this.liveEvents.unshift({
            id: executionResult.digest || `reb_${Date.now()}`,
            type: 'REBALANCE',
            vaultKey: vaultCfg.key,
            vaultLabel: vaultCfg.shortLabel,
            txDigest: executionResult.digest || null,
            oldRange: `$${analysis.rangeMetrics.priceLower.toFixed(4)} - $${analysis.rangeMetrics.priceUpper.toFixed(4)}`,
            newRange: `$${targetRange.targetLowerPrice.toFixed(4)} - $${targetRange.targetUpperPrice.toFixed(4)}`,
            costUsd: 0.008,
            timestamp
          });
          if (this.liveEvents.length > 20) this.liveEvents.pop();
        }
      }
    } else {
      clmmTimer.driftSince = 0;
    }

    this.vaultStatuses[vaultCfg.key] = {
      vaultId: liveVaultSnapshot.vaultId,
      dex: vaultCfg.dex,
      feeTier: vaultCfg.feeTier,
      positionNftId: liveVaultSnapshot.positionNftId,
      price: analysis.pool.currentPrice,
      inRange: analysis.rangeMetrics.inRange,
      progressPct: analysis.rangeMetrics.progressPct,
      feesUsd: resolvedFees.totalFeesUsd,
      actionTaken,
      confirmRemainingSec,
      lastDigest: executionResult?.digest || this.vaultStatuses[vaultCfg.key]?.lastDigest || null,
      updatedAt: timestamp
    };

    return { vaultCfg, liveVaultSnapshot, analysis, actionTaken, executionResult, targetRange };
  }

  /**
   * Executes a single monitoring, hedging, yield-routing, and evaluation cycle across all live vaults.
   */
  async checkOnce(simulatedPrice = null) {
    this.cycleCount++;
    const timestamp = new Date().toISOString();
    const ownerAddress = this.wallet.getAddress();
    const isLiveMode = SUI_CONFIG.executionMode === 'LIVE';
    const catalog = getVaultCatalog();
    const activeVaults = Object.values(catalog).filter((v) => v.objectId && v.operatorCap && !v.retired);

    if (isLiveMode && activeVaults.length > 0) {
      const results = [];
      for (const vCfg of activeVaults) {
        try {
          const r = await this._evaluateLiveVault(vCfg, ownerAddress, simulatedPrice, timestamp);
          if (r) results.push(r);
        } catch (err) {
          console.warn(`[Daemon ${vCfg.shortLabel}] Cycle skip: ${err.message}`);
        }
      }

      if (results.length === 0) {
        throw new Error('No live Mainnet vault positions available; skipping cycle safely.');
      }

      const preferred = results.find((r) => r.vaultCfg.key === resolveVaultConfig().key) || results[0];
      const primaryAnalysis = preferred.analysis;
      const cetusAnalysis = results.find((r) => r.vaultCfg.dex === 'cetus')?.analysis
        || await this.cetusService.analyzePosition(catalog.cetus005.poolId, -71280, -69060, '0x_cetus_bench', simulatedPrice);
      const turbosAnalysis = SUI_CONFIG.turbosEnabled
        ? (results.find((r) => r.vaultCfg.dex === 'turbos')?.analysis
          || await this.turbosService.analyzePosition(catalog.turbos005.poolId, -73200, -71200, '0x_turbos_bench', simulatedPrice))
        : null;

      const cetusApr = cetusAnalysis.metrics ? cetusAnalysis.metrics.grossApr : 250.0;
      const turbosApr = turbosAnalysis?.metrics ? turbosAnalysis.metrics.grossApr : 0;
      const yieldRouting = this.evaluateYieldRouting(cetusApr, turbosApr);

      let hedgeReport = null;
      if (SUI_CONFIG.hedging.enabled) {
        try {
          hedgeReport = await this.hedgingEngine.evaluateMultiVaultHedge(results, simulatedPrice, {
            executeOrders: true
          });
        } catch (hedgeErr) {
          console.warn(`[Daemon Hedging] Live Bluefin Pro evaluation skipped: ${hedgeErr.message}`);
        }
      }

      const anyRebalanced = results.find((r) => r.executionResult?.mode === 'LIVE');
      const record = {
        cycle: this.cycleCount,
        timestamp,
        primaryDex: preferred.vaultCfg.dex,
        monitoredVaults: results.map((r) => r.vaultCfg.key),
        price: primaryAnalysis.pool.currentPrice,
        inRange: primaryAnalysis.rangeMetrics.inRange,
        progressPct: primaryAnalysis.rangeMetrics.progressPct,
        nearestBoundaryPct: primaryAnalysis.rangeMetrics.nearestBoundaryDistancePct,
        feesUsd: primaryAnalysis.accruedFees?.totalFeesUsd || 0,
        isDriftTriggered: primaryAnalysis.rangeMetrics.isDriftTriggered,
        isViable: primaryAnalysis.viability?.isViable ?? true,
        shouldRebalance: results.some((r) => r.analysis.shouldRebalance),
        yieldRouting,
        hedgeReport,
        actionTaken: anyRebalanced ? 'REBALANCED_LIVE' : 'HOLD',
        executionResult: anyRebalanced?.executionResult || null
      };

      // On-Chain Delta-Neutral Vault (blusky_dn_vault: Cetus + NAVI) Keeper Cycle
      await this.evaluateDnVaultCycle(isLiveMode, ownerAddress);

      this.history.push(record);
      if (this.history.length > 50) this.history.shift();
      this._persistStatus(record, primaryAnalysis, preferred.liveVaultSnapshot);
      if (this.onEvent) this.onEvent(record, primaryAnalysis, hedgeReport);
      return { record, primaryAnalysis, cetusAnalysis, turbosAnalysis, hedgeReport, dnVault: this.dnVaultStatus };
    }

    if (isLiveMode && activeVaults.length === 0) {
      // DN-only LIVE mode (legacy CLMM vaults retired): run on-chain Delta-Neutral keeper cleanly
      const dnStatus = await this.evaluateDnVaultCycle(isLiveMode, ownerAddress);
      const record = {
        cycle: this.cycleCount,
        timestamp,
        primaryDex: 'cetus',
        monitoredVaults: dnStatus ? ['dn_cetus005'] : [],
        price: dnStatus?.price || 0,
        inRange: dnStatus?.inRange ?? true,
        progressPct: dnStatus?.progressPct ?? 50,
        nearestBoundaryPct: dnStatus?.nearestBoundaryPct ?? 50,
        feesUsd: dnStatus?.feesUsd || 0,
        isDriftTriggered: false,
        isViable: true,
        shouldRebalance: false,
        yieldRouting: null,
        hedgeReport: null,
        actionTaken: dnStatus?.actionTaken || 'HOLD',
        executionResult: null
      };
      this.history.push(record);
      if (this.history.length > 50) this.history.shift();
      this._persistStatus(record, null, null);
      if (this.onEvent) this.onEvent(record, null, null);
      return { record, primaryAnalysis: null, cetusAnalysis: null, turbosAnalysis: null, hedgeReport: null, dnVault: this.dnVaultStatus };
    }

    // DRY_RUN / offline simulation path
    const liveVaultSnapshot = null;

    let primaryAnalysis;
    let turbosAnalysis;
    let cetusAnalysis;

    if (this.primaryDex === 'cetus') {
      const targetPool = liveVaultSnapshot?.pool?.objectId || SUI_CONFIG.pools.cetus_sui_usdc;
      const posLower = liveVaultSnapshot?.position?.lowerTick ?? -71280;
      const posUpper = liveVaultSnapshot?.position?.upperTick ?? -69060;
      const posNftId = liveVaultSnapshot?.positionNftId || '0x_cetus_position_nft_demo';

      cetusAnalysis = await this.cetusService.analyzePosition(
        targetPool,
        posLower,
        posUpper,
        posNftId,
        simulatedPrice
      );
      if (isLiveMode && liveVaultSnapshot?.positionNftId) {
        const liveFees = await this.cetusService.getVaultAccruedFees(
          liveVaultSnapshot.vaultId,
          cetusAnalysis.pool,
          SUI_CONFIG.vault.callPackageId || SUI_CONFIG.vault.packageId,
          ownerAddress
        );
        const resolvedFees = liveFees || {
          feeA_Sui: 0,
          feeB_Usdc: 0,
          totalFeesUsd: 0,
          protocolFeeUsd: 0,
          compoundedYieldUsd: 0,
          isSimulated: false
        };
        cetusAnalysis.accruedFees = resolvedFees;
        cetusAnalysis.viability = evaluateEconomicViability(
          resolvedFees.totalFeesUsd,
          0.008,
          SUI_CONFIG.strategy.maxCostToFeeRatio,
          SUI_CONFIG.strategy.minFeesBeforeRebalanceUsd,
          !cetusAnalysis.rangeMetrics.inRange
        );
        cetusAnalysis.shouldRebalance =
          cetusAnalysis.rangeMetrics.isDriftTriggered && cetusAnalysis.viability.isViable;
      }
      primaryAnalysis = cetusAnalysis;

      turbosAnalysis = await this.turbosService.analyzePosition(
        SUI_CONFIG.pools.turbos_sui_usdc,
        SUI_CONFIG.targetPositionNft,
        ownerAddress
      );
    } else {
      turbosAnalysis = await this.turbosService.analyzePosition(
        SUI_CONFIG.pools.turbos_sui_usdc,
        SUI_CONFIG.targetPositionNft,
        ownerAddress
      );
      if (simulatedPrice !== null) {
        turbosAnalysis.pool.currentPrice = simulatedPrice;
      }
      primaryAnalysis = turbosAnalysis;

      cetusAnalysis = await this.cetusService.analyzePosition(
        SUI_CONFIG.pools.cetus_sui_usdc,
        -71280,
        -69060,
        '0x_cetus_position_nft_demo',
        simulatedPrice
      );
    }

    // Apply simulated price override if provided (for stress testing)
    if (simulatedPrice !== null) {
      primaryAnalysis.pool.currentPrice = simulatedPrice;
    }

    // 2. Evaluate Cross-DEX Yield Spread
    const cetusApr = cetusAnalysis.metrics ? cetusAnalysis.metrics.grossApr : 250.0;
    const turbosApr = turbosAnalysis.metrics ? turbosAnalysis.metrics.grossApr : 180.0;
    const yieldRouting = this.evaluateYieldRouting(cetusApr, turbosApr);

    const record = {
      cycle: this.cycleCount,
      timestamp,
      primaryDex: this.primaryDex,
      price: primaryAnalysis.pool.currentPrice,
      inRange: primaryAnalysis.rangeMetrics.inRange,
      progressPct: primaryAnalysis.rangeMetrics.progressPct,
      nearestBoundaryPct: primaryAnalysis.rangeMetrics.nearestBoundaryDistancePct,
      feesUsd: primaryAnalysis.accruedFees ? primaryAnalysis.accruedFees.totalFeesUsd : 45.0,
      isDriftTriggered: primaryAnalysis.rangeMetrics.isDriftTriggered,
      isViable: primaryAnalysis.viability ? primaryAnalysis.viability.isViable : true,
      shouldRebalance: primaryAnalysis.shouldRebalance,
      yieldRouting,
      actionTaken: 'HOLD'
    };

    // 3. Evaluate Delta-Neutral Hedging (Phase 2)
    let hedgeReport = null;
    if (SUI_CONFIG.hedging.enabled) {
      hedgeReport = await this.hedgingEngine.evaluateAndHedge(primaryAnalysis, simulatedPrice);
      record.hedgeReport = hedgeReport;
    }

    // 4. Evaluate CLMM Tick Rebalance Action
    if (primaryAnalysis.shouldRebalance) {
      const poolIsCoinASui = primaryAnalysis.pool.isCoinASui !== undefined
        ? Boolean(primaryAnalysis.pool.isCoinASui)
        : true;
      const decA = primaryAnalysis.pool.decimalsA || (poolIsCoinASui ? SUI_CONFIG.decimals.SUI : SUI_CONFIG.decimals.USDC);
      const decB = primaryAnalysis.pool.decimalsB || (poolIsCoinASui ? SUI_CONFIG.decimals.USDC : SUI_CONFIG.decimals.SUI);

      // Calculate new optimal target range centered on current spot
      const targetRange = computeTargetTickRange(
        primaryAnalysis.pool.currentPrice,
        SUI_CONFIG.strategy.targetBandWidthPct,
        primaryAnalysis.pool.tickSpacing || 60,
        decA,
        decB,
        poolIsCoinASui
      );

      let executionResult;

      if (this.primaryDex === 'cetus') {
        let swapPlan;
        let ptbOptions = {
          poolId: primaryAnalysis.pool.objectId,
          positionNftId: liveVaultSnapshot?.positionNftId || '0x_cetus_active_vault_position',
          ownerAddress,
          currentTick: primaryAnalysis.pool.currentTick,
          newLowerTick: targetRange.lowerTick,
          newUpperTick: targetRange.upperTick,
          accruedFeesUsd: record.feesUsd
        };

        if (isLiveMode && liveVaultSnapshot?.positionNftId) {
          swapPlan = computeCetusFlashSwapAndAddPlan({
            rawCoinA: liveVaultSnapshot.totalRawA,
            rawCoinB: liveVaultSnapshot.totalRawB,
            poolSqrtPriceX64: primaryAnalysis.pool.sqrtPriceX64,
            poolLiquidity: primaryAnalysis.pool.liquidity,
            lowerTick: targetRange.lowerTick,
            upperTick: targetRange.upperTick,
            feeRateBps: primaryAnalysis.pool.feeRate || 2500
          });
          ptbOptions = {
            ...ptbOptions,
            swapPlan,
            isLiveRebalance: true,
            vaultId: liveVaultSnapshot.vaultId,
            vaultPackageId: SUI_CONFIG.vault.callPackageId || SUI_CONFIG.vault.packageId,
            operatorCapId: SUI_CONFIG.vault.operatorCap,
            coinTypeA: liveVaultSnapshot.coinTypeA,
            coinTypeB: liveVaultSnapshot.coinTypeB,
            redeployFixAmount: swapPlan.redeployFixAmount,
            isFixA: swapPlan.isFixA,
            rewardCoins: primaryAnalysis.pool.rewarders || [],
            rewarderGlobalVaultId: this.cetusService.contracts.rewarderGlobalVaultId
          };
        } else {
          const estimatedSuiCapital = 4878;
          const estimatedUsdcCapital = 10000;
          swapPlan = calculateOptimalSwapForRebalance(
            estimatedSuiCapital,
            estimatedUsdcCapital,
            primaryAnalysis.pool.currentPrice,
            targetRange.targetLowerPrice,
            targetRange.targetUpperPrice
          );
          ptbOptions.swapPlan = swapPlan;
        }

        const ptbResult = await this.cetusPtbBuilder.buildAtomicRebalancePtb(ptbOptions);

        executionResult = await this.cetusPtbBuilder.execute({
          ptbResult,
          signer: this.wallet
        });
      } else {
        const estimatedSuiCapital = 4878;
        const estimatedUsdcCapital = 10000;
        const swapPlan = calculateOptimalSwapForRebalance(
          estimatedSuiCapital,
          estimatedUsdcCapital,
          primaryAnalysis.pool.currentPrice,
          targetRange.targetLowerPrice,
          targetRange.targetUpperPrice
        );
        const ptbResult = await this.turbosPtbBuilder.buildAtomicRebalancePtb({
          poolId: primaryAnalysis.pool.objectId,
          positionNftId: primaryAnalysis.position ? primaryAnalysis.position.nftId : '0x_turbos_nft',
          ownerAddress,
          newLowerTick: targetRange.lowerTick,
          newUpperTick: targetRange.upperTick,
          swapPlan
        });

        executionResult = await this.turbosPtbBuilder.execute({
          ptbResult,
          signer: this.wallet
        });
      }

      record.actionTaken = executionResult.mode === 'LIVE' ? 'REBALANCED_LIVE' : 'REBALANCED_SIMULATED';
      record.executionResult = executionResult;
      record.targetRange = targetRange;

      if (executionResult.mode === 'LIVE') {
        this.liveEvents.unshift({
          id: executionResult.digest || `reb_${Date.now()}`,
          type: 'REBALANCE',
          txDigest: executionResult.digest || null,
          oldRange: `$${primaryAnalysis.rangeMetrics.priceLower.toFixed(4)} - $${primaryAnalysis.rangeMetrics.priceUpper.toFixed(4)}`,
          newRange: `$${targetRange.targetLowerPrice.toFixed(4)} - $${targetRange.targetUpperPrice.toFixed(4)}`,
          costUsd: 0.008,
          timestamp
        });
        if (this.liveEvents.length > 20) this.liveEvents.pop();
      }
    }

    // Optional On-Chain Delta-Neutral Vault (blusky_dn_vault: Cetus + NAVI) Keeper Cycle
    await this.evaluateDnVaultCycle(isLiveMode, ownerAddress);

    this.history.push(record);
    if (this.history.length > 50) this.history.shift();
    this._persistStatus(record, primaryAnalysis, liveVaultSnapshot);

    if (this.onEvent) {
      this.onEvent(record, primaryAnalysis, hedgeReport);
    }

    return { record, primaryAnalysis, cetusAnalysis, turbosAnalysis, hedgeReport, dnVault: this.dnVaultStatus };
  }

  /**
   * Monitors and maintains all configured 100% On-Chain Delta-Neutral Vaults (`dn_cetus` + `dn_turbos`).
   * Priority order per vault:
   *   1. Critical HF (< 1.25): permissionless `emergency_deleverage(5000)` (no cooldown)
   *   2. Range drift triggered: atomic reward collection + `rebalance_range`
   *   3. Delta drift >= tolerance: atomic `rehedge_delta` (respects cooldown unless urgent)
   *   4. Periodic fee harvest: permissionless `harvest_and_supply_fees` (every 6h if fees >= min)
   */
  async evaluateDnVaultCycle(isLiveMode, ownerAddress) {
    const operatorGas = await this._checkOperatorGas(ownerAddress);
    const cetusCfg = getDnVaultConfig();
    const turbosCfg = getDnTurbosVaultConfig();

    this.dnVaultStatus = await this._evaluateSingleDnVault({
      vaultKey: 'dn_cetus005',
      dex: 'cetus',
      dnCfg: cetusCfg,
      builder: this.dnVaultBuilder,
      isLiveMode,
      ownerAddress,
      operatorGas
    });
    if (SUI_CONFIG.turbosEnabled) {
      this.dnTurbosVaultStatus = await this._evaluateSingleDnVault({
        vaultKey: 'dn_turbos005',
        dex: 'turbos',
        dnCfg: turbosCfg,
        builder: this.dnTurbosVaultBuilder,
        isLiveMode,
        ownerAddress,
        operatorGas
      });
    } else {
      this.dnTurbosVaultStatus = null;
    }
    this.dnVaults = {
      ...(this.dnVaultStatus ? { dn_cetus005: this.dnVaultStatus } : {}),
      ...(this.dnTurbosVaultStatus ? { dn_turbos005: this.dnTurbosVaultStatus } : {})
    };
    return this.dnVaultStatus || this.dnTurbosVaultStatus;
  }

  async _evaluateSingleDnVault({ vaultKey, dex, dnCfg, builder, isLiveMode, ownerAddress, operatorGas }) {
    if (!dnCfg?.vaultObjectId || !dnCfg?.packageId) {
      return null;
    }
    const timers = this.dnTimers[vaultKey] || (this.dnTimers[vaultKey] = {
      lastRehedgeAt: 0,
      lastRebalanceAt: 0,
      lastHarvestAt: 0,
      rangeDriftSince: 0,
      consecutiveErrors: 0,
      backoffUntil: 0,
      lastErrorMessage: null
    });
    const tag = dex === 'turbos' ? 'DN Turbos Keeper' : 'DN Cetus Keeper';
    try {
      const snap = await builder.getVaultSnapshot(dnCfg.vaultObjectId);
      if (!snap) return null;

      let actionTaken = 'HOLD';
      let lastDigest = null;
      let cooldownRemainingSec = 0;

      const executeTx = async (tx, label) => {
        tx.setGasBudget(150_000_000);
        const grpcClient = dex === 'turbos' ? this.turbosService.getGrpcClient() : this.cetusService.getGrpcClient();
        const txBytes = await tx.build({ client: grpcClient });
        if (!isLiveMode || !this.wallet.isConfigured()) {
          const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true } });
          const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
          console.log(`🧪 [${tag} DRY-RUN ${label}] success=${Boolean(simRes?.status?.success)}`);
          return { mode: 'DRY_RUN', success: Boolean(simRes?.status?.success), digest: null };
        }
        const sig = await this.wallet.getKeypair().signTransaction(txBytes);
        const execRes = await grpcClient.executeTransaction({
          transaction: txBytes,
          signatures: [sig.signature],
          include: { effects: true }
        });
        const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
        if (txRec?.digest) await grpcClient.waitForTransaction({ digest: txRec.digest });
        if (!txRec?.status?.success) {
          throw new Error(`${label} failed: ${JSON.stringify(txRec?.status?.error)}`);
        }
        console.log(`✅ [${tag} LIVE ${label}] digest=${txRec.digest}`);
        return { mode: 'LIVE', success: true, digest: txRec.digest };
      };

      const now = Date.now();
      const cooldownMs = Number(SUI_CONFIG.dnVault?.rehedgeCooldownMinutes || 240) * 60_000;
      const rehedgeConfirmMs = Math.max(0, Number(SUI_CONFIG.dnVault?.rehedgeConfirmMinutes ?? 30)) * 60_000;
      const urgentCooldownMs = Number(SUI_CONFIG.dnVault?.rehedgeUrgentCooldownMinutes || 20) * 60_000;
      const rebalanceCooldownMs = Number(SUI_CONFIG.dnVault?.rebalanceCooldownMinutes || 60) * 60_000;
      const rangeConfirmMs = Math.max(0, Number(SUI_CONFIG.dnVault?.rebalanceConfirmMinutes ?? 30)) * 60_000;
      const errorBackoffBaseMs = Number(SUI_CONFIG.dnVault?.errorBackoffBaseMinutes || 2) * 60_000;
      const errorBackoffMaxMs = Number(SUI_CONFIG.dnVault?.errorBackoffMaxMinutes || 30) * 60_000;
      const harvestIntervalMs = Number(SUI_CONFIG.dnVault?.harvestIntervalHours || 6) * 3_600_000;
      const harvestMinFeeUsd = Number(SUI_CONFIG.dnVault?.harvestMinFeeUsd || 0.25);
      const poolOverride = dex === 'turbos'
        ? { turbosPoolId: snap.turbosPoolId, feeType: snap.feeType }
        : { cetusPoolId: snap.cetusPoolId };

      if (!snap.actions.isRangeRebalanceNeeded) {
        timers.rangeDriftSince = 0;
      }
      if (!snap.actions.shouldRehedge) {
        timers.rehedgeDriftSince = 0;
      }

      let lastError = null;
      const inErrorBackoff = timers.backoffUntil > now;
      if (inErrorBackoff && !snap.actions.shouldEmergencyDeleverage) {
        cooldownRemainingSec = Math.ceil((timers.backoffUntil - now) / 1000);
        actionTaken = 'ERROR_BACKOFF';
        lastError = timers.lastErrorMessage;
      } else {
        try {
          if (snap.actions.shouldEmergencyDeleverage) {
            if (inErrorBackoff) {
              cooldownRemainingSec = Math.ceil((timers.backoffUntil - now) / 1000);
              actionTaken = 'ERROR_BACKOFF';
              lastError = timers.lastErrorMessage;
            } else {
              const tx = await builder.buildEmergencyDeleverageTx({
                callerAddress: ownerAddress,
                vaultId: dnCfg.vaultObjectId,
                ...poolOverride,
                deleverageBps: 5000
              });
              const res = await executeTx(tx, 'EMERGENCY_DELEVERAGE');
              actionTaken = `EMERGENCY_DELEVERAGE_${res.mode}`;
              lastDigest = res.digest;
              timers.lastRehedgeAt = now;
              timers.lastRebalanceAt = now;
              timers.lastHarvestAt = now;
              timers.rangeDriftSince = 0;
              timers.consecutiveErrors = 0;
              timers.backoffUntil = 0;
              timers.lastErrorMessage = null;
            }
          } else if (!snap.paused && snap.hasPosition && dnCfg.operatorCapId) {
            if (snap.actions.shouldRebalance) {
              const isPureRangeRebal = snap.actions.isRangeRebalanceNeeded && !snap.actions.shouldRebalanceForHf;
              let waitingRangeConfirm = false;
              if (isPureRangeRebal && rangeConfirmMs > 0) {
                if (!timers.rangeDriftSince) timers.rangeDriftSince = now;
                const driftHeldMs = now - timers.rangeDriftSince;
                if (driftHeldMs < rangeConfirmMs) {
                  cooldownRemainingSec = Math.ceil((rangeConfirmMs - driftHeldMs) / 1000);
                  actionTaken = 'REBALANCE_CONFIRM_WAIT';
                  waitingRangeConfirm = true;
                }
              }
              if (!waitingRangeConfirm) {
                const requiredRebalCooldown = snap.actions.isRangeRebalanceNeeded ? urgentCooldownMs : rebalanceCooldownMs;
                const elapsedRebal = now - (timers.lastRebalanceAt || 0);
                if (timers.lastRebalanceAt > 0 && elapsedRebal < requiredRebalCooldown) {
                  cooldownRemainingSec = Math.ceil((requiredRebalCooldown - elapsedRebal) / 1000);
                  actionTaken = 'COOLDOWN_HOLD';
                } else {
                  const { tx } = await builder.buildRebalanceRangeTx({
                    operatorAddress: ownerAddress,
                    vaultId: dnCfg.vaultObjectId,
                    operatorCapId: dnCfg.operatorCapId,
                    ...poolOverride
                  });
                  const label = snap.actions.shouldRebalanceForHf && !snap.actions.isRangeRebalanceNeeded
                    ? 'REBALANCE_HF_RESET'
                    : 'REBALANCE_RANGE';
                  const res = await executeTx(tx, label);
                  actionTaken = `${label}_${res.mode}`;
                  lastDigest = res.digest;
                  timers.lastRebalanceAt = now;
                  timers.lastRehedgeAt = now;
                  timers.lastHarvestAt = now;
                  timers.rangeDriftSince = 0;
                  timers.consecutiveErrors = 0;
                  timers.backoffUntil = 0;
                  timers.lastErrorMessage = null;
                }
              }
            } else if (snap.actions.shouldRehedge) {
              const elapsed = now - timers.lastRehedgeAt;
              const effectiveCooldownMs = snap.actions.isUrgentRehedge ? urgentCooldownMs : cooldownMs;
              let waitingRehedgeConfirm = false;
              if (!snap.actions.isUrgentRehedge && rehedgeConfirmMs > 0) {
                if (!timers.rehedgeDriftSince) timers.rehedgeDriftSince = now;
                const driftHeldMs = now - timers.rehedgeDriftSince;
                if (driftHeldMs < rehedgeConfirmMs) {
                  cooldownRemainingSec = Math.ceil((rehedgeConfirmMs - driftHeldMs) / 1000);
                  actionTaken = 'REHEDGE_CONFIRM_WAIT';
                  waitingRehedgeConfirm = true;
                }
              }
              if (!waitingRehedgeConfirm) {
                if (timers.lastRehedgeAt > 0 && elapsed < effectiveCooldownMs) {
                  cooldownRemainingSec = Math.ceil((effectiveCooldownMs - elapsed) / 1000);
                  actionTaken = 'COOLDOWN_HOLD';
                } else {
                  const tx = await builder.buildRehedgeDeltaTx({
                    operatorAddress: ownerAddress,
                    vaultId: dnCfg.vaultObjectId,
                    operatorCapId: dnCfg.operatorCapId,
                    ...poolOverride
                  });
                  const res = await executeTx(tx, 'REHEDGE_DELTA');
                  actionTaken = `REHEDGE_${res.mode}`;
                  lastDigest = res.digest;
                  timers.lastRehedgeAt = now;
                  timers.lastHarvestAt = now;
                  timers.rehedgeDriftSince = 0;
                  timers.consecutiveErrors = 0;
                  timers.backoffUntil = 0;
                  timers.lastErrorMessage = null;
                }
              }
            } else if (snap.positionId && (timers.lastHarvestAt === 0 || (now - timers.lastHarvestAt) >= harvestIntervalMs)) {
              let pendingUsd = 0;
              let harvestSimOk = true;
              if (dex === 'turbos') {
                const pendingFees = await this.turbosService
                  .getVaultAccruedFees(null, snap.pool, null, ownerAddress, snap.innerPosition)
                  .catch(() => null);
                pendingUsd = Number(pendingFees?.totalFeesUsd || 0);
              } else {
                // Simulate real on-chain `dn_cetus::harvest_and_supply_fees` (zero gas) instead of simulated stub
                try {
                  const probeTx = builder.buildHarvestFeesTx({
                    callerAddress: ownerAddress,
                    vaultId: dnCfg.vaultObjectId,
                    ...poolOverride
                  });
                  const probeGrpc = this.cetusService.getGrpcClient();
                  const sim = await probeGrpc.simulateTransaction({
                    transaction: probeTx,
                    checksEnabled: true,
                    include: { events: true }
                  });
                  const simRec = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
                  harvestSimOk = Boolean(simRec?.status?.success);
                  const feeEv = (simRec?.events || []).find((e) => String(e.eventType || '').includes('DnFeeHarvestedEvent'));
                  if (feeEv?.json) {
                    const gq = Number(feeEv.json.gross_quote || 0) / 1e6;
                    const gb = Number(feeEv.json.gross_base || 0) / 1e9;
                    pendingUsd = gq + gb * Number(snap.currentPrice || 0);
                  }
                } catch {
                  harvestSimOk = false;
                  pendingUsd = 0;
                }
              }
              const overdue24h = timers.lastHarvestAt > 0 && (now - timers.lastHarvestAt) >= 24 * 3_600_000;
              if (harvestSimOk && (pendingUsd >= harvestMinFeeUsd || (overdue24h && pendingUsd >= 0.01))) {
                const tx = builder.buildHarvestFeesTx({
                  callerAddress: ownerAddress,
                  vaultId: dnCfg.vaultObjectId,
                  ...poolOverride
                });
                const res = await executeTx(tx, 'HARVEST_FEES');
                actionTaken = `HARVEST_${res.mode}`;
                lastDigest = res.digest;
                timers.lastHarvestAt = now;
                timers.consecutiveErrors = 0;
                timers.backoffUntil = 0;
                timers.lastErrorMessage = null;
              } else {
                if (timers.lastHarvestAt === 0) timers.lastHarvestAt = now;
              }
            }
          }
        } catch (execErr) {
          actionTaken = 'KEEPER_ERROR';
          lastError = execErr.message;
          timers.consecutiveErrors = (timers.consecutiveErrors || 0) + 1;
          const backoffMs = snap.actions.shouldEmergencyDeleverage
            ? 60_000
            : Math.min(errorBackoffMaxMs, errorBackoffBaseMs * (2 ** Math.min(6, timers.consecutiveErrors - 1)));
          timers.backoffUntil = now + backoffMs;
          timers.lastErrorMessage = execErr.message;
          cooldownRemainingSec = Math.ceil(backoffMs / 1000);
          console.warn(`⚠️ [${tag} Action] ${execErr.message} (backoff ${cooldownRemainingSec}s)`);
        }
      }

      return {
        ...snap,
        vaultKey,
        actionTaken,
        lastDigest,
        lastError,
        cooldownRemainingSec,
        consecutiveErrors: timers.consecutiveErrors || 0,
        lastRehedgeAt: timers.lastRehedgeAt ? new Date(timers.lastRehedgeAt).toISOString() : null,
        lastRebalanceAt: timers.lastRebalanceAt ? new Date(timers.lastRebalanceAt).toISOString() : null,
        lastHarvestAt: timers.lastHarvestAt ? new Date(timers.lastHarvestAt).toISOString() : null,
        operatorGas,
        checkedAt: new Date().toISOString()
      };
    } catch (err) {
      console.warn(`⚠️ [${tag}] ${err.message}`);
      return null;
    }
  }

  /**
   * Starts the continuous monitoring loop.
   */
  start(intervalMs = SUI_CONFIG.strategy.checkIntervalMs) {
    if (this.isRunning) return;
    this.isRunning = true;
    console.log(`[Daemon] BluSky-Sui Position Monitor started (Primary DEX: ${this.primaryDex.toUpperCase()}, Interval: ${intervalMs / 1000}s, Mode: ${SUI_CONFIG.executionMode})`);

    // Initial check immediately
    this.checkOnce().catch(err => console.error('[Daemon Error]', err.message));

    this.timer = setInterval(async () => {
      try {
        await this.checkOnce();
      } catch (err) {
        console.error('[Daemon Cycle Error]', err.message);
      }
    }, intervalMs);
  }

  /**
   * Stops the continuous monitoring loop.
   */
  stop() {
    if (!this.isRunning) return;
    clearInterval(this.timer);
    this.isRunning = false;
    console.log('[Daemon] BluSky-Sui Position Monitor stopped.');
  }
}
