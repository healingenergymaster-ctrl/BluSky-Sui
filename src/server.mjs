// src/server.mjs
// BluSky-Sui Web Dashboard Server & REST API

// Catch any unhandled promise rejections or background RPC socket drops
process.on('unhandledRejection', () => {});
process.on('uncaughtException', (err) => {
  if (err.message?.includes('fetch failed') || err.message?.includes('INVALID_ARGUMENT')) return;
  console.warn('[Server Warning]', err.message);
});

import http from 'http';
import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { fromBase64, toBase64 } from '@mysten/sui/utils';
import {
  SUI_CONFIG,
  getVaultCatalog,
  getDnVaultCatalogEntry,
  getDnTurbosVaultCatalogEntry,
  getDnVaultCatalogEntries,
  resolveVaultConfig
} from './config.mjs';
import { VaultApiService } from './dashboard/vaultApi.mjs';
import { listAllOwnedVaultShares } from './services/vaultContract.mjs';
import { TurbosService, fetchLiveSuiPrice } from './services/turbos.mjs';
import { defaultCetusService } from './services/cetus.mjs';
import { CetusRebalancePtbBuilder } from './ptb/cetusRebalanceBuilder.mjs';
import { TurbosRebalancePtbBuilder } from './ptb/rebalanceBuilder.mjs';
import { DnVaultPtbBuilder, getDnVaultConfig } from './ptb/dnVaultBuilder.mjs';
import { DnTurbosVaultPtbBuilder, getDnTurbosVaultConfig } from './ptb/dnTurbosVaultBuilder.mjs';
import { defaultNaviService } from './services/navi.mjs';
import { WalletManager } from './services/wallet.mjs';
import { HedgingEngine } from './hedging/hedgingEngine.mjs';
import { computeTargetTickRange, evaluateEconomicViability } from './strategy/rebalanceMath.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PUBLIC_DIR = path.join(__dirname, '..', 'public');
const MONITOR_STATUS_PATH = path.join(__dirname, '..', '.monitor-status.json');

const PORT = process.env.PORT || 3000;

// State management for interactive demo
let currentScenario = 'normal'; // 'normal', 'drift', 'hedge'

const vaultApi = new VaultApiService();
const turbosService = new TurbosService();
const hedgingEngine = new HedgingEngine({ turbosService });
const operatorWallet = new WalletManager();
const operatorAddress = operatorWallet.isConfigured() ? operatorWallet.getAddress() : null;
const ptbBuilder = new CetusRebalancePtbBuilder(defaultCetusService);
const turbosPtbBuilder = new TurbosRebalancePtbBuilder(turbosService);
const dnVaultBuilder = new DnVaultPtbBuilder({ cetusService: defaultCetusService, naviService: defaultNaviService });
const dnTurbosVaultBuilder = new DnTurbosVaultPtbBuilder({ turbosService, naviService: defaultNaviService });

function resolveDnRuntime({ vaultId = null, dex = null, vaultKey = null } = {}) {
  const turbosCfg = getDnTurbosVaultConfig();
  const cetusCfg = getDnVaultConfig();
  const reqIdLc = String(vaultId || '').toLowerCase();
  const isTurbos = String(dex || '').toLowerCase() === 'turbos'
    || String(vaultKey || '').toLowerCase() === 'dn_turbos005'
    || (reqIdLc && turbosCfg.vaultObjectId && reqIdLc === turbosCfg.vaultObjectId.toLowerCase());
  if (isTurbos) {
    return {
      dex: 'turbos',
      vaultKey: 'dn_turbos005',
      cfg: turbosCfg,
      builder: dnTurbosVaultBuilder,
      entry: getDnTurbosVaultCatalogEntry()
    };
  }
  return {
    dex: 'cetus',
    vaultKey: 'dn_cetus005',
    cfg: cetusCfg,
    builder: dnVaultBuilder,
    entry: getDnVaultCatalogEntry()
  };
}
const pendingPreparedTxs = new Map();
const PREPARED_TX_TTL_MS = 5 * 60 * 1000;
const statusCache = new Map();
const statusInflight = new Map();
const STATUS_FRESH_TTL_MS = 12_000;
const STATUS_STALE_TTL_MS = 90_000;
const dnStatusCache = new Map();
const dnStatusInflight = new Map();
const dnCostBasisCache = new Map();
const dnHarvestFeesCache = new Map();
const DN_STATUS_FRESH_TTL_MS = 15_000;
const DN_STATUS_STALE_TTL_MS = 90_000;
const DN_COST_BASIS_TTL_MS = 60_000;
const DN_HARVEST_FEES_TTL_MS = 60_000;

async function fetchDnUserCostBasis(userAddress, vaultId, packageId, userSharesNum, dex = 'cetus') {
  if (!userAddress || !vaultId || !packageId || !(userSharesNum > 0)) return null;
  const cacheKey = `${vaultId.toLowerCase()}:${userAddress.toLowerCase()}`;
  const cached = dnCostBasisCache.get(cacheKey);
  if (cached && Date.now() - cached.ts < DN_COST_BASIS_TTL_MS) {
    return cached.value;
  }
  try {
    const depType = dex === 'turbos'
      ? `${packageId}::dn_turbos::DnTurbosDepositEvent`
      : `${packageId}::dn_cetus::DnDepositEvent`;
    const wdType = dex === 'turbos'
      ? `${packageId}::dn_turbos::DnTurbosWithdrawEvent`
      : `${packageId}::dn_cetus::DnWithdrawEvent`;
    const query = `
      query($user: SuiAddress!, $depType: String!, $wdType: String!) {
        deposits: events(filter: { sender: $user, type: $depType }, last: 50) {
          nodes { timestamp contents { json } }
        }
        withdraws: events(filter: { sender: $user, type: $wdType }, last: 50) {
          nodes { timestamp contents { json } }
        }
      }
    `;
    const res = await fetch(SUI_CONFIG.graphqlUrl, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ query, variables: { user: userAddress, depType, wdType } }),
      signal: AbortSignal.timeout(5000)
    });
    const json = await res.json();
    const targetVaultLc = vaultId.toLowerCase();
    const targetUserLc = userAddress.toLowerCase();

    const timeline = [];
    for (const n of (json?.data?.deposits?.nodes || [])) {
      const j = n?.contents?.json;
      if (!j) continue;
      if (j.vault_id && String(j.vault_id).toLowerCase() !== targetVaultLc) continue;
      if (j.depositor && String(j.depositor).toLowerCase() !== targetUserLc) continue;
      timeline.push({ kind: 'deposit', ts: new Date(n.timestamp || 0).getTime(), j });
    }
    for (const n of (json?.data?.withdraws?.nodes || [])) {
      const j = n?.contents?.json;
      if (!j) continue;
      if (j.vault_id && String(j.vault_id).toLowerCase() !== targetVaultLc) continue;
      if (j.withdrawer && String(j.withdrawer).toLowerCase() !== targetUserLc) continue;
      timeline.push({ kind: 'withdraw', ts: new Date(n.timestamp || 0).getTime(), j });
    }
    timeline.sort((a, b) => a.ts - b.ts);

    let costBasisUsd = 0;
    let trackedShares = 0;
    let firstActiveDepositTs = 0;
    for (const item of timeline) {
      if (item.kind === 'deposit') {
        const depUsd = Number(item.j.deposit_quote_raw || 0) / 1e6;
        const minted = Number(item.j.shares_minted || 0);
        if (depUsd > 0 && minted > 0) {
          if (trackedShares <= 0 || firstActiveDepositTs <= 0) {
            firstActiveDepositTs = item.ts;
          }
          costBasisUsd += depUsd;
          trackedShares += minted;
        }
      } else {
        const burned = Number(item.j.shares_burned || 0);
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

    const resolvedUsd = (trackedShares > 0 && costBasisUsd > 0)
      ? (Math.abs(trackedShares - userSharesNum) / userSharesNum <= 0.1
          ? costBasisUsd
          : costBasisUsd * (userSharesNum / trackedShares))
      : null;

    const value = resolvedUsd !== null
      ? { costBasisUsd: resolvedUsd, firstActiveDepositTs }
      : null;

    if (value !== null) {
      dnCostBasisCache.set(cacheKey, { value, ts: Date.now() });
    }
    return value;
  } catch {
    return null;
  }
}

async function fetchDnHarvestedLpFeesSinceUsd(vaultId, packageId, dex, sinceTs, currentPrice) {
  if (!vaultId || !packageId || !(sinceTs > 0)) return 0;
  const cacheKey = `${vaultId.toLowerCase()}:${dex}`;
  const cached = dnHarvestFeesCache.get(cacheKey);
  let events = null;

  if (cached && Date.now() - cached.ts < DN_HARVEST_FEES_TTL_MS) {
    events = cached.events;
  } else {
    try {
      const harvestType = dex === 'turbos'
        ? `${packageId}::dn_turbos::DnTurbosFeeHarvestedEvent`
        : `${packageId}::dn_cetus::DnFeeHarvestedEvent`;
      const targetVaultLc = vaultId.toLowerCase();
      const collected = [];
      let cursor = null;

      for (let page = 0; page < 3; page++) {
        const query = `
          query($type: String!, $before: String) {
            events(filter: { type: $type }, last: 50, before: $before) {
              pageInfo { hasPreviousPage startCursor }
              nodes { timestamp contents { json } }
            }
          }
        `;
        const res = await fetch(SUI_CONFIG.graphqlUrl, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ query, variables: { type: harvestType, before: cursor } }),
          signal: AbortSignal.timeout(5000)
        });
        const json = await res.json();
        const conn = json?.data?.events;
        const nodes = conn?.nodes || [];
        for (const n of nodes) {
          const j = n?.contents?.json;
          if (!j) continue;
          if (j.vault_id && String(j.vault_id).toLowerCase() !== targetVaultLc) continue;
          const ts = new Date(n.timestamp || 0).getTime();
          const netQuote = Math.max(0, Number(j.gross_quote || 0) - Number(j.perf_fee_quote || 0)) / 1e6;
          const netBase = Math.max(0, Number(j.gross_base || 0) - Number(j.perf_fee_base || 0)) / 1e9;
          collected.push({ ts, netQuote, netBase });
        }
        const oldestTs = nodes.length > 0 ? new Date(nodes[0].timestamp || 0).getTime() : 0;
        if (!conn?.pageInfo?.hasPreviousPage || (oldestTs > 0 && oldestTs < sinceTs)) break;
        cursor = conn.pageInfo.startCursor;
      }
      events = collected;
      dnHarvestFeesCache.set(cacheKey, { events, ts: Date.now() });
    } catch {
      events = cached?.events || [];
    }
  }

  let totalUsd = 0;
  for (const ev of (events || [])) {
    if (ev.ts >= sinceTs) {
      totalUsd += ev.netQuote + ev.netBase * currentPrice;
    }
  }
  return totalUsd;
}

let operatorGasCache = { data: null, ts: 0 };

