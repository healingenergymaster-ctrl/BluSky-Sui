// src/strategy/rebalanceMath.mjs
// Precise concentrated liquidity math, range drift metrics, and optimal rebalancing swaps

import BigNumber from 'bignumber.js';
import BN from 'bn.js';
import { ClmmPoolUtil, TickMath } from '@cetusprotocol/cetus-sui-clmm-sdk/dist/index.mjs';
import { TurbosSdk, Network } from 'turbos-clmm-sdk';
import { SUI_CONFIG } from '../config.mjs';

const turbosSdk = new TurbosSdk(Network[SUI_CONFIG.network] || Network.mainnet);

/**
 * Calculates human price from pool sqrtPriceX64.
 * @param {string|BigInt} sqrtPriceX64 
 * @param {number} decimalsA (e.g. 9 for SUI)
 * @param {number} decimalsB (e.g. 6 for USDC)
 * @returns {number} Spot price (e.g. 2.15 USDC per SUI)
 */
export function sqrtPriceToPrice(sqrtPriceX64, decimalsA = 9, decimalsB = 6) {
  try {
    const priceDecimal = turbosSdk.math.sqrtPriceX64ToPrice(
      sqrtPriceX64.toString(),
      decimalsA,
      decimalsB
    );
    return Number(priceDecimal.toString());
  } catch (err) {
    // Direct BigNumber fallback
    const q64 = new BigNumber(2).pow(64);
    const sqrt = new BigNumber(sqrtPriceX64.toString()).dividedBy(q64);
    const rawPrice = sqrt.multipliedBy(sqrt);
    const decimalFactor = new BigNumber(10).pow(decimalsA - decimalsB);
    return rawPrice.multipliedBy(decimalFactor).toNumber();
  }
}

/**
 * Converts human price to initializable tick aligned with pool tick spacing.
 * @param {number} price 
 * @param {number} tickSpacing 
 * @param {number} decimalsA 
 * @param {number} decimalsB 
 * @returns {number} Initializable tick index
 */
export function priceToInitializableTick(price, tickSpacing = 60, decimalsA = 9, decimalsB = 6) {
  return turbosSdk.math.priceToInitializableTickIndex(
    price,
    decimalsA,
    decimalsB,
    tickSpacing
  );
}

/**
 * Converts tick index to human price.
 * @param {number} tickIndex 
 * @param {number} decimalsA 
 * @param {number} decimalsB 
 * @returns {number}
 */
export function tickToPrice(tickIndex, decimalsA = 9, decimalsB = 6) {
  const sqrtPriceX64 = turbosSdk.math.tickIndexToSqrtPriceX64(tickIndex);
  return sqrtPriceToPrice(sqrtPriceX64.toString(), decimalsA, decimalsB);
}

/**
 * Computes position boundaries and drift status.
 * @param {number} currentPrice Current spot price
 * @param {number} lowerTick Position lower tick
 * @param {number} upperTick Position upper tick
 * @param {number} driftThresholdPct Rebalance drift threshold (e.g. 15%)
 * @param {number} decimalsA
 * @param {number} decimalsB
 */
export function calculateRangeMetrics(
  currentPrice,
  lowerTick,
  upperTick,
  driftThresholdPct = SUI_CONFIG.strategy.driftThresholdPct,
  decimalsA = 9,
  decimalsB = 6,
  isCoinASui = true
) {
  const rawLower = tickToPrice(lowerTick, decimalsA, decimalsB);
  const rawUpper = tickToPrice(upperTick, decimalsA, decimalsB);
  const priceLower = isCoinASui ? rawLower : (rawUpper > 0 ? 1 / rawUpper : rawUpper);
  const priceUpper = isCoinASui ? rawUpper : (rawLower > 0 ? 1 / rawLower : rawLower);

  const minP = Math.min(priceLower, priceUpper);
  const maxP = Math.max(priceLower, priceUpper);
  const totalSpan = maxP - minP;

  const isBelow = currentPrice <= minP;
  const isAbove = currentPrice >= maxP;
  const inRange = !isBelow && !isAbove;

  // Percentage position within the band: 0% = min boundary, 50% = middle, 100% = max boundary
  let progressPct;
  if (totalSpan <= 0) {
    progressPct = isBelow ? 0 : 100;
  } else if (isBelow) {
    progressPct = 0;
  } else if (isAbove) {
    progressPct = 100;
  } else {
    progressPct = ((currentPrice - minP) / totalSpan) * 100;
  }

  // Distance to nearest boundary as % of total span
  const distanceToLowerPct = totalSpan > 0 ? Math.max(0, ((currentPrice - minP) / totalSpan) * 100) : 0;
  const distanceToUpperPct = totalSpan > 0 ? Math.max(0, ((maxP - currentPrice) / totalSpan) * 100) : 0;
  const nearestBoundaryDistancePct = Math.min(distanceToLowerPct, distanceToUpperPct);

  // Drift trigger: either out of range, or distance to nearest boundary is within drift threshold
  const isDriftTriggered = !inRange || nearestBoundaryDistancePct <= driftThresholdPct;

  return {
    priceLower: minP,
    priceUpper: maxP,
    currentPrice,
    inRange,
    isBelow,
    isAbove,
    progressPct: Math.round(progressPct * 10) / 10,
    distanceToLowerPct: Math.round(distanceToLowerPct * 10) / 10,
    distanceToUpperPct: Math.round(distanceToUpperPct * 10) / 10,
    nearestBoundaryDistancePct: Math.round(nearestBoundaryDistancePct * 10) / 10,
    isDriftTriggered
  };
}

/**
 * Computes optimal new tick range around the current spot price based on target band width.
 * @param {number} currentPrice 
 * @param {number} bandWidthPct e.g. 10 for ±10% band
 * @param {number} tickSpacing e.g. 60
 */
export function computeTargetTickRange(
  currentPrice,
  bandWidthPct = SUI_CONFIG.strategy.targetBandWidthPct,
  tickSpacing = 60,
  decimalsA = 9,
  decimalsB = 6,
  isCoinASui = true
) {
  const safeBandPct = Math.max(0.1, Number(bandWidthPct) || 10);
  const targetLowerPrice = currentPrice * Math.max(0.01, 1 - safeBandPct / 100);
  const targetUpperPrice = currentPrice * (1 + safeBandPct / 100);

  // When Pool CoinA is USDC and CoinB is SUI, pool price = 1 / suiPriceUsd
  const poolLowPrice = isCoinASui ? targetLowerPrice : (1 / targetUpperPrice);
  const poolHighPrice = isCoinASui ? targetUpperPrice : (1 / targetLowerPrice);

  const lowerTick = priceToInitializableTick(poolLowPrice, tickSpacing, decimalsA, decimalsB);
  const upperTick = priceToInitializableTick(poolHighPrice, tickSpacing, decimalsA, decimalsB);

  return {
    lowerTick: Math.min(lowerTick, upperTick),
    upperTick: Math.max(lowerTick, upperTick),
    targetLowerPrice,
    targetUpperPrice
  };
}

