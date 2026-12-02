#[allow(unused_field, unused_variable)]
module lending_core::incentive_v3 {
    use std::ascii::String;
    use sui::balance::{Self, Balance};
    use sui::clock::Clock;
    use sui::coin::{Self, Coin};
    use sui_system::sui_system::SuiSystemState;
    use oracle::oracle::PriceOracle;
    use lending_core::account::{Self, AccountCap};
    use lending_core::incentive_v2::Incentive as IncentiveV2;
    use lending_core::logic;
    use lending_core::pool::{Self, Pool};
    use lending_core::storage::{Self, Storage};

    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000;
    const EHealthFactorTooLow: u64 = 1002;
    const ENoCollateral: u64 = 1003;

    public struct Incentive has key, store {
        id: UID,
        borrow_fee_bps: u64,
    }

    public struct RewardFund<phantom CoinType> has key, store {
        id: UID,
        balance: Balance<CoinType>,
    }

    public fun get_borrow_fee_v2(
        incentive: &Incentive,
        _user: address,
        _asset: u8,
        amount: u64,
    ): u64 {
        (((amount as u128) * (incentive.borrow_fee_bps as u128)) / 10_000) as u64
    }

    public fun deposit_with_account_cap<CoinType>(
        _clock: &Clock,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        deposit_coin: Coin<CoinType>,
        _inc_v2: &mut IncentiveV2,
        _inc_v3: &mut Incentive,
        account_cap: &AccountCap,
    ) {
        let owner = account::account_owner(account_cap);
        let raw_amt = coin::value(&deposit_coin);
        let norm_amt = pool::normal_amount(pool, raw_amt);
        pool::deposit_balance(pool, coin::into_balance(deposit_coin));
        storage::add_collateral(storage, asset, owner, (norm_amt as u256));
    }

    public fun borrow_with_account_cap<CoinType>(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        amount: u64,
        _inc_v2: &mut IncentiveV2,
        inc_v3: &mut Incentive,
        account_cap: &AccountCap,
    ): Balance<CoinType> {
        let owner = account::account_owner(account_cap);
        let fee = get_borrow_fee_v2(inc_v3, owner, asset, amount);
        let total_debt_raw = amount + fee;
        let norm_debt = pool::normal_amount(pool, total_debt_raw);
        storage::add_loan(storage, asset, owner, (norm_debt as u256));
        assert!(logic::is_healthy_for_borrow(clock, storage, price_oracle, owner), EHealthFactorTooLow);
        pool::withdraw_balance(pool, amount)
    }

    public fun borrow_with_account_cap_v2<CoinType>(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        amount: u64,
        inc_v2: &mut IncentiveV2,
        inc_v3: &mut Incentive,
        account_cap: &AccountCap,
        _system_state: &mut SuiSystemState,
        _ctx: &mut TxContext,
    ): Balance<CoinType> {
        borrow_with_account_cap(
            clock,
            price_oracle,
            storage,
            pool,
            asset,
            amount,
            inc_v2,
            inc_v3,
            account_cap,
        )
    }

    public fun repay_with_account_cap<CoinType>(
        _clock: &Clock,
        _price_oracle: &PriceOracle,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        repay_coin: Coin<CoinType>,
        _inc_v2: &mut IncentiveV2,
        _inc_v3: &mut Incentive,
        account_cap: &AccountCap,
    ): Balance<CoinType> {
        let owner = account::account_owner(account_cap);
        let raw_in = coin::value(&repay_coin);
        let norm_in = pool::normal_amount(pool, raw_in);
        pool::deposit_balance(pool, coin::into_balance(repay_coin));
        let excess_norm = storage::sub_loan(storage, asset, owner, (norm_in as u256));
        let excess_raw = pool::unnormal_amount(pool, (excess_norm as u64));
        if (excess_raw > 0) {
            pool::withdraw_balance(pool, excess_raw)
        } else {
            balance::zero<CoinType>()
        }
    }

    public fun withdraw_with_account_cap<CoinType>(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        amount: u64,
        _inc_v2: &mut IncentiveV2,
        _inc_v3: &mut Incentive,
        account_cap: &AccountCap,
    ): Balance<CoinType> {
        let owner = account::account_owner(account_cap);
        let norm_req = pool::normal_amount(pool, amount);
        let actual_norm = storage::sub_collateral(storage, asset, owner, (norm_req as u256));
        let actual_raw = pool::unnormal_amount(pool, (actual_norm as u64));
        assert!(actual_raw > 0, ENoCollateral);
        let hf = logic::user_health_factor(clock, storage, price_oracle, owner);
        assert!(hf >= RAY, EHealthFactorTooLow);
        pool::withdraw_balance(pool, actual_raw)
    }

    public fun withdraw_with_account_cap_v2<CoinType>(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        pool: &mut Pool<CoinType>,
        asset: u8,
        amount: u64,
        inc_v2: &mut IncentiveV2,
        inc_v3: &mut Incentive,
        account_cap: &AccountCap,
        _system_state: &mut SuiSystemState,
        _ctx: &mut TxContext,
    ): Balance<CoinType> {
        withdraw_with_account_cap(
            clock,
            price_oracle,
            storage,
            pool,
            asset,
            amount,
            inc_v2,
            inc_v3,
            account_cap,
        )
    }

    public fun claim_reward_with_account_cap<CoinType>(
        _clock: &Clock,
        _inc_v3: &mut Incentive,
        _storage: &mut Storage,
        reward_fund: &mut RewardFund<CoinType>,
        _coin_types: vector<String>,
        _rule_ids: vector<address>,
        _account_cap: &AccountCap,
    ): Balance<CoinType> {
        balance::withdraw_all(&mut reward_fund.balance)
    }

    #[test_only]
    public fun new_for_testing(borrow_fee_bps: u64, ctx: &mut TxContext): Incentive {
        Incentive { id: object::new(ctx), borrow_fee_bps }
    }

    #[test_only]
    public fun new_reward_fund_for_testing<CoinType>(
        bal: Balance<CoinType>,
        ctx: &mut TxContext,
    ): RewardFund<CoinType> {
        RewardFund { id: object::new(ctx), balance: bal }
    }

    #[test_only]
    public fun destroy_for_testing(inc: Incentive) {
        let Incentive { id, borrow_fee_bps: _ } = inc;
        object::delete(id);
    }

    #[test_only]
    public fun destroy_reward_fund_for_testing<CoinType>(rf: RewardFund<CoinType>) {
        let RewardFund { id, balance } = rf;
        balance::destroy_for_testing(balance);
        object::delete(id);
    }
}