async function getOperatorGasTelemetry(monitorDn = null) {
  if (monitorDn?.operatorGas && Number.isFinite(monitorDn.operatorGas.suiBalance)) {
    return monitorDn.operatorGas;
  }
  const addr = operatorAddress;
  if (!addr) return null;
  const now = Date.now();
  if (operatorGasCache.data && now - operatorGasCache.ts < 60_000) {
    return operatorGasCache.data;
  }
  try {
    const balRes = await defaultCetusService.grpcClient.getBalance({ owner: addr, coinType: '0x2::sui::SUI' });
    const b = balRes?.balance || balRes || {};
    const totalMist = BigInt(b.balance || '0');
    const coinMist = BigInt(b.coinBalance || b.balance || '0');
    const suiBalance = Math.round((Number(totalMist) / 1e9) * 10000) / 10000;
    const coinBalanceSui = Math.round((Number(coinMist) / 1e9) * 10000) / 10000;
    const thresholdSui = Number(SUI_CONFIG.dnVault?.operatorLowGasSui || 2.0);
    const data = {
      address: addr,
      suiBalance,
      coinBalanceSui,
      thresholdSui,
      isLowGas: suiBalance < thresholdSui,
      checkedAt: new Date(now).toISOString()
    };
    operatorGasCache = { data, ts: now };
    return data;
  } catch {
    return operatorGasCache.data;
  }
}

async function getLiveDnStatus(address = null, requestedVaultId = null, forceFresh = false, requestedDex = null) {
  const runtime = resolveDnRuntime({ vaultId: requestedVaultId, dex: requestedDex });
  const cfg = runtime.cfg;
  const vaultId = requestedVaultId || cfg.vaultObjectId || '';
  const cacheKey = `${runtime.dex}:${vaultId.toLowerCase()}:${(address || '').toLowerCase()}`;
  const now = Date.now();
  const cached = dnStatusCache.get(cacheKey);
  const ageMs = cached ? now - cached.ts : Infinity;

  if (!forceFresh && cached && ageMs < DN_STATUS_FRESH_TTL_MS) {
    return cached.data;
  }

  const startRefresh = () => {
    if (dnStatusInflight.has(cacheKey)) return dnStatusInflight.get(cacheKey);
    const p = (async () => {
      const monitorRaw = readMonitorStatus();
      const monitorDn = monitorRaw?.dnVaults?.[runtime.vaultKey]
        || (runtime.dex === 'cetus' ? monitorRaw?.dnVault : null)
        || null;
      const keeper = monitorDn
        ? {
            actionTaken: monitorDn.actionTaken || 'HOLD',
            lastDigest: monitorDn.lastDigest || null,
            lastError: monitorDn.lastError || null,
            cooldownRemainingSec: monitorDn.cooldownRemainingSec || 0,
            lastRehedgeAt: monitorDn.lastRehedgeAt || null,
            lastHarvestAt: monitorDn.lastHarvestAt || null,
            checkedAt: monitorDn.checkedAt || null
          }
        : null;
      const operatorGas = await getOperatorGasTelemetry(monitorDn || monitorRaw?.dnVault || null);

      const naviRates = await defaultNaviService.fetchLivePoolRates();
      if (!vaultId || !cfg.packageId) {
        return {
          success: true,
          deployed: false,
          dex: runtime.dex,
          vaultKey: runtime.vaultKey,
          mode: 'DELTA_NEUTRAL_NAVI',
          network: SUI_CONFIG.network,
          message: runtime.dex === 'turbos'
            ? 'blusky_dn_vault::dn_turbos is ready for Mainnet deployment (DN_TURBOS_VAULT_OBJECT_ID not set yet)'
            : 'blusky_dn_vault is ready for Mainnet deployment (DN_CETUS_VAULT_OBJECT_ID not set yet)',
          naviRates,
          poolId: runtime.dex === 'turbos' ? cfg.turbosPoolId : cfg.cetusPoolId,
          keeper,
          operatorGas,
          timestamp: new Date().toISOString()
        };
      }

      const snapshot = await runtime.builder.getVaultSnapshot(vaultId);
      let userPosition = null;
      if (address && snapshot) {
        const shares = await runtime.builder.listUserShares(address, vaultId);
        const totalUserShares = shares.reduce((acc, s) => acc + BigInt(s.shares), 0n);
        const totalShares = BigInt(snapshot.totalShares || '0');
        const equityUsd = totalShares > 0n ? (Number(totalUserShares) / Number(totalShares)) * snapshot.navUsd : 0;
        userPosition = {
          address,
          shares: totalUserShares.toString(),
          shareObjects: shares,
          equityUsd: Math.round(equityUsd * 10000) / 10000
        };
      }
      return {
        success: true,
        deployed: true,
        dex: runtime.dex,
        vaultKey: runtime.vaultKey,
        network: SUI_CONFIG.network,
        snapshot,
        userPosition,
        naviRates,
        keeper,
        operatorGas,
        timestamp: new Date().toISOString()
      };
    })();
    dnStatusInflight.set(cacheKey, p);
    p.then((data) => {
      dnStatusCache.set(cacheKey, { data, ts: Date.now() });
    }).catch(() => {}).finally(() => {
      dnStatusInflight.delete(cacheKey);
    });
    return p;
  };

  if (!forceFresh && cached && ageMs < DN_STATUS_STALE_TTL_MS) {
    startRefresh();
    return cached.data;
  }

  return startRefresh();
}

function computeDnVaultApyBreakdown(dnSnap, cetusMetrics = null) {
  const lpWeight = Math.max(0, Math.min(1, Number(dnSnap?.naviRates?.lpWeight ?? 0.63)));
  const poolFeeApr = Number(cetusMetrics?.feeApr ?? 0);
  const poolRewardApr = Number(cetusMetrics?.rewardApr ?? 0);
  const lpFeeApr = Math.round(poolFeeApr * lpWeight * 10) / 10;
  const lpRewardApr = Math.round(poolRewardApr * lpWeight * 10) / 10;
  const naviCarryApr = Math.round(Number(dnSnap?.naviRates?.netCarryApyPct ?? 0) * 10) / 10;
  const perfFeePct = Number(dnSnap?.performanceFeeBps ?? 1000) / 100;
  const lpGrossApr = Math.round((lpFeeApr + lpRewardApr) * 10) / 10;
  const perfFeeDeduction = Math.round(lpGrossApr * (perfFeePct / 100) * 10) / 10;
  const grossApr = Math.round((lpGrossApr + naviCarryApr) * 10) / 10;
  const netInvestorApy = Math.round((lpGrossApr - perfFeeDeduction + naviCarryApr) * 10) / 10;
  return {
    lpWeight,
    lpWeightPct: Math.round(lpWeight * 1000) / 10,
    lpFeeApr,
    lpRewardApr,
    naviCarryApr,
    perfFeePct,
    perfFeeDeduction,
    grossApr,
    netInvestorApy
  };
}

function buildDnAvailableVaultEntry(dnEntry, dnData, poolMetrics = null) {
  if (!dnEntry) return null;
  const snap = dnData?.snapshot || null;
  const apy = computeDnVaultApyBreakdown(snap, poolMetrics);
  return {
    key: dnEntry.key,
    label: dnEntry.label,
    shortLabel: dnEntry.shortLabel,
    dex: dnEntry.dex || 'cetus',
    dexName: dnEntry.dexName || (dnEntry.dex === 'turbos' ? 'NAVI + Turbos' : 'NAVI + Cetus'),
    feeTier: dnEntry.feeTier,
    objectId: dnEntry.objectId,
    poolId: dnEntry.poolId,
    deployed: Boolean(dnData?.deployed && snap),
    isDeltaNeutral: true,
    grossApr: apy.grossApr,
    netApy: apy.netInvestorApy,
    tvlUsd: snap ? snap.navUsd : 0
  };
}

