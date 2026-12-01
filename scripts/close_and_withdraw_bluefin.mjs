// scripts/close_and_withdraw_bluefin.mjs
// Safely unwinds all open Bluefin Pro perpetual positions (reduceOnly) and withdraws 100% of
// available USDC margin back to the Sui operator wallet ahead of the Dec 4, 2026 Bluefin Perps sunset.

process.env.BLUEFIN_SDK_HTTP_VERSION = '1';

import path from 'path';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const rootDir = path.resolve(__dirname, '..');

dotenv.config({ path: path.join(rootDir, '.env'), override: true });

const { SUI_CONFIG } = await import('../src/config.mjs');
const { BluefinService, quantizeLimitPrice } = await import('../src/services/bluefin.mjs');
const { OrderSide, OrderType, OrderTimeInForce } = await import('@bluefin-exchange/pro-sdk');

const E9 = 1_000_000_000;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const parseE9 = (v) => (Number.isFinite(Number(v)) ? Number(v) / E9 : 0);

async function fetchAccount(address) {
  const res = await fetch(`https://api.sui-prod.bluefin.io/api/v1/account?accountAddress=${encodeURIComponent(address)}`, {
    headers: { Accept: 'application/json' },
    signal: AbortSignal.timeout(15_000)
  });
  if (!res.ok) throw new Error(`Bluefin account API HTTP ${res.status}`);
  return res.json();
}

async function fetchWalletUsdc(suiClient, address) {
  try {
    const res = await suiClient.getBalance({ owner: address, coinType: SUI_CONFIG.coins.USDC });
    return Number(res?.balance?.balance || 0) / 1e6;
  } catch {
    return null;
  }
}

