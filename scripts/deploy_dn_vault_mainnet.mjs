// scripts/deploy_dn_vault_mainnet.mjs
// Staged Mainnet Deployment & Initialization Script for `blusky_dn_vault` (Cetus + NAVI Delta-Neutral Vault)
//
// Usage:
//   node scripts/deploy_dn_vault_mainnet.mjs --dry-run                       # Safe simulation (default)
//   node scripts/deploy_dn_vault_mainnet.mjs --publish                       # Publish Move package to Mainnet
//   node scripts/deploy_dn_vault_mainnet.mjs --create-vault --max-tvl 500    # Create DnCetusVault ($500 cap)
//   node scripts/deploy_dn_vault_mainnet.mjs --seed 15                       # Open initial ±10% range with $15 USDC

import fs from 'fs';
import path from 'path';
import { execSync } from 'child_process';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';
import { Transaction } from '@mysten/sui/transactions';
import { WalletManager } from '../src/services/wallet.mjs';
import { CetusService, CETUS_CONFIG } from '../src/services/cetus.mjs';
import { DnVaultPtbBuilder, getDnVaultConfig } from '../src/ptb/dnVaultBuilder.mjs';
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
  tx.setGasBudget(500_000_000);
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

async function runCreateVault({ dryRun, sender, keypair, grpcClient, builder }) {
  const maxTvlUsdc = Number(getArgValue('--max-tvl', '500'));
  const perfFeeBps = Number(getArgValue('--fee-bps', '1000'));
  const cetusPoolId = getArgValue('--pool', CETUS_CONFIG.mainnet.pools.sui_usdc_005);

  console.log(`🏗️ Creating DnCetusVault<USDC, SUI> on pool ${cetusPoolId} (max TVL $${maxTvlUsdc}, fee ${perfFeeBps / 100}%)...`);
  const tx = builder.buildCreateVaultTx({
    sender,
    maxTvlUsdc,
    performanceFeeBps: perfFeeBps,
    feeTreasury: SUI_CONFIG.feeTreasuryAddress,
    cetusPoolId
  });
  tx.setGasBudget(100_000_000);
  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true } });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`create_vault simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  console.log('✅ create_vault dry-run PASSED!');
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
  for (const [id, type] of Object.entries(objTypes)) {
    if (type.includes('::dn_cetus::DnCetusVault<')) vaultId = id;
    if (type.includes('::dn_core::DnAdminCap')) adminCapId = id;
    if (type.includes('::dn_core::DnOperatorCap')) operatorCapId = id;
  }

  console.log(`🚀 DnCetusVault Created! Digest: ${txRec.digest}`);
  console.log(`   DN_CETUS_VAULT_OBJECT_ID=${vaultId}`);
  console.log(`   DN_CETUS_VAULT_ADMIN_CAP=${adminCapId}`);
  console.log(`   DN_CETUS_VAULT_OPERATOR_CAP=${operatorCapId}`);

  if (vaultId) {
    upsertEnvVars({
      DN_CETUS_VAULT_OBJECT_ID: vaultId,
      DN_CETUS_POOL_ID: cetusPoolId,
      ...(adminCapId ? { DN_CETUS_VAULT_ADMIN_CAP: adminCapId } : {}),
      ...(operatorCapId ? { DN_CETUS_VAULT_OPERATOR_CAP: operatorCapId } : {})
    });
  }
  return { vaultId, adminCapId, operatorCapId, digest: txRec.digest };
}

async function runSeedVault({ dryRun, sender, keypair, grpcClient, cetusService, builder }) {
  const seedUsdc = Number(getArgValue('--seed', '15'));
  const bandPct = Number(getArgValue('--band-pct', String(SUI_CONFIG.strategy.targetBandWidthPct || 10)));
  const cfg = getDnVaultConfig();
  if (!cfg.vaultObjectId || !cfg.operatorCapId) {
    throw new Error('DN_CETUS_VAULT_OBJECT_ID and DN_CETUS_VAULT_OPERATOR_CAP must be set in .env');
  }
  const pool = await cetusService.getPool(cfg.cetusPoolId);
  const range = computeTargetTickRange(pool.currentPrice, bandPct, pool.tickSpacing || 10, 6, 9, false);
  console.log(`🌱 Seeding DnCetusVault ${cfg.vaultObjectId} with $${seedUsdc} USDC at ±${bandPct}% ticks [${range.lowerTick}, ${range.upperTick}]...`);

  const tx = await builder.buildOpenInitialPositionTx({
    sender,
    vaultId: cfg.vaultObjectId,
    operatorCapId: cfg.operatorCapId,
    cetusPoolId: cfg.cetusPoolId,
    lowerTick: range.lowerTick,
    upperTick: range.upperTick,
    seedUsdcAmount: seedUsdc,
    includePythVaa: hasFlag('--pyth-vaa')
  });
  tx.setGasBudget(150_000_000);
  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true, events: true } });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`open_initial_position simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  console.log('✅ open_initial_position dry-run PASSED!');
  if (dryRun) return null;

  const sig = await keypair.signTransaction(txBytes);
  const execRes = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, events: true }
  });
  const txRec = execRes.$kind === 'Transaction' ? execRes.Transaction : execRes.FailedTransaction;
  if (!txRec?.status?.success) {
    throw new Error(`open_initial_position execution failed: ${JSON.stringify(txRec?.status?.error)}`);
  }
  await grpcClient.waitForTransaction({ digest: txRec.digest });
  console.log(`🚀 Vault seeded & active on Mainnet! Digest: ${txRec.digest}`);
  return { digest: txRec.digest };
}

async function main() {
  const doPublish = hasFlag('--publish');
  const doCreate = hasFlag('--create-vault');
  const doSeed = hasFlag('--seed');
  const dryRun = hasFlag('--dry-run') || (!doPublish && !doCreate && !doSeed);

  const wallet = new WalletManager(process.env.SUI_PRIVATE_KEY);
  const sender = wallet.isConfigured()
    ? wallet.getAddress()
    : '0xda645b2de6938a7160a6ea31419059d9240f3fab038abc41e1a41fc99c660d33';
  if (!dryRun && !wallet.isConfigured()) {
    throw new Error('SUI_PRIVATE_KEY must be configured in .env for live execution');
  }
  const keypair = wallet.isConfigured() ? wallet.getKeypair() : null;
  const cetusService = new CetusService('mainnet');
  const grpcClient = cetusService.getGrpcClient();
  const builder = new DnVaultPtbBuilder({ cetusService, grpcClient });

  if (doPublish || dryRun) {
    await runPublish({ dryRun, sender, keypair, grpcClient });
  }
  if (doCreate) {
    await runCreateVault({ dryRun: false, sender, keypair, grpcClient, builder });
  }
  if (doSeed) {
    await runSeedVault({ dryRun: false, sender, keypair, grpcClient, cetusService, builder });
  }
}

main().catch((err) => {
  console.error('❌', err.message);
  process.exit(1);
});