async function buildDnVaultDashboardState(userAddress = null, bypassCache = false, selectedDnEntry = null) {
  const dnEntries = getDnVaultCatalogEntries();
  const dnEntry = selectedDnEntry || getDnVaultCatalogEntry() || dnEntries[0];
  if (!dnEntry) throw new Error('On-chain Delta-Neutral vault is not configured');

  const isTurbosDn = dnEntry.dex === 'turbos';
  const otherDnEntry = dnEntries.find((e) => e.key !== dnEntry.key) || null;
  const cetusPoolIdForApr = SUI_CONFIG.dnVault?.cetusPoolId || SUI_CONFIG.pools.cetus_sui_usdc_tight;
  const turbosPoolIdForApr = SUI_CONFIG.dnVault?.turbosPoolId || SUI_CONFIG.pools.turbos_sui_usdc;

  const [dnData, otherDnData, cetusAnalysis, turbosApr] = await Promise.all([
    getLiveDnStatus(userAddress, dnEntry.objectId, bypassCache, dnEntry.dex),
    otherDnEntry ? getLiveDnStatus(null, otherDnEntry.objectId, false, otherDnEntry.dex).catch(() => null) : Promise.resolve(null),
    defaultCetusService.analyzePosition(
      cetusPoolIdForApr,
      74260,
      76270,
      '0x_dn_cetus_active_position',
      null,
      { skipFees: true }
    ).catch(() => null),
    SUI_CONFIG.turbosEnabled
      ? turbosService.getDynamicApr(SUI_CONFIG.strategy.targetBandWidthPct || 10, true, {
          poolId: turbosPoolIdForApr
        }).catch(() => ({ grossApr: 0, feeApr: 0, rewardApr: 0 }))
      : Promise.resolve({ grossApr: 0, feeApr: 0, rewardApr: 0 })
  ]);

  const snap = dnData?.snapshot;
  if (!snap) throw new Error(`Unable to read live ${isTurbosDn ? 'DnTurbosVault' : 'DnCetusVault'} snapshot`);

  const livePrice = snap.currentPrice || cetusAnalysis?.pool?.currentPrice || await fetchLiveSuiPrice();
  const simPrice = resolveScenarioPrice(livePrice, currentScenario);
  const posLowerTick = snap.lowerTick;
  const posUpperTick = snap.upperTick;

  let activePoolMetrics = {};
  let activeRangeMetricsFallback = null;
  if (isTurbosDn) {
    const tRange = snap.rangeMetrics || null;
    const tApr = await turbosService.getDynamicApr(SUI_CONFIG.strategy.targetBandWidthPct || 10, Boolean(tRange?.inRange ?? true), {
      poolId: snap.turbosPoolId || dnEntry.poolId,
      lowerPrice: tRange?.priceLower || 0,
      upperPrice: tRange?.priceUpper || 0
    }).catch(() => turbosApr);
    activePoolMetrics = {
      ...tApr,
      volume24hUsd: tApr?.volume24hUsd || 0,
      liquidityUsd: tApr?.liquidityUsd || 0,
      concentrationMultiplier: tApr?.concentrationMultiplier || 1.0
    };
  } else {
    const dnCetusAnalysis = await defaultCetusService.analyzePosition(
      snap.cetusPoolId || dnEntry.poolId,
      posLowerTick,
      posUpperTick,
      snap.positionId || '0x_dn_cetus_active_position',
      simPrice,
      { pool: snap.pool || cetusAnalysis?.pool || null, skipFees: true }
    ).catch(() => cetusAnalysis);
    activePoolMetrics = dnCetusAnalysis?.metrics || cetusAnalysis?.metrics || {};
    activeRangeMetricsFallback = dnCetusAnalysis?.rangeMetrics || null;
  }

  const cetusMetrics = isTurbosDn ? (cetusAnalysis?.metrics || {}) : activePoolMetrics;
  const turbosMetrics = isTurbosDn ? activePoolMetrics : (turbosApr || {});
  const apy = computeDnVaultApyBreakdown(snap, activePoolMetrics);
  const catalog = getVaultCatalog();
  const cetus005Gross = cetusMetrics.grossApr ?? 0;
  const cetus005Net = Math.round(cetus005Gross * 0.9 * 10) / 10;
  const turbos005Gross = turbosMetrics.grossApr ?? 0;
  const turbos005Net = Math.round(turbos005Gross * 0.9 * 10) / 10;

  const dnBarEntries = dnEntries.map((entry) => {
    const entryData = entry.key === dnEntry.key ? dnData : otherDnData;
    const entryMetrics = entry.dex === 'turbos' ? turbosMetrics : cetusMetrics;
    return buildDnAvailableVaultEntry(entry, entryData, entryMetrics);
  }).filter(Boolean);

  const availableVaults = [
    ...dnBarEntries,
    ...(!catalog.cetus005.retired ? [{
      key: 'cetus005',
      label: catalog.cetus005.label,
      shortLabel: catalog.cetus005.shortLabel,
      dex: 'cetus',
      dexName: catalog.cetus005.dexName,
      feeTier: catalog.cetus005.feeTier,
      objectId: catalog.cetus005.objectId,
      poolId: catalog.cetus005.poolId,
      deployed: Boolean(catalog.cetus005.objectId),
      grossApr: cetus005Gross,
      netApy: cetus005Net
    }] : []),
    ...(SUI_CONFIG.turbosEnabled ? [{
      key: 'turbos005',
      label: catalog.turbos005.label,
      shortLabel: catalog.turbos005.shortLabel,
      dex: 'turbos',
      dexName: catalog.turbos005.dexName,
      feeTier: catalog.turbos005.feeTier,
      objectId: catalog.turbos005.objectId,
      poolId: catalog.turbos005.poolId,
      deployed: Boolean(catalog.turbos005.objectId),
      grossApr: turbos005Gross,
      netApy: turbos005Net
    }] : [])
  ].filter(Boolean);

  const totalSharesNum = Number(snap.totalShares || '0');
  const rawTvlUsd = Number(snap.navUsd || 0);
  const dailyGrossYieldUsd = (rawTvlUsd * (apy.grossApr / 100)) / 365;
  const dailyNetYieldUsd = (rawTvlUsd * (apy.netInvestorApy / 100)) / 365;
  const annualProtocolRevenueUsd = (rawTvlUsd * ((apy.lpFeeApr + apy.lpRewardApr) / 100)) * (apy.perfFeePct / 100);
  const dailyProtocolRevenueUsd = annualProtocolRevenueUsd / 365;

  const uPos = dnData.userPosition;
  let userPosition = null;
  if (userAddress) {
    const userSharesNum = uPos ? Number(uPos.shares || '0') : 0;
    const equityUsd = uPos ? Number(uPos.equityUsd || 0) : 0;
    const hasPos = userSharesNum > 0;
    const shareFraction = totalSharesNum > 0 ? userSharesNum / totalSharesNum : 0;
    const costInfo = hasPos
      ? await fetchDnUserCostBasis(userAddress, snap.vaultId, snap.packageId, userSharesNum, dnEntry.dex)
      : null;
    const initialDepositUsd = hasPos ? (costInfo ? costInfo.costBasisUsd : equityUsd) : 0;
    const pnlUsd = hasPos ? Math.round((equityUsd - initialDepositUsd) * 10000) / 10000 : 0;
    const pnlPct = hasPos && initialDepositUsd > 0 ? Math.round((pnlUsd / initialDepositUsd) * 10000) / 100 : 0;

    let earnedYieldUsd = 0;
    let elapsedDays = 0;
    if (hasPos && costInfo?.firstActiveDepositTs > 0) {
      const vaultHarvestedLpUsd = await fetchDnHarvestedLpFeesSinceUsd(
        snap.vaultId,
        snap.packageId,
        dnEntry.dex,
        costInfo.firstActiveDepositTs,
        livePrice
      );
      const userLpFeesUsd = vaultHarvestedLpUsd * shareFraction;
      elapsedDays = Math.max(0, (Date.now() - costInfo.firstActiveDepositTs) / 86_400_000);
      const naviCarryRate = Math.max(0, Number(apy.naviCarryApr || 0)) / 100;
      const naviCarryUsd = initialDepositUsd * naviCarryRate * (elapsedDays / 365);
      earnedYieldUsd = Math.max(0, userLpFeesUsd + naviCarryUsd);
    } else if (hasPos && pnlUsd > 0) {
      earnedYieldUsd = pnlUsd;
    }
    const earnedYieldPct = hasPos && initialDepositUsd > 0
      ? Math.round((earnedYieldUsd / initialDepositUsd) * 10000) / 100
      : 0;
    const earnedYieldApr = hasPos && initialDepositUsd > 0 && elapsedDays >= 1
      ? Math.round((earnedYieldUsd / initialDepositUsd) * (365 / elapsedDays) * 1000) / 10
      : null;

    userPosition = {
      address: userAddress,
      hasPosition: hasPos,
      shares: userSharesNum,
      shareObjects: uPos?.shareObjects || [],
      shareOfPoolPct: Math.round(shareFraction * 10000) / 100,
      currentValuationUsd: Math.round(equityUsd * 10000) / 10000,
      initialDepositUsd: Math.round(initialDepositUsd * 10000) / 10000,
      earnedYieldUsd: Math.round(earnedYieldUsd * 10000) / 10000,
      earnedYieldPct,
      earnedYieldApr,
      positionAgeDays: Math.round(elapsedDays * 10) / 10,
      netPnlUsd: pnlUsd,
      netPnlPct: pnlPct,
      accruedYieldUsd: Math.round(pnlUsd * 100) / 100,
      accruedYieldExactUsd: pnlUsd,
      hasCostBasis: costInfo !== null,
      unclaimedFeeShareUsd: 0,
      isDeltaNeutral: true
    };
  }

  const monitorStatus = readMonitorStatus();
  const dnRecentEvents = [
    ...vaultApi.historicalEvents.filter((e) => e.vaultKey === dnEntry.key).slice(0, 5),
    {
      id: `dn_vault_live_${snap.positionId || snap.vaultId}`,
      type: 'VAULT_LIVE',
      vaultKey: dnEntry.key,
      vaultId: snap.vaultId,
      positionNftId: snap.positionId,
      lowerTick: snap.lowerTick,
      upperTick: snap.upperTick,
      totalUsdc: snap.legs.naviUsdcCollateral + snap.legs.lpUsdc,
      totalSui: snap.legs.lpSui,
      tvlUsd: snap.navUsd,
      timestamp: dnData.timestamp || new Date().toISOString()
    }
  ];

  const accruedFeesUsd = Math.round(((snap.legs.accruedFeeUsdc || 0) + (snap.legs.accruedFeeSui || 0) * livePrice) * 10000) / 10000;
  const rangeMetrics = snap.rangeMetrics || activeRangeMetricsFallback || {};
  const targetLower = Math.round(simPrice * (1 - (SUI_CONFIG.strategy.targetBandWidthPct || 10) / 100) * 10000) / 10000;
  const targetUpper = Math.round(simPrice * (1 + (SUI_CONFIG.strategy.targetBandWidthPct || 10) / 100) * 10000) / 10000;
  const activePoolId = isTurbosDn ? (snap.turbosPoolId || dnEntry.poolId) : (snap.cetusPoolId || dnEntry.poolId);
  const dexDisplayLong = isTurbosDn ? 'NAVI + Turbos Finance' : 'NAVI + Cetus Protocol';
  const dexDisplayShort = isTurbosDn ? 'NAVI + Turbos' : 'NAVI + Cetus';
  const vaultTitle = isTurbosDn
    ? 'BluSky Delta-Neutral Vault (NAVI + Turbos 0.05%)'
    : 'BluSky Delta-Neutral Vault (NAVI + Cetus 0.05%)';

  return {
    scenario: currentScenario,
    executionMode: SUI_CONFIG.executionMode,
    hedgingEnabled: true,
    operatorAddress,
    liveMarketPrice: livePrice,
    currentPrice: simPrice,
    monitor: monitorStatus,
    clmm: {
      dex: dexDisplayLong,
      vaultKey: dnEntry.key,
      feeTier: '0.05%',
      poolId: activePoolId,
      positionNftId: snap.positionId || 'None',
      lowerTick: snap.lowerTick,
      upperTick: snap.upperTick,
      isRebalancing: false,
      price: simPrice,
      lowerPrice: rangeMetrics.priceLower || 0,
      upperPrice: rangeMetrics.priceUpper || 0,
      progressPct: rangeMetrics.progressPct || 0,
      nearestBoundaryPct: rangeMetrics.nearestBoundaryDistancePct || 0,
      inRange: Boolean(rangeMetrics.inRange),
      isDriftTriggered: Boolean(rangeMetrics.isDriftTriggered),
      accruedFeesUsd,
      accruedFeesSui: snap.legs.accruedFeeSui || 0,
      accruedFeesUsdc: snap.legs.accruedFeeUsdc || 0,
      isSimulatedFees: false,
      shouldRebalance: Boolean(snap.actions?.shouldRebalance),
      rebalanceAction: snap.actions?.shouldRebalance ? 'REBALANCE_PENDING' : 'HOLDING',
      targetNewBand: snap.actions?.shouldRebalance ? { lower: targetLower, upper: targetUpper } : null,
      volume24hUsd: activePoolMetrics.volume24hUsd || 0,
      poolLiquidityUsd: activePoolMetrics.liquidityUsd || 0,
      concentrationMultiplier: activePoolMetrics.concentrationMultiplier || 1.0
    },
    hedging: {
      enabled: true,
      mode: 'DELTA_NEUTRAL_NAVI',
      market: 'NAVI SUI Borrow Hedge',
      source: 'On-Chain NAVI Protocol',
      accountAddress: snap.naviAccountOwner,
      spotDeltaSui: snap.delta.spotSui,
      spotDeltaUsd: Math.round(snap.delta.spotSui * livePrice * 10000) / 10000,
      perpShortSizeSui: snap.delta.shortSui,
      perpShortNotionalUsd: snap.legs.naviDebtUsd,
      netDeltaSui: snap.delta.netDeltaSui,
      netDeltaUsd: snap.delta.netDeltaUsd,
      deltaDriftPct: snap.delta.deltaDriftPct,
      annualizedFundingApr: apy.naviCarryApr,
      vaultFundingImpactApr: apy.naviCarryApr,
      netApy: apy.netInvestorApy
    },
    vault: {
      vaultKey: dnEntry.key,
      isDeltaNeutral: true,
      dex: dnEntry.dex,
      dexName: dexDisplayShort,
      feeTier: '0.05%',
      poolId: activePoolId,
      availableVaults,
      isLiveVault: true,
      vaultId: snap.vaultId,
      packageId: snap.packageId,
      callPackageId: dnEntry.callPackageId,
      vaultName: vaultTitle,
      underlyingPair: 'Circle USDC (100% Pure USDC In/Out)',
      strategyType: `100% On-Chain Delta-Neutral (NAVI Borrow Hedge + ${isTurbosDn ? 'Turbos' : 'Cetus'} 0.05%)`,
      tvlUsd: snap.navUsd,
      maxTvlUsdc: snap.maxTvlUsdc,
      sharePriceUsd: snap.navPerShareUsd,
      sharePriceUnit: 'per 1M raw shares',
      totalShares: totalSharesNum,
      balances: {
        totalUsdc: Math.round((snap.legs.naviUsdcCollateral + snap.legs.lpUsdc) * 10000) / 10000,
        totalSui: snap.legs.lpSui,
        naviUsdcCollateral: snap.legs.naviUsdcCollateral,
        naviSuiDebt: snap.legs.naviSuiDebt,
        lpUsdc: snap.legs.lpUsdc,
        lpSui: snap.legs.lpSui,
        lpValueUsd: snap.legs.lpValueUsd
      },
      performanceFeePct: `${apy.perfFeePct}%`,
      managementFeePct: '0.0%',
      apy: {
        grossTradingApr: `${apy.grossApr}%`,
        feeApr: `${apy.lpFeeApr}%`,
        rewardApr: `${apy.lpRewardApr}%`,
        naviCarryApr: `${apy.naviCarryApr >= 0 ? '+' : ''}${apy.naviCarryApr}%`,
        lpWeightPct: apy.lpWeightPct,
        bluefinFundingApr: `${apy.naviCarryApr >= 0 ? '+' : ''}${apy.naviCarryApr}% NAVI Carry`,
        protocolFeeDeduction: `-${apy.perfFeeDeduction.toFixed(1)}%`,
        rehedgeChurnCost: '0.0%',
        netInvestorApy: `${apy.netInvestorApy}%`,
        isDynamic: true,
        methodology: 'onchain_navi_dn_active_L'
      },
      economics: {
        dailyGrossYieldUsd: Math.round(dailyGrossYieldUsd * 10000) / 10000,
        dailyNetYieldUsd: Math.round(dailyNetYieldUsd * 10000) / 10000,
        dailyProtocolFeeEarnedUsd: Math.round(dailyProtocolRevenueUsd * 10000) / 10000,
        annualProtocolFeeEarnedUsd: Math.round(annualProtocolRevenueUsd * 10000) / 10000,
        feeTreasuryAddress: SUI_CONFIG.feeTreasuryAddress
      },
      dualDexRouting: {
        primaryDex: dexDisplayLong,
        cetusGrossApr: `${cetus005Gross}%`,
        turbosGrossApr: `${turbos005Gross}%`,
        spreadPct: `${Math.round((cetus005Gross - turbos005Gross) * 10) / 10}%`
      },
      recentEvents: dnRecentEvents
    },
    vaultAllocation: {
      isDeltaNeutral: true,
      totalUsdc: snap.navUsd,
      totalSui: 0,
      usdcPct: 100,
      suiPct: 0,
      totalShares: snap.totalShares,
      maxTvlUsdc: snap.maxTvlUsdc,
      remainingCapUsd: Math.max(0, Math.round((snap.maxTvlUsdc - snap.navUsd) * 100) / 100),
      naviUsdcCollateral: snap.legs.naviUsdcCollateral,
      naviSuiDebt: snap.legs.naviSuiDebt,
      lpValueUsd: snap.legs.lpValueUsd,
      healthFactor: snap.health.healthFactor
    },
    userPosition,
    dnSnapshot: snap,
    network: SUI_CONFIG.network,
    isTestnet: SUI_CONFIG.isTestnet,
    timestamp: new Date().toISOString()
  };
}

