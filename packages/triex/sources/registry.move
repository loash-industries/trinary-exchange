/// Registry holds all created pools.
module triex::registry {
    use std::type_name::{Self, TypeName};
    use sui::{
        bag::{Self, Bag},
        coin,
        dynamic_field,
        event,
        table::{Self, Table},
        vec_set::{Self, VecSet},
        versioned::{Self, Versioned}
    };
    use triex::constants;

    // === Errors ===
    const EPoolAlreadyExists: u64 = 1;
    const EPoolDoesNotExist: u64 = 2;
    const EPackageVersionNotEnabled: u64 = 3;
    const EVersionNotEnabled: u64 = 4;
    const EVersionAlreadyEnabled: u64 = 5;
    // 6 was ECannotDisableCurrentVersion, removed so `disable_version` can act as a
    // kill switch on the running version. Left unrecycled: an off-chain decoder
    // mapping an archived abort code should not silently resolve it to a new meaning.
    const EMaxTradingAccountsReached: u64 = 9;
    const EQuoteNotApproved: u64 = 10;
    const EQuoteAlreadyApproved: u64 = 11;
    const EMulticoinPoolAlreadyExists: u64 = 13;
    const EMulticoinPoolDoesNotExist: u64 = 14;
    const EQuoteInsufficientDecimals: u64 = 15;

    const MIN_QUOTE_DECIMALS: u8 = 3;

    // === Structs ===
    /// TriexAdminCap is used to call admin functions.
    public struct TriexAdminCap has key, store {
        id: UID,
    }

    public struct Registry has key {
        id: UID,
        inner: Versioned,
    }

    public struct RegistryInner has store {
        allowed_versions: VecSet<u64>,
        pools: Bag,
        treasury_address: address,
    }

    /// Emitted when `set_treasury_address` changes where pool-creation fees
    /// and swept trading fees are paid. The same `TriexAdminCap` that sweeps
    /// can redirect the treasury, so this is the record that lets indexers and
    /// alerts catch a redirect before the next sweep.
    public struct TreasuryAddressSet has copy, drop {
        registry_id: ID,
        old_address: address,
        new_address: address,
    }

    public struct PoolKey has copy, drop, store {
        base: TypeName,
        quote: TypeName,
    }

    public struct TradingAccountKey has copy, drop, store {}
    public struct ApprovedQuoteKey has copy, drop, store {}
    public struct MultiCoinPoolsKey has copy, drop, store {}

    /// Key for looking up MultiCoin pools by (collection_id, asset_id, quote_type)
    public struct MultiCoinPoolKey has copy, drop, store {
        collection_id: ID,
        asset_id: u64,
        quote: TypeName,
    }

    fun init(ctx: &mut TxContext) {
        let registry_inner = RegistryInner {
            allowed_versions: vec_set::singleton(constants::current_version()),
            pools: bag::new(ctx),
            treasury_address: ctx.sender(),
        };

        let registry = Registry {
            id: object::new(ctx),
            inner: versioned::create(
                constants::current_version(),
                registry_inner,
                ctx,
            ),
        };
        transfer::share_object(registry);

        let admin = TriexAdminCap { id: object::new(ctx) };
        transfer::public_transfer(admin, ctx.sender());
    }

    // === Public Admin Functions ===
    /// Sets the treasury address where pool-creation fees and swept trading
    /// fees are sent. By default, the treasury address is the publisher of the
    /// triex package. Emits `TreasuryAddressSet`.
    public fun set_treasury_address(
        self: &mut Registry,
        treasury_address: address,
        _cap: &TriexAdminCap,
    ) {
        let registry_id = object::id(self);
        let inner = self.load_inner_mut();
        let old_address = inner.treasury_address;
        inner.treasury_address = treasury_address;
        event::emit(TreasuryAddressSet {
            registry_id,
            old_address,
            new_address: treasury_address,
        });
    }

    /// Enables a package version. Reached only through
    /// `fee_policy::enable_version`, which adds it to `FeePolicy`'s copy of the
    /// set in the same call, so the two sets never disagree.
    ///
    /// Not version-gated: it reaches `load_value_mut` directly rather than
    /// through `load_inner_mut`, so a disabled version can be re-enabled.
    public(package) fun enable_version(self: &mut Registry, version: u64, _cap: &TriexAdminCap) {
        let self: &mut RegistryInner = self.inner.load_value_mut();
        assert!(!self.allowed_versions.contains(&version), EVersionAlreadyEnabled);
        self.allowed_versions.insert(version);
    }

