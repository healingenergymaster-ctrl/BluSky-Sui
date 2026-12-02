#[allow(unused_variable)]
module lending_core::lending {
    use sui::clock::Clock;
    use lending_core::account::{Self, AccountCap};
    use lending_core::storage::Storage;

    public fun create_account(ctx: &mut TxContext): AccountCap {
        account::mint_account_cap(ctx)
    }

    public fun delete_account(cap: AccountCap) {
        account::delete_account_cap(cap);
    }

    public fun update_state_of_user(_clock: &Clock, _storage: &mut Storage, _user: address) {
        // On Mainnet, updates reserve & user accrued interest indices up to `clock`.
    }
}