function getVaultRuntime(vaultKeyOrId = null) {
  const vaultConfig = resolveVaultConfig(vaultKeyOrId);
  const isTurbos = vaultConfig.dex === 'turbos';
  return {
    vaultConfig,
    dexService: isTurbos ? turbosService : defaultCetusService,
    builder: isTurbos ? turbosPtbBuilder : ptbBuilder
  };
}

function sendJson(res, statusCode, payload) {
  res.writeHead(statusCode, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(payload));
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let body = '';
    req.on('data', (chunk) => {
      body += chunk;
      if (body.length > 1_000_000) reject(new Error('Request payload too large'));
    });
    req.on('end', () => {
      try {
        resolve(JSON.parse(body || '{}'));
      } catch {
        reject(new Error('Invalid JSON payload'));
      }
    });
    req.on('error', reject);
  });
}

function hashBytesBase64(bytesBase64) {
  return crypto.createHash('sha256').update(String(bytesBase64 || '')).digest('hex');
}

function storePreparedTx(entry) {
  const now = Date.now();
  for (const [k, v] of pendingPreparedTxs.entries()) {
    if (now - v.createdAt > PREPARED_TX_TTL_MS) pendingPreparedTxs.delete(k);
  }
  const key = hashBytesBase64(entry.bytesBase64);
  pendingPreparedTxs.set(key, { ...entry, createdAt: now });
  return key;
}

async function getUserVaultShareObjects(userAddress, vaultSnapshot) {
  const grpcClient = defaultCetusService.grpcClient;
  if (!grpcClient || !vaultSnapshot) return [];
  const shareType = `${SUI_CONFIG.vault.packageId}::vault::VaultShare<${vaultSnapshot.coinTypeA}, ${vaultSnapshot.coinTypeB}>`;
  return listAllOwnedVaultShares(grpcClient, userAddress, vaultSnapshot.vaultId, shareType);
}

function clampGasPriorityMultiplier(value, fallback = 5) {
  const num = Number(value);
  if (!Number.isFinite(num) || num <= 0) return fallback;
  return Math.max(1, Math.min(50, Math.round(num)));
}

async function prepareLivePtbResponse({ ptbResult, action, userAddress, gasPriorityMultiplier = 5 }) {
  const priorityMultiplier = clampGasPriorityMultiplier(gasPriorityMultiplier, 5);
  let baseRefPrice = 100n;
  try {
    const rgp = await defaultCetusService.grpcClient.getReferenceGasPrice();
    const parsed = BigInt(rgp?.referenceGasPrice || 100);
    if (parsed > 0n) baseRefPrice = parsed;
  } catch {}
  const uncappedGasPrice = baseRefPrice * BigInt(priorityMultiplier);
  const targetGasPrice = uncappedGasPrice > 50000n ? 50000n : uncappedGasPrice;
  ptbResult.tx.setGasPrice(targetGasPrice);

  const txBytes = await ptbResult.tx.build({ client: defaultCetusService.grpcClient });
  const bytesBase64 = toBase64(txBytes);
  const txJson = await ptbResult.tx.toJSON();

  const simRes = await defaultCetusService.grpcClient.simulateTransaction({
    transaction: txBytes,
    include: { effects: true, balanceChanges: true }
  });
  const simTx = simRes.$kind === 'Transaction' ? simRes.Transaction : simRes.FailedTransaction;
  if (simRes.$kind === 'FailedTransaction' || !simTx?.status?.success) {
    throw new Error(`Dry-run simulation failed: ${JSON.stringify(simTx?.status?.error || simRes)}`);
  }

  const gasUsed = simTx?.effects?.gasUsed;
  const netGasMist =
    Number(gasUsed?.computationCost || 0) +
    Number(gasUsed?.storageCost || 0) -
    Number(gasUsed?.storageRebate || 0);
  const summary = {
    ...ptbResult.summary,
    estGasSui: Math.max(0, netGasMist) / 1e9,
    gasPriceMist: targetGasPrice.toString(),
    referenceGasPriceMist: baseRefPrice.toString(),
    gasPriorityMultiplier: priorityMultiplier,
    requiresOperatorCosign: Boolean(ptbResult?.requiresOperatorCosign)
  };

  storePreparedTx({ action, userAddress, bytesBase64, summary });
  return { success: true, txJson, bytesBase64, summary, steps: ptbResult.steps };
}

async function executeSignedLivePtb({ bytesBase64, signature, userAddress, expectedAction }) {
  if (!bytesBase64 || !signature || !userAddress) {
    throw new Error('Missing signed transaction bytes, signature, or userAddress');
  }
  const grpcClient = defaultCetusService.grpcClient;
  if (!grpcClient) throw new Error('Sui gRPC client unavailable');

  const key = hashBytesBase64(bytesBase64);
  const pending = pendingPreparedTxs.get(key);
  const txBytes = fromBase64(bytesBase64);
  const signatures = [signature];

  if (pending?.summary?.requiresOperatorCosign) {
    if (pending.action !== expectedAction || pending.userAddress.toLowerCase() !== userAddress.toLowerCase()) {
      throw new Error('Transaction mismatch or expired preparation; please re-prepare before signing');
    }
    if (!operatorWallet.isConfigured()) {
      throw new Error('Operator keypair is not configured on backend for co-signing');
    }
    const opSigned = await operatorWallet.getKeypair().signTransaction(txBytes);
    signatures.push(opSigned.signature);
  }

  pendingPreparedTxs.delete(key);

  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures,
    include: { effects: true, events: true, balanceChanges: true }
  });
  const txRecord = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  const digest = txRecord?.digest;
  if (digest) {
    await grpcClient.waitForTransaction({ digest });
  }
  if (execRes.$kind === 'FailedTransaction' || !txRecord?.status?.success) {
    const rawErr = txRecord?.status?.error || execRes;
    const congestedList = rawErr?.CongestedObjects?.objects || [];
    const errDetail = JSON.stringify(rawErr);
    if (rawErr?.$kind === 'CongestedObjects' || errDetail.includes('SharedObjectCongestion')) {
      const objPreview = congestedList.length > 0 ? congestedList.map((id) => `${id.slice(0, 10)}...${id.slice(-6)}`).join(', ') : 'shared DEX pool';
      const err = new Error(`Shared pool object temporarily congested (${objPreview}). No VaultShares or funds were spent — please retry with higher priority gas.`);
      err.code = 'SHARED_OBJECT_CONGESTION';
      err.digest = digest || null;
      err.congestedObjects = congestedList;
      throw err;
    }
    const err = new Error(`On-chain transaction failed${digest ? ` (${digest})` : ''}: ${errDetail}`);
    err.digest = digest || null;
    throw err;
  }

  return {
    digest,
    events: (txRecord.events || []).map((e) => ({ type: e.eventType, json: e.json })),
    balanceChanges: txRecord.balanceChanges || [],
    summary: pending?.summary || null
  };
}

function readMonitorStatus() {
  try {
    if (!fs.existsSync(MONITOR_STATUS_PATH)) return null;
    const raw = fs.readFileSync(MONITOR_STATUS_PATH, 'utf8');
    const parsed = JSON.parse(raw);
    const ageMs = parsed?.updatedAt ? (Date.now() - new Date(parsed.updatedAt).getTime()) : Infinity;
    return {
      ...parsed,
      ageSec: Number.isFinite(ageMs) ? Math.max(0, Math.round(ageMs / 1000)) : null,
      isActive: Number.isFinite(ageMs) && ageMs < 120000
    };
  } catch {
    return null;
  }
}

function buildLiveRecentEvents(vaultSnapshot, monitorStatus, currentPrice) {
  const events = [];
  if (Array.isArray(monitorStatus?.recentEvents)) {
    events.push(...monitorStatus.recentEvents);
  }
  if (vaultSnapshot) {
    events.push({
      id: `live_vault_${vaultSnapshot.positionNftId || vaultSnapshot.vaultId}`,
      type: 'VAULT_LIVE',
      vaultId: vaultSnapshot.vaultId,
      positionNftId: vaultSnapshot.positionNftId,
      lowerTick: vaultSnapshot.position?.lowerTick ?? vaultSnapshot.currentLowerTick,
      upperTick: vaultSnapshot.position?.upperTick ?? vaultSnapshot.currentUpperTick,
      totalUsdc: vaultSnapshot.totalUsdc,
      totalSui: vaultSnapshot.totalSui,
      tvlUsd: Math.round((vaultSnapshot.totalUsdc + vaultSnapshot.totalSui * currentPrice) * 100) / 100,
      timestamp: monitorStatus?.updatedAt || new Date().toISOString()
    });
  }
  return events.length > 0 ? events : null;
}

