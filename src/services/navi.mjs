// src/services/navi.mjs
// NAVI Protocol On-Chain Integration, Live Market Rates & Pyth/Oracle PTB Helper for BluSky-Sui

import { Transaction } from '@mysten/sui/transactions';
import { SuiGrpcClient } from '@mysten/sui/grpc';
import { fromHex } from '@mysten/sui/utils';
import { SUI_CONFIG } from '../config.mjs';

export const NAVI_MAINNET_CONFIG = {
  lendingOriginalId: '0xd899cf7d2b5db716bd2cf55599fb0d5ee38a3061e7b6bb6eebf73fa5bc4c81ca',
  lendingPackageId: '0xb3e30ea20b048e468ec403bce5ae63769d7b3b3ff81dbed8e4a813167bbc0089', // v27
  oracleOriginalId: '0xca441b44943c16be0e6e23c5a955bb971537ea3289ae8016fbf33fffe1fd210f',
  oraclePackageId: '0xaadae8013396f705a170d758854f348ac2be137cdbeb96e44e92bc52d9f739b5', // v6
  storageId: '0xbb4e2f4b6205c2e2a2db47aeb4f830796ec7c005f88537ee775986639bc442fe',
  priceOracleId: '0x1568865ed9a0b5ec414220e8f79b3d04c77acc82358f6e5ae4635687392ffbef',
  oracleConfigId: '0x1afe1cb83634f581606cc73c4487ddd8cc39a944b951283af23f7d69d5589478',
  incentiveV2Id: '0xf87a8acb8b81d14307894d12595541a73f19933f88e1326d5be349c7a6f7559c',
  incentiveV3Id: '0x62982dad27fb10bb314b3384d5de8d2ac2d72ab2dbeae5d801dbdb9efa816c80',
  supraOracleHolderId: '0xaa0315f0748c1f24ddb2b45f7939cff40f7a8104af5ccbc4a1d32f870c0b4105',
  switchboardAggregatorId: '0x1fa7566f40f93cdbafd5a029a231e06664219444debb59beec2fe3f19ca08b7e',
  pythPackageId: '0x55300367a2d40813727ccac4ecee977a39fb9cdb46f2e6b2c354b9798f5de2c0',
  pythStateId: '0x03719fae774ddab3cfcaa53bbc046f0cbe21410019b6280811bf3f9f4b05839d',
  wormholePackageId: '0x99de5c967d8206ef4b75c0afab3df2a59eb02b05c282821db803831008ac25b4',
  wormholeStateId: '0xdbca52b9fb4f712e25f61f974586d93ac541bcf8389564f0323bb07215168b5c',
  hermesEndpoints: [
    'https://open-api.naviprotocol.io/api/pyth-hermes-proxy',
    'https://hermes.pyth.network'
  ],
  assets: {
    SUI: {
      symbol: 'SUI',
      assetId: 0,
      oracleId: 0,
      decimals: 9,
      coinType: '0x0000000000000000000000000000000000000000000000000000000000000002::sui::SUI',
      poolId: '0x96df0fce3c471489f4debaaa762cf960b3d97820bd1f3f025ff8190730e958c5',
      reserveId: '0xab644b5fd11aa11e930d1c7bc903ef609a9feaf9ffe1b23532ad8441854fbfaf',
      feedId: '0x2cab9b151ca1721624b09b421cc57d0bb26a1feb5da1f821492204b098ec35c9',
      pythPriceFeedId: '0x23d7315113f5b1d3ba7a83604c44b94d79f4fd69af77f804fc7f920a6dc65744',
      pythPriceInfoObject: '0x89b2add829cb6fcd017153fff428bc9faec4d06d643ecfc435af5b55a9e987f0',
      priceDecimal: 9,
      ltv: 0.75,
      liquidationThreshold: 0.80
    },
    USDC: {
      symbol: 'USDC',
      assetId: 10,
      oracleId: 10,
      decimals: 6,
      coinType: '0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC',
      poolId: '0xa3582097b4c57630046c0c49a88bfc6b202a3ec0a9db5597c31765f7563755a8',
      reserveId: '0x4c8a2c72a22ae8da803a8519798d312c86e74a9e0d6ec0eec2bfcf7e4b3fef5e',
      feedId: '0xe120611435395f144b4bcc4466a00b6b26d7a27318f96e148648852a9dd6b31c',
      pythPriceFeedId: '0xeaa020c61cc479712813461ce153894a96a6c00b21ed0cfc2798d1f9a9e9c94a',
      pythPriceInfoObject: '0x6ddfc6f9921e55998cbc2e68f78eba897981d79ac17f66c5277bc38954a2a3f8',
      priceDecimal: 6,
      ltv: 0.80,
      liquidationThreshold: 0.85
    }
  }
};

function decodeU256Le(bytes) {
  let acc = 0n;
  for (let i = bytes.length - 1; i >= 0; i--) {
    acc = (acc << 8n) | BigInt(bytes[i]);
  }
  return acc;
}