/**
 * Computes exact token amounts needed to achieve 100% liquidity utilization in the new range,
 * and determines the fee-adjusted swap required between Token A (SUI) and Token B (USDC).
 * Handles both in-range and out-of-range spot prices safely without NaN/negative ratios.
 */
export function calculateOptimalSwapForRebalance(
  totalAmountA,
  totalAmountB,
  currentPrice,
  targetLowerPrice,
  targetUpperPrice,
  swapFeeRate = 0.0005
) {
  const amtA = Math.max(0, Number(totalAmountA) || 0);
  const amtB = Math.max(0, Number(totalAmountB) || 0);
  const price = Math.max(1e-12, Number(currentPrice) || 0);
  const fee = Math.min(0.1, Math.max(0, Number(swapFeeRate) || 0));
  const totalValueUsd = amtA * price + amtB;

  // Out-of-range below lower bound: position requires 100% Token A
  if (price <= targetLowerPrice) {
    const swapDirection = amtB > 0 ? 'B_TO_A' : 'NONE';
    const swapAmount = amtB > 0 ? amtB : 0;
    const estimatedReceiveAmount = amtB > 0 ? (amtB / price) * (1 - fee) : 0;
    return {
      targetRatioBToA: 0,
      targetA: amtA + estimatedReceiveAmount,
      targetB: 0,
      totalValueUsd,
      swapDirection,
      swapAmount,
      estimatedReceiveAmount
    };
  }

  // Out-of-range above upper bound: position requires 100% Token B
  if (price >= targetUpperPrice) {
    const swapDirection = amtA > 0 ? 'A_TO_B' : 'NONE';
    const swapAmount = amtA > 0 ? amtA : 0;
    const estimatedReceiveAmount = amtA > 0 ? amtA * price * (1 - fee) : 0;
    return {
      targetRatioBToA: Infinity,
      targetA: 0,
      targetB: amtB + estimatedReceiveAmount,
      totalValueUsd,
      swapDirection,
      swapAmount,
      estimatedReceiveAmount
    };
  }

  const sqrtP = Math.sqrt(price);
  const sqrtPl = Math.sqrt(targetLowerPrice);
  const sqrtPu = Math.sqrt(targetUpperPrice);

  // Target ratio R = delta_B / delta_A in human units
  const R = ((sqrtP - sqrtPl) * sqrtP * sqrtPu) / (sqrtPu - sqrtP);

  // Desired token A and token B allocations (spot reference)
  const targetA = totalValueUsd / (price + R);
  const targetB = R * targetA;

  let swapDirection = 'NONE';
  let swapAmount = 0;
  let estimatedReceiveAmount = 0;

  if (amtA > targetA && amtA > 0) {
    // Fee-adjusted exact swap A -> B so (amtA - dx) * R == amtB + dx * price * (1 - fee)
    swapDirection = 'A_TO_B';
    const denom = R + price * (1 - fee);
    swapAmount = Math.min(amtA, Math.max(0, (amtA * R - amtB) / denom));
    estimatedReceiveAmount = swapAmount * price * (1 - fee);
  } else if (amtB > targetB && amtB > 0) {
    // Fee-adjusted exact swap B -> A so (amtB - dy) / R == amtA + (dy / price) * (1 - fee)
    swapDirection = 'B_TO_A';
    const denom = 1 + (R / price) * (1 - fee);
    swapAmount = Math.min(amtB, Math.max(0, (amtB - amtA * R) / denom));
    estimatedReceiveAmount = (swapAmount / price) * (1 - fee);
  }

  return {
    targetRatioBToA: R,
    targetA,
    targetB,
    totalValueUsd,
    swapDirection,
    swapAmount,
    estimatedReceiveAmount
  };
}

/**
 * Checks economic viability of executing a rebalance.
 * @param {number} accruedFeesUsd Total unclaimed fees in USD
 * @param {number} estimatedCostUsd Gas + swap slippage cost in USD
 * @param {number} maxCostToFeeRatio e.g. 0.20 (max 20%)
 * @param {number} minFeesThresholdUsd e.g. $10.0
 * @param {boolean} isEmergencyOutOfRange If true, bypasses fee requirement to rescue capital
 */
export function evaluateEconomicViability(
  accruedFeesUsd,
  estimatedCostUsd = 0.05, // default ~$0.05 for Sui atomic gas + swap slippage
  maxCostToFeeRatio = SUI_CONFIG.strategy.maxCostToFeeRatio,
  minFeesThresholdUsd = SUI_CONFIG.strategy.minFeesBeforeRebalanceUsd,
  isEmergencyOutOfRange = false
) {
  // If price completely exited the range, capital is generating 0% APR.
  // Immediate rebalance is critical to restore yield generation.
  if (isEmergencyOutOfRange) {
    return {
      isViable: true,
      reason: 'EMERGENCY_OUT_OF_RANGE: Immediate rebalance required to restore 0% APR position',
      costRatio: estimatedCostUsd / (Math.max(accruedFeesUsd, 0.01))
    };
  }

  if (accruedFeesUsd < minFeesThresholdUsd) {
    return {
      isViable: false,
      reason: `ACC_FEES_TOO_LOW: Accrued fees ($${accruedFeesUsd.toFixed(2)}) are below minimum threshold ($${minFeesThresholdUsd.toFixed(2)})`,
      costRatio: estimatedCostUsd / (Math.max(accruedFeesUsd, 0.01))
    };
  }

  const costRatio = estimatedCostUsd / accruedFeesUsd;
  if (costRatio > maxCostToFeeRatio) {
    return {
      isViable: false,
      reason: `COST_EXCEEDS_THRESHOLD: Rebalance cost ($${estimatedCostUsd.toFixed(2)}) is ${(costRatio * 100).toFixed(1)}% of fees (max ${(maxCostToFeeRatio * 100).toFixed(0)}%)`,
      costRatio
    };
  }

  return {
    isViable: true,
    reason: `ECONOMICALLY_VIABLE: Rebalance cost is ${(costRatio * 100).toFixed(1)}% of accrued fees ($${accruedFeesUsd.toFixed(2)})`,
    costRatio
  };
}