let immediateHedgeSyncInflight = null;

async function triggerImmediateHedgeSync(reason = 'vault_tx') {
  if (SUI_CONFIG.executionMode !== 'LIVE' || !SUI_CONFIG.hedging.enabled) {
    return null;
  }
  if (immediateHedgeSyncInflight) {
    return immediateHedgeSyncInflight;
  }
  immediateHedgeSyncInflight = (async () => {
    try {
      const catalog = getVaultCatalog();
      const entries = [];
      for (const vCfg of Object.values(catalog)) {
        if (!vCfg?.objectId) continue;
        const dexService = vCfg.dex === 'turbos' ? turbosService : defaultCetusService;
        const snap = await dexService.getVaultSnapshot(vCfg.objectId).catch(() => null);
        if (!snap?.positionNftId || !snap?.pool) continue;
        const analysis = await dexService.analyzePosition(
          snap.pool.objectId,
          snap.position.lowerTick,
          snap.position.upperTick,
          snap.positionNftId
        ).catch(() => null);
        if (analysis) {
          entries.push({ vaultCfg: vCfg, liveVaultSnapshot: snap, analysis });
        }
      }
      if (entries.length === 0) return null;

      const report = await hedgingEngine.evaluateMultiVaultHedge(entries, null, {
        executeOrders: true,
        minOrderSizeSui: 1.0
      });

      const existing = readMonitorStatus();
      if (existing) {
        const updated = {
          ...existing,
          updatedAt: new Date().toISOString(),
          hedging: {
            ...(existing.hedging || {}),
            timestamp: report.timestamp,
            spotDeltaSui: report.spotMetrics?.spotDeltaSui,
            spotDeltaUsd: report.spotMetrics?.spotDeltaUsd,
            perpShortSizeSui: report.perpStatus?.shortSizeSui,
            perpShortNotionalUsd: report.perpStatus?.notionalUsd,
            netDeltaSui: report.deltaStatus?.netDeltaSui,
            netDeltaUsd: report.deltaStatus?.netDeltaUsd,
            deltaDriftPct: report.deltaStatus?.deltaDriftPct,
            adjustmentAction: report.deltaStatus?.adjustmentAction,
            adjustmentResult: report.adjustmentResult,
            hedgeCapacity: report.hedgeCapacity || null,
            marginAvailableUsd: report.perpStatus?.marginAvailableUsd,
            totalAccountValueUsd: report.perpStatus?.totalAccountValueUsd,
            vaultBreakdown: report.vaultBreakdown
          }
        };
        const tmpPath = `${MONITOR_STATUS_PATH}.tmp`;
        fs.writeFileSync(tmpPath, JSON.stringify(updated, null, 2));
        fs.renameSync(tmpPath, MONITOR_STATUS_PATH);
      }
      statusCache.clear();
      if (report?.adjustmentResult) {
        console.log(`⚡ [Immediate Hedge Sync (${reason})] ${report.adjustmentResult.description}`);
      } else {
        console.log(`🛡️ [Immediate Hedge Sync (${reason})] Δ=${report?.deltaStatus?.netDeltaSui?.toFixed(2)} SUI (${report?.deltaStatus?.deltaDriftPct?.toFixed(2)}% drift)`);
      }
      return report;
    } catch (err) {
      console.warn(`⚠️ [Immediate Hedge Sync (${reason})] skipped:`, err.message);
      return null;
    } finally {
      immediateHedgeSyncInflight = null;
    }
  })();
  return immediateHedgeSyncInflight;
}

function resolveScenarioPrice(livePrice, scenario) {
  if (scenario === 'drift') {
    return Math.round(livePrice * 0.85 * 10000) / 10000; // -15% drop -> breaches active band!
  }
  if (scenario === 'hedge') {
    return Math.round(livePrice * 0.94 * 10000) / 10000; // -6% drop -> in-range, triggers Perp delta re-hedge
  }
  return livePrice;
}

