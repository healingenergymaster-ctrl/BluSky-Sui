// src/config.mjs
// Central Configuration for BluSky-Sui Protocol

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const rootDir = path.resolve(__dirname, '..');

// Load default .env first
dotenv.config();

// If SUI_NETWORK is testnet or argument contains --testnet, load .env.testnet overrides
const isTestnetMode = process.env.SUI_NETWORK === 'testnet' || process.argv.includes('--testnet');
if (isTestnetMode && fs.existsSync(path.join(rootDir, '.env.testnet'))) {
  dotenv.config({ path: path.join(rootDir, '.env.testnet'), override: true });
}

const network = process.env.SUI_NETWORK || (isTestnetMode ? 'testnet' : 'mainnet');
const isTestnet = network === 'testnet';

export const SUI_CONFIG = {
  network,
  isTestnet,
  rpcUrl: process.env.SUI_RPC_URL || (isTestnet ? 'https://fullnode.testnet.sui.io:443' : 'https://fullnode.mainnet.sui.io:443'),
  graphqlUrl: process.env.SUI_GRAPHQL_URL || (isTestnet ? 'https://graphql.testnet.sui.io/graphql' : 'https://graphql.mainnet.sui.io/graphql'),
  fallbackRpcUrl: process.env.SUI_FALLBACK_RPC || (isTestnet ? 'https://testnet.sui.rpcpool.com' : 'https://sui-mainnet-rpc.allthatnode.com'),
  
  // Protocol Monetization Treasury
  feeTreasuryAddress: process.env.FEE_TREASURY_ADDRESS || '0xa81ad397c3aadae2ddcfde5cef96aa21d4f445c918f8d819c5ea757aafa8f6db',
  
  // Execution Mode: 'DRY_RUN' (safe simulation) or 'LIVE' (real on-chain transactions)
  executionMode: (process.env.EXECUTION_MODE || 'DRY_RUN').toUpperCase(),

  // Wallet
  privateKey: process.env.SUI_PRIVATE_KEY || '',

  // Optional: Specific Position NFT to monitor/rebalance. If blank, monitors all user positions.
  targetPositionNft: process.env.TARGET_POSITION_NFT || '',

  // On-Chain Vault Deployment (Published Move Package & Shared Objects)
  vault: {
    packageId: process.env.VAULT_PACKAGE_ID || '0xdbc40c8e2c8fce1e9d9e401725567bd07f841644ee0f78f73f7d2c6831487f30',
    callPackageId: process.env.VAULT_CALL_PACKAGE_ID || process.env.VAULT_PACKAGE_ID || '0xdbc40c8e2c8fce1e9d9e401725567bd07f841644ee0f78f73f7d2c6831487f30',
    objectId: process.env.VAULT_OBJECT_ID || '0x349690a26474c0b6441ad9392e15015e286899c11f49105c25b7e8036e24bd66',
    adminCap: process.env.VAULT_ADMIN_CAP || '0x7266318ecabcb09f4fd97bb33e75576ee3cf125deb952427de959db0eda7b4e5',
    operatorCap: process.env.VAULT_OPERATOR_CAP || '0x1589848a2fd5a8054bc9d281a8628cf8d6afe43e29b6803b1bd4b9b117ae2cc3',
    upgradeCap: process.env.VAULT_UPGRADE_CAP || '0x23a6d43eaffc2f1156f749d42e2b5610d8a3cd7de6bc1026706ec32240cff16f',
    // Enable on-chain value-guarded `start_cetus_rebalance` + `finish_cetus_rebalance_checked` (v7+)
    useCheckedCetusRebalance: process.env.VAULT_CHECKED_CETUS_REBALANCE === 'true'
  },

  // 100% On-Chain Delta-Neutral Vaults (blusky_dn_vault: Cetus + Turbos CLMM + NAVI Protocol)
  dnVault: {
    packageId: process.env.DN_VAULT_PACKAGE_ID || '',
    callPackageId: process.env.DN_VAULT_CALL_PACKAGE_ID || process.env.DN_VAULT_PACKAGE_ID || '',
    cetusVaultId: process.env.DN_CETUS_VAULT_OBJECT_ID || '',
    cetusAdminCap: process.env.DN_CETUS_VAULT_ADMIN_CAP || '',
    cetusOperatorCap: process.env.DN_CETUS_VAULT_OPERATOR_CAP || '',
    cetusPoolId: process.env.DN_CETUS_POOL_ID || '0x51e883ba7c0b566a26cbc8a94cd33eb0abd418a77cc1e60ad22fd9b1f29cd2ab',
    turbosVaultId: process.env.DN_TURBOS_VAULT_OBJECT_ID || '',
    turbosAdminCap: process.env.DN_TURBOS_VAULT_ADMIN_CAP || '',
    turbosOperatorCap: process.env.DN_TURBOS_VAULT_OPERATOR_CAP || '',
    turbosPoolId: process.env.DN_TURBOS_POOL_ID || '0x0df4f02d0e210169cb6d5aabd03c3058328c06f2c4dbb0804faa041159c78443',
    turbosFeeType: process.env.DN_TURBOS_FEE_TYPE || '0x91bfbc386a41afcfd9b2533058d7e915a1d3829089cc268ff4333d54d6339ca1::fee500bps::FEE500BPS',
    upgradeCap: process.env.DN_VAULT_UPGRADE_CAP || '',
    // Keeper tuning: prevent gas burn & whipsaw churn while keeping HF & drift safe
    targetBandWidthPct: Number(process.env.DN_TARGET_BAND_WIDTH_PCT || 22),
    rangeDriftThresholdPct: Number(process.env.DN_RANGE_DRIFT_THRESHOLD_PCT || 10),
    rebalanceConfirmMinutes: Number(process.env.DN_REBALANCE_CONFIRM_MINUTES || 30),
    rehedgeDriftPct: Number(process.env.DN_REHEDGE_DRIFT_PCT || 22.0),
    rehedgeMinNavDeltaPct: Number(process.env.DN_REHEDGE_MIN_NAV_DELTA_PCT || 6.0),
    rehedgeMinSui: Number(process.env.DN_REHEDGE_MIN_SUI || 2.0),
    rehedgeUrgentDriftPct: Number(process.env.DN_REHEDGE_URGENT_DRIFT_PCT || 35.0),
    rehedgeUrgentHf: Number(process.env.DN_REHEDGE_URGENT_HF || 1.58),
    rehedgeCooldownMinutes: Number(process.env.DN_REHEDGE_COOLDOWN_MINUTES || 240),
    rehedgeConfirmMinutes: Number(process.env.DN_REHEDGE_CONFIRM_MINUTES || 30),
    rehedgeUrgentCooldownMinutes: Number(process.env.DN_REHEDGE_URGENT_COOLDOWN_MINUTES || 20),
    rebalanceCooldownMinutes: Number(process.env.DN_REBALANCE_COOLDOWN_MINUTES || 60),
    errorBackoffBaseMinutes: Number(process.env.DN_ERROR_BACKOFF_BASE_MINUTES || 2),
    errorBackoffMaxMinutes: Number(process.env.DN_ERROR_BACKOFF_MAX_MINUTES || 30),
    harvestIntervalHours: Number(process.env.DN_HARVEST_INTERVAL_HOURS || 6),
    harvestMinFeeUsd: Number(process.env.DN_HARVEST_MIN_FEE_USD || 0.25),
    operatorLowGasSui: Number(process.env.OPERATOR_LOW_GAS_SUI || 2.0)
  },

  // Turbos Finance announced an orderly shutdown (Dec 28, 2026; frontend sunset Feb 26, 2027).
  // Both Turbos vaults (`turbos005`, `dn_turbos005`) are drained, hidden from UI, and stopped in the keeper by default.
  turbosEnabled: process.env.TURBOS_VAULTS_ENABLED === 'true',
  // Legacy unversioned v1-v3 `blusky_vault` (`0x5ec95b86...`) is retired and drained to $0.
  legacyClmmEnabled: process.env.LEGACY_CLMM_VAULTS_ENABLED === 'true',

  defaultVaultKey: process.env.DEFAULT_VAULT_KEY || 'dn_cetus005',

  // Known Core Objects & Coins (Testnet vs Mainnet)
  coins: {
    SUI: '0x2::sui::SUI',
    USDC: isTestnet
      ? (process.env.TESTNET_USDC_COIN_TYPE || '0xa1ec7fc00a6f40db9693ad1415d0c193ad3906494428cf252621037bd7117e29::usdc::USDC')
      : '0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC', // Native Circle USDC
    WUSDC: '0x5d4b302506645c37ff133b98c4b50a5ae14841659738d6d733d59d0d257a9dc4::coin::COIN' // Wormhole bridged USDC
  },

  decimals: {
    SUI: 9,
    USDC: 6,
    WUSDC: 6
  },

  // Target DEX Pools
  pools: {
    turbos_sui_usdc: process.env.TURBOS_SUI_USDC_POOL || '0x0df4f02d0e210169cb6d5aabd03c3058328c06f2c4dbb0804faa041159c78443',
    cetus_sui_usdc: process.env.CETUS_SUI_USDC_POOL || (isTestnet ? '0xf4cac8c2720d1d250cfe50011e108db73fd3b4e9caf84fb6283ef3020b9ef576' : '0xb8d7d9e66a60c239e7a60110efcf8de6c705580ed924d0dde141f4a0e2c90105'),
    cetus_sui_usdc_tight: '0x51e883ba7c0b566a26cbc8a94cd33eb0abd418a77cc1e60ad22fd9b1f29cd2ab',
    bluefin_sui_usdc: process.env.BLUEFIN_SUI_USDC_POOL || ''
  },

  // Strategy Parameters
  strategy: {
    // Trigger rebalance when price is within X% of the range boundaries
    driftThresholdPct: Number(process.env.DRIFT_THRESHOLD_PCT || 10),
    // Target width for new CLMM-only positions: e.g. 18 means ±18% around current spot price
    targetBandWidthPct: Number(process.env.TARGET_BAND_WIDTH_PCT || 18),
    // Require sustained boundary/out-of-range breach before rebalancing (anti-wick protection)
    rebalanceConfirmMinutes: Number(process.env.REBALANCE_CONFIRM_MINUTES || 30),
    // Minimum accrued fees (USD) before auto-compounding / rebalancing is triggered
    minFeesBeforeRebalanceUsd: Number(process.env.MIN_FEES_BEFORE_REBALANCE_USD || 10.0),
    // Max rebalance cost ratio: gas + swap slippage must not exceed 20% of accrued fees
    maxCostToFeeRatio: Number(process.env.MAX_COST_TO_FEE_RATIO || 0.20),
    // Maximum allowed swap slippage percentage
    maxSlippagePct: Number(process.env.MAX_SLIPPAGE_PCT || 0.5),
    // Polling interval in milliseconds
    checkIntervalMs: Number(process.env.CHECK_INTERVAL_MS || 30000)
  },

  // Phase 2: Bluefin Delta-Neutral Hedging Parameters
  hedging: {
    enabled: process.env.HEDGING_ENABLED !== 'false',
    market: 'SUI-PERP',
    targetLeverage: Number(process.env.HEDGE_LEVERAGE || 1.0), // 1x Short
    deltaDriftTolerancePct: Number(process.env.DELTA_DRIFT_TOLERANCE_PCT || 5.0), // Re-hedge when delta drifts >5%
    rehedgeMinSuiAmount: Number(process.env.REHEDGE_MIN_SUI_AMOUNT || 2.0), // Minimum adjustment size in SUI (exchange min 1 SUI)
    orderSlippagePct: Number(process.env.BLUEFIN_ORDER_SLIPPAGE_PCT || 0.5), // Bounded IOC order slippage band
    lowMarginBufferWarningPct: Number(process.env.BLUEFIN_LOW_MARGIN_WARNING_PCT || 25.0),
    fundingRateIntervalHours: 8
  },

  // Smart Yield Routing (Dual-DEX Cetus + Turbos)
  yieldRouting: {
    enabled: process.env.YIELD_ROUTING_ENABLED !== 'false',
    minAprSpreadPct: Number(process.env.YIELD_ROUTING_MIN_SPREAD_PCT || 15.0), // 15% net APR spread required
    spreadCooldownHours: Number(process.env.YIELD_ROUTING_COOLDOWN_HOURS || 24),
    primaryDex: process.env.PRIMARY_DEX || 'cetus' // 'cetus' or 'turbos'
  }
};

