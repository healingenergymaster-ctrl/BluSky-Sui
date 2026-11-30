// scripts/migrate_vaults_v5_mainnet.mjs
// Migrates all live Mainnet BluSky-Sui vaults to v5, pins each vault's authorized CLMM pool ID,
// enables strict typed rebalance custody, and runs live post-migration verification simulations.

import path from 'path';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';
import { Transaction } from '@mysten/sui/transactions';
import { WalletManager } from '../src/services/wallet.mjs';
import { CetusService } from '../src/services/cetus.mjs';
import { TurbosService } from '../src/services/turbos.mjs';
import { SUI_CONFIG, getVaultCatalog } from '../src/config.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const rootDir = path.resolve(__dirname, '..');

dotenv.config({ path: path.join(rootDir, '.env'), override: true });

const TARGET_VERSION = 5n;

function decodeU64(bcsObj) {
  if (!bcsObj) return 0n;
  const bytes = bcsObj instanceof Uint8Array ? bcsObj : Uint8Array.from(Object.values(bcsObj));
  let val = 0n;
  for (let i = Math.min(bytes.length, 8) - 1; i >= 0; i--) {
    val = (val << 8n) + BigInt(bytes[i]);
  }
  return val;
}

function decodeBool(bcsObj) {
  if (!bcsObj) return false;
  const bytes = bcsObj instanceof Uint8Array ? bcsObj : Uint8Array.from(Object.values(bcsObj));
  return bytes.length > 0 && bytes[0] === 1;
}

function decodeOptionId(bcsObj) {
  if (!bcsObj) return null;
  const bytes = bcsObj instanceof Uint8Array ? bcsObj : Uint8Array.from(Object.values(bcsObj));
  if (bytes.length < 33 || bytes[0] === 0) return null;
  const hex = Array.from(bytes.slice(1, 33)).map((b) => b.toString(16).padStart(2, '0')).join('');
  return `0x${hex}`;
}

async function inspectVaultGovernance(grpcClient, callPkg, vaultId, coinTypeA, coinTypeB, sender) {
  const tx = new Transaction();
  tx.setSender(sender);
  tx.moveCall({
    target: `${callPkg}::vault::vault_version`,
    typeArguments: [coinTypeA, coinTypeB],
    arguments: [tx.object(vaultId)]
  });
  tx.moveCall({
    target: `${callPkg}::vault::pinned_pool`,
    typeArguments: [coinTypeA, coinTypeB],
    arguments: [tx.object(vaultId)]
  });
  tx.moveCall({
    target: `${callPkg}::vault::strict_rebalance_custody`,
    typeArguments: [coinTypeA, coinTypeB],
    arguments: [tx.object(vaultId)]
  });

  const sim = await grpcClient.simulateTransaction({
    transaction: tx,
    checksEnabled: false,
    include: { commandResults: true }
  });

  return {
    version: decodeU64(sim?.commandResults?.[0]?.returnValues?.[0]?.bcs),
    pinnedPool: decodeOptionId(sim?.commandResults?.[1]?.returnValues?.[0]?.bcs),
    strictCustody: decodeBool(sim?.commandResults?.[2]?.returnValues?.[0]?.bcs)
  };
}

async function resolvePoolIdFromPosition(grpcClient, posId, fallbackPoolId) {
  if (!posId) return fallbackPoolId || null;
  try {
    const res = await grpcClient.getObject({ objectId: posId, include: { json: true } });
    const j = res?.object?.json;
    if (j?.pool) return j.pool;
    if (j?.pool_id) return j.pool_id;
  } catch (_) {}
  return fallbackPoolId || null;
}

