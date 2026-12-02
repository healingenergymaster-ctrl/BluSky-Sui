module lending_core::account {
    public struct AccountCap has key, store {
        id: UID,
        owner: address,
    }

    public fun account_owner(cap: &AccountCap): address {
        cap.owner
    }

    public(package) fun mint_account_cap(ctx: &mut TxContext): AccountCap {
        let id = object::new(ctx);
        let owner = object::uid_to_address(&id);
        AccountCap { id, owner }
    }

    public(package) fun delete_account_cap(cap: AccountCap) {
        let AccountCap { id, owner: _ } = cap;
        object::delete(id);
    }
}