export class NaviService {
  constructor(options = {}) {
    this.config = { ...NAVI_MAINNET_CONFIG, ...(options.config || {}) };
    this.grpcClient = options.grpcClient || new SuiGrpcClient({
      network: SUI_CONFIG.isTestnet ? 'testnet' : 'mainnet',
      baseUrl: SUI_CONFIG.rpcUrl
    });
    this._ratesCache = { data: null, ts: 0 };
  }

  /**
   * Fetches live NAVI SUI and Native USDC supply/borrow APYs, LTVs, and oracle prices.
   */
  async fetchLivePoolRates(ttlMs = 30_000) {
    if (this._ratesCache.data && (Date.now() - this._ratesCache.ts) < ttlMs) {
      return this._ratesCache.data;
    }
    try {
      const res = await fetch('https://open-api.naviprotocol.io/api/navi/pools', {
        signal: AbortSignal.timeout(8_000)
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const json = await res.json();
      const list = Array.isArray(json?.data) ? json.data : [];

      const findAsset = (id) => list.find((p) => Number(p?.id) === id) || null;
      const sui = findAsset(this.config.assets.SUI.assetId);
      const usdc = findAsset(this.config.assets.USDC.assetId);

      const parseRate = (p) => ({
        assetId: Number(p?.id ?? 0),
        oracleId: Number(p?.oracleId ?? 0),
        supplyApyPct: Number(p?.supplyIncentiveApyInfo?.apy ?? 0),
        borrowApyPct: Number(p?.borrowIncentiveApyInfo?.apy ?? 0),
        ltv: Number(p?.ltvValue ?? (Number(p?.ltv || 0) / 1e27)),
        liquidationThreshold: Number(p?.liquidationFactor?.threshold ?? 0.85),
        availableBorrow: Number(p?.availableBorrow ?? 0),
        oraclePrice: Number(p?.oracle?.price ?? 0)
      });

      const result = {
        sui: sui ? parseRate(sui) : { assetId: 0, oracleId: 0, supplyApyPct: 1.5, borrowApyPct: 1.0, ltv: 0.75, liquidationThreshold: 0.80, availableBorrow: 0, oraclePrice: 0 },
        usdc: usdc ? parseRate(usdc) : { assetId: 10, oracleId: 10, supplyApyPct: 5.5, borrowApyPct: 6.5, ltv: 0.80, liquidationThreshold: 0.85, availableBorrow: 0, oraclePrice: 1.0 },
        source: 'navi-open-api',
        updatedAt: new Date().toISOString()
      };
      this._ratesCache = { data: result, ts: Date.now() };
      return result;
    } catch (err) {
      return this._ratesCache.data || {
        sui: { assetId: 0, oracleId: 0, supplyApyPct: 1.5, borrowApyPct: 1.0, ltv: 0.75, liquidationThreshold: 0.80, availableBorrow: 0, oraclePrice: 0 },
        usdc: { assetId: 10, oracleId: 10, supplyApyPct: 5.5, borrowApyPct: 6.5, ltv: 0.80, liquidationThreshold: 0.85, availableBorrow: 0, oraclePrice: 1.0 },
        source: `fallback (${err.message})`,
        updatedAt: new Date().toISOString()
      };
    }
  }

  /**
   * Fetches latest Pyth VAA binary updates from Hermes for the requested NAVI asset keys.
   */
  async fetchPythVaas(assetKeys = ['SUI', 'USDC']) {
    const feedIds = assetKeys
      .map((k) => this.config.assets[k]?.pythPriceFeedId)
      .filter(Boolean);
    if (feedIds.length === 0) return [];

    const qs = feedIds.map((id) => `ids[]=${encodeURIComponent(id)}`).join('&');
    for (const base of this.config.hermesEndpoints) {
      try {
        const res = await fetch(`${base}/v2/updates/price/latest?${qs}&encoding=hex`, {
          signal: AbortSignal.timeout(6_000)
        });
        if (!res.ok) continue;
        const json = await res.json();
        const binaries = json?.binary?.data || [];
        if (binaries.length > 0) {
          return binaries.map((hex) => fromHex(hex.startsWith('0x') ? hex.slice(2) : hex));
        }
      } catch {
        // Try next Hermes endpoint
      }
    }
    return [];
  }

  /**
   * Appends NAVI `oracle_pro::update_single_price_v3` calls (and optional Pyth VAA updates if stale)
   * onto `tx` so NAVI's 15-second on-chain PriceOracle freshness check passes inside atomic PTBs.
   */
  async appendOraclePriceUpdates(tx, assetKeys = ['SUI', 'USDC'], { includePythVaa = false } = {}) {
    if (includePythVaa) {
      const vaas = await this.fetchPythVaas(assetKeys);
      for (const vaaBytes of vaas) {
        const [verifiedVaa] = tx.moveCall({
          target: `${this.config.wormholePackageId}::vaa::parse_and_verify`,
          arguments: [
            tx.object(this.config.wormholeStateId),
            tx.pure.vector('u8', Array.from(vaaBytes)),
            tx.object('0x6')
          ]
        });
        const [hotPotato] = tx.moveCall({
          target: `${this.config.pythPackageId}::pyth::create_authenticated_price_infos_using_accumulator`,
          arguments: [
            tx.object(this.config.pythStateId),
            verifiedVaa,
            tx.object('0x6')
          ]
        });
        let potato = hotPotato;
        for (const key of assetKeys) {
          const asset = this.config.assets[key];
          if (!asset) continue;
          const [feeCoin] = tx.splitCoins(tx.gas, [tx.pure.u64(1_000_000)]);
          [potato] = tx.moveCall({
            target: `${this.config.pythPackageId}::pyth::update_single_price_feed`,
            arguments: [
              tx.object(this.config.pythStateId),
              potato,
              tx.object(asset.pythPriceInfoObject),
              feeCoin,
              tx.object('0x6')
            ]
          });
        }
        tx.moveCall({
          target: `${this.config.pythPackageId}::hot_potato_vector::destroy`,
          typeArguments: [`${this.config.pythPackageId}::price_info::PriceInfo`],
          arguments: [potato]
        });
      }
    }

    for (const key of assetKeys) {
      const asset = this.config.assets[key];
      if (!asset) continue;
      tx.moveCall({
        target: `${this.config.oraclePackageId}::oracle_pro::update_single_price_v3`,
        arguments: [
          tx.object('0x6'),
          tx.object(this.config.oracleConfigId),
          tx.object(this.config.priceOracleId),
          tx.object(this.config.supraOracleHolderId),
          tx.object(asset.pythPriceInfoObject),
          tx.object(this.config.switchboardAggregatorId),
          tx.pure.address(asset.feedId)
        ]
      });
    }
  }

  /**
   * Reads live on-chain NAVI collateral (USDC), debt (SUI), and Health Factor for an AccountCap owner
   * via read-only PTB simulation (`simulateTransaction` with `commandResults`).
   */
  async readAccountPosition(accountOwner, senderAddress = accountOwner) {
    const tx = new Transaction();
    tx.setSender(senderAddress);
    await this.appendOraclePriceUpdates(tx, ['SUI', 'USDC'], { includePythVaa: false });

    tx.moveCall({
      target: `${this.config.lendingPackageId}::lending::update_state_of_user`,
      arguments: [tx.object('0x6'), tx.object(this.config.storageId), tx.pure.address(accountOwner)]
    });
    tx.moveCall({
      target: `${this.config.lendingPackageId}::logic::user_collateral_balance`,
      arguments: [tx.object(this.config.storageId), tx.pure.u8(this.config.assets.USDC.assetId), tx.pure.address(accountOwner)]
    });
    tx.moveCall({
      target: `${this.config.lendingPackageId}::logic::user_loan_balance`,
      arguments: [tx.object(this.config.storageId), tx.pure.u8(this.config.assets.SUI.assetId), tx.pure.address(accountOwner)]
    });
    tx.moveCall({
      target: `${this.config.lendingPackageId}::logic::user_health_factor`,
      arguments: [
        tx.object('0x6'),
        tx.object(this.config.storageId),
        tx.object(this.config.priceOracleId),
        tx.pure.address(accountOwner)
      ]
    });

    const sim = await this.grpcClient.simulateTransaction({
      transaction: tx,
      checksEnabled: false,
      include: { commandResults: true, effects: true }
    });
    const res = sim.$kind === 'Transaction' ? sim.Transaction : sim.FailedTransaction;
    if (!res?.status?.success) {
      throw new Error(`NAVI position read failed: ${JSON.stringify(res?.status?.error)}`);
    }
    const cmds = sim.commandResults || res.commandResults || [];
    const n = cmds.length;
    const toBytes = (rv) => {
      const b = rv?.bcs;
      if (!b) return new Uint8Array();
      return b instanceof Uint8Array ? b : new Uint8Array(b);
    };
    const collNorm = decodeU256Le(toBytes(cmds[n - 3]?.returnValues?.[0]));
    const loanNorm = decodeU256Le(toBytes(cmds[n - 2]?.returnValues?.[0]));
    const hfRay = decodeU256Le(toBytes(cmds[n - 1]?.returnValues?.[0]));

    const usdcCollateral = Number(collNorm) / 1e9; // Storage is 9-dec normalized
    const suiDebt = Number(loanNorm) / 1e9;
    const healthFactor = loanNorm === 0n ? Infinity : Number(hfRay / 1_000_000_000_000_000_000_000_000n) / 1000;

    return {
      accountOwner,
      usdcCollateralRaw: collNorm / 1000n,
      usdcCollateral,
      suiDebtRaw: loanNorm,
      suiDebt,
      healthFactorRay: hfRay.toString(),
      healthFactor
    };
  }
}

export const defaultNaviService = new NaviService();
