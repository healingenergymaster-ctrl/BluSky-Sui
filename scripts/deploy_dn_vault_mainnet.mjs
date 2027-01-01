// scripts/deploy_dn_vault_mainnet.mjs
// Staged Mainnet Deployment & Initialization Script for `blusky_dn_vault` (Cetus + NAVI Delta-Neutral Vault)
//
// Usage:
//   node scripts/deploy_dn_vault_mainnet.mjs --dry-run                             # Safe simulation (default)
//   node scripts/deploy_dn_vault_mainnet.mjs --publish                             # Publish Move package to Mainnet
//   node scripts/deploy_dn_vault_mainnet.mjs --upgrade [--dry-run]                 # Upgrade existing package via UpgradeCap
//   node scripts/deploy_dn_vault_mainnet.mjs --create-vault [--dex turbos] --max-tvl 500
//   node scripts/deploy_dn_vault_mainnet.mjs --seed 15 [--dex turbos]              # Open initial ±10% range with $15 USDC
//   node scripts/deploy_dn_vault_mainnet.mjs --migrate [--dex turbos] [--dry-run]  # Migrate vault version via AdminCap
//   node scripts/deploy_dn_vault_mainnet.mjs --rebalance [--dex turbos] [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --rehedge [--dex turbos] [--dry-run]  # Force delta re-hedge via OperatorCap
//   node scripts/deploy_dn_vault_mainnet.mjs --harvest [--dex turbos] [--dry-run]  # Harvest LP fees & supply to NAVI
//   node scripts/deploy_dn_vault_mainnet.mjs --set-max-tvl 2500 [--dex turbos] [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --pause|--unpause [--dex turbos] [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --claim-fees [--dex turbos] [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --restrict-access true|false [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --allow-address 0x... [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --disallow-address 0x... [--dry-run]
//   node scripts/deploy_dn_vault_mainnet.mjs --check-allowed 0x...

import fs from 'fs';
import path from 'path';
import { execSync } from 'child_process';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';
import { blake2b } from '@noble/hashes/blake2.js';
import { Transaction } from '@mysten/sui/transactions';
import { normalizeSuiObjectId } from '@mysten/sui/utils';
import { WalletManager } from '../src/services/wallet.mjs';
import { CetusService, CETUS_CONFIG } from '../src/services/cetus.mjs';
import { TurbosService } from '../src/services/turbos.mjs';
import { DnVaultPtbBuilder, getDnVaultConfig } from '../src/ptb/dnVaultBuilder.mjs';
import { DnTurbosVaultPtbBuilder, getDnTurbosVaultConfig } from '../src/ptb/dnTurbosVaultBuilder.mjs';
import { computeTargetTickRange } from '../src/strategy/rebalanceMath.mjs';
import { SUI_CONFIG } from '../src/config.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const rootDir = path.resolve(__dirname, '..');
const envPath = path.join(rootDir, '.env');
const publishedTomlPath = path.join(rootDir, 'move_dn', 'Published.toml');
const GQL_URL = 'https://graphql.mainnet.sui.io/graphql';

dotenv.config({ path: envPath, override: true });

function getArgValue(flag, fallback = null) {
  const idx = process.argv.indexOf(flag);
  if (idx !== -1 && idx + 1 < process.argv.length) return process.argv[idx + 1];
  return fallback;
}

function hasFlag(flag) {
  return process.argv.includes(flag);
}

function getSuiCli() {
  const candidates = [
    'sui',
    path.join(process.env.USERPROFILE || 'C:\\Users\\crypt', '.cargo', 'bin', 'sui.exe')
  ];
  for (const c of candidates) {
    try {
      execSync(`"${c}" --version`, { stdio: 'pipe' });
      return c;
    } catch {}
  }
  throw new Error('Sui CLI binary not found');
}

function upsertEnvVars(updates) {
  let content = fs.existsSync(envPath) ? fs.readFileSync(envPath, 'utf8') : '';
  for (const [key, val] of Object.entries(updates)) {
    const line = `${key}=${val}`;
    const re = new RegExp(`^${key}=.*$`, 'm');
    if (re.test(content)) {
      content = content.replace(re, line);
    } else {
      if (content && !content.endsWith('\n')) content += '\n';
      content += `${line}\n`;
    }
  }
  fs.writeFileSync(envPath, content, 'utf8');
}