    /// Disables a package version, which may be the one running. Reached only
    /// through `fee_policy::disable_version`, which removes it from
    /// `FeePolicy`'s copy of the set in the same call; that copy is what stops
    /// the version's trading and account code everywhere at once. See there for
    /// the whole reach.
    ///
    /// Here, it gates the registry itself (`load_inner` / `load_inner_mut`), and
    /// it reaches a pool's own gate — which stops everything on that pool, exits
    /// included — once the pool's cached copy has been refreshed with the
    /// permissionless `update_pool_allowed_versions`, one call per pool. The
    /// refresh works while the version is disabled (`allowed_versions` is
    /// ungated), so anyone can script the fan-out.
    ///
    /// Not version-gated, and `enable_version` undoes it; pools pick the
    /// change up the same way.
    public(package) fun disable_version(self: &mut Registry, version: u64, _cap: &TriexAdminCap) {
        let self: &mut RegistryInner = self.inner.load_value_mut();
        assert!(self.allowed_versions.contains(&version), EVersionNotEnabled);
        self.allowed_versions.remove(&version);
    }

    /// Adds a quote currency to the approved list.
    /// Rejects tokens with fewer than MIN_QUOTE_DECIMALS decimals to ensure fee
    /// precision is meaningful across all supported quote currencies.
    /// Only Admin can add approved quote currency.
    public fun add_approved_quote<QuoteCoin>(
        self: &mut Registry,
        metadata: &coin::CoinMetadata<QuoteCoin>,
        _cap: &TriexAdminCap,
    ) {
        assert!(coin::get_decimals(metadata) >= MIN_QUOTE_DECIMALS, EQuoteInsufficientDecimals);
        self.add_approved_quote_internal<QuoteCoin>();
    }

    /// Adds a quote currency without the decimal check. For test scenarios where
    /// the test token is a plain struct with no CoinMetadata, or to grandfather in
    /// low-decimal tokens under admin discretion.
    #[test_only]
    public fun add_approved_quote_unchecked<QuoteCoin>(self: &mut Registry, _cap: &TriexAdminCap) {
        self.add_approved_quote_internal<QuoteCoin>();
    }

    fun add_approved_quote_internal<QuoteCoin>(self: &mut Registry) {
        let _: &mut RegistryInner = self.load_inner_mut();
        let quote_type = type_name::with_defining_ids<QuoteCoin>();
        if (
            !dynamic_field::exists(
                &self.id,
                ApprovedQuoteKey {},
            )
        ) {
            dynamic_field::add(
                &mut self.id,
                ApprovedQuoteKey {},
                vec_set::singleton(quote_type),
            );
        } else {
            let approved_quotes: &mut VecSet<TypeName> = dynamic_field::borrow_mut(
                &mut self.id,
                ApprovedQuoteKey {},
            );
            assert!(!approved_quotes.contains(&quote_type), EQuoteAlreadyApproved);
            approved_quotes.insert(quote_type);
        };
    }

    /// Removes a quote currency from the approved list
    /// Only Admin can remove approved quote currency
    public fun remove_approved_quote<QuoteCoin>(self: &mut Registry, _cap: &TriexAdminCap) {
        let _: &mut RegistryInner = self.load_inner_mut();
        let quote_type = type_name::with_defining_ids<QuoteCoin>();
        assert!(
            dynamic_field::exists(
                &self.id,
                ApprovedQuoteKey {},
            ),
            EQuoteNotApproved,
        );
        let approved_quotes: &mut VecSet<TypeName> = dynamic_field::borrow_mut(
            &mut self.id,
            ApprovedQuoteKey {},
        );
        assert!(approved_quotes.contains(&quote_type), EQuoteNotApproved);
        approved_quotes.remove(&quote_type);
    }

    /// Adds the TradingAccountKey dynamic field to the registry
    public fun init_trading_account_map(
        self: &mut Registry,
        _cap: &TriexAdminCap,
        ctx: &mut TxContext,
    ) {
        let _: &mut RegistryInner = self.load_inner_mut();
        if (
            !dynamic_field::exists(
                &self.id,
                TradingAccountKey {},
            )
        ) {
            dynamic_field::add(
                &mut self.id,
                TradingAccountKey {},
                table::new<address, VecSet<ID>>(ctx),
            );
        };
    }