async function main() {
  console.log('=== Bluefin Pro Sunset Unwind & Full USDC Margin Withdrawal ===\n');

  if (process.env.HEDGING_ENABLED !== 'false') {
    throw new Error('Safety abort: set HEDGING_ENABLED=false in .env before unwinding Bluefin positions');
  }

  // Verify live Render deployment also has hedging disabled so it will not re-open shorts
  try {
    const renderRes = await fetch('https://app.bluskysui.xyz/api/status?vault=cetus005', { signal: AbortSignal.timeout(20_000) });
    if (renderRes.ok) {
      const renderJson = await renderRes.json();
      if (renderJson.hedgingEnabled === true || renderJson.hedging?.enabled === true) {
        throw new Error('Safety abort: Render still has HEDGING_ENABLED=true! Disable on Render first.');
      }
      console.log(`✅ Confirmed Render is in ${renderJson.hedging?.mode || 'CLMM_ONLY'} mode (hedgingEnabled=false)`);
    }
  } catch (err) {
    if (err.message.includes('Safety abort')) throw err;
    console.warn(`⚠️  Could not verify Render status (${err.message}); continuing because local HEDGING_ENABLED=false`);
  }

  const bf = new BluefinService({ environment: 'mainnet' });
  const addr = bf.getAccountAddress();
  const suiClient = bf._getSuiClient();

  const walletUsdcBefore = await fetchWalletUsdc(suiClient, addr);
  console.log(`👛 Operator Sui Wallet: ${addr}`);
  if (walletUsdcBefore !== null) {
    console.log(`💵 Sui Wallet USDC BEFORE: $${walletUsdcBefore.toFixed(6)}\n`);
  }

  const sdk = await bf._ensureAuthenticatedSdk();
  // Sync SDK clock offset to Bluefin server UTC time (prevents SignedAtUtcMillis >1m drift errors on withdraw)
  try {
    const hdrRes = await fetch('https://api.sui-prod.bluefin.io/v1/exchange/info', {
      method: 'GET',
      signal: AbortSignal.timeout(10_000)
    });
    const serverDateHdr = hdrRes.headers.get('date');
    if (serverDateHdr) {
      const serverMs = Date.parse(serverDateHdr);
      if (Number.isFinite(serverMs)) {
        const driftMs = serverMs - Date.now();
        sdk.updateCurrentTimeMs(serverMs);
        console.log(`🕒 Synced Bluefin SDK clock to server UTC (local drift=${Math.round(driftMs / 1000)}s)`);
      }
    }
  } catch {}
  const exchangeInfo = (await sdk.exchangeDataApi.getExchangeInfo())?.data;

  // Step 1: Close all open positions (reduceOnly)
  let acct = await fetchAccount(addr);
  const openPositions = (acct.positions || []).filter((p) => BigInt(p.sizeE9 || '0') > 0n);

  if (openPositions.length === 0) {
    console.log('ℹ️  No open Bluefin Pro perpetual positions to close.');
  } else {
    for (const pos of openPositions) {
      const sym = pos.symbol;
      const sizeE9 = String(pos.sizeE9);
      const sizeHuman = parseE9(sizeE9);
      const isShort = pos.side === OrderSide.Short || pos.side === 'SHORT';
      const closeSide = isShort ? OrderSide.Long : OrderSide.Short;
      const mkt = (exchangeInfo?.markets || []).find((m) => m.symbol === sym);
      const tickSize = parseE9(mkt?.tickSizeE9) || 0.0001;
      const markPrice = parseE9(pos.markPriceE9);

      // Fetch live ticker for tight IOC close price with 2% aggressive slippage cap
      let refPrice = markPrice;
      try {
        const tRes = await fetch(`https://api.sui-prod.bluefin.io/v1/exchange/ticker?symbol=${encodeURIComponent(sym)}`, {
          signal: AbortSignal.timeout(10_000)
        });
        const t = await tRes.json();
        const bookPrice = isShort ? parseE9(t?.bestAskPriceE9) : parseE9(t?.bestBidPriceE9);
        if (bookPrice > 0) refPrice = bookPrice;
      } catch {}

      const limitPrice = quantizeLimitPrice(
        refPrice * (isShort ? 1.02 : 0.98),
        tickSize,
        isShort ? 'LONG' : 'SHORT'
      );

      console.log(`🔻 Closing ${sym} ${pos.side} position: size=${sizeHuman} (mark=$${markPrice.toFixed(4)}, reduceOnly IOC limit=$${limitPrice.toFixed(4)})...`);

      const orderRes = await sdk.createOrder({
        clientOrderId: `blusky-sunset-close-${Date.now()}`,
        symbol: sym,
        type: OrderType.Limit,
        timeInForce: OrderTimeInForce.Ioc,
        side: closeSide,
        priceE9: BigInt(Math.round(limitPrice * E9)).toString(),
        quantityE9: sizeE9,
        leverageE9: BigInt(Math.round((parseE9(pos.clientSetLeverageE9) || 1) * E9)).toString(),
        isIsolated: Boolean(pos.isIsolated),
        reduceOnly: true,
        postOnly: false,
        expiresAtMillis: Date.now() + 60_000
      });
      console.log(`   ✅ Close order accepted (hash=${orderRes?.data?.orderHash || orderRes?.data?.id || 'ok'})`);
    }

    // Wait for matching engine settlement so full margin unlocks
    for (let i = 0; i < 10; i++) {
      await sleep(1500);
      acct = await fetchAccount(addr);
      const stillOpen = (acct.positions || []).filter((p) => BigInt(p.sizeE9 || '0') > 0n);
      if (stillOpen.length === 0) break;
    }
  }

  acct = await fetchAccount(addr);
  const remainingPositions = (acct.positions || []).filter((p) => BigInt(p.sizeE9 || '0') > 0n);
  if (remainingPositions.length > 0) {
    throw new Error(`Position still open after close attempt: ${JSON.stringify(remainingPositions)}`);
  }
  console.log('✅ Verified 0 open positions on Bluefin Pro!\n');

  // Step 2: Withdraw 100% of available USDC margin
  const usdcAsset = (acct.assets || []).find((a) => a.symbol === 'USDC');
  const rawMaxWithdrawE9 = BigInt(usdcAsset?.maxWithdrawQuantityE9 || '0');
  // Floor to exact 6-decimal USDC precision (multiples of 1000 in E9) so Move bank transfer rounds cleanly
  const withdrawE9 = (rawMaxWithdrawE9 / 1000n) * 1000n;
  const withdrawUsdc = Number(withdrawE9) / E9;

  console.log(`💰 Bluefin USDC Asset State Post-Close:`);
  console.log(`   quantity:            $${parseE9(usdcAsset?.quantityE9).toFixed(6)}`);
  console.log(`   maxWithdrawQuantity: $${parseE9(usdcAsset?.maxWithdrawQuantityE9).toFixed(6)}`);
  console.log(`   Withdrawing (6-dec): $${withdrawUsdc.toFixed(6)} (amountE9=${withdrawE9.toString()})`);

  if (withdrawE9 <= 0n) {
    console.log('ℹ️  No withdrawable USDC remaining on Bluefin Pro.');
  } else {
    await sdk.withdraw('USDC', withdrawE9.toString());
    console.log('✅ Bluefin Pro USDC withdrawal request submitted!');

    // Poll briefly for settlement on Sui Mainnet
    for (let i = 0; i < 10; i++) {
      await sleep(2000);
      const postAcct = await fetchAccount(addr);
      const postUsdc = (postAcct.assets || []).find((a) => a.symbol === 'USDC');
      const postQty = parseE9(postUsdc?.quantityE9);
      const walletNow = await fetchWalletUsdc(suiClient, addr);
      if (postQty < 0.01 || (walletUsdcBefore !== null && walletNow !== null && walletNow > walletUsdcBefore + 0.5)) {
        console.log(`\n✅ Withdrawal Settled!`);
        console.log(`   Bluefin Remaining USDC: $${postQty.toFixed(6)}`);
        if (walletNow !== null) {
          console.log(`   Sui Wallet USDC AFTER:  $${walletNow.toFixed(6)} (delta: +$${(walletNow - (walletUsdcBefore || 0)).toFixed(6)})`);
        }
        break;
      }
      if (i === 9) {
        console.log(`\n⏳ Withdrawal submitted (processing asynchronously by Bluefin relayer).`);
        console.log(`   Bluefin Remaining USDC: $${postQty.toFixed(6)}`);
        if (walletNow !== null) {
          console.log(`   Sui Wallet USDC now:    $${walletNow.toFixed(6)}`);
        }
      }
    }
  }

  await bf.dispose();
  console.log('\n🏁 Bluefin Pro unwind & withdrawal script finished.');
}

main().catch((err) => {
  console.error('❌ Bluefin unwind error:', err?.response?.data || err);
  process.exit(1);
});