export function getVaultCatalog(config = SUI_CONFIG) {
  const pkg = config.vault.packageId;
  const callPkg = config.vault.callPackageId || pkg;
  return {
    cetus005: {
      key: 'cetus005',
      label: 'Cetus 0.05% SUI/USDC',
      shortLabel: 'Cetus 0.05%',
      dex: 'cetus',
      dexName: 'Cetus Protocol',
      feeTier: '0.05%',
      feeRateBps: 500,
      tickSpacing: 10,
      isCoinASui: false,
      retired: !config.legacyClmmEnabled && pkg.toLowerCase() === '0x5ec95b86aec0b1b3b3277383713ee1815a49303b16216d90688dbda5c8cb710a',
      poolId: config.pools.cetus_sui_usdc_tight,
      packageId: pkg,
      callPackageId: callPkg,
      objectId: process.env.CETUS005_VAULT_OBJECT_ID || '',
      adminCap: process.env.CETUS005_VAULT_ADMIN_CAP || '',
      operatorCap: process.env.CETUS005_VAULT_OPERATOR_CAP || ''
    },
    turbos005: {
      key: 'turbos005',
      label: 'Turbos 0.05% SUI/USDC',
      shortLabel: 'Turbos 0.05%',
      dex: 'turbos',
      dexName: 'Turbos Finance',
      feeTier: '0.05%',
      feeRateBps: 500,
      tickSpacing: 10,
      isCoinASui: true,
      retired: !config.turbosEnabled,
      poolId: config.pools.turbos_sui_usdc,
      packageId: pkg,
      callPackageId: callPkg,
      objectId: process.env.TURBOS005_VAULT_OBJECT_ID || '',
      adminCap: process.env.TURBOS005_VAULT_ADMIN_CAP || '',
      operatorCap: process.env.TURBOS005_VAULT_OPERATOR_CAP || ''
    }
  };
}