/**
 * Resolves all transitive Mainnet package dependencies deduplicated by originalId (keeping latest version).
 * Required when publishing packages depending on upgraded external protocols (NAVI v27 + Cetus v16).
 */
async function resolveTransitiveMainnetDeps(baseDeps) {
  const byOriginal = new Map();
  const visited = new Set();
  const queue = [...baseDeps];

  while (queue.length > 0) {
    const addr = queue.shift();
    const norm = addr.toLowerCase();
    if (visited.has(norm)) continue;
    visited.add(norm);

    const r = await fetch(GQL_URL, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        query: `{ package(address: "${addr}") { address version linkage { originalId upgradedId version } } }`
      })
    });
    const pkg = (await r.json()).data?.package;
    if (!pkg) continue;

    if (!/^0x0+[123]$/.test(norm)) {
      const vr = await fetch(GQL_URL, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ query: `{ packageVersions(address: "${addr}", first: 1) { nodes { address } } }` })
      });
      const orig = ((await vr.json()).data?.packageVersions?.nodes?.[0]?.address || addr).toLowerCase();
      const prev = byOriginal.get(orig);
      if (!prev || pkg.version > prev.version) {
        byOriginal.set(orig, { upgradedId: pkg.address, version: pkg.version });
      }
    } else {
      byOriginal.set(norm, { upgradedId: pkg.address, version: pkg.version });
    }

    for (const l of (pkg.linkage || [])) {
      const orig = l.originalId.toLowerCase();
      const prev = byOriginal.get(orig);
      if (!prev || l.version > prev.version) {
        byOriginal.set(orig, { upgradedId: l.upgradedId, version: l.version });
      }
      if (!visited.has(l.upgradedId.toLowerCase())) {
        queue.push(l.upgradedId);
      }
    }
  }

  return [...byOriginal.values()].map((v) => v.upgradedId);
}

/**
 * Computes Sui's exact `MovePackage::compute_digest_for_modules_and_deps(modules, dependencies)`:
 * Blake2b-256 over lexicographically sorted 32-byte components:
 *   - Blake2b-256(moduleBytes) for each compiled module
 *   - raw 32-byte ObjectID for each dependency address
 */
function computeSuiPackageDigest(modulesBase64, dependenciesHex) {
  const components = [];
  for (const modB64 of modulesBase64) {
    const modBytes = Buffer.from(modB64, 'base64');
    components.push(Buffer.from(blake2b(modBytes, { dkLen: 32 })));
  }
  for (const depHex of dependenciesHex) {
    const norm = normalizeSuiObjectId(depHex).replace(/^0x/, '');
    components.push(Buffer.from(norm, 'hex'));
  }
  components.sort((a, b) => Buffer.compare(a, b));
  const combined = Buffer.concat(components);
  return Array.from(blake2b(combined, { dkLen: 32 }));
}

function updatePublishedMainnet(newPackageId) {
  if (!fs.existsSync(publishedTomlPath)) return;
  let toml = fs.readFileSync(publishedTomlPath, 'utf8');
  const secIdx = toml.indexOf('[published.mainnet]');
  if (secIdx === -1) return;
  const head = toml.slice(0, secIdx);
  let tail = toml.slice(secIdx);
  tail = tail.replace(/published-at = "[^"]+"/, `published-at = "${newPackageId}"`);
  tail = tail.replace(/version = (\d+)/, (_, v) => `version = ${Number(v) + 1}`);
  fs.writeFileSync(publishedTomlPath, head + tail, 'utf8');
}