    /// Get the trading account IDs for a given owner
    public fun get_trading_account_ids(self: &Registry, owner: address): VecSet<ID> {
        let trading_account_map: &Table<address, VecSet<ID>> = dynamic_field::borrow(
            &self.id,
            TradingAccountKey {},
        );
        if (trading_account_map.contains(owner)) {
            *trading_account_map.borrow<address, VecSet<ID>>(owner)
        } else {
            vec_set::empty()
        }
    }

    /// Returns whether the given quote currency is approved for pool creation
    public fun is_quote_approved(self: &Registry, quote_type: TypeName): bool {
        let _: &RegistryInner = self.load_inner();
        if (
            !dynamic_field::exists(
                &self.id,
                ApprovedQuoteKey {},
            )
        ) {
            false
        } else {
            let approved_quotes: &VecSet<TypeName> = dynamic_field::borrow(
                &self.id,
                ApprovedQuoteKey {},
            );

            approved_quotes.contains(&quote_type)
        }
    }

    // === Public-Package Functions ===
    public(package) fun load_inner_mut(self: &mut Registry): &mut RegistryInner {
        let inner: &mut RegistryInner = self.inner.load_value_mut();
        let package_version = constants::current_version();
        assert!(inner.allowed_versions.contains(&package_version), EPackageVersionNotEnabled);

        inner
    }

    /// Register a new pool in the registry.
    /// Asserts if (Base, Quote) pool already exists or
    /// (Quote, Base) pool already exists.
    public(package) fun register_pool<BaseAsset, QuoteAsset>(self: &mut Registry, pool_id: ID) {
        let self = self.load_inner_mut();
        let key = PoolKey {
            base: type_name::with_defining_ids<QuoteAsset>(),
            quote: type_name::with_defining_ids<BaseAsset>(),
        };
        assert!(!self.pools.contains(key), EPoolAlreadyExists);

        let key = PoolKey {
            base: type_name::with_defining_ids<BaseAsset>(),
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };
        assert!(!self.pools.contains(key), EPoolAlreadyExists);

        self.pools.add(key, pool_id);
    }

    /// Register a new MultiCoin pool in the registry.
    /// Asserts if pool with same (collection_id, asset_id, QuoteAsset) already exists.
    /// Pools from any collection are accepted — each (collection_id, asset_id, quote) triple is unique.
    public(package) fun register_multicoin_pool<QuoteAsset>(
        self: &mut Registry,
        collection_id: ID,
        asset_id: u64,
        pool_id: ID,
        ctx: &mut TxContext,
    ) {
        let _inner = self.load_inner_mut();

        let key = MultiCoinPoolKey {
            collection_id,
            asset_id,
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };

        // Initialize multicoin pools bag if not exists
        if (!dynamic_field::exists(&self.id, MultiCoinPoolsKey {})) {
            dynamic_field::add(&mut self.id, MultiCoinPoolsKey {}, bag::new(ctx));
        };

        let pools: &mut Bag = dynamic_field::borrow_mut(&mut self.id, MultiCoinPoolsKey {});
        assert!(!pools.contains(key), EMulticoinPoolAlreadyExists);
        pools.add(key, pool_id);
    }

    /// Unregister a MultiCoin pool from the registry (admin only).
    public(package) fun unregister_multicoin_pool<QuoteAsset>(
        self: &mut Registry,
        collection_id: ID,
        asset_id: u64,
    ) {
        let _inner = self.load_inner_mut();
        let key = MultiCoinPoolKey {
            collection_id,
            asset_id,
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };

        assert!(dynamic_field::exists(&self.id, MultiCoinPoolsKey {}), EMulticoinPoolDoesNotExist);
        let pools: &mut Bag = dynamic_field::borrow_mut(&mut self.id, MultiCoinPoolsKey {});
        assert!(pools.contains(key), EMulticoinPoolDoesNotExist);
        pools.remove<MultiCoinPoolKey, ID>(key);
    }

    /// Only admin can call this function
    public(package) fun unregister_pool<BaseAsset, QuoteAsset>(self: &mut Registry) {
        let self = self.load_inner_mut();
        let key = PoolKey {
            base: type_name::with_defining_ids<BaseAsset>(),
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };
        assert!(self.pools.contains(key), EPoolDoesNotExist);
        self.pools.remove<PoolKey, ID>(key);
    }

    public(package) fun load_inner(self: &Registry): &RegistryInner {
        let inner: &RegistryInner = self.inner.load_value();
        let package_version = constants::current_version();
        assert!(inner.allowed_versions.contains(&package_version), EPackageVersionNotEnabled);

        inner
    }