export function getDnVaultCatalogEntry(config = SUI_CONFIG) {
  const pkgId = process.env.DN_VAULT_PACKAGE_ID || config.dnVault?.packageId || '';
  const callPkgId = process.env.DN_VAULT_CALL_PACKAGE_ID || config.dnVault?.callPackageId || pkgId;
  const objectId = process.env.DN_CETUS_VAULT_OBJECT_ID || config.dnVault?.cetusVaultId || '';
  const poolId = process.env.DN_CETUS_POOL_ID || config.dnVault?.cetusPoolId || config.pools.cetus_sui_usdc_tight;
  if (!pkgId || !objectId) return null;
  const hasTurbosDn = Boolean(config.turbosEnabled && (process.env.DN_TURBOS_VAULT_OBJECT_ID || config.dnVault?.turbosVaultId));
  return {
    key: 'dn_cetus005',
    label: 'Delta-Neutral (NAVI + Cetus 0.05%)',
    shortLabel: hasTurbosDn ? 'DN Cetus 0.05%' : 'Delta-Neutral',
    dex: 'cetus',
    dexName: 'NAVI + Cetus',
    feeTier: '0.05%',
    feeRateBps: 500,
    tickSpacing: 10,
    isCoinASui: false,
    isDeltaNeutral: true,
    poolId,
    packageId: pkgId,
    callPackageId: callPkgId,
    objectId,
    operatorCap: process.env.DN_CETUS_VAULT_OPERATOR_CAP || config.dnVault?.cetusOperatorCap || ''
  };
}