async function runUpgrade({ dryRun, sender, keypair, grpcClient }) {
  const originalPkg = process.env.DN_VAULT_PACKAGE_ID;
  const currentCallPkg = process.env.DN_VAULT_CALL_PACKAGE_ID || originalPkg;
  const upgradeCapId = process.env.DN_VAULT_UPGRADE_CAP;
  if (!originalPkg || !currentCallPkg || !upgradeCapId) {
    throw new Error('DN_VAULT_PACKAGE_ID, DN_VAULT_CALL_PACKAGE_ID, and DN_VAULT_UPGRADE_CAP must be set in .env');
  }

  console.log('🔨 Building upgraded blusky_dn_vault (move_dn) for Sui Mainnet...');
  const suiCli = getSuiCli();
  const buildOut = execSync(
    `"${suiCli}" move --client.env mainnet build --build-env mainnet --dump-bytecode-as-base64 --path move_dn`,
    { cwd: rootDir, encoding: 'utf8' }
  );
  const jsonLine = buildOut.slice(buildOut.lastIndexOf('{"modules":'));
  const compiled = JSON.parse(jsonLine);

  // Sanity-check our digest helper against Sui CLI's own compiled.digest
  const cliCheckDigest = computeSuiPackageDigest(compiled.modules, compiled.dependencies);
  const matchesCli = Array.isArray(compiled.digest)
    && cliCheckDigest.length === compiled.digest.length
    && cliCheckDigest.every((b, i) => b === compiled.digest[i]);
  if (!matchesCli) {
    throw new Error('Package digest helper mismatch against sui move build compiled.digest!');
  }

  const totalBytes = compiled.modules.reduce((acc, m) => acc + Buffer.from(m, 'base64').length, 0);
  console.log(`📦 Compiled ${compiled.modules.length} modules (${totalBytes} bytes). Resolving Mainnet linkages...`);
  const dependencies = await resolveTransitiveMainnetDeps(compiled.dependencies);
  const upgradeDigest = computeSuiPackageDigest(compiled.modules, dependencies);
  console.log(`🔗 Resolved ${dependencies.length} deduplicated Mainnet dependencies. Digest verified.`);

  const tx = new Transaction();
  tx.setSender(sender);
  tx.setGasBudget(2_500_000_000);

  const [ticket] = tx.moveCall({
    target: '0x2::package::authorize_upgrade',
    arguments: [
      tx.object(upgradeCapId),
      tx.pure.u8(0), // UpgradePolicy::COMPATIBLE
      tx.pure.vector('u8', upgradeDigest)
    ]
  });

  const receipt = tx.upgrade({
    modules: compiled.modules,
    dependencies,
    package: currentCallPkg,
    ticket
  });

  tx.moveCall({
    target: '0x2::package::commit_upgrade',
    arguments: [tx.object(upgradeCapId), receipt]
  });

  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({
    transaction: txBytes,
    include: { effects: true }
  });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`Upgrade simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  const g = simRes.effects?.gasUsed;
  const estSui = g ? (Number(g.computationCost) + Number(g.storageCost) - Number(g.storageRebate)) / 1e9 : 0;
  console.log(`✅ Upgrade dry-run PASSED on live Sui Mainnet! Estimated gas: ${estSui.toFixed(4)} SUI`);

  if (dryRun) {
    console.log('ℹ️  Dry-run complete. Re-run with `--upgrade` (without `--dry-run`) to execute on Mainnet.');
    return null;
  }

  const sig = await keypair.signTransaction(txBytes);
  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, objectTypes: true }
  });
  const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  if (!txRec?.status?.success) {
    throw new Error(`Upgrade execution failed: ${JSON.stringify(txRec?.status?.error)}`);
  }
  await grpcClient.waitForTransaction({ digest: txRec.digest });

  const pkgChange = (txRec.effects?.changedObjects || []).find(
    (c) => c.outputState === 'PackageWrite'
  );
  const newPackageId = pkgChange?.objectId;
  if (!newPackageId) {
    throw new Error('Upgrade succeeded on-chain, but could not parse new Package ID from effects');
  }

  process.env.DN_VAULT_CALL_PACKAGE_ID = newPackageId;
  upsertEnvVars({ DN_VAULT_CALL_PACKAGE_ID: newPackageId });
  updatePublishedMainnet(newPackageId);

  console.log(`🚀 Upgraded blusky_dn_vault on Mainnet! Digest: ${txRec.digest}`);
  console.log(`   DN_VAULT_PACKAGE_ID (unchanged): ${originalPkg}`);
  console.log(`   DN_VAULT_CALL_PACKAGE_ID (new):  ${newPackageId}`);
  return { newPackageId, digest: txRec.digest };
}

async function runMigrate({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`🔄 Migrating ${dex === 'turbos' ? 'DnTurbosVault' : 'DnCetusVault'} ${cfg.vaultObjectId} using callPackageId ${cfg.callPackageId}...`);
  const tx = builder.buildMigrateVersionTx({
    adminAddress: sender,
    vaultId: cfg.vaultObjectId,
    adminCapId: cfg.adminCapId,
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `migrate_version(${dex})`, gasBudget: 50_000_000, dryRun, keypair, grpcClient });
}

async function runRebalance({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.operatorCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, operatorCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`⚡ Building ${dex.toUpperCase()} reward collection + atomic rebalance_range for ${cfg.vaultObjectId}...`);
  const { tx, lowerTick, upperTick, targetLpQuoteRaw, rewardCoins } = await builder.buildRebalanceRangeTx({
    operatorAddress: sender,
    vaultId: cfg.vaultObjectId,
    operatorCapId: cfg.operatorCapId,
    ...(dex === 'turbos' ? { turbosPoolId: cfg.turbosPoolId, feeType: cfg.feeType } : { cetusPoolId: cfg.cetusPoolId }),
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId,
    includePythVaa: hasFlag('--pyth-vaa')
  });
  console.log(`   Target ticks: [${lowerTick}, ${upperTick}], targetLpQuoteRaw=${targetLpQuoteRaw}, rewarders=${rewardCoins.length}`);
  return simulateAndMaybeExecute({ tx, label: `rebalance_range(${dex})`, gasBudget: 150_000_000, dryRun, keypair, grpcClient });
}

async function runPublish({ dryRun, sender, keypair, grpcClient }) {
  console.log('🔨 Building blusky_dn_vault (move_dn) for Sui Mainnet...');
  const suiCli = getSuiCli();
  const buildOut = execSync(
    `"${suiCli}" move --client.env mainnet build --build-env mainnet --dump-bytecode-as-base64 --path move_dn`,
    { cwd: rootDir, encoding: 'utf8' }
  );
  const jsonLine = buildOut.slice(buildOut.lastIndexOf('{"modules":'));
  const compiled = JSON.parse(jsonLine);

  const totalBytes = compiled.modules.reduce((acc, m) => acc + Buffer.from(m, 'base64').length, 0);
  console.log(`📦 Compiled ${compiled.modules.length} modules (${totalBytes} bytes). Resolving Mainnet linkages...`);
  const dependencies = await resolveTransitiveMainnetDeps(compiled.dependencies);
  console.log(`🔗 Resolved ${dependencies.length} deduplicated Mainnet dependencies.`);

  const tx = new Transaction();
  tx.setSender(sender);
  tx.setGasBudget(2_500_000_000);
  const [upgradeCap] = tx.publish({ modules: compiled.modules, dependencies });
  tx.transferObjects([upgradeCap], tx.pure.address(sender));

  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({
    transaction: txBytes,
    include: { effects: true }
  });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`Publish simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  const g = simRes.effects?.gasUsed;
  const estSui = g ? (Number(g.computationCost) + Number(g.storageCost) - Number(g.storageRebate)) / 1e9 : 0;
  console.log(`✅ Publish dry-run PASSED on live Sui Mainnet! Estimated gas: ${estSui.toFixed(4)} SUI`);

  if (dryRun) {
    console.log('ℹ️  Dry-run complete. Re-run with `--publish` to execute on Mainnet.');
    return null;
  }

  const sig = await keypair.signTransaction(txBytes);
  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, objectTypes: true }
  });
  const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  if (!txRec?.status?.success) {
    throw new Error(`Publish execution failed: ${JSON.stringify(txRec?.status?.error)}`);
  }
  await grpcClient.waitForTransaction({ digest: txRec.digest });

  const changed = txRec.effects?.changedObjects || [];
  const objTypes = txRec.objectTypes || {};
  let packageId = null;
  let upgradeCapId = null;
  for (const c of changed) {
    if (c.outputState === 'PackageWrite') packageId = c.objectId;
    if ((objTypes[c.objectId] || '').includes('::package::UpgradeCap')) upgradeCapId = c.objectId;
  }

  console.log(`🚀 Published blusky_dn_vault! Digest: ${txRec.digest}`);
  console.log(`   DN_VAULT_PACKAGE_ID=${packageId}`);
  console.log(`   DN_VAULT_UPGRADE_CAP=${upgradeCapId}`);

  if (packageId) {
    upsertEnvVars({
      DN_VAULT_PACKAGE_ID: packageId,
      DN_VAULT_CALL_PACKAGE_ID: packageId,
      ...(upgradeCapId ? { DN_VAULT_UPGRADE_CAP: upgradeCapId } : {})
    });
    const toml = [
      '# Generated by scripts/deploy_dn_vault_mainnet.mjs',
      '[published.mainnet]',
      'chain-id = "35834a8a"',
      `published-at = "${packageId}"`,
      `original-id = "${packageId}"`,
      'version = 1',
      `upgrade-capability = "${upgradeCapId || ''}"`,
      ''
    ].join('\n');
    fs.writeFileSync(publishedTomlPath, toml, 'utf8');
  }
  return { packageId, upgradeCapId, digest: txRec.digest };
}