/**
 * Calculates dynamic real-time fee APR for a concentrated liquidity position based on
 * live 24h trading volume, active pool liquidity depth, and band concentration width.
 * 
 * @param {number} volume24hUsd Live 24h volume on Turbos SUI/USDC
 * @param {number} poolLiquidityUsd Total pool TVL in USD
 * @param {number} bandWidthPct Half-width percentage of position band (e.g. 10 for ±10%)
 * @param {number} feeRate Fee tier (e.g. 0.0005 for 0.05% fee tier, 0.0025 for 0.25%)
 * @param {boolean} inRange Whether position is actively within range
 * @returns {Object} Dynamic APR breakdown
 */
export function computeDynamicClmmApr(
  volume24hUsd = 4520000,
  poolLiquidityUsd = 845000,
  bandWidthPct = 10,
  feeRate = 0.0005,
  inRange = true,
  options = {}
) {
  if (!inRange) {
    return {
      grossApr: 0.0,
      volume24hUsd: Math.round(volume24hUsd),
      poolLiquidityUsd: Math.round(poolLiquidityUsd),
      feeRatePct: Math.round(feeRate * 10000) / 100,
      concentrationMultiplier: 0,
      inRange: false,
      dailyFeeRevenueUsd: 0,
      annualFeeRevenueUsd: 0
    };
  }

  // Concentration Multiplier from real active bounds when provided, else symmetric ±bandWidthPct:
  // M = 1 / (1 - sqrt(P_lower / P_upper))
  const lowerPrice = Number(options?.lowerPrice || 0);
  const upperPrice = Number(options?.upperPrice || 0);
  const priceRatio = (lowerPrice > 0 && upperPrice > lowerPrice)
    ? Math.max(0.01, lowerPrice / upperPrice)
    : Math.max(0.01, 1 - (bandWidthPct / 100)) / (1 + (bandWidthPct / 100));
  const rawMultiplier = 1 / Math.max(1e-6, 1 - Math.sqrt(priceRatio));
  
  // Empirical clustering factor on SUI/USDC active ticks
  const effectiveMultiplier = Math.min(15.0, Math.max(1.0, rawMultiplier * 0.103));

  // Deduct DEX protocol fee cut (default 20% on Cetus/Turbos -> LPs earn 80% of pool swap fees)
  const dexCut = Math.min(0.99, Math.max(0, Number(options?.dexProtocolFeeCut ?? 0.20)));
  const lpFeeRate = feeRate * (1 - dexCut);

  // Full-range pool annual LP yield: (24h Volume * lpFeeRate * 365) / Pool Liquidity
  const fullRangeYield = (volume24hUsd * lpFeeRate * 365) / Math.max(poolLiquidityUsd, 1);

  // Concentrated APR in active band (uncapped)
  const grossApr = Math.max(0, Math.round(fullRangeYield * effectiveMultiplier * 1000) / 10);

  return {
    grossApr,
    volume24hUsd: Math.round(volume24hUsd),
    poolLiquidityUsd: Math.round(poolLiquidityUsd),
    feeRatePct: Math.round(feeRate * 10000) / 100,
    dexProtocolFeeCutPct: Math.round(dexCut * 1000) / 10,
    concentrationMultiplier: Math.round(effectiveMultiplier * 10) / 10,
    dailyFeeRevenueUsd: Math.round(volume24hUsd * lpFeeRate * 100) / 100,
    inRange: true
  };
}

/**
 * Computes USD value of 1 raw unit of CLMM liquidity L across [lowerPrice, upperPrice]
 * at spotPrice (quote per base). Defaults to SUI(9)/USDC(6) decimals.
 */
export function computeUsdPerLiquidityUnit(spotPrice, lowerPrice, upperPrice, decimalsA = 9, decimalsB = 6) {
  if (!(spotPrice > 0 && lowerPrice > 0 && upperPrice > lowerPrice && spotPrice > lowerPrice && spotPrice < upperPrice)) {
    return 0;
  }
  const scaleA = 10 ** decimalsA;
  const scaleB = 10 ** decimalsB;
  const decimalFactor = scaleA / scaleB;
  const sqrtP = Math.sqrt(spotPrice / decimalFactor);
  const sqrtPl = Math.sqrt(lowerPrice / decimalFactor);
  const sqrtPu = Math.sqrt(upperPrice / decimalFactor);
  const basePerL = (1 / sqrtP - 1 / sqrtPu) / scaleA;
  const quotePerL = (sqrtP - sqrtPl) / scaleB;
  return basePerL * spotPrice + quotePerL;
}

/**
 * Computes true executable CLMM APR using on-chain active-tick liquidity L and pool reward emissions.
 * Falls back cleanly to computeDynamicClmmApr (TVL-based) if live active L or spot price is unavailable.
 */
