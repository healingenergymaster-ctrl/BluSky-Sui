// scripts/upgrade_vault_mainnet.mjs
// Upgrades the deployed blusky_vault Move package on Sui Mainnet in-place via UpgradeCap,
// preserving existing Vault & VaultShare state while updating external protocol linkages (e.g. Cetus v16).
//
// Usage:
//   node scripts/upgrade_vault_mainnet.mjs --dry-run   # Simulate upgrade on live Mainnet (no gas spent)
//   node scripts/upgrade_vault_mainnet.mjs             # Execute live Mainnet upgrade

import fs from 'fs';
import path from 'path';
import { execSync } from 'child_process';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';
import { blake2b } from '@noble/hashes/blake2.js';
import { Transaction } from '@mysten/sui/transactions';
import { normalizeSuiObjectId } from '@mysten/sui/utils';
import { WalletManager } from '../src/services/wallet.mjs';
import { CetusService } from '../src/services/cetus.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const rootDir = path.resolve(__dirname, '..');
const envPath = path.join(rootDir, '.env');
const publishedTomlPath = path.join(rootDir, 'move', 'Published.toml');
const GQL_URL = 'https://graphql.mainnet.sui.io/graphql';

dotenv.config({ path: envPath, override: true });

function getSuiCli() {
  const candidates = [
    'sui',
    path.join(process.env.USERPROFILE || 'C:\\Users\\crypt', '.cargo', 'bin', 'sui.exe')
  ];
  for (const c of candidates) {
    try {
      execSync(`"${c}" --version`, { stdio: 'pipe' });
      return c;
    } catch (_) {}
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
  return Array.from(blake2b(Buffer.concat(components), { dkLen: 32 }));
}

async function main() {
  const dryRun = process.argv.includes('--dry-run');
  const wallet = new WalletManager(process.env.SUI_PRIVATE_KEY);
  if (!dryRun && !wallet.isConfigured()) throw new Error('SUI_PRIVATE_KEY not configured in .env');

  const keypair = wallet.isConfigured() ? wallet.getKeypair() : null;
  const sender = wallet.isConfigured()
    ? wallet.getAddress()
    : '0xda645b2de6938a7160a6ea31419059d9240f3fab038abc41e1a41fc99c660d33';
  const cetusService = new CetusService('mainnet');
  const grpcClient = cetusService.getGrpcClient();

  const currentPkg = process.env.VAULT_CALL_PACKAGE_ID || process.env.VAULT_PACKAGE_ID;
  const upgradeCapId = process.env.VAULT_UPGRADE_CAP;
  if (!currentPkg || !upgradeCapId) {
    throw new Error('VAULT_PACKAGE_ID and VAULT_UPGRADE_CAP must be set in .env');
  }

  console.log('🔨 Compiling blusky_vault bytecode for Mainnet...');
  const suiCli = getSuiCli();
  const buildOut = execSync(`"${suiCli}" move --client.env mainnet build --build-env mainnet --dump-bytecode-as-base64 --path move`, {
    cwd: rootDir,
    encoding: 'utf8'
  });
  const jsonLine = buildOut.slice(buildOut.lastIndexOf('{"modules":'));
  const compiled = JSON.parse(jsonLine);

  const dependencies = await resolveTransitiveMainnetDeps(compiled.dependencies);
  const upgradeDigest = computeSuiPackageDigest(compiled.modules, dependencies);
  console.log(`📦 Compiled ${compiled.modules.length} module(s); resolved ${dependencies.length} Mainnet dependencies.`);

  console.log(`🚀 ${dryRun ? 'Simulating' : 'Upgrading'} Mainnet package ${currentPkg} using UpgradeCap ${upgradeCapId}...`);
  const tx = new Transaction();
  tx.setSender(sender);
  tx.setGasBudget(1_500_000_000);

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
    package: currentPkg,
    ticket
  });

  tx.moveCall({
    target: '0x2::package::commit_upgrade',
    arguments: [tx.object(upgradeCapId), receipt]
  });

  const txBytes = await tx.build({ client: grpcClient });
  const sim = await grpcClient.simulateTransaction({ transaction: txBytes, include: { effects: true } });
  const simRes = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
  if (!simRes?.status?.success) {
    throw new Error(`Upgrade simulation failed: ${JSON.stringify(simRes?.status?.error)}`);
  }
  const g = simRes.effects?.gasUsed;
  const estSui = g ? (Number(g.computationCost) + Number(g.storageCost) - Number(g.storageRebate)) / 1e9 : 0;
  console.log(`✅ Upgrade dry-run PASSED on live Sui Mainnet! Estimated gas: ${estSui.toFixed(4)} SUI`);

  if (dryRun) {
    console.log('ℹ️  Dry-run complete. Re-run without `--dry-run` to execute on Mainnet.');
    return;
  }

  const sig = await keypair.signTransaction(txBytes);
  const res = await grpcClient.executeTransaction({
    transaction: txBytes,
    signatures: [sig.signature],
    include: { effects: true, objectTypes: true }
  });

  const txObj = res.$kind === 'Transaction' ? res.Transaction : res.FailedTransaction;
  if (res.$kind === 'FailedTransaction' || !txObj?.status?.success) {
    throw new Error(`Upgrade failed (digest=${txObj?.digest}): ${JSON.stringify(txObj?.status?.error || res)}`);
  }

  await grpcClient.waitForTransaction({ digest: txObj.digest });

  const pkgChange = (txObj.effects?.changedObjects || []).find(
    (c) => c.outputState === 'PackageWrite'
  );
  const newPackageId = pkgChange?.objectId;
  if (!newPackageId) {
    throw new Error('Upgrade succeeded on-chain, but could not parse new Package ID from effects');
  }

  upsertEnvVars({ VAULT_CALL_PACKAGE_ID: newPackageId });
  updatePublishedMainnet(newPackageId);

  console.log(`✅ Upgrade Complete!`);
  console.log(`   Digest:               ${txObj.digest}`);
  console.log(`   Original Type Pkg:    ${process.env.VAULT_PACKAGE_ID}`);
  console.log(`   Upgraded Call Pkg:    ${newPackageId}`);
}

main().catch((err) => {
  console.error('❌ Mainnet upgrade error:', err.message);
  process.exit(1);
});