async function runCreateVault({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const isTurbos = dex === 'turbos';
  const maxTvlUsdc = Number(getArgValue('--max-tvl', '500'));
  const perfFeeBps = Number(getArgValue('--fee-bps', '1000'));
  const poolId = getArgValue('--pool', isTurbos ? SUI_CONFIG.pools.turbos_sui_usdc : CETUS_CONFIG.mainnet.pools.sui_usdc_005);

  console.log(`🏗️ Creating ${isTurbos ? 'DnTurbosVault<USDC, SUI, FEE500BPS>' : 'DnCetusVault<USDC, SUI>'} on pool ${poolId} (max TVL $${maxTvlUsdc}, fee ${perfFeeBps / 100}%)...`);
  const tx = builder.buildCreateVaultTx({
    sender,
    maxTvlUsdc,
    performanceFeeBps: perfFeeBps,
    feeTreasury: SUI_CONFIG.feeTreasuryAddress,
    ...(isTurbos ? { turbosPoolId: poolId } : { cetusPoolId: poolId })
  });
  tx.setGasBudget(100_000_000);
  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true } });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`create_vault simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  console.log(`✅ create_vault(${dex}) dry-run PASSED!`);
  if (dryRun) return null;

  const sig = await keypair.signTransaction(txBytes);
  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, objectTypes: true, events: true }
  });
  const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  if (!txRec?.status?.success) {
    throw new Error(`create_vault execution failed: ${JSON.stringify(txRec?.status?.error)}`);
  }
  await grpcClient.waitForTransaction({ digest: txRec.digest });

  const objTypes = txRec.objectTypes || {};
  let vaultId = null;
  let adminCapId = null;
  let operatorCapId = null;
  const vaultMatch = isTurbos ? '::dn_turbos::DnTurbosVault<' : '::dn_cetus::DnCetusVault<';
  for (const [id, type] of Object.entries(objTypes)) {
    if (type.includes(vaultMatch)) vaultId = id;
    if (type.includes('::dn_core::DnAdminCap')) adminCapId = id;
    if (type.includes('::dn_core::DnOperatorCap')) operatorCapId = id;
  }

  const prefix = isTurbos ? 'DN_TURBOS' : 'DN_CETUS';
  console.log(`🚀 ${isTurbos ? 'DnTurbosVault' : 'DnCetusVault'} Created! Digest: ${txRec.digest}`);
  console.log(`   ${prefix}_VAULT_OBJECT_ID=${vaultId}`);
  console.log(`   ${prefix}_VAULT_ADMIN_CAP=${adminCapId}`);
  console.log(`   ${prefix}_VAULT_OPERATOR_CAP=${operatorCapId}`);

  if (vaultId) {
    process.env[`${prefix}_VAULT_OBJECT_ID`] = vaultId;
    process.env[`${prefix}_POOL_ID`] = poolId;
    if (adminCapId) process.env[`${prefix}_VAULT_ADMIN_CAP`] = adminCapId;
    if (operatorCapId) process.env[`${prefix}_VAULT_OPERATOR_CAP`] = operatorCapId;
    upsertEnvVars({
      [`${prefix}_VAULT_OBJECT_ID`]: vaultId,
      [`${prefix}_POOL_ID`]: poolId,
      ...(adminCapId ? { [`${prefix}_VAULT_ADMIN_CAP`]: adminCapId } : {}),
      ...(operatorCapId ? { [`${prefix}_VAULT_OPERATOR_CAP`]: operatorCapId } : {})
    });
  }
  return { vaultId, adminCapId, operatorCapId, digest: txRec.digest };
}

async function runSeedVault({ dex, dryRun, sender, keypair, grpcClient, cetusService, turbosService, builder }) {
  const isTurbos = dex === 'turbos';
  const seedUsdc = Number(getArgValue('--seed', '15'));
  const bandPct = Number(getArgValue('--band-pct', String(SUI_CONFIG.strategy.targetBandWidthPct || 10)));
  const cfg = isTurbos ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.operatorCapId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId and operatorCapId must be set in .env`);
  }
  const pool = isTurbos
    ? await turbosService.getPool(cfg.turbosPoolId)
    : await cetusService.getPool(cfg.cetusPoolId);
  const range = isTurbos
    ? computeTargetTickRange(pool.currentPrice, bandPct, pool.tickSpacing || 10, 9, 6, true)
    : computeTargetTickRange(pool.currentPrice, bandPct, pool.tickSpacing || 10, 6, 9, false);
  console.log(`🌱 Seeding ${isTurbos ? 'DnTurbosVault' : 'DnCetusVault'} ${cfg.vaultObjectId} with $${seedUsdc} USDC at ±${bandPct}% ticks [${range.lowerTick}, ${range.upperTick}]...`);

  const tx = await builder.buildOpenInitialPositionTx({
    sender,
    vaultId: cfg.vaultObjectId,
    operatorCapId: cfg.operatorCapId,
    ...(isTurbos ? { turbosPoolId: cfg.turbosPoolId, feeType: cfg.feeType } : { cetusPoolId: cfg.cetusPoolId }),
    lowerTick: range.lowerTick,
    upperTick: range.upperTick,
    seedUsdcAmount: seedUsdc,
    includePythVaa: hasFlag('--pyth-vaa')
  });
  return simulateAndMaybeExecute({ tx, label: `open_initial_position(${dex})`, gasBudget: 150_000_000, dryRun, keypair, grpcClient });
}