async function main() {
  const wallet = new WalletManager(process.env.SUI_PRIVATE_KEY);
  if (!wallet.isConfigured()) throw new Error('SUI_PRIVATE_KEY not configured in .env');

  const keypair = wallet.getKeypair();
  const sender = wallet.getAddress();
  const callPkg = process.env.VAULT_CALL_PACKAGE_ID || process.env.VAULT_PACKAGE_ID;
  if (!callPkg) throw new Error('VAULT_CALL_PACKAGE_ID not set in .env');

  const cetusService = new CetusService('mainnet');
  const turbosService = new TurbosService('mainnet');
  const grpcClient = cetusService.getGrpcClient();
  const catalog = getVaultCatalog();

  const targets = [];
  const seen = new Set();
  const addTarget = (name, vaultId, adminCapId, fallbackPoolId, dex) => {
    if (!vaultId || !adminCapId) return;
    const key = vaultId.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    targets.push({ name, vaultId, adminCapId, fallbackPoolId, dex });
  };

  addTarget('cetus005', process.env.CETUS005_VAULT_OBJECT_ID, process.env.CETUS005_VAULT_ADMIN_CAP, catalog.cetus005.poolId, 'cetus');
  addTarget('turbos005', process.env.TURBOS005_VAULT_OBJECT_ID, process.env.TURBOS005_VAULT_ADMIN_CAP, catalog.turbos005.poolId, 'turbos');
  addTarget('legacy_cetus', process.env.VAULT_OBJECT_ID, process.env.VAULT_ADMIN_CAP, SUI_CONFIG.pools.cetus_sui_usdc, 'cetus');

  if (targets.length === 0) {
    throw new Error('No live Mainnet vaults configured in .env');
  }

  console.log(`🔐 Migrating ${targets.length} Mainnet vault(s) to v5 package ${callPkg}...\n`);

  for (const t of targets) {
    const objRes = await grpcClient.getObject({ objectId: t.vaultId, include: { json: true } });
    const obj = objRes?.object;
    const j = obj?.json;
    if (!j || !obj?.type) {
      throw new Error(`Could not fetch live Vault object ${t.vaultId} (${t.name})`);
    }
    if (j.is_rebalancing) {
      throw new Error(`Vault ${t.name} (${t.vaultId}) is currently rebalancing — aborting migration safely`);
    }

    const typeMatch = obj.type.match(/Vault<([^,>]+),\s*([^>]+)>/);
    if (!typeMatch) {
      throw new Error(`Failed to parse Vault<CoinA, CoinB> type from ${obj.type}`);
    }
    const coinTypeA = typeMatch[1].trim();
    const coinTypeB = typeMatch[2].trim();
    const posId = j.clmm_position_id || null;
    const resolvedPoolId = await resolvePoolIdFromPosition(grpcClient, posId, t.fallbackPoolId);

    const before = await inspectVaultGovernance(grpcClient, callPkg, t.vaultId, coinTypeA, coinTypeB, sender);
    console.log(`📦 [${t.name}] ${t.vaultId}`);
    console.log(`   Types:   <${coinTypeA.slice(-18)}, ${coinTypeB.slice(-18)}>`);
    console.log(`   Before:  version=${before.version}, pinnedPool=${before.pinnedPool || 'NONE'}, strictCustody=${before.strictCustody}`);
    console.log(`   Target:  version=${TARGET_VERSION}, pinnedPool=${resolvedPoolId || 'NONE'}, strictCustody=true`);

    const needsMigrate = before.version < TARGET_VERSION;
    const needsPin = Boolean(resolvedPoolId) && before.pinnedPool?.toLowerCase() !== resolvedPoolId.toLowerCase();
    const needsStrict = !before.strictCustody;

    if (!needsMigrate && !needsPin && !needsStrict) {
      console.log(`   ✅ Already migrated & hardened!\n`);
    } else {
      const tx = new Transaction();
      tx.setSender(sender);
      tx.setGasBudget(80_000_000);

      if (needsMigrate) {
        tx.moveCall({
          target: `${callPkg}::vault::migrate_version`,
          typeArguments: [coinTypeA, coinTypeB],
          arguments: [tx.object(t.adminCapId), tx.object(t.vaultId)]
        });
      }
      if (needsPin) {
        tx.moveCall({
          target: `${callPkg}::vault::pin_pool`,
          typeArguments: [coinTypeA, coinTypeB],
          arguments: [tx.object(t.adminCapId), tx.object(t.vaultId), tx.pure.id(resolvedPoolId)]
        });
      }
      if (needsStrict) {
        tx.moveCall({
          target: `${callPkg}::vault::set_strict_rebalance_custody`,
          typeArguments: [coinTypeA, coinTypeB],
          arguments: [tx.object(t.adminCapId), tx.object(t.vaultId), tx.pure.bool(true)]
        });
      }

      const res = await grpcClient.signAndExecuteTransaction({
        transaction: tx,
        signer: keypair,
        include: { effects: true }
      });
      const txObj = res.$kind === 'Transaction' ? res.Transaction : res.FailedTransaction;
      if (res.$kind === 'FailedTransaction' || !txObj?.status?.success) {
        throw new Error(`Migration failed for ${t.name} (digest=${txObj?.digest}): ${JSON.stringify(txObj?.status?.error || res)}`);
      }
      await grpcClient.waitForTransaction({ digest: txObj.digest });

      const after = await inspectVaultGovernance(grpcClient, callPkg, t.vaultId, coinTypeA, coinTypeB, sender);
      console.log(`   ✅ Migrated! Digest: ${txObj.digest}`);
      console.log(`   After:   version=${after.version}, pinnedPool=${after.pinnedPool}, strictCustody=${after.strictCustody}`);
      if (after.version !== TARGET_VERSION || !after.strictCustody) {
        throw new Error(`Post-migration invariant check failed for ${t.name}`);
      }
    }

    // Live zero-gas verification of v5 security & fee inspection
    if (t.dex === 'cetus' && posId && resolvedPoolId) {
      const pool = await cetusService.getPool(resolvedPoolId);
      const fees = await cetusService.getVaultAccruedFees(t.vaultId, pool, callPkg, sender);
      console.log(`   🔎 v5 compound_cetus_fees simulation: ${fees ? `$${fees.totalFeesUsd} accrued` : 'returned null'}`);

      // Verify disabled borrow_position fails on-chain simulation
      const borrowTx = new Transaction();
      borrowTx.setSender(sender);
      borrowTx.moveCall({
        target: `${callPkg}::vault::borrow_position`,
        typeArguments: [coinTypeA, coinTypeB, `${cetusService.contracts.packageId}::position::Position`],
        arguments: [borrowTx.object(t.vaultId)]
      });
      const borrowSim = await grpcClient.simulateTransaction({ transaction: borrowTx, checksEnabled: false, include: { effects: true } });
      const blocked = borrowSim.$kind === 'FailedTransaction' || !borrowSim?.Transaction?.status?.success;
      console.log(`   🛡️  v5 borrow_position blocked check: ${blocked ? 'BLOCKED (PASS)' : 'WARNING: NOT BLOCKED'}`);
      if (!blocked) throw new Error('Expected borrow_position to abort in v5!');
    } else if (t.dex === 'turbos' && posId && resolvedPoolId) {
      const snap = await turbosService.getVaultSnapshot(t.vaultId);
      console.log(`   🔎 Turbos snapshot check: position=${snap?.positionNftId || 'none'}, totalShares=${snap?.totalShares || 0n}`);
    }
    console.log('');
  }

  console.log('🏁 All Mainnet vaults upgraded to v5, pool-pinned, and strict-custody locked!');
}

main().catch((err) => {
  console.error('❌ Mainnet v5 migration error:', err);
  process.exit(1);
});