async function getLiveState(userAddress = null, vaultKey = null, bypassCache = false) {
  const catalogForRoute = getVaultCatalog();
  const clmmRetired = Boolean(catalogForRoute.cetus005?.retired);
  const dnEntries = getDnVaultCatalogEntries();
  let effectiveVaultKey = !SUI_CONFIG.turbosEnabled && vaultKey === 'dn_turbos005'
    ? 'dn_cetus005'
    : (!SUI_CONFIG.turbosEnabled && vaultKey === 'turbos005' ? (clmmRetired ? 'dn_cetus005' : 'cetus005') : vaultKey);
  if (clmmRetired && dnEntries.length > 0 && (!effectiveVaultKey || effectiveVaultKey === 'cetus005' || effectiveVaultKey === 'cetus025')) {
    effectiveVaultKey = dnEntries[0].key;
  }
  const matchedDnEntry = effectiveVaultKey
    ? dnEntries.find((e) => e.key === effectiveVaultKey || String(effectiveVaultKey).toLowerCase() === e.objectId.toLowerCase())
    : null;
  if (matchedDnEntry) {
    const dnCacheKey = `${matchedDnEntry.key}:${String(userAddress || '').toLowerCase()}:${currentScenario}`;
    const cachedDn = !bypassCache ? statusCache.get(dnCacheKey) : null;
    const dnAgeMs = cachedDn ? (Date.now() - cachedDn.ts) : Infinity;
    if (cachedDn && dnAgeMs < STATUS_FRESH_TTL_MS) return cachedDn.data;
    const refreshDn = () => {
      if (statusInflight.has(dnCacheKey)) return statusInflight.get(dnCacheKey);
      const p = buildDnVaultDashboardState(userAddress, bypassCache, matchedDnEntry);
      statusInflight.set(dnCacheKey, p);
      p.then((data) => {
        statusCache.set(dnCacheKey, { data, ts: Date.now() });
      }).catch(() => {}).finally(() => {
        statusInflight.delete(dnCacheKey);
      });
      return p;
    };
    if (cachedDn && dnAgeMs < STATUS_STALE_TTL_MS) {
      refreshDn();
      return cachedDn.data;
    }
    return refreshDn();
  }

  const { vaultConfig, dexService } = getVaultRuntime(effectiveVaultKey);
  const cacheKey = `${vaultConfig.key}:${String(userAddress || '').toLowerCase()}:${currentScenario}`;
  const cached = !bypassCache ? statusCache.get(cacheKey) : null;
  const ageMs = cached ? (Date.now() - cached.ts) : Infinity;

  if (cached && ageMs < STATUS_FRESH_TTL_MS) {
    return cached.data;
  }

  const startRefresh = () => {
    if (statusInflight.has(cacheKey)) {
      return statusInflight.get(cacheKey);
    }
    const p = (async () => {
  const vaultId = vaultConfig.objectId;
  const vaultSnapshot = (vaultId && /^0x[0-9a-fA-F]{32,64}$/.test(vaultId))
    ? await dexService.getVaultSnapshot(vaultId).catch(() => null)
    : null;

  const livePrice = vaultSnapshot?.pool?.currentPrice || await fetchLiveSuiPrice();
  const simPrice = resolveScenarioPrice(livePrice, currentScenario);

  const isCoinASui = Boolean(vaultConfig.isCoinASui);
  const fallbackBand = computeTargetTickRange(
    livePrice,
    SUI_CONFIG.strategy.targetBandWidthPct || 10,
    vaultConfig.tickSpacing || 10,
    isCoinASui ? SUI_CONFIG.decimals.SUI : SUI_CONFIG.decimals.USDC,
    isCoinASui ? SUI_CONFIG.decimals.USDC : SUI_CONFIG.decimals.SUI,
    isCoinASui
  );

  const targetPoolId = vaultSnapshot?.pool?.objectId || vaultConfig.poolId;
  const posLowerTick = vaultSnapshot?.position?.lowerTick ?? fallbackBand.lowerTick;
  const posUpperTick = vaultSnapshot?.position?.upperTick ?? fallbackBand.upperTick;
  const posNftId = vaultSnapshot?.positionNftId || `0x_${vaultConfig.dex}_active_vault_position`;
  const hasLivePos = Boolean(vaultSnapshot?.positionNftId && currentScenario === 'normal');

  const catalog = getVaultCatalog();
  const siblingVaults = (currentScenario === 'normal' && SUI_CONFIG.executionMode === 'LIVE')
    ? Object.values(catalog).filter((v) => v?.objectId && !v.retired && v.key !== vaultConfig.key && /^0x[0-9a-fA-F]{32,64}$/.test(v.objectId))
    : [];

  // 1. Run CLMM analysis (reusing preloaded pool/position), sibling vault snapshots, accrued fees, and recent Bluefin fills in parallel
  const [clmmAnalysis, liveFees, siblingSnapshots, recentBluefinFills] = await Promise.all([
    dexService.analyzePosition(
      targetPoolId,
      posLowerTick,
      posUpperTick,
      posNftId,
      simPrice,
      { pool: vaultSnapshot?.pool || null, position: vaultSnapshot?.position || null, skipFees: hasLivePos }
    ),
    (hasLivePos && vaultSnapshot?.pool)
      ? dexService.getVaultAccruedFees(
          vaultSnapshot.vaultId,
          vaultSnapshot.pool,
          vaultConfig.callPackageId || vaultConfig.packageId,
          operatorAddress || SUI_CONFIG.feeTreasuryAddress,
          vaultSnapshot.position
        )
      : Promise.resolve(null),
    Promise.all(siblingVaults.map(async (vCfg) => {
      const sDex = vCfg.dex === 'turbos' ? turbosService : defaultCetusService;
      const snap = await sDex.getVaultSnapshot(vCfg.objectId).catch(() => null);
      return { vCfg, snap };
    })),
    (SUI_CONFIG.executionMode === 'LIVE' && SUI_CONFIG.hedging.enabled)
      ? hedgingEngine.bluefinService.getRecentTrades(5).catch(() => [])
      : Promise.resolve([])
  ]);

  const userPosition = userAddress
    ? await vaultApi.getUserPosition(userAddress, simPrice, vaultSnapshot, liveFees?.compoundedYieldUsd || 0)
    : null;

  if (hasLivePos) {
    const resolvedFees = liveFees || {
      feeA_Sui: 0,
      feeB_Usdc: 0,
      totalFeesUsd: 0,
      protocolFeeUsd: 0,
      compoundedYieldUsd: 0,
      isSimulated: false
    };
    clmmAnalysis.accruedFees = resolvedFees;
    clmmAnalysis.viability = evaluateEconomicViability(
      resolvedFees.totalFeesUsd,
      0.008,
      SUI_CONFIG.strategy.maxCostToFeeRatio,
      SUI_CONFIG.strategy.minFeesBeforeRebalanceUsd,
      !clmmAnalysis.rangeMetrics.inRange
    );
    clmmAnalysis.shouldRebalance =
      clmmAnalysis.rangeMetrics.isDriftTriggered && clmmAnalysis.viability.isViable;
  }

  const monitorStatus = readMonitorStatus();
  const liveRecentEvents = buildLiveRecentEvents(vaultSnapshot, monitorStatus, simPrice);
  const hedgingActive = SUI_CONFIG.hedging.enabled || currentScenario === 'hedge';

  // 2. Vault Summary (computed using live selected Mainnet vault snapshot)
  const vaultSummary = await vaultApi.getPublicVaultSummary(simPrice, {
    vaultConfig,
    vaultSnapshot,
    ...(vaultConfig.dex === 'turbos' ? { turbosAnalysis: clmmAnalysis } : { cetusAnalysis: clmmAnalysis }),
    recentEvents: liveRecentEvents,
    hedgingEnabled: hedgingActive
  });

  // Prepend all live On-Chain Delta-Neutral vaults (NAVI + Cetus / Turbos) into the top vault selector bar
  if (dnEntries.length > 0 && Array.isArray(vaultSummary.availableVaults)) {
    try {
      const dnBarItems = await Promise.all(dnEntries.map(async (entry) => {
        const dnDataForBar = await getLiveDnStatus(null, entry.objectId, false, entry.dex).catch(() => null);
        const poolMetrics = entry.dex === 'turbos'
          ? (vaultSummary.dexPools?.turbos005 || vaultSummary.dexPools?.turbos || null)
          : (vaultSummary.dexPools?.cetus005 || vaultSummary.dexPools?.cetus || null);
        return buildDnAvailableVaultEntry(entry, dnDataForBar, poolMetrics);
      }));
      for (const dnBarEntry of dnBarItems.reverse()) {
        if (dnBarEntry && !vaultSummary.availableVaults.some((v) => v.key === dnBarEntry.key)) {
          vaultSummary.availableVaults.unshift(dnBarEntry);
        }
      }
    } catch {}
  }

  // 3. Hedging Evaluation (combine all live vaults when on Mainnet normal state so account-wide Bluefin short matches combined spot SUI)
  const activeVaultBreakdown = [];
  if (vaultSnapshot) {
    activeVaultBreakdown.push({
      key: vaultConfig.key,
      label: vaultConfig.shortLabel || vaultConfig.key,
      spotSui: Math.round(Number(vaultSnapshot.totalSui || 0) * 10000) / 10000,
      usdcHeld: Math.round(Number(vaultSnapshot.totalUsdc || 0) * 10000) / 10000
    });
  }
  for (const sib of (siblingSnapshots || [])) {
    if (!sib?.snap) continue;
    activeVaultBreakdown.push({
      key: sib.vCfg.key,
      label: sib.vCfg.shortLabel || sib.vCfg.key,
      spotSui: Math.round(Number(sib.snap.totalSui || 0) * 10000) / 10000,
      usdcHeld: Math.round(Number(sib.snap.totalUsdc || 0) * 10000) / 10000
    });
  }
  const useCombinedHedgeView = currentScenario === 'normal' && activeVaultBreakdown.length > 0;
  const combinedSpotDeltaSui = useCombinedHedgeView
    ? activeVaultBreakdown.reduce((sum, b) => sum + b.spotSui, 0)
    : (vaultSnapshot ? vaultSnapshot.totalSui : undefined);
  const combinedUsdcHeld = useCombinedHedgeView
    ? activeVaultBreakdown.reduce((sum, b) => sum + b.usdcHeld, 0)
    : (vaultSnapshot ? vaultSnapshot.totalUsdc : undefined);

  let hedgingState;
  if (hedgingActive) {
    const isSimulatedScenario = currentScenario === 'hedge';
    const activeEngine = isSimulatedScenario
      ? new HedgingEngine({ turbosService, forceVirtual: true, initialShortSizeSui: Math.max(10, Math.round((vaultSnapshot?.totalSui || 371.729) * 1000) / 1000) })
      : hedgingEngine;
    const hedgeReport = await activeEngine.evaluateAndHedge(clmmAnalysis, simPrice, {
      spotDeltaSui: combinedSpotDeltaSui,
      usdcHeld: combinedUsdcHeld,
      grossApr: parseFloat(vaultSummary.apy.grossTradingApr) || undefined,
      executeOrders: isSimulatedScenario,
      vaultBreakdown: activeVaultBreakdown.length > 0 ? activeVaultBreakdown : null
    });
    hedgingState = {
      enabled: true,
      mode: isSimulatedScenario ? 'DELTA_NEUTRAL_SIMULATED' : 'DELTA_NEUTRAL',
      market: hedgeReport.perpStatus.market,
      source: hedgeReport.perpStatus.source,
      accountAddress: hedgeReport.perpStatus.accountAddress,
      accountExists: hedgeReport.perpStatus.accountExists,
      accountNeedsDeposit: hedgeReport.perpStatus.accountNeedsDeposit,
      marginAvailableUsd: hedgeReport.perpStatus.marginAvailableUsd,
      totalAccountValueUsd: hedgeReport.perpStatus.totalAccountValueUsd,
      spotDeltaSui: hedgeReport.spotMetrics.spotDeltaSui,
      spotDeltaUsd: hedgeReport.spotMetrics.spotDeltaUsd,
      perpShortSizeSui: hedgeReport.perpStatus.shortSizeSui,
      perpShortNotionalUsd: hedgeReport.perpStatus.notionalUsd,
      netDeltaSui: hedgeReport.deltaStatus.netDeltaSui,
      netDeltaUsd: hedgeReport.deltaStatus.netDeltaUsd,
      deltaDriftPct: hedgeReport.deltaStatus.deltaDriftPct,
      requiresRehedge: hedgeReport.deltaStatus.requiresRehedge,
      adjustmentAction: hedgeReport.deltaStatus.adjustmentAction,
      adjustmentResult: hedgeReport.adjustmentResult,
      fundingRate8hPct: hedgeReport.fundingInfo.rate8hPct,
      annualizedFundingApr: hedgeReport.fundingInfo.annualizedApr,
      vaultFundingImpactApr: hedgeReport.apyBreakdown.annualizedFundingApr,
      spot8hFundingApr: hedgeReport.fundingInfo.spot8hAnnualizedApr ?? hedgeReport.fundingInfo.annualizedApr,
      fundingWindowDays: hedgeReport.fundingInfo.smoothingWindowDays || 90,
      fundingSource: hedgeReport.fundingInfo.source,
      liquidationPrice: hedgeReport.perpStatus.marginHealth?.liquidationPrice || 0,
      liquidationBufferPct: hedgeReport.perpStatus.marginHealth?.safetyMarginToLiqPct || 0,
      hedgeCapacity: hedgeReport.hedgeCapacity || null,
      vaultBreakdown: hedgeReport.vaultBreakdown || null,
      recentFills: recentBluefinFills || [],
      netApy: hedgeReport.apyBreakdown.netMarketNeutralApy
    };
  } else {
    const spotSui = combinedSpotDeltaSui ?? (vaultSnapshot ? vaultSnapshot.totalSui : 0);
    const spotUsd = Math.round(spotSui * simPrice * 10000) / 10000;
    hedgingState = {
      enabled: false,
      mode: 'CLMM_ONLY',
      market: 'DISABLED (CLMM-Only)',
      source: 'Disabled (Bluefin Perps Sunset)',
      accountAddress: operatorAddress,
      accountExists: false,
      accountNeedsDeposit: false,
      marginAvailableUsd: 0,
      totalAccountValueUsd: 0,
      spotDeltaSui: spotSui,
      spotDeltaUsd: spotUsd,
      perpShortSizeSui: 0,
      perpShortNotionalUsd: 0,
      netDeltaSui: Math.round(spotSui * 10000) / 10000,
      netDeltaUsd: Math.round(spotUsd * 10000) / 10000,
      deltaDriftPct: 0,
      requiresRehedge: false,
      adjustmentAction: 'DISABLED',
      adjustmentResult: null,
      fundingRate8hPct: 0,
      annualizedFundingApr: 0,
      vaultFundingImpactApr: 0,
      spot8hFundingApr: 0,
      fundingWindowDays: 0,
      fundingSource: 'Disabled (CLMM-Only)',
      liquidationPrice: 0,
      liquidationBufferPct: 0,
      vaultBreakdown: activeVaultBreakdown.length > 0 ? activeVaultBreakdown : null,
      recentFills: [],
      netApy: parseFloat(vaultSummary.apy.netInvestorApy) || 0
    };
  }

  const targetLower = Math.round(simPrice * (1 - (SUI_CONFIG.strategy.targetBandWidthPct || 10) / 100) * 10000) / 10000;
  const targetUpper = Math.round(simPrice * (1 + (SUI_CONFIG.strategy.targetBandWidthPct || 10) / 100) * 10000) / 10000;

  return {
    scenario: currentScenario,
    executionMode: SUI_CONFIG.executionMode,
    hedgingEnabled: SUI_CONFIG.hedging.enabled,
    operatorAddress,
    liveMarketPrice: livePrice,
    currentPrice: simPrice,
    monitor: monitorStatus,
    clmm: {
      dex: vaultConfig.dexName || clmmAnalysis.dex || 'Cetus Protocol',
      vaultKey: vaultConfig.key,
      feeTier: vaultConfig.feeTier,
      poolId: clmmAnalysis.pool.objectId,
      positionNftId: posNftId,
      lowerTick: posLowerTick,
      upperTick: posUpperTick,
      isRebalancing: Boolean(vaultSnapshot?.isRebalancing),
      price: simPrice,
      lowerPrice: clmmAnalysis.rangeMetrics.priceLower,
      upperPrice: clmmAnalysis.rangeMetrics.priceUpper,
      progressPct: clmmAnalysis.rangeMetrics.progressPct,
      nearestBoundaryPct: clmmAnalysis.rangeMetrics.nearestBoundaryDistancePct,
      inRange: clmmAnalysis.rangeMetrics.inRange,
      isDriftTriggered: clmmAnalysis.rangeMetrics.isDriftTriggered,
      accruedFeesUsd: clmmAnalysis.accruedFees.totalFeesUsd,
      accruedFeesSui: clmmAnalysis.accruedFees.feeA_Sui,
      accruedFeesUsdc: clmmAnalysis.accruedFees.feeB_Usdc,
      isSimulatedFees: Boolean(clmmAnalysis.accruedFees.isSimulated),
      shouldRebalance: clmmAnalysis.shouldRebalance,
      rebalanceAction: clmmAnalysis.shouldRebalance ? 'REBALANCED_SIMULATED' : 'HOLDING',
      targetNewBand: clmmAnalysis.shouldRebalance ? { lower: targetLower, upper: targetUpper } : null,
      volume24hUsd: clmmAnalysis.metrics.volume24hUsd,
      poolLiquidityUsd: clmmAnalysis.metrics.liquidityUsd,
      concentrationMultiplier: clmmAnalysis.metrics.concentrationMultiplier
    },
    hedging: hedgingState,
    vault: vaultSummary,
    vaultAllocation: vaultSnapshot ? (() => {
      const usdcVal = vaultSnapshot.totalUsdc;
      const suiVal = vaultSnapshot.totalSui * simPrice;
      const totVal = usdcVal + suiVal;
      return {
        totalUsdc: usdcVal,
        totalSui: vaultSnapshot.totalSui,
        usdcPct: totVal > 0 ? Math.round((usdcVal / totVal) * 1000) / 10 : 50,
        suiPct: totVal > 0 ? Math.round((suiVal / totVal) * 1000) / 10 : 50,
        totalShares: vaultSnapshot.totalShares.toString()
      };
    })() : null,
    userPosition,
    network: SUI_CONFIG.network,
    isTestnet: SUI_CONFIG.isTestnet,
    timestamp: new Date().toISOString()
  };
    })();
    statusInflight.set(cacheKey, p);
    p.then((data) => {
      statusCache.set(cacheKey, { data, ts: Date.now() });
    }).catch(() => {}).finally(() => {
      statusInflight.delete(cacheKey);
    });
    return p;
  };

  // Stale-while-revalidate: serve immediately (<5ms) if <=90s old and refresh in background
  if (cached && ageMs < STATUS_STALE_TTL_MS) {
    startRefresh();
    return cached.data;
  }

  return startRefresh();
}