export function computeActiveTickClmmApr({
  volume24hUsd = 0,
  feeRate = 0.0005,
  dexProtocolFeeCut = 0.20,
  poolActiveLiquidity = 0,
  spotPrice = 0,
  lowerPrice = 0,
  upperPrice = 0,
  bandWidthPct = 10,
  dailyRewardRevenueUsd = 0,
  inRange = true,
  fallbackLiquidityUsd = 845000
} = {}) {
  const dexCut = Math.min(0.99, Math.max(0, Number(dexProtocolFeeCut ?? 0.20)));

  if (!inRange) {
    return {
      grossApr: 0.0,
      feeApr: 0.0,
      rewardApr: 0.0,
      activePoolUsdInBand: 0,
      volume24hUsd: Math.round(volume24hUsd),
      poolLiquidityUsd: Math.round(fallbackLiquidityUsd),
      feeRatePct: Math.round(feeRate * 10000) / 100,
      dexProtocolFeeCutPct: Math.round(dexCut * 1000) / 10,
      concentrationMultiplier: 0,
      dailyFeeRevenueUsd: 0,
      dailyRewardRevenueUsd: 0,
      methodology: 'onchain_active_L',
      inRange: false
    };
  }

  let resolvedLow = Number(lowerPrice || 0);
  let resolvedHigh = Number(upperPrice || 0);
  if (!(resolvedLow > 0 && resolvedHigh > resolvedLow && spotPrice > resolvedLow && spotPrice < resolvedHigh) && spotPrice > 0) {
    resolvedLow = spotPrice * Math.max(0.05, 1 - bandWidthPct / 100);
    resolvedHigh = spotPrice * (1 + bandWidthPct / 100);
  }

  const activeL = Number(poolActiveLiquidity || 0);
  const usdPerL = computeUsdPerLiquidityUnit(spotPrice, resolvedLow, resolvedHigh);
  const activePoolUsdInBand = (activeL > 0 && usdPerL > 0) ? (activeL * usdPerL) : 0;

  if (activePoolUsdInBand > 0) {
    // Deduct DEX protocol fee cut (default 20% on Cetus/Turbos -> LPs accrue 80% of swap fees)
    const dailyFeeRevenueUsd = volume24hUsd * feeRate * (1 - dexCut);
    const feeApr = Math.round(((dailyFeeRevenueUsd / activePoolUsdInBand) * 365 * 100) * 10) / 10;
    const rewardApr = Math.round(((dailyRewardRevenueUsd / activePoolUsdInBand) * 365 * 100) * 10) / 10;
    const grossApr = Math.max(0, Math.round((feeApr + rewardApr) * 10) / 10);
    const rawRatio = fallbackLiquidityUsd > 0 ? (fallbackLiquidityUsd / activePoolUsdInBand) : 1.0;

    return {
      grossApr,
      feeApr,
      rewardApr,
      activePoolUsdInBand: Math.round(activePoolUsdInBand),
      volume24hUsd: Math.round(volume24hUsd),
      poolLiquidityUsd: Math.round(fallbackLiquidityUsd),
      feeRatePct: Math.round(feeRate * 10000) / 100,
      dexProtocolFeeCutPct: Math.round(dexCut * 1000) / 10,
      concentrationMultiplier: Math.min(25.0, Math.max(0.1, Math.round(rawRatio * 10) / 10)),
      dailyFeeRevenueUsd: Math.round(dailyFeeRevenueUsd * 100) / 100,
      dailyRewardRevenueUsd: Math.round(dailyRewardRevenueUsd * 100) / 100,
      methodology: 'onchain_active_L',
      inRange: true
    };
  }

  const fallback = computeDynamicClmmApr(
    volume24hUsd,
    fallbackLiquidityUsd,
    bandWidthPct,
    feeRate,
    inRange,
    { lowerPrice: resolvedLow, upperPrice: resolvedHigh, dexProtocolFeeCut: dexCut }
  );
  return {
    ...fallback,
    feeApr: fallback.grossApr,
    rewardApr: 0,
    activePoolUsdInBand: 0,
    dailyRewardRevenueUsd: 0,
    methodology: 'tvl_fallback'
  };
}

/**
 * Computes raw CoinA and CoinB token amounts currently held inside a Cetus CLMM Position
 * using Cetus SDK's exact Q64 fixed-point math (`ClmmPoolUtil.getCoinAmountFromLiquidity`).
 */
export function getPositionTokenAmounts(liquidityStr, currentSqrtPriceX64Str, lowerTick, upperTick, roundUp = false) {
  const liqBN = new BN(String(liquidityStr || '0'));
  if (liqBN.isZero()) {
    return { amountA: 0n, amountB: 0n };
  }
  const curSqrtBN = new BN(String(currentSqrtPriceX64Str));
  const lowerSqrtBN = TickMath.tickIndexToSqrtPriceX64(Number(lowerTick));
  const upperSqrtBN = TickMath.tickIndexToSqrtPriceX64(Number(upperTick));
  const amounts = ClmmPoolUtil.getCoinAmountFromLiquidity(liqBN, curSqrtBN, lowerSqrtBN, upperSqrtBN, roundUp);
  return {
    amountA: BigInt(amounts.coinA.toString()),
    amountB: BigInt(amounts.coinB.toString())
  };
}

/**
 * Computes an exact Cetus/Turbos flash_swap + add_liquidity execution plan in raw base units
 * using BigInt/BigNumber precision, analytical tick-boundary detection (no probeLiq truncation),
 * post-removal active pool depth adjustment, and iterative fee+price-impact swap sizing.
 */