    /// Adds a trading_account to the registry
    public(package) fun add_trading_account(
        self: &mut Registry,
        owner: address,
        trading_account_id: ID,
    ) {
        let _: &mut RegistryInner = self.load_inner_mut();
        let trading_account_map: &mut Table<address, VecSet<ID>> = dynamic_field::borrow_mut(
            &mut self.id,
            TradingAccountKey {},
        );
        if (!trading_account_map.contains(owner)) {
            trading_account_map.add(owner, vec_set::empty());
        };
        let trading_account_ids = trading_account_map.borrow_mut(owner);
        if (!trading_account_ids.contains(&trading_account_id)) {
            trading_account_ids.insert(trading_account_id);
        };
        assert!(
            trading_account_ids.length() <= constants::max_trading_accounts(),
            EMaxTradingAccountsReached,
        );
    }

    /// Get the pool id for the given base and quote assets.
    public(package) fun get_pool_id<BaseAsset, QuoteAsset>(self: &Registry): ID {
        let self = self.load_inner();
        let key = PoolKey {
            base: type_name::with_defining_ids<BaseAsset>(),
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };
        assert!(self.pools.contains(key), EPoolDoesNotExist);

        *self.pools.borrow<PoolKey, ID>(key)
    }

    #[test_only]
    /// Get the MultiCoin pool ID for the given collection, asset, and quote type.
    /// Production reaches multicoin pools through the shared object directly; only
    /// tests resolve one by key.
    public(package) fun get_multicoin_pool_id<QuoteAsset>(
        self: &Registry,
        collection_id: ID,
        asset_id: u64,
    ): ID {
        let _inner = self.load_inner();
        let key = MultiCoinPoolKey {
            collection_id,
            asset_id,
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };

        assert!(dynamic_field::exists(&self.id, MultiCoinPoolsKey {}), EMulticoinPoolDoesNotExist);
        let pools: &Bag = dynamic_field::borrow(&self.id, MultiCoinPoolsKey {});
        assert!(pools.contains(key), EMulticoinPoolDoesNotExist);

        *pools.borrow<MultiCoinPoolKey, ID>(key)
    }

    /// Check if a MultiCoin pool exists for the given collection, asset, and quote type.
    public fun multicoin_pool_exists<QuoteAsset>(
        self: &Registry,
        collection_id: ID,
        asset_id: u64,
    ): bool {
        let _inner = self.load_inner();
        if (!dynamic_field::exists(&self.id, MultiCoinPoolsKey {})) {
            return false
        };

        let key = MultiCoinPoolKey {
            collection_id,
            asset_id,
            quote: type_name::with_defining_ids<QuoteAsset>(),
        };
        let pools: &Bag = dynamic_field::borrow(&self.id, MultiCoinPoolsKey {});
        pools.contains(key)
    }

    /// Get the treasury address
    public(package) fun treasury_address(self: &Registry): address {
        let self = self.load_inner();
        self.treasury_address
    }

    /// Deliberately reads the inner value directly rather than through
    /// `load_inner`, so it is **not** version-gated.
    ///
    /// This accessor exists to propagate the allowed-version set to pools, which
    /// cache it. Gating it on the very flag it propagates would be circular: once an
    /// admin disabled the running version, `allowed_versions` would abort, so
    /// `pool::update_allowed_versions` and the permissionless
    /// `pool::update_pool_allowed_versions` would abort too — and the disable could
    /// never reach a single pool. The kill switch would flip a flag nothing observes.
    public(package) fun allowed_versions(self: &Registry): VecSet<u64> {
        let self: &RegistryInner = self.inner.load_value();

        self.allowed_versions
    }

    // === Test Functions ===
    #[test_only]
    public fun treasury_address_set_parts(self: &TreasuryAddressSet): (ID, address, address) {
        (self.registry_id, self.old_address, self.new_address)
    }

    #[test_only]
    public fun test_registry(ctx: &mut TxContext): ID {
        let registry_inner = RegistryInner {
            allowed_versions: vec_set::singleton(constants::current_version()),
            pools: bag::new(ctx),
            treasury_address: ctx.sender(),
        };
        let registry = Registry {
            id: object::new(ctx),
            inner: versioned::create(
                constants::current_version(),
                registry_inner,
                ctx,
            ),
        };
        let id = object::id(&registry);
        transfer::share_object(registry);

        id
    }

    #[test_only]
    public fun get_admin_cap_for_testing(ctx: &mut TxContext): TriexAdminCap {
        TriexAdminCap { id: object::new(ctx) }
    }
}