const server = http.createServer(async (req, res) => {
  const reqUrl = new URL(req.url, `http://${req.headers.host}`);
  const pathname = reqUrl.pathname;

  // CORS headers
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');

  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    res.end();
    return;
  }

  // --- API Endpoints ---

  if (pathname === '/api/status' && req.method === 'GET') {
    const address = reqUrl.searchParams.get('address');
    const vaultKey = reqUrl.searchParams.get('vault') || reqUrl.searchParams.get('vaultId');
    const fresh = reqUrl.searchParams.get('fresh') === '1';
    const data = await getLiveState(address, vaultKey, fresh);
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(data));
    return;
  }

  // --- 100% On-Chain Delta-Neutral Vaults (Cetus + Turbos CLMM + NAVI Protocol) API ---
  if (pathname === '/api/dn/status' && req.method === 'GET') {
    try {
      const address = reqUrl.searchParams.get('address');
      const vaultId = reqUrl.searchParams.get('vaultId');
      const dexParam = reqUrl.searchParams.get('dex') || (reqUrl.searchParams.get('vault') === 'dn_turbos005' ? 'turbos' : null);
      const fresh = reqUrl.searchParams.get('fresh') === '1';
      const data = await getLiveDnStatus(address, vaultId, fresh, dexParam);
      sendJson(res, 200, data);
    } catch (err) {
      sendJson(res, 500, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/dn/deposit/prepare' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const amountUsdc = parseFloat(payload.amountUsdc || payload.amount || 0);
      const runtime = resolveDnRuntime({
        vaultId: payload.vaultId,
        dex: payload.dex,
        vaultKey: payload.vaultKey || payload.vault
      });
      const vaultId = payload.vaultId || runtime.cfg.vaultObjectId;
      if (!userAddress) throw new Error('Missing userAddress');
      if (typeof runtime.builder.getAccessControlStatus === 'function') {
        const ac = await runtime.builder.getAccessControlStatus(vaultId, userAddress).catch(() => null);
        if (ac?.accessRestricted && !ac.isAllowed) {
          sendJson(res, 403, {
            success: false,
            error: `🔒 Private Allowlist Mode is active on this vault. Wallet ${userAddress.slice(0, 8)}...${userAddress.slice(-4)} is not on the allowlist.`
          });
          return;
        }
      }
      const ptbResult = await runtime.builder.buildDepositUsdcTx({
        userAddress,
        vaultId,
        amountUsdc,
        slippagePct: payload.slippagePct ?? 1.0,
        includePythVaa: Boolean(payload.includePythVaa)
      });
      const response = await prepareLivePtbResponse({
        ptbResult,
        action: 'dn_deposit',
        userAddress,
        gasPriorityMultiplier: payload.gasPriorityMultiplier
      });
      console.log(`🔧 [DN ${runtime.dex.toUpperCase()}+NAVI Deposit Prepare] user=${userAddress.slice(0, 8)}... amountUsdc=${amountUsdc}`);
      sendJson(res, 200, response);
    } catch (err) {
      console.error('❌ [DN Deposit Prepare Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/dn/deposit/execute' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const result = await executeSignedLivePtb({
        bytesBase64: payload.bytes || payload.bytesBase64,
        signature: payload.signature,
        userAddress,
        expectedAction: 'dn_deposit'
      });
      const depEvtObj = result.events?.find((e) => e.type?.includes('::dn_cetus::DnDepositEvent') || e.type?.includes('::dn_turbos::DnTurbosDepositEvent'));
      const depEvt = depEvtObj?.json;
      const isTurbosEvt = Boolean(depEvtObj?.type?.includes('::dn_turbos::') || result.summary?.dex === 'turbos');
      const evtVaultKey = result.summary?.vaultKey || (isTurbosEvt ? 'dn_turbos005' : 'dn_cetus005');
      const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
      const amtUsd = depEvt?.deposit_quote_raw !== undefined ? Number(depEvt.deposit_quote_raw) / 1e6 : (result.summary?.depositUsdc || 0);
      const sharesMinted = depEvt?.shares_minted || result.summary?.estSharesOut || 0;
      vaultApi.historicalEvents.unshift({
        id: result.digest || `dn_dep_${Date.now()}`,
        type: 'DEPOSIT',
        vaultKey: evtVaultKey,
        user: displayAddr,
        amountUsd: Math.round(amtUsd * 100) / 100,
        sharesMinted,
        digest: result.digest,
        timestamp: new Date().toISOString()
      });
      console.log(`✅ [DN Live Deposit ${evtVaultKey}] user=${userAddress.slice(0, 8)}... digest=${result.digest}`);
      dnStatusCache.clear();
      dnCostBasisCache.clear();
      statusCache.clear();
      sendJson(res, 200, { success: true, result });
    } catch (err) {
      console.error('❌ [DN Deposit Execute Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message, code: err.code || null, digest: err.digest || null });
    }
    return;
  }

  if (pathname === '/api/dn/withdraw/prepare' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const runtime = resolveDnRuntime({
        vaultId: payload.vaultId,
        dex: payload.dex,
        vaultKey: payload.vaultKey || payload.vault
      });
      const vaultId = payload.vaultId || runtime.cfg.vaultObjectId;
      if (!userAddress) throw new Error('Missing userAddress');
      const ptbResult = await runtime.builder.buildWithdrawUsdcTx({
        userAddress,
        vaultId,
        sharePct: payload.sharePct ?? 100,
        sharesToBurn: payload.shares ?? payload.sharesToBurn ?? null,
        slippagePct: payload.slippagePct ?? 1.0,
        includePythVaa: Boolean(payload.includePythVaa)
      });
      const response = await prepareLivePtbResponse({
        ptbResult,
        action: 'dn_withdraw',
        userAddress,
        gasPriorityMultiplier: payload.gasPriorityMultiplier
      });
      console.log(`🔧 [DN ${runtime.dex.toUpperCase()}+NAVI Withdraw Prepare] user=${userAddress.slice(0, 8)}... estUsdc=${response.summary.estUsdcOut}`);
      sendJson(res, 200, response);
    } catch (err) {
      console.error('❌ [DN Withdraw Prepare Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/dn/withdraw/execute' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const result = await executeSignedLivePtb({
        bytesBase64: payload.bytes || payload.bytesBase64,
        signature: payload.signature,
        userAddress,
        expectedAction: 'dn_withdraw'
      });
      const wdEvtObj = result.events?.find((e) => e.type?.includes('::dn_cetus::DnWithdrawEvent') || e.type?.includes('::dn_turbos::DnTurbosWithdrawEvent'));
      const wdEvt = wdEvtObj?.json;
      const isTurbosEvt = Boolean(wdEvtObj?.type?.includes('::dn_turbos::') || result.summary?.dex === 'turbos');
      const evtVaultKey = result.summary?.vaultKey || (isTurbosEvt ? 'dn_turbos005' : 'dn_cetus005');
      const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
      const usdcOut = wdEvt?.usdc_returned_raw !== undefined ? Number(wdEvt.usdc_returned_raw) / 1e6 : (result.summary?.estUsdcOut || 0);
      const sharesBurned = wdEvt?.shares_burned || result.summary?.sharesBurned || 0;
      vaultApi.historicalEvents.unshift({
        id: result.digest || `dn_wd_${Date.now()}`,
        type: 'WITHDRAW',
        vaultKey: evtVaultKey,
        user: displayAddr,
        amountUsd: Math.round(usdcOut * 100) / 100,
        sharesBurned,
        digest: result.digest,
        timestamp: new Date().toISOString()
      });
      console.log(`✅ [DN Live Withdraw ${evtVaultKey}] user=${userAddress.slice(0, 8)}... digest=${result.digest}`);
      dnStatusCache.clear();
      dnCostBasisCache.clear();
      statusCache.clear();
      sendJson(res, 200, { success: true, result });
    } catch (err) {
      console.error('❌ [DN Withdraw Execute Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message, code: err.code || null, digest: err.digest || null });
    }
    return;
  }

  if (pathname === '/api/suins/resolve' && req.method === 'GET') {
    try {
      const raw = String(reqUrl.searchParams.get('name') || '').trim().toLowerCase();
      if (!raw) {
        sendJson(res, 400, { success: false, error: 'Missing SuiNS name' });
        return;
      }
      const cleaned = raw.startsWith('@') ? `${raw.slice(1)}.sui` : (raw.endsWith('.sui') ? raw : `${raw}.sui`);
      if (!/^[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63})*\.sui$/.test(cleaned)) {
        sendJson(res, 400, { success: false, error: 'Invalid SuiNS name format' });
        return;
      }
      const gqlRes = await fetch(SUI_CONFIG.graphqlUrl, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          query: 'query($domain: String!) { nameRecord(name: $domain) { domain target { address } } }',
          variables: { domain: cleaned }
        })
      });
      const gqlJson = await gqlRes.json();
      const targetAddr = gqlJson?.data?.nameRecord?.target?.address || null;
      if (!targetAddr) {
        sendJson(res, 404, { success: false, error: `SuiNS name ${cleaned} does not resolve to an address` });
        return;
      }
      sendJson(res, 200, {
        success: true,
        domain: gqlJson.data.nameRecord.domain || cleaned,
        handle: `@${cleaned.replace(/\.sui$/, '')}`,
        address: targetAddr
      });
    } catch (err) {
      sendJson(res, 500, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/user/position' && req.method === 'GET') {
    const address = reqUrl.searchParams.get('address');
    const vaultKey = reqUrl.searchParams.get('vault') || reqUrl.searchParams.get('vaultId');
    const { vaultConfig, dexService } = getVaultRuntime(vaultKey);
    const snap = vaultConfig.objectId ? await dexService.getVaultSnapshot(vaultConfig.objectId).catch(() => null) : null;
    const simPrice = resolveScenarioPrice(snap?.pool?.currentPrice || await fetchLiveSuiPrice(), currentScenario);
    const fees = (snap?.positionNftId && snap?.pool && currentScenario === 'normal')
      ? await dexService.getVaultAccruedFees(
          snap.vaultId,
          snap.pool,
          vaultConfig.callPackageId || vaultConfig.packageId,
          operatorAddress || SUI_CONFIG.feeTreasuryAddress,
          snap.position
        ).catch(() => null)
      : null;
    const position = await vaultApi.getUserPosition(address, simPrice, snap, fees?.compoundedYieldUsd || 0);
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ success: true, vaultKey: vaultConfig.key, position }));
    return;
  }

  if (pathname === '/api/vault/deposit/prepare' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const amountUsdc = parseFloat(payload.amountUsdc || payload.amount || 0);
      const vaultKey = payload.vault || payload.vaultKey || payload.vaultId;
      const { vaultConfig, dexService, builder } = getVaultRuntime(vaultKey);
      if (vaultConfig.packageId?.toLowerCase() === '0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a') {
        sendJson(res, 400, {
          success: false,
          error: 'Legacy CLMM vault is withdraw-only (deprecating unversioned v1-v3 package). Please withdraw remaining funds or deposit into the Delta-Neutral vault (dn_cetus005).'
        });
        return;
      }
      const vaultSnapshot = await dexService.getVaultSnapshot(vaultConfig.objectId);
      if (!vaultSnapshot) throw new Error(`Could not load live state for vault ${vaultConfig.label}`);

      const ptbResult = await builder.buildZapDepositPtb({
        userAddress,
        depositUsdcAmount: amountUsdc,
        vaultSnapshot,
        vaultId: vaultConfig.objectId,
        vaultCallPackageId: vaultConfig.callPackageId,
        operatorCapId: vaultConfig.operatorCap,
        poolId: vaultConfig.poolId
      });
      const response = await prepareLivePtbResponse({
        ptbResult,
        action: 'deposit',
        userAddress,
        gasPriorityMultiplier: payload.gasPriorityMultiplier
      });
      console.log(`🔧 [${vaultConfig.shortLabel} Deposit Prepare] user=${userAddress.slice(0, 8)}... amountUsdc=${amountUsdc} shares=${response.summary.sharesToMint}`);
      sendJson(res, 200, response);
    } catch (err) {
      console.error('❌ [Deposit Prepare Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/vault/deposit/execute' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const result = await executeSignedLivePtb({
        bytesBase64: payload.bytes || payload.bytesBase64,
        signature: payload.signature,
        userAddress,
        expectedAction: 'deposit'
      });
      const depEvt = result.events.find((e) => e.type?.includes('::vault::DepositEvent'))?.json;
      const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
      vaultApi.historicalEvents.unshift({
        id: result.digest || `evt_${Date.now()}`,
        type: 'DEPOSIT',
        user: displayAddr,
        amountUsd: result.summary?.depositUsdcAmount || 0,
        sharesMinted: depEvt?.shares_minted || result.summary?.sharesToMint || 0,
        digest: result.digest,
        timestamp: new Date().toISOString()
      });
      console.log(`✅ [Live Deposit] user=${displayAddr} digest=${result.digest}`);
      statusCache.clear();
      const hedgeSyncTriggered = SUI_CONFIG.executionMode === 'LIVE' && SUI_CONFIG.hedging.enabled;
      if (hedgeSyncTriggered) {
        void triggerImmediateHedgeSync('deposit');
      }
      sendJson(res, 200, { success: true, result, hedgeSyncTriggered });
    } catch (err) {
      console.error('❌ [Deposit Execute Error]', err.message);
      sendJson(res, 400, {
        success: false,
        error: err.message,
        code: err.code || null,
        digest: err.digest || null,
        congestedObjects: err.congestedObjects || null
      });
    }
    return;
  }

  if (pathname === '/api/vault/withdraw/prepare' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const shares = payload.shares || payload.sharesToBurn || '0';
      const vaultKey = payload.vault || payload.vaultKey || payload.vaultId;
      const { vaultConfig, dexService, builder } = getVaultRuntime(vaultKey);
      const vaultSnapshot = await dexService.getVaultSnapshot(vaultConfig.objectId);
      if (!vaultSnapshot) throw new Error(`Could not load live state for vault ${vaultConfig.label}`);

      const userShareObjects = await getUserVaultShareObjects(userAddress, vaultSnapshot);
      const ptbResult = await builder.buildActiveWithdrawPtb({
        userAddress,
        sharesToBurn: shares,
        vaultSnapshot,
        userShareObjects,
        vaultId: vaultConfig.objectId,
        vaultCallPackageId: vaultConfig.callPackageId,
        operatorCapId: vaultConfig.operatorCap,
        poolId: vaultConfig.poolId,
        exitInUsdc: Boolean(payload.exitInUsdc)
      });
      const response = await prepareLivePtbResponse({
        ptbResult,
        action: 'withdraw',
        userAddress,
        gasPriorityMultiplier: payload.gasPriorityMultiplier
      });
      console.log(`🔧 [${vaultConfig.shortLabel} Withdraw Prepare] user=${userAddress.slice(0, 8)}... shares=${shares} estUsdc=${response.summary.estOutUsdc} estSui=${response.summary.estOutSui}`);
      sendJson(res, 200, response);
    } catch (err) {
      console.error('❌ [Withdraw Prepare Error]', err.message);
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/vault/withdraw/execute' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      const userAddress = payload.userAddress || payload.address;
      const result = await executeSignedLivePtb({
        bytesBase64: payload.bytes || payload.bytesBase64,
        signature: payload.signature,
        userAddress,
        expectedAction: 'withdraw'
      });
      const wdEvt = result.events.find((e) => e.type?.includes('::vault::WithdrawEvent'))?.json;
      const displayAddr = userAddress.length > 10 ? `${userAddress.slice(0, 6)}...${userAddress.slice(-4)}` : userAddress;
      const livePrice = await fetchLiveSuiPrice();
      const usdcOut = wdEvt?.amount_a_returned !== undefined ? Number(wdEvt.amount_a_returned) / 1e6 : (result.summary?.estOutUsdc || 0);
      const suiOut = wdEvt?.amount_b_returned !== undefined ? Number(wdEvt.amount_b_returned) / 1e9 : (result.summary?.estOutSui || 0);
      vaultApi.historicalEvents.unshift({
        id: result.digest || `evt_${Date.now()}`,
        type: 'WITHDRAW',
        user: displayAddr,
        amountUsd: Math.round((usdcOut + suiOut * livePrice) * 100) / 100,
        sharesBurned: wdEvt?.shares_burned || result.summary?.sharesToBurn || 0,
        digest: result.digest,
        timestamp: new Date().toISOString()
      });
      console.log(`✅ [Live Withdraw] user=${displayAddr} digest=${result.digest}`);
      statusCache.clear();
      const hedgeSyncTriggered = SUI_CONFIG.executionMode === 'LIVE' && SUI_CONFIG.hedging.enabled;
      if (hedgeSyncTriggered) {
        void triggerImmediateHedgeSync('withdraw');
      }
      sendJson(res, 200, { success: true, result, hedgeSyncTriggered });
    } catch (err) {
      console.error('❌ [Withdraw Execute Error]', err.message);
      sendJson(res, 400, {
        success: false,
        error: err.message,
        code: err.code || null,
        digest: err.digest || null,
        congestedObjects: err.congestedObjects || null
      });
    }
    return;
  }

  if (pathname === '/api/vault/deposit' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      if (SUI_CONFIG.executionMode === 'LIVE' && !payload.isDemo) {
        sendJson(res, 400, { success: false, error: 'LIVE mode requires wallet signature via /api/vault/deposit/prepare and /api/vault/deposit/execute' });
        return;
      }
      const userAddress = payload.userAddress || payload.address;
      const amountUsdc = parseFloat(payload.amountUsdc || payload.amount || 0);
      const simPrice = resolveScenarioPrice(await fetchLiveSuiPrice(), currentScenario);
      const result = await vaultApi.executeDeposit(userAddress, amountUsdc, simPrice);
      sendJson(res, 200, { success: true, result });
    } catch (err) {
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/vault/withdraw' && req.method === 'POST') {
    try {
      const payload = await readJsonBody(req);
      if (SUI_CONFIG.executionMode === 'LIVE' && !payload.isDemo) {
        sendJson(res, 400, { success: false, error: 'LIVE mode requires wallet signature via /api/vault/withdraw/prepare and /api/vault/withdraw/execute' });
        return;
      }
      const userAddress = payload.userAddress || payload.address;
      const shares = parseFloat(payload.shares || payload.sharesToBurn || 0);
      const simPrice = resolveScenarioPrice(await fetchLiveSuiPrice(), currentScenario);
      const result = await vaultApi.executeWithdraw(userAddress, shares, simPrice);
      sendJson(res, 200, { success: true, result });
    } catch (err) {
      sendJson(res, 400, { success: false, error: err.message });
    }
    return;
  }

  if (pathname === '/api/simulate' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => body += chunk);
    req.on('end', async () => {
      try {
        const payload = JSON.parse(body || '{}');
        if (payload.scenario) {
          currentScenario = payload.scenario;
        }
        const address = payload.address || null;
        const vaultKey = payload.vault || payload.vaultKey || payload.vaultId || null;
        const data = await getLiveState(address, vaultKey, true);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ success: true, scenario: currentScenario, state: data }));
      } catch (err) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: err.message }));
      }
    });
    return;
  }

  if (pathname === '/api/deposit' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => body += chunk);
    req.on('end', async () => {
      try {
        const payload = JSON.parse(body || '{}');
        const amountUsdc = parseFloat(payload.amountUsdc || 1000);
        const vaultKey = payload.vault || payload.vaultKey || payload.vaultId || null;
        const { vaultConfig, dexService } = getVaultRuntime(vaultKey);
        const vaultId = vaultConfig.objectId;
        const vaultSnapshot = (vaultId && /^0x[0-9a-fA-F]{32,64}$/.test(vaultId))
          ? await dexService.getVaultSnapshot(vaultId).catch(() => null)
          : null;
        const livePrice = vaultSnapshot?.pool?.currentPrice || await fetchLiveSuiPrice();
        const sim = await vaultApi.simulateDeposit(amountUsdc, livePrice, vaultSnapshot, vaultConfig);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ success: true, simulation: sim }));
      } catch (err) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: err.message }));
      }
    });
    return;
  }

  // --- Static File Serving ---

  let filePath = path.join(PUBLIC_DIR, pathname === '/' ? 'index.html' : pathname);
  const ext = path.extname(filePath);
  const mimeTypes = {
    '.html': 'text/html',
    '.js': 'text/javascript',
    '.css': 'text/css',
    '.json': 'application/json',
    '.png': 'image/png',
    '.svg': 'image/svg+xml'
  };

  fs.readFile(filePath, (err, content) => {
    if (err) {
      if (err.code === 'ENOENT') {
        // Fallback to index.html for SPA
        fs.readFile(path.join(PUBLIC_DIR, 'index.html'), (err2, content2) => {
          if (err2) {
            res.writeHead(404, { 'Content-Type': 'text/plain' });
            res.end('404 Not Found');
          } else {
            res.writeHead(200, { 'Content-Type': 'text/html', 'Cache-Control': 'no-store' });
            res.end(content2);
          }
        });
      } else {
        res.writeHead(500);
        res.end(`Server Error: ${err.code}`);
      }
    } else {
      res.writeHead(200, { 'Content-Type': mimeTypes[ext] || 'application/octet-stream', 'Cache-Control': 'no-store' });
      res.end(content);
    }
  });
});

server.listen(PORT, () => {
  console.log(`🌊 BluSky-Sui Web Dashboard live at: http://localhost:${PORT}`);
  // Pre-warm vault caches silently so dashboard switches feel instantaneous
  setTimeout(() => {
    const catalog = getVaultCatalog();
    Object.values(catalog).forEach((v) => {
      if (v.objectId) {
        getLiveState(operatorAddress, v.key).catch(() => {});
      }
    });
    for (const entry of getDnVaultCatalogEntries()) {
      getLiveDnStatus(null, entry.objectId, false, entry.dex).catch(() => {});
      getLiveState(operatorAddress, entry.key).catch(() => {});
    }
  }, 400);
});