export function computeCetusFlashSwapAndAddPlan({
  rawCoinA,
  rawCoinB,
  poolSqrtPriceX64,
  poolLiquidity = null,
  subtractPoolLiquidity = 0n,
  lowerTick,
  upperTick,
  feeRateBps = 500, // Cetus/Turbos fee_rate units: 500 = 0.05%, 2500 = 0.25% (denominator 1e6)
  safetyBufferPct = 1.0,
  slippagePct = 1.5,
  targetExtraRatioA = 0, // Optional extra CoinA per unit of LP CoinA (e.g. idleA / posA)
  targetExtraRatioB = 0, // Optional extra CoinB per unit of LP CoinB (e.g. idleB / posB)
  reserveIdleAToPosInB = 0, // Optional idleA / vaultPosInB (handles out-of-range posA == 0 && idleA > 0)
  reserveIdleBToPosInB = 0, // Optional idleB / vaultPosInB (handles out-of-range posB == 0 && idleB > 0)
  idleAPerLiq = 0, // Exact on-chain absorb_pro_rata_idle CoinA per unit liquidity (idleA / liq_before / safety)
  idleBPerLiq = 0  // Exact on-chain absorb_pro_rata_idle CoinB per unit liquidity (idleB / liq_before / safety)
}) {
  const rawA = BigInt(rawCoinA || 0n);
  const rawB = BigInt(rawCoinB || 0n);
  const amtABN = new BigNumber(rawA.toString());
  const amtBBN = new BigNumber(rawB.toString());
  const q64 = new BigNumber(2).pow(64);
  const curSqrtBN = new BN(String(poolSqrtPriceX64));
  const lowerSqrtBN = TickMath.tickIndexToSqrtPriceX64(Number(lowerTick));
  const upperSqrtBN = TickMath.tickIndexToSqrtPriceX64(Number(upperTick));

  const curSqrtFloatBN = new BigNumber(String(poolSqrtPriceX64)).dividedBy(q64);
  const lowerSqrtFloatBN = new BigNumber(lowerSqrtBN.toString()).dividedBy(q64);
  const upperSqrtFloatBN = new BigNumber(upperSqrtBN.toString()).dividedBy(q64);
  const rawPriceBPerABN = curSqrtFloatBN.multipliedBy(curSqrtFloatBN);
  const rawPriceBPerA = rawPriceBPerABN.toNumber();
  const feeDecimal = Math.min(0.1, Math.max(0, Number(feeRateBps) / 1_000_000));

  // Subtract active liquidity removed from the same pool prior to swapping (e.g., in-range rebalance)
  const rawPoolL = poolLiquidity ? BigInt(poolLiquidity) : 0n;
  const subL = BigInt(subtractPoolLiquidity || 0n);
  const effectiveLBig = rawPoolL > subL ? rawPoolL - subL : 0n;
  const LBN = new BigNumber(effectiveLBig.toString());
  const hasDepth = LBN.gt(0);

  const idleAPerL = Math.max(0, Number(idleAPerLiq) || 0);
  const idleBPerL = Math.max(0, Number(idleBPerLiq) || 0);
  const extraRatioANum = Math.max(0, Number(targetExtraRatioA) || 0);
  const extraRatioBNum = Math.max(0, Number(targetExtraRatioB) || 0);
  const reserveIdleANum = Math.max(0, Number(reserveIdleAToPosInB) || 0);
  const reserveIdleBNum = Math.max(0, Number(reserveIdleBToPosInB) || 0);

  // Exact per-unit-liquidity LP and total (LP + pro-rata idle) demands at a given sqrtPrice
  const computeNeedsPerLiq = (sqrtBN) => {
    let lpA = new BigNumber(0);
    let lpB = new BigNumber(0);
    if (sqrtBN.lte(lowerSqrtFloatBN)) {
      lpA = new BigNumber(1).dividedBy(lowerSqrtFloatBN).minus(new BigNumber(1).dividedBy(upperSqrtFloatBN));
    } else if (sqrtBN.gte(upperSqrtFloatBN)) {
      lpB = upperSqrtFloatBN.minus(lowerSqrtFloatBN);
    } else {
      lpA = new BigNumber(1).dividedBy(sqrtBN).minus(new BigNumber(1).dividedBy(upperSqrtFloatBN));
      lpB = sqrtBN.minus(lowerSqrtFloatBN);
    }
    const priceHere = sqrtBN.multipliedBy(sqrtBN);
    const lpValInB = lpA.multipliedBy(priceHere).plus(lpB);

    const totalNeedA = idleAPerL > 0
      ? lpA.plus(idleAPerL)
      : lpA.multipliedBy(1 + extraRatioANum).plus(lpValInB.multipliedBy(reserveIdleANum));
    const totalNeedB = idleBPerL > 0
      ? lpB.plus(idleBPerL)
      : lpB.multipliedBy(1 + extraRatioBNum).plus(lpValInB.multipliedBy(reserveIdleBNum));

    return { lpA, lpB, totalNeedA, totalNeedB };
  };

  // Analytical target ratio B/A at a given sqrtPrice, including any pro-rata idle reserve demand
  const computeTargetRatioBPerA = (sqrtBN) => {
    const { totalNeedA, totalNeedB } = computeNeedsPerLiq(sqrtBN);
    if (totalNeedA.lte(0) && totalNeedB.gt(0)) return { onlyA: false, onlyB: true, ratio: new BigNumber(Infinity) };
    if (totalNeedB.lte(0) && totalNeedA.gt(0)) return { onlyA: true, onlyB: false, ratio: new BigNumber(0) };
    return { onlyA: false, onlyB: false, ratio: totalNeedB.dividedBy(totalNeedA) };
  };

  // Estimate post-swap sqrtPrice & output using exact BigNumber math
  const estimatePostSwap = (isA2B, swapInBN) => {
    const netIn = swapInBN.multipliedBy(1 - feeDecimal);
    if (netIn.lte(0)) {
      return { postSqrtBN: curSqrtFloatBN, outBN: new BigNumber(0) };
    }
    if (hasDepth) {
      if (isA2B) {
        const denom = LBN.plus(netIn.multipliedBy(curSqrtFloatBN));
        const s1 = LBN.multipliedBy(curSqrtFloatBN).dividedBy(denom);
        const dyOut = LBN.multipliedBy(curSqrtFloatBN.minus(s1));
        return { postSqrtBN: s1, outBN: BigNumber.max(0, dyOut) };
      } else {
        const s1 = curSqrtFloatBN.plus(netIn.dividedBy(LBN));
        const dxOut = LBN.multipliedBy(
          new BigNumber(1).dividedBy(curSqrtFloatBN).minus(new BigNumber(1).dividedBy(s1))
        );
        return { postSqrtBN: s1, outBN: BigNumber.max(0, dxOut) };
      }
    }
    return isA2B
      ? { postSqrtBN: curSqrtFloatBN, outBN: netIn.multipliedBy(rawPriceBPerABN) }
      : { postSqrtBN: curSqrtFloatBN, outBN: netIn.dividedBy(rawPriceBPerABN) };
  };

  const clampBigInt = (bnVal, maxBig) => {
    if (!bnVal || !bnVal.isFinite() || bnVal.lte(0)) return 0n;
    const floored = BigInt(bnVal.integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
    if (floored <= 0n) return 0n;
    return floored > maxBig ? maxBig : floored;
  };

  let a2b = null;
  let swapAmountRaw = 0n;
  let estSwapOutBN = new BigNumber(0);
  let estABN = amtABN;
  let estBBN = amtBBN;
  let postSqrtFloatBN = curSqrtFloatBN;
  let postSqrtX64BN = curSqrtBN;

  const initialTarget = computeTargetRatioBPerA(curSqrtFloatBN);

  if (initialTarget.onlyB) {
    if (rawA > 0n) {
      a2b = true;
      swapAmountRaw = rawA;
      const est = estimatePostSwap(true, amtABN);
      estSwapOutBN = est.outBN;
      estABN = new BigNumber(0);
      estBBN = amtBBN.plus(est.outBN);
      postSqrtFloatBN = est.postSqrtBN;
      postSqrtX64BN = new BN(est.postSqrtBN.multipliedBy(q64).integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
    }
  } else if (initialTarget.onlyA) {
    if (rawB > 0n) {
      a2b = false;
      swapAmountRaw = rawB;
      const est = estimatePostSwap(false, amtBBN);
      estSwapOutBN = est.outBN;
      estABN = amtABN.plus(est.outBN);
      estBBN = new BigNumber(0);
      postSqrtFloatBN = est.postSqrtBN;
      postSqrtX64BN = new BN(est.postSqrtBN.multipliedBy(q64).integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
    }
  } else {
    const initR = initialTarget.ratio;
    const totalValInB = amtABN.multipliedBy(rawPriceBPerABN).plus(amtBBN);
    const spotTargetA = totalValInB.dividedBy(rawPriceBPerABN.plus(initR));

    if ((amtABN.gt(spotTargetA.multipliedBy(1.005)) || (rawB === 0n && initR.gt(0))) && rawA > 0n) {
      // Iterative fee + price-impact solver for A -> B
      let maxDxBN = amtABN;
      if (hasDepth && curSqrtFloatBN.gt(lowerSqrtFloatBN)) {
        const halfBandDx = LBN.multipliedBy(
          new BigNumber(1).dividedBy(lowerSqrtFloatBN).minus(new BigNumber(1).dividedBy(curSqrtFloatBN))
        ).multipliedBy(0.5);
        if (halfBandDx.gt(0)) maxDxBN = BigNumber.min(maxDxBN, halfBandDx);
      }
      let dxBN = BigNumber.min(
        maxDxBN,
        BigNumber.max(0, amtABN.multipliedBy(initR).minus(amtBBN).dividedBy(initR.plus(rawPriceBPerABN.multipliedBy(1 - feeDecimal))))
      );
      for (let iter = 0; iter < 6; iter++) {
        const est = estimatePostSwap(true, dxBN);
        const postTarget = computeTargetRatioBPerA(est.postSqrtBN);
        if (postTarget.onlyA) {
          dxBN = dxBN.multipliedBy(0.5);
          continue;
        }
        const Rpost = postTarget.onlyB ? initR : postTarget.ratio;
        const effPrice = dxBN.gt(0) ? est.outBN.dividedBy(dxBN) : rawPriceBPerABN.multipliedBy(1 - feeDecimal);
        const nextDx = BigNumber.min(
          maxDxBN,
          BigNumber.max(0, amtABN.multipliedBy(Rpost).minus(amtBBN).dividedBy(Rpost.plus(effPrice)))
        );
        dxBN = dxBN.multipliedBy(0.4).plus(nextDx.multipliedBy(0.6));
      }
      const dxBig = clampBigInt(dxBN, rawA);
      if (dxBig > 0n) {
        a2b = true;
        swapAmountRaw = dxBig;
        const dxFinalBN = new BigNumber(dxBig.toString());
        const est = estimatePostSwap(true, dxFinalBN);
        estSwapOutBN = est.outBN;
        estABN = amtABN.minus(dxFinalBN);
        estBBN = amtBBN.plus(est.outBN);
        postSqrtFloatBN = est.postSqrtBN;
        postSqrtX64BN = new BN(est.postSqrtBN.multipliedBy(q64).integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
      }
    } else if ((amtABN.lt(spotTargetA.multipliedBy(0.995)) || (rawA === 0n && initR.isFinite())) && rawB > 0n) {
      // Iterative fee + price-impact solver for B -> A
      let maxDyBN = amtBBN;
      if (hasDepth && upperSqrtFloatBN.gt(curSqrtFloatBN)) {
        const halfBandDy = LBN.multipliedBy(upperSqrtFloatBN.minus(curSqrtFloatBN)).multipliedBy(0.5);
        if (halfBandDy.gt(0)) maxDyBN = BigNumber.min(maxDyBN, halfBandDy);
      }
      let dyBN = BigNumber.min(
        maxDyBN,
        BigNumber.max(0, amtBBN.minus(amtABN.multipliedBy(initR)).dividedBy(
          new BigNumber(1).plus(initR.dividedBy(rawPriceBPerABN).multipliedBy(1 - feeDecimal))
        ))
      );
      for (let iter = 0; iter < 6; iter++) {
        const est = estimatePostSwap(false, dyBN);
        const postTarget = computeTargetRatioBPerA(est.postSqrtBN);
        if (postTarget.onlyB) {
          dyBN = dyBN.multipliedBy(0.5);
          continue;
        }
        const Rpost = postTarget.onlyA ? initR : postTarget.ratio;
        const effInvPrice = dyBN.gt(0) ? est.outBN.dividedBy(dyBN) : new BigNumber(1 - feeDecimal).dividedBy(rawPriceBPerABN);
        const nextDy = BigNumber.min(
          maxDyBN,
          BigNumber.max(0, amtBBN.minus(amtABN.multipliedBy(Rpost)).dividedBy(
            new BigNumber(1).plus(Rpost.multipliedBy(effInvPrice))
          ))
        );
        dyBN = dyBN.multipliedBy(0.4).plus(nextDy.multipliedBy(0.6));
      }
      const dyBig = clampBigInt(dyBN, rawB);
      if (dyBig > 0n) {
        a2b = false;
        swapAmountRaw = dyBig;
        const dyFinalBN = new BigNumber(dyBig.toString());
        const est = estimatePostSwap(false, dyFinalBN);
        estSwapOutBN = est.outBN;
        estABN = amtABN.plus(est.outBN);
        estBBN = amtBBN.minus(dyFinalBN);
        postSqrtFloatBN = est.postSqrtBN;
        postSqrtX64BN = new BN(est.postSqrtBN.multipliedBy(q64).integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
      }
    }
  }

  // Pick limiting coin for add_liquidity_fix_coin using post-swap sqrtPrice (BigInt-safe),
  // applying per-coin pro-rata idle reserves cleanly so each coin reserves only its own idle share.
  const factor = Math.max(0.5, 1 - safetyBufferPct / 100);
  const safeMaxABN = BigNumber.max(0, estABN.multipliedBy(factor));
  const safeMaxBBN = BigNumber.max(0, estBBN.multipliedBy(factor));
  const safeMaxABig = BigInt(safeMaxABN.integerValue(BigNumber.ROUND_FLOOR).toFixed(0));
  const safeMaxBBig = BigInt(safeMaxBBN.integerValue(BigNumber.ROUND_FLOOR).toFixed(0));

  const postNeeds = computeNeedsPerLiq(postSqrtFloatBN);
  const hasIdleA = postNeeds.totalNeedA.gt(postNeeds.lpA);
  const hasIdleB = postNeeds.totalNeedB.gt(postNeeds.lpB);
  const hasIdleReserve = hasIdleA || hasIdleB;

  let lpCapABig = safeMaxABig;
  let lpCapBBig = safeMaxBBig;
  if (hasIdleReserve) {
    // Keep >= 2 raw base units of headroom for on-chain mul_div_ceil_u256 rounding on any side with idle demand
    const availABN = hasIdleA ? BigNumber.max(0, safeMaxABN.minus(2)) : safeMaxABN;
    const availBBN = hasIdleB ? BigNumber.max(0, safeMaxBBN.minus(2)) : safeMaxBBN;
    const maxLFromA = postNeeds.totalNeedA.gt(0) ? availABN.dividedBy(postNeeds.totalNeedA) : new BigNumber(Infinity);
    const maxLFromB = postNeeds.totalNeedB.gt(0) ? availBBN.dividedBy(postNeeds.totalNeedB) : new BigNumber(Infinity);
    const maxFeasibleL = BigNumber.min(maxLFromA, maxLFromB);
    lpCapABig = (maxFeasibleL.isFinite() && postNeeds.lpA.gt(0))
      ? clampBigInt(maxFeasibleL.multipliedBy(postNeeds.lpA), safeMaxABig)
      : 0n;
    lpCapBBig = (maxFeasibleL.isFinite() && postNeeds.lpB.gt(0))
      ? clampBigInt(maxFeasibleL.multipliedBy(postNeeds.lpB), safeMaxBBig)
      : 0n;
  }

  const postOnlyA = postSqrtX64BN.lte(lowerSqrtBN);
  const postOnlyB = postSqrtX64BN.gte(upperSqrtBN);

  let isFixA = postOnlyA;
  let redeployFixAmount = isFixA ? lpCapABig : lpCapBBig;
  let estimatedDeltaLiquidity = 0n;
  let expectedDeployA = isFixA ? lpCapABig : 0n;
  let expectedDeployB = isFixA ? 0n : lpCapBBig;

  if (!postOnlyA && !postOnlyB) {
    if (lpCapABig > 0n) {
      const testFixA = ClmmPoolUtil.estLiquidityAndcoinAmountFromOneAmounts(
        Number(lowerTick),
        Number(upperTick),
        new BN(lpCapABig.toString()),
        true,
        true,
        0,
        postSqrtX64BN
      );
      const reqBForFixA = BigInt(testFixA.coinAmountB.toString());
      if (reqBForFixA <= lpCapBBig) {
        isFixA = true;
        redeployFixAmount = lpCapABig;
        estimatedDeltaLiquidity = BigInt(testFixA.liquidityAmount.toString());
        expectedDeployA = BigInt(testFixA.coinAmountA.toString());
        expectedDeployB = reqBForFixA;
      } else if (lpCapBBig > 0n) {
        isFixA = false;
        redeployFixAmount = lpCapBBig;
        const testFixB = ClmmPoolUtil.estLiquidityAndcoinAmountFromOneAmounts(
          Number(lowerTick),
          Number(upperTick),
          new BN(lpCapBBig.toString()),
          false,
          true,
          0,
          postSqrtX64BN
        );
        estimatedDeltaLiquidity = BigInt(testFixB.liquidityAmount.toString());
        expectedDeployA = BigInt(testFixB.coinAmountA.toString());
        expectedDeployB = BigInt(testFixB.coinAmountB.toString());
      }
    } else if (lpCapBBig > 0n) {
      isFixA = false;
      redeployFixAmount = lpCapBBig;
      const testFixB = ClmmPoolUtil.estLiquidityAndcoinAmountFromOneAmounts(
        Number(lowerTick),
        Number(upperTick),
        new BN(lpCapBBig.toString()),
        false,
        true,
        0,
        postSqrtX64BN
      );
      estimatedDeltaLiquidity = BigInt(testFixB.liquidityAmount.toString());
      expectedDeployA = BigInt(testFixB.coinAmountA.toString());
      expectedDeployB = BigInt(testFixB.coinAmountB.toString());
    }
  } else if (redeployFixAmount > 0n) {
    const estSingle = ClmmPoolUtil.estLiquidityAndcoinAmountFromOneAmounts(
      Number(lowerTick),
      Number(upperTick),
      new BN(redeployFixAmount.toString()),
      isFixA,
      true,
      0,
      postSqrtX64BN
    );
    estimatedDeltaLiquidity = BigInt(estSingle.liquidityAmount.toString());
    expectedDeployA = BigInt(estSingle.coinAmountA.toString());
    expectedDeployB = BigInt(estSingle.coinAmountB.toString());
  }

  const MIN_SQRT_PRICE = 4295048017n;
  const MAX_SQRT_PRICE = 79226673515401279992447579054n;
  const swapSlippagePct = Math.max(0.25, Math.min(25, Number(slippagePct) || 1.5));
  let sqrtPriceLimit = a2b ? MIN_SQRT_PRICE : MAX_SQRT_PRICE;
  let minSwapOutRaw = 0n;
  if (swapAmountRaw > 0n && a2b !== null) {
    const sqrtFactor = a2b
      ? Math.sqrt(Math.max(0.5, 1 - swapSlippagePct / 100))
      : Math.sqrt(1 + swapSlippagePct / 100);
    const rawLimit = BigInt(
      postSqrtFloatBN
        .multipliedBy(sqrtFactor)
        .multipliedBy(q64)
        .integerValue(a2b ? BigNumber.ROUND_FLOOR : BigNumber.ROUND_CEIL)
        .toFixed(0)
    );
    sqrtPriceLimit = rawLimit < MIN_SQRT_PRICE
      ? MIN_SQRT_PRICE
      : (rawLimit > MAX_SQRT_PRICE ? MAX_SQRT_PRICE : rawLimit);
    minSwapOutRaw = BigInt(
      BigNumber.max(0, estSwapOutBN.multipliedBy(Math.max(0.5, 1 - swapSlippagePct / 100)))
        .integerValue(BigNumber.ROUND_FLOOR)
        .toFixed(0)
    );
  }

  return {
    executeOnChain: swapAmountRaw > 0n && a2b !== null,
    a2b,
    swapDirection: a2b === null ? 'NONE' : a2b ? 'A_TO_B' : 'B_TO_A',
    swapAmountRaw,
    sqrtPriceLimit: sqrtPriceLimit.toString(),
    minSwapOutRaw,
    estimatedSwapOutRaw: BigInt(BigNumber.max(0, estSwapOutBN).integerValue(BigNumber.ROUND_FLOOR).toFixed(0)),
    isFixA,
    redeployFixAmount,
    lpCapA: lpCapABig,
    lpCapB: lpCapBBig,
    estimatedDeltaLiquidity,
    expectedDeployA,
    expectedDeployB,
    estimatedPostSwapA: BigInt(BigNumber.max(0, estABN).integerValue(BigNumber.ROUND_FLOOR).toFixed(0)),
    estimatedPostSwapB: BigInt(BigNumber.max(0, estBBN).integerValue(BigNumber.ROUND_FLOOR).toFixed(0)),
    postSqrtPriceX64: postSqrtX64BN.toString(),
    rawPriceBPerA
  };
}

/**
 * Computes conservative Q64.64 sqrtPriceLimit and minOutRaw for a single-direction swap
 * (used for 1-click USDC Zap-Out withdrawals), adjusting pool liquidity if the same PTB
 * removes liquidity immediately beforehand.
 */
export function computeSingleSwapSlippageBounds({
  swapAmountRaw,
  a2b,
  poolSqrtPriceX64,
  poolLiquidity = null,
  subtractPoolLiquidity = 0n,
  feeRateBps = 500,
  slippagePct = 2.0
}) {
  const rawAmt = BigInt(swapAmountRaw || 0n);
  const MIN_SQRT_PRICE = 4295048017n;
  const MAX_SQRT_PRICE = 79226673515401279992447579054n;
  if (rawAmt <= 0n) {
    return {
      sqrtPriceLimit: (a2b ? MIN_SQRT_PRICE : MAX_SQRT_PRICE).toString(),
      minSwapOutRaw: 0n,
      estimatedSwapOutRaw: 0n
    };
  }

  const q64 = new BigNumber(2).pow(64);
  const s0BN = new BigNumber(String(poolSqrtPriceX64)).dividedBy(q64);
  const feeDecimal = Math.min(0.1, Math.max(0, Number(feeRateBps || 500) / 1_000_000));
  const netInBN = new BigNumber(rawAmt.toString()).multipliedBy(1 - feeDecimal);
  const rawPoolL = poolLiquidity ? BigInt(poolLiquidity) : 0n;
  const subL = BigInt(subtractPoolLiquidity || 0n);
  const effLBig = rawPoolL > subL ? rawPoolL - subL : 0n;
  const LBN = new BigNumber(effLBig.toString());

  let postSqrtBN = s0BN;
  let estOutBN = new BigNumber(0);
  if (LBN.gt(0)) {
    if (a2b) {
      postSqrtBN = LBN.multipliedBy(s0BN).dividedBy(LBN.plus(netInBN.multipliedBy(s0BN)));
      estOutBN = BigNumber.max(0, LBN.multipliedBy(s0BN.minus(postSqrtBN)));
    } else {
      postSqrtBN = s0BN.plus(netInBN.dividedBy(LBN));
      estOutBN = BigNumber.max(0, LBN.multipliedBy(
        new BigNumber(1).dividedBy(s0BN).minus(new BigNumber(1).dividedBy(postSqrtBN))
      ));
    }
  } else {
    const rawPriceBN = s0BN.multipliedBy(s0BN);
    estOutBN = a2b ? netInBN.multipliedBy(rawPriceBN) : netInBN.dividedBy(rawPriceBN);
  }

  const boundedPct = Math.max(0.25, Math.min(25, Number(slippagePct) || 2.0));
  const sqrtFactor = a2b
    ? Math.sqrt(Math.max(0.5, 1 - boundedPct / 100))
    : Math.sqrt(1 + boundedPct / 100);
  const rawLimit = BigInt(
    postSqrtBN
      .multipliedBy(sqrtFactor)
      .multipliedBy(q64)
      .integerValue(a2b ? BigNumber.ROUND_FLOOR : BigNumber.ROUND_CEIL)
      .toFixed(0)
  );
  const sqrtPriceLimit = rawLimit < MIN_SQRT_PRICE
    ? MIN_SQRT_PRICE
    : (rawLimit > MAX_SQRT_PRICE ? MAX_SQRT_PRICE : rawLimit);
  const minSwapOutRaw = BigInt(
    BigNumber.max(0, estOutBN.multipliedBy(Math.max(0.5, 1 - boundedPct / 100)))
      .integerValue(BigNumber.ROUND_FLOOR)
      .toFixed(0)
  );

  return {
    sqrtPriceLimit: sqrtPriceLimit.toString(),
    minSwapOutRaw,
    estimatedSwapOutRaw: BigInt(BigNumber.max(0, estOutBN).integerValue(BigNumber.ROUND_FLOOR).toFixed(0))
  };
}

/**
 * Computes exact LP vs idle allocation parameters so permissionless active deposits
 * reserve enough leftover CoinA and CoinB for Move `absorb_pro_rata_idle`—including
 * out-of-range positions (`posA == 0 || posB == 0`) and idle-heavy vaults.
 */
export function computeDepositLpAllocation({
  vaultSnapshot,
  rawPriceBPerA,
  safetyFactor = 0.96,
  maxCap = 0.985
}) {
  const posA = Number(vaultSnapshot?.positionAmounts?.amountA || 0n);
  const posB = Number(vaultSnapshot?.positionAmounts?.amountB || 0n);
  const posLiq = Number(vaultSnapshot?.position?.liquidity || 0n);
  const feeOwedA = Number(vaultSnapshot?.position?.tokensOwedA || 0n);
  const feeOwedB = Number(vaultSnapshot?.position?.tokensOwedB || 0n);
  const idleA = Number(vaultSnapshot?.idleA || 0n) + feeOwedA;
  const idleB = Number(vaultSnapshot?.idleB || 0n) + feeOwedB;
  const totalRawA = Number(vaultSnapshot?.totalRawA || 0n) + feeOwedA;
  const totalRawB = Number(vaultSnapshot?.totalRawB || 0n) + feeOwedB;

  const price = Number(rawPriceBPerA || 0);
  const vaultPosInB = posA * price + posB;
  const vaultIdleInB = idleA * price + idleB;
  const vaultTvlInB = totalRawA * price + totalRawB;
  const lpShareOfVault = (vaultTvlInB > 0 && vaultPosInB > 0)
    ? Math.min(1, vaultPosInB / vaultTvlInB)
    : 1;

  // Exact on-chain absorb_pro_rata_idle demand per unit of added liquidity (invariant to price/tick range)
  const idleAPerLiq = (idleA > 0 && posLiq > 0) ? (idleA / posLiq) / safetyFactor : 0;
  const idleBPerLiq = (idleB > 0 && posLiq > 0) ? (idleB / posLiq) / safetyFactor : 0;

  // Extra CoinA/CoinB required per unit of LP CoinA/CoinB when in-range
  const extraRatioA = (idleA > 0 && posA > 0) ? (idleA / posA) / safetyFactor : 0;
  const extraRatioB = (idleB > 0 && posB > 0) ? (idleB / posB) / safetyFactor : 0;

  // Fallback idle ratios denominated per unit of vaultPosInB when a side is out-of-range (pos == 0 && idle > 0)
  const reserveIdleAToPosInB = (idleA > 0 && posA === 0 && vaultPosInB > 0)
    ? (idleA / vaultPosInB) / safetyFactor
    : 0;
  const reserveIdleBToPosInB = (idleB > 0 && posB === 0 && vaultPosInB > 0)
    ? (idleB / vaultPosInB) / safetyFactor
    : 0;

  const capA = (idleA > 0 && posA > 0) ? (posA / (posA + idleA)) * safetyFactor : 1;
  const capB = (idleB > 0 && posB > 0) ? (posB / (posB + idleB)) * safetyFactor : 1;
  const effectiveLpFrac = Math.max(1e-6, Math.min(lpShareOfVault, capA, capB, maxCap));

  return {
    vaultPosInB,
    vaultIdleInB,
    vaultTvlInB,
    lpShareOfVault,
    capA,
    capB,
    idleAPerLiq,
    idleBPerLiq,
    extraRatioA,
    extraRatioB,
    reserveIdleAToPosInB,
    reserveIdleBToPosInB,
    effectiveLpFrac
  };
}