async function simulateAndMaybeExecute({ tx, label, gasBudget = 150_000_000, dryRun, keypair, grpcClient }) {
  tx.setGasBudget(gasBudget);
  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true, events: true } });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`${label} simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  console.log(`✅ ${label} dry-run PASSED!`);
  if (dryRun) return { digest: null, dryRun: true, events: simRes.events || [] };

  const sig = await keypair.signTransaction(txBytes);
  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, events: true }
  });
  const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  if (!txRec?.status?.success) {
    throw new Error(`${label} execution failed: ${JSON.stringify(txRec?.status?.error)}`);
  }
  await grpcClient.waitForTransaction({ digest: txRec.digest });
  console.log(`🚀 ${label} confirmed on Mainnet! Digest: ${txRec.digest}`);
  return { digest: txRec.digest, dryRun: false, events: txRec.events || [] };
}

async function runRehedge({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.operatorCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, operatorCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`⚖️ Building atomic rehedge_delta(${dex}) for ${cfg.vaultObjectId}...`);
  const tx = await builder.buildRehedgeDeltaTx({
    operatorAddress: sender,
    vaultId: cfg.vaultObjectId,
    operatorCapId: cfg.operatorCapId,
    ...(dex === 'turbos' ? { turbosPoolId: cfg.turbosPoolId, feeType: cfg.feeType } : { cetusPoolId: cfg.cetusPoolId }),
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId,
    includePythVaa: hasFlag('--pyth-vaa')
  });
  return simulateAndMaybeExecute({ tx, label: `rehedge_delta(${dex})`, gasBudget: 150_000_000, dryRun, keypair, grpcClient });
}

async function runHarvest({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`🌾 Building permissionless harvest_and_supply_fees(${dex}) for ${cfg.vaultObjectId}...`);
  const tx = builder.buildHarvestFeesTx({
    callerAddress: sender,
    vaultId: cfg.vaultObjectId,
    ...(dex === 'turbos' ? { turbosPoolId: cfg.turbosPoolId, feeType: cfg.feeType } : { cetusPoolId: cfg.cetusPoolId }),
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `harvest_and_supply_fees(${dex})`, gasBudget: 100_000_000, dryRun, keypair, grpcClient });
}

async function runSetMaxTvl({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  const newCap = Number(getArgValue('--set-max-tvl', '0'));
  if (!Number.isFinite(newCap) || newCap <= 0) {
    throw new Error('Provide a positive USDC cap, e.g. --set-max-tvl 2500');
  }
  console.log(`🏛️ Setting max_tvl_quote(${dex}) on ${cfg.vaultObjectId} to $${newCap} USDC...`);
  const tx = builder.buildSetMaxTvlTx({
    adminAddress: sender,
    vaultId: cfg.vaultObjectId,
    adminCapId: cfg.adminCapId,
    maxTvlUsdc: newCap,
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `set_max_tvl_quote(${dex}, $${newCap})`, gasBudget: 50_000_000, dryRun, keypair, grpcClient });
}

async function runSetPaused({ dex, paused, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`⏸️ Setting paused=${paused} on ${dex} vault ${cfg.vaultObjectId} (withdrawals always stay open)...`);
  const tx = builder.buildSetPausedTx({
    adminAddress: sender,
    vaultId: cfg.vaultObjectId,
    adminCapId: cfg.adminCapId,
    paused,
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `set_paused(${dex}, ${paused})`, gasBudget: 50_000_000, dryRun, keypair, grpcClient });
}

async function runClaimFees({ dex, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`💰 Claiming accrued protocol fees on ${dex} vault ${cfg.vaultObjectId} to fee_treasury...`);
  const tx = builder.buildClaimProtocolFeesTx({
    adminAddress: sender,
    vaultId: cfg.vaultObjectId,
    adminCapId: cfg.adminCapId,
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `claim_protocol_fees(${dex})`, gasBudget: 50_000_000, dryRun, keypair, grpcClient });
}

async function runSetAccessRestricted({ dex, restricted, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  console.log(`🔒 Setting access_restricted=${restricted} on ${dex} vault ${cfg.vaultObjectId}...`);
  const tx = builder.buildSetAccessRestrictedTx({
    adminAddress: sender,
    vaultId: cfg.vaultObjectId,
    adminCapId: cfg.adminCapId,
    restricted,
    packageId: cfg.packageId,
    callPackageId: cfg.callPackageId
  });
  return simulateAndMaybeExecute({ tx, label: `set_access_restricted(${dex}, ${restricted})`, gasBudget: 50_000_000, dryRun, keypair, grpcClient });
}

async function runAllowAddress({ dex, addr, allow, dryRun, sender, keypair, grpcClient, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.adminCapId || !cfg.callPackageId) {
    throw new Error(`DN ${dex.toUpperCase()} vaultObjectId, adminCapId, and DN_VAULT_CALL_PACKAGE_ID must be set`);
  }
  const normalized = normalizeSuiObjectId(addr);
  console.log(`${allow ? '✅ Adding' : '🚫 Removing'} ${normalized} ${allow ? 'to' : 'from'} ${dex} vault ${cfg.vaultObjectId} allowlist...`);
  const tx = allow
    ? builder.buildAddAllowedAddressTx({
        adminAddress: sender,
        vaultId: cfg.vaultObjectId,
        adminCapId: cfg.adminCapId,
        allowedAddress: normalized,
        packageId: cfg.packageId,
        callPackageId: cfg.callPackageId
      })
    : builder.buildRemoveAllowedAddressTx({
        adminAddress: sender,
        vaultId: cfg.vaultObjectId,
        adminCapId: cfg.adminCapId,
        allowedAddress: normalized,
        packageId: cfg.packageId,
        callPackageId: cfg.callPackageId
      });
  return simulateAndMaybeExecute({
    tx,
    label: `${allow ? 'add' : 'remove'}_allowed_address(${dex}, ${normalized.slice(0, 10)})`,
    gasBudget: 50_000_000,
    dryRun,
    keypair,
    grpcClient
  });
}

async function runCheckAllowed({ dex, addr, builder }) {
  const cfg = dex === 'turbos' ? getDnTurbosVaultConfig() : getDnVaultConfig();
  const normalized = normalizeSuiObjectId(addr);
  const status = await builder.getAccessControlStatus(cfg.vaultObjectId, normalized);
  console.log(`🔍 Access control status on ${dex} vault ${cfg.vaultObjectId}:`);
  console.log(`   accessRestricted: ${status.accessRestricted}`);
  console.log(`   address:          ${normalized}`);
  console.log(`   isAllowlisted:    ${status.isAllowlisted}`);
  console.log(`   isAllowedNow:     ${status.isAllowed}`);
}

async function main() {
  const dex = String(getArgValue('--dex', 'cetus')).toLowerCase() === 'turbos' ? 'turbos' : 'cetus';
  const doPublish = hasFlag('--publish');
  const doUpgrade = hasFlag('--upgrade');
  const doMigrate = hasFlag('--migrate');
  const doRebalance = hasFlag('--rebalance');
  const doRehedge = hasFlag('--rehedge');
  const doHarvest = hasFlag('--harvest');
  const doSetMaxTvl = hasFlag('--set-max-tvl');
  const doPause = hasFlag('--pause');
  const doUnpause = hasFlag('--unpause');
  const doClaimFees = hasFlag('--claim-fees');
  const doRestrictAccess = hasFlag('--restrict-access');
  const allowAddrArg = getArgValue('--allow-address', null);
  const disallowAddrArg = getArgValue('--disallow-address', null);
  const checkAllowedArg = getArgValue('--check-allowed', null);
  const doCreate = hasFlag('--create-vault');
  const doSeed = hasFlag('--seed');
  if (doPause && doUnpause) throw new Error('Cannot pass both --pause and --unpause');
  const anyAction = doPublish || doUpgrade || doMigrate || doRebalance || doRehedge || doHarvest || doSetMaxTvl || doPause || doUnpause || doClaimFees || doRestrictAccess || Boolean(allowAddrArg) || Boolean(disallowAddrArg) || Boolean(checkAllowedArg) || doCreate || doSeed;
  const dryRun = hasFlag('--dry-run') || !anyAction;

  const wallet = new WalletManager(process.env.SUI_PRIVATE_KEY);
  const sender = wallet.isConfigured()
    ? wallet.getAddress()
    : '0xda645b2de6938a7160a6ea31419059d9240f3fab038abc41e1a41fc99c660d33';
  if (!dryRun && !checkAllowedArg && !wallet.isConfigured()) {
    throw new Error('SUI_PRIVATE_KEY must be configured in .env for live execution');
  }
  const keypair = wallet.isConfigured() ? wallet.getKeypair() : null;
  const cetusService = new CetusService('mainnet');
  const turbosService = new TurbosService('mainnet');
  const grpcClient = cetusService.getGrpcClient();
  const builder = dex === 'turbos'
    ? new DnTurbosVaultPtbBuilder({ turbosService, grpcClient })
    : new DnVaultPtbBuilder({ cetusService, grpcClient });

  if (doUpgrade) {
    await runUpgrade({ dryRun, sender, keypair, grpcClient });
  } else if (doPublish || (dryRun && !anyAction)) {
    await runPublish({ dryRun, sender, keypair, grpcClient });
  }
  if (doMigrate) {
    await runMigrate({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (allowAddrArg) {
    for (const a of String(allowAddrArg).split(',').map((s) => s.trim()).filter(Boolean)) {
      await runAllowAddress({ dex, addr: a, allow: true, dryRun, sender, keypair, grpcClient, builder });
    }
  }
  if (disallowAddrArg) {
    for (const a of String(disallowAddrArg).split(',').map((s) => s.trim()).filter(Boolean)) {
      await runAllowAddress({ dex, addr: a, allow: false, dryRun, sender, keypair, grpcClient, builder });
    }
  }
  if (doRestrictAccess) {
    const val = String(getArgValue('--restrict-access', 'true')).toLowerCase();
    const restricted = !(val === 'false' || val === '0' || val === 'off' || val === 'public');
    await runSetAccessRestricted({ dex, restricted, dryRun, sender, keypair, grpcClient, builder });
  }
  if (checkAllowedArg) {
    await runCheckAllowed({ dex, addr: checkAllowedArg, builder });
  }
  if (doRebalance) {
    await runRebalance({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doRehedge) {
    await runRehedge({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doHarvest) {
    await runHarvest({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doSetMaxTvl) {
    await runSetMaxTvl({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doPause) {
    await runSetPaused({ dex, paused: true, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doUnpause) {
    await runSetPaused({ dex, paused: false, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doClaimFees) {
    await runClaimFees({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doCreate) {
    await runCreateVault({ dex, dryRun, sender, keypair, grpcClient, builder });
  }
  if (doSeed) {
    await runSeedVault({ dex, dryRun, sender, keypair, grpcClient, cetusService, turbosService, builder });
  }
}

main().catch((err) => {
  console.error('❌', err.message);
  process.exit(1);
});