export function getDnTurbosVaultCatalogEntry(config = SUI_CONFIG) {
  const pkgId = process.env.DN_VAULT_PACKAGE_ID || config.dnVault?.packageId || '';
  const callPkgId = process.env.DN_VAULT_CALL_PACKAGE_ID || config.dnVault?.callPackageId || pkgId;
  const objectId = process.env.DN_TURBOS_VAULT_OBJECT_ID || config.dnVault?.turbosVaultId || '';
  const poolId = process.env.DN_TURBOS_POOL_ID || config.dnVault?.turbosPoolId || config.pools.turbos_sui_usdc;
  const feeType = process.env.DN_TURBOS_FEE_TYPE || config.dnVault?.turbosFeeType
    || '0x91bfbc386a41afcfd9b2533058d7e915a1d3829089cc268ff4333d54d6339ca1::fee500bps::FEE500BPS';
  if (!pkgId || !objectId) return null;
  return {
    key: 'dn_turbos005',
    label: 'Delta-Neutral (NAVI + Turbos 0.05%)',
    shortLabel: 'DN Turbos 0.05%',
    dex: 'turbos',
    dexName: 'NAVI + Turbos',
    feeTier: '0.05%',
    feeRateBps: 500,
    tickSpacing: 10,
    isCoinASui: true,
    isDeltaNeutral: true,
    poolId,
    feeType,
    packageId: pkgId,
    callPackageId: callPkgId,
    objectId,
    operatorCap: process.env.DN_TURBOS_VAULT_OPERATOR_CAP || config.dnVault?.turbosOperatorCap || ''
  };
}

export function getDnVaultCatalogEntries(config = SUI_CONFIG) {
  return [
    getDnVaultCatalogEntry(config),
    config.turbosEnabled ? getDnTurbosVaultCatalogEntry(config) : null
  ].filter(Boolean);
}

export function resolveVaultConfig(vaultKeyOrId = null, config = SUI_CONFIG) {
  const catalog = getVaultCatalog(config);
  if (vaultKeyOrId && catalog[vaultKeyOrId] && !catalog[vaultKeyOrId].retired) {
    return catalog[vaultKeyOrId];
  }
  if (vaultKeyOrId) {
    const byId = Object.values(catalog).find(
      (v) => !v.retired && v.objectId && v.objectId.toLowerCase() === String(vaultKeyOrId).toLowerCase()
    );
    if (byId) return byId;
  }
  const preferredKey = process.env.DEFAULT_VAULT_KEY || 'cetus005';
  const resolved = catalog[preferredKey];
  return (resolved && !resolved.retired) ? resolved : catalog.cetus005;
}
