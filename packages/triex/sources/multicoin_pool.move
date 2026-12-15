/// MultiCoinPool implements trading pools where:
/// - Base asset: MultiCoin Balance identified by (collection_id, asset_id)
/// - Quote asset: Traditional Sui Coin<QuoteAsset>
///
/// This is the MultiCoin equivalent of Pool<BaseAsset, QuoteAsset>.
module triex::multicoin_pool {
    use multicoin::multicoin::{Self, Collection};
    use std::type_name;
    use sui::{
        balance,
        clock::Clock,
        coin::{Self, Coin},
        event,
        vec_set::{Self, VecSet},
        versioned::{Self, Versioned}
    };
    use token::cred::CRED;
    use triex::{
        account::Account,
        big_vector::BigVector,
        book::{Self, Book},
        constants,
        fee_policy::{Self, FeePolicy, OperatorPayouts},
        fee_schedule::FeeSchedule,
        multicoin_vault::{Self, MultiCoinVault},
        order::Order,
        order_info::{Self, OrderInfo},
        registry::{TriexAdminCap, Registry},
        state::{Self, FeeFlows, State},
        trading_account::{Self, TradingAccount, TradeProof, TradeCap, DepositCap, WithdrawCap},
        vault
    };

    // === Errors ===
    const EInvalidFee: u64 = 1;
    const EInvalidQuantityIn: u64 = 8;
    const EInvalidOrderTradingAccount: u64 = 9;
    const EPackageVersionDisabled: u64 = 11;
    const EMinimumQuantityOutNotMet: u64 = 13;
    const EPoolNotRegistered: u64 = 14;
    const EQuoteNotApproved: u64 = 20;
    const ENoOperatorBeneficiary: u64 = 21;
    const ETooManyOrders: u64 = 22;
    // qty × price (raw) would exceed u64::MAX — lower the quantity or price.

    // === Structs ===

    /// MultiCoinPool for trading MultiCoin assets against Coin<QuoteAsset>.
    /// Unlike Pool<Base, Quote>, base asset is identified at runtime by collection_id + asset_id.
    public struct MultiCoinPool<phantom QuoteAsset> has key {
        id: UID,
        inner: Versioned,
    }

    public struct MultiCoinPoolInner<phantom QuoteAsset> has store {
        allowed_versions: VecSet<u64>,
        pool_id: ID,
        /// The MultiCoin collection this pool trades
        collection_id: ID,
        /// The specific asset_id within the collection
        asset_id: u64,
        book: Book,
        state: State,
        vault: MultiCoinVault<QuoteAsset>,
        registered_pool: bool,
        /// The pricing class this pool belongs to in the shared `FeePolicy`
        /// object — the only fee policy state a pool carries.
        fee_class: u16,
    }

    public struct MultiCoinPoolCreated<phantom QuoteAsset> has copy, drop, store {
        pool_id: ID,
        collection_id: ID,
        asset_id: u64,
        taker_fee: u64,
        maker_fee: u64,
        treasury_address: address,
    }

    // === Public-Mutative Functions * POOL CREATION * ===

    /// Create a new permissionless MultiCoin pool with a creation fee.
    /// Returns the id of the pool created.
    /// #ref:functions
    public fun create_permissionless_pool<QuoteAsset>(
        registry: &mut Registry,
        policy: &FeePolicy,
        collection: &Collection,
        asset_id: u64,
        creation_fee: Coin<CRED>,
        ctx: &mut TxContext,
    ): ID {
        policy.assert_trading_live();
        assert!(creation_fee.value() == constants::pool_creation_fee(), EInvalidFee);
        create_pool<QuoteAsset>(
            registry,
            policy,
            collection,
            asset_id,
            creation_fee,
            ctx,
        )
    }

    /// Create a new MultiCoin pool (package-level).
    /// Returns the id of the pool created.
    /// #ref:functions
    public(package) fun create_pool<QuoteAsset>(
        registry: &mut Registry,
        policy: &FeePolicy,
        collection: &Collection,
        asset_id: u64,
        creation_fee: Coin<CRED>,
        ctx: &mut TxContext,
    ): ID {
        // Derive collection_id from the on-chain Collection object — any collection is valid.
        let collection_id = object::id(collection);

        // Check if quote currency is approved for pool creation
        let quote_type = type_name::with_defining_ids<QuoteAsset>();
        assert!(registry.is_quote_approved(quote_type), EQuoteNotApproved);

        // Deliberately no beneficiary registration here. Pool creation is
        // permissionless and proves nothing about who operates the hub, so
        // pinning the deployer would let whoever deploys first capture the
        // collection's revenue share. The payout address is registered
        // separately, through `fee_policy`'s adapter witness, which binds the
        // write to the storage unit's `OwnerCap` — and creation therefore only
        // ever *reads* the policy object.

        // Born into the multicoin default class for its quote — multicoin pools
        // price differently from coin pools sharing the same quote, so they get
        // their own default table in the policy object.
        let fee_class = policy.multicoin_default_class(quote_type);

        let pool_id = object::new(ctx);
        let pool_inner = MultiCoinPoolInner<QuoteAsset> {
            allowed_versions: registry.allowed_versions(),
            pool_id: pool_id.to_inner(),
            collection_id,
            asset_id,
            book: book::empty_multicoin(ctx),
            state: state::empty(ctx),
            vault: multicoin_vault::empty(collection_id, asset_id, ctx),
            registered_pool: true,
            fee_class,
        };
        let (_tier, taker_fee, maker_fee) = policy.resolve(fee_class, 0, ctx.epoch());
        let treasury_address = registry.treasury_address();
        let pool = MultiCoinPool<QuoteAsset> {
            id: pool_id,
            inner: versioned::create(constants::current_version(), pool_inner, ctx),
        };
        let pool_id = object::id(&pool);

        // Register the pool in the registry
        registry.register_multicoin_pool<QuoteAsset>(collection_id, asset_id, pool_id, ctx);

        event::emit(MultiCoinPoolCreated<QuoteAsset> {
            pool_id,
            collection_id,
            asset_id,
            taker_fee,
            maker_fee,
            treasury_address,
        });
        fee_policy::emit_pool_fee_class_set(pool_id, fee_class);

        // Into the treasury's address balance rather than as a new `Coin`
        // object, like every other payout to the treasury. The admin paths
        // pass a zero fee, which is destroyed rather than delivered.
        if (creation_fee.value() == 0) creation_fee.destroy_zero()
        else balance::send_funds(creation_fee.into_balance(), treasury_address);
        transfer::share_object(pool);

        pool_id
    }

    /// Admin version of create_pool (no creation fee).
    /// #ref:functions
    public fun create_pool_admin<QuoteAsset>(
        registry: &mut Registry,
        policy: &FeePolicy,
        collection: &Collection,
        asset_id: u64,
        _cap: &TriexAdminCap,
        ctx: &mut TxContext,
    ): ID {
        let creation_fee = coin::zero(ctx);
        create_pool<QuoteAsset>(
            registry,
            policy,
            collection,
            asset_id,
            creation_fee,
            ctx,
        )
    }

    // === Public-Mutative Functions * EXCHANGE * ===

    /// Place a limit order. Quantity is in base asset (MultiCoin) terms.
    /// Fees are quote-denominated.
    /// #ref:functions
    public fun place_limit_order<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_type: u8,
        self_matching_option: u8,
        price: u64,
        quantity: u64,
        is_bid: bool,
        expire_timestamp: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): OrderInfo {
        self.place_limit_order_with_quote_fees(
            policy,
            trading_account,
            trade_proof,
            order_type,
            self_matching_option,
            price,
            quantity,
            is_bid,
            expire_timestamp,
            clock,
            ctx,
        )
    }

    public fun place_limit_order_with_quote_fees<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_type: u8,
        self_matching_option: u8,
        price: u64,
        quantity: u64,
        is_bid: bool,
        expire_timestamp: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): OrderInfo {
        self.place_order_int(
            policy,
            trading_account,
            trade_proof,
            order_type,
            self_matching_option,
            price,
            quantity,
            is_bid,
            expire_timestamp,
            clock,
            false,
            ctx,
        )
    }

    /// Place a market order. Quantity is in base asset (MultiCoin) terms.
    /// #ref:functions
    public fun place_market_order<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        self_matching_option: u8,
        quantity: u64,
        is_bid: bool,
        clock: &Clock,
        ctx: &mut TxContext,
    ): OrderInfo {
        self.place_market_order_with_quote_fees(
            policy,
            trading_account,
            trade_proof,
            self_matching_option,
            quantity,
            is_bid,
            clock,
            ctx,
        )
    }

    public fun place_market_order_with_quote_fees<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        self_matching_option: u8,
        quantity: u64,
        is_bid: bool,
        clock: &Clock,
        ctx: &mut TxContext,
    ): OrderInfo {
        self.place_order_int(
            policy,
            trading_account,
            trade_proof,
            constants::immediate_or_cancel(),
            self_matching_option,
            if (is_bid) constants::max_price() else constants::min_price(),
            quantity,
            is_bid,
            clock.timestamp_ms(),
            clock,
            true,
            ctx,
        )
    }

    // === Public-Mutative Functions * SWAP * ===

    /// Swap exact base (MultiCoin) for quote without needing a trading_account.
    /// Returns the leftover MultiCoin base, quote Coin received, and leftover CRED (returned unchanged).
    /// #ref:functions
    public fun swap_exact_base_for_quote<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        base_in: multicoin::Balance,
        cred_in: Coin<CRED>,
        min_quote_out: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>, Coin<CRED>) {
        let quote_in = coin::zero(ctx);
        let collection_id = self.load_inner().collection_id;
        let asset_id = self.load_inner().asset_id;

        self.swap_exact_quantity(
            policy,
            base_in,
            quote_in,
            cred_in,
            min_quote_out,
            collection_id,
            asset_id,
            clock,
            ctx,
        )
    }

    /// Swap exact base (MultiCoin) for quote with a trading_account.
    /// Fees are quote-denominated.
    /// #ref:functions
    public fun swap_exact_base_for_quote_with_trading_account<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_cap: &TradeCap,
        deposit_cap: &DepositCap,
        withdraw_cap: &WithdrawCap,
        base_in: multicoin::Balance,
        min_quote_out: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>) {
        let quote_in = coin::zero(ctx);
        let collection_id = self.load_inner().collection_id;
        let asset_id = self.load_inner().asset_id;

        self.swap_exact_quantity_with_trading_account(
            policy,
            trading_account,
            trade_cap,
            deposit_cap,
            withdraw_cap,
            base_in,
            quote_in,
            min_quote_out,
            collection_id,
            asset_id,
            clock,
            ctx,
        )
    }

    /// Swap exact quote quantity for base (MultiCoin) without needing a trading_account.
    /// Returns leftover MultiCoin base, leftover quote, and leftover CRED (returned unchanged).
    /// #ref:functions
    public fun swap_exact_quote_for_base<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        quote_in: Coin<QuoteAsset>,
        cred_in: Coin<CRED>,
        min_base_out: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>, Coin<CRED>) {
        let collection_id = self.load_inner().collection_id;
        let asset_id = self.load_inner().asset_id;
        let base_in = multicoin::zero(collection_id, asset_id, ctx);

        self.swap_exact_quantity(
            policy,
            base_in,
            quote_in,
            cred_in,
            min_base_out,
            collection_id,
            asset_id,
            clock,
            ctx,
        )
    }

    /// Swap exact quote for base (MultiCoin) with a trading_account.
    /// Fees are quote-denominated.
    /// #ref:functions
    public fun swap_exact_quote_for_base_with_trading_account<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_cap: &TradeCap,
        deposit_cap: &DepositCap,
        withdraw_cap: &WithdrawCap,
        quote_in: Coin<QuoteAsset>,
        min_base_out: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>) {
        let collection_id = self.load_inner().collection_id;
        let asset_id = self.load_inner().asset_id;
        let base_in = multicoin::zero(collection_id, asset_id, ctx);

        self.swap_exact_quantity_with_trading_account(
            policy,
            trading_account,
            trade_cap,
            deposit_cap,
            withdraw_cap,
            base_in,
            quote_in,
            min_base_out,
            collection_id,
            asset_id,
            clock,
            ctx,
        )
    }

    /// Swap exact quantity without needing a trading_account.
    /// #ref:functions
    fun swap_exact_quantity<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        base_in: multicoin::Balance,
        quote_in: Coin<QuoteAsset>,
        cred_in: Coin<CRED>,
        min_out: u64,
        collection_id: ID,
        asset_id: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>, Coin<CRED>) {
        let mut base_quantity = base_in.value();
        let quote_quantity = quote_in.value();
        assert!((base_quantity > 0) != (quote_quantity > 0), EInvalidQuantityIn);

        let is_bid = quote_quantity > 0;
        if (is_bid) {
            (base_quantity, _) =
                self.get_quantity_out_input_fee(policy, 0, quote_quantity, clock, ctx)
        };

        let mut temp_trading_account = trading_account::new(policy, ctx);
        let trade_proof = temp_trading_account.generate_proof_as_owner(policy, ctx);
        temp_trading_account.deposit_multicoin(base_in, ctx);
        temp_trading_account.deposit(quote_in, ctx);
        temp_trading_account.deposit(cred_in, ctx);

        self.place_market_order(
            policy,
            &mut temp_trading_account,
            &trade_proof,
            constants::self_matching_allowed(),
            base_quantity,
            is_bid,
            clock,
            ctx,
        );

        let base_out = temp_trading_account.withdraw_all_multicoin(
            collection_id,
            asset_id,
            ctx,
        );
        let quote_out = temp_trading_account.withdraw_all<QuoteAsset>(ctx);
        let cred_out = temp_trading_account.withdraw_all<CRED>(ctx);

        if (is_bid) {
            assert!(base_out.value() >= min_out, EMinimumQuantityOutNotMet);
        } else {
            assert!(quote_out.value() >= min_out, EMinimumQuantityOutNotMet);
        };

        // The market order above credited taker fees into a ring on the
        // temporary trading_account; detach it before deletion so nothing leaks.
        temp_trading_account.remove_fee_turnover<QuoteAsset>();
        temp_trading_account.delete();

        (base_out, quote_out, cred_out)
    }

    /// Swap exact quantity with a trading_account using quote-denominated fees.
    /// #ref:functions
    fun swap_exact_quantity_with_trading_account<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_cap: &TradeCap,
        deposit_cap: &DepositCap,
        withdraw_cap: &WithdrawCap,
        base_in: multicoin::Balance,
        quote_in: Coin<QuoteAsset>,
        min_out: u64,
        collection_id: ID,
        asset_id: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (multicoin::Balance, Coin<QuoteAsset>) {
        let mut adjusted_base_quantity = base_in.value();
        let base_quantity = base_in.value();
        let quote_quantity = quote_in.value();
        assert!((adjusted_base_quantity > 0) != (quote_quantity > 0), EInvalidQuantityIn);

        let is_bid = quote_quantity > 0;
        if (is_bid) {
            // Sized at this account's own taker rate — see the twin in `pool`.
            (adjusted_base_quantity, _) =
                self.get_quantity_out_for_account(
                    policy,
                    trading_account,
                    0,
                    quote_quantity,
                    clock,
                    ctx,
                )
        } else {
            let (base_remaining, _) = self.get_quantity_out_for_account(
                policy,
                trading_account,
                base_quantity,
                0,
                clock,
                ctx,
            );
            adjusted_base_quantity = base_quantity - base_remaining;
        };

        trading_account.deposit_multicoin_with_cap(deposit_cap, base_in, ctx);
        trading_account.deposit_with_cap(deposit_cap, quote_in, ctx);
        let trade_proof = trading_account.generate_proof_as_trader(policy, trade_cap, ctx);
        let order_info = self.place_market_order(
            policy,
            trading_account,
            &trade_proof,
            constants::self_matching_allowed(),
            adjusted_base_quantity,
            is_bid,
            clock,
            ctx,
        );

        let (base_out, quote_out) = if (is_bid) {
            let quote_left =
                quote_quantity
            - order_info.cumulative_quote_quantity()
            - order_info.paid_fees();
            (order_info.executed_quantity(), quote_left)
        } else {
            let base_left = base_quantity - order_info.executed_quantity();
            // Ask-taker fees come out of the quote proceeds
            (base_left, order_info.cumulative_quote_quantity() - order_info.paid_fees())
        };

        // A full ask fill drains the base key during settlement, and multicoin
        // rejects zero-amount withdrawals, so a zero remainder is minted directly
        let base_out = if (base_out == 0) {
            multicoin::zero(collection_id, asset_id, ctx)
        } else {
            trading_account.withdraw_multicoin_with_cap(
                withdraw_cap,
                collection_id,
                asset_id,
                base_out,
                ctx,
            )
        };
        let quote_out = trading_account.withdraw_with_cap(withdraw_cap, quote_out, ctx);

        if (is_bid) {
            assert!(base_out.value() >= min_out, EMinimumQuantityOutNotMet);
        } else {
            assert!(quote_out.value() >= min_out, EMinimumQuantityOutNotMet);
        };

        (base_out, quote_out)
    }

    /// Modify an existing order's quantity.
    /// New quantity must be less than the original.
    ///
    /// Takes `&FeePolicy` (immutably — reads of the shared policy commute) so the
    /// hub's share of the retained escrow can be credited at recognition. The
    /// rate resolution is total: any missing configuration resolves to zero, so
    /// this path can never abort on policy state.
    /// #ref:functions #ref:order_modify
    public fun modify_order<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_id: u128,
        new_quantity: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        let previous_quantity = self.get_order(order_id).quantity();

        let pool_inner = self.load_inner_mut();
        let (cancel_quantity, order) = pool_inner
            .book
            .modify_order(order_id, new_quantity, clock.timestamp_ms());
        assert!(order.trading_account_id() == trading_account.id(), EInvalidOrderTradingAccount);
        let (settled, owed, fee_release) = pool_inner
            .state
            .process_modify(
                trading_account.id(),
                cancel_quantity,
                order,
                pool_inner.book.price_scaling(),
            );
        // The refund is already in `settled`, so it must reach the pool balance
        // before settlement pays it out.
        pool_inner
            .vault
            .unlock_quote_fees(
                pool_inner.pool_id,
                order_id,
                trading_account.id(),
                fee_release.release_refunded(),
                clock.timestamp_ms(),
            );
        pool_inner
            .vault
            .settle_trading_account(
                settled,
                owed,
                trading_account,
                trade_proof,
                option::none(),
                ctx,
            );
        pool_inner
            .state
            .fold_pending_turnover<QuoteAsset>(pool_inner.pool_id, trading_account, ctx);
        // A modify-down retains its share on the same terms as a cancel, so
        // requoting down cannot dodge the retention. The retained escrow is
        // revenue recognized now, so the hub is credited its share of it now.
        // The rate is resolved only when something was actually retained, so
        // the common zero-retention modify never walks the policy.
        let retained = fee_release.release_retained();
        let operator_bps = if (retained > 0) {
            policy.operator_share_bps_at(pool_inner.collection_id, ctx.epoch())
        } else {
            0
        };
        pool_inner.vault.recognize_locked_maker_fees(retained, operator_bps);

        order.emit_order_modified(
            pool_inner.pool_id,
            previous_quantity,
            ctx.sender(),
            fee_release.release_refunded(),
            fee_release.release_retained(),
            clock.timestamp_ms(),
        );
    }

    /// Cancel an order by order_id.
    ///
    /// Takes `&FeePolicy` so the hub's share of the retained escrow is credited
    /// at recognition. Resolution is total — cancellation can never abort on
    /// policy state; see `modify_order`.
    /// #ref:functions #ref:order_cancel
    public fun cancel_order<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_id: u128,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        let _ = self.cancel_order_int(
            policy,
            false,
            trading_account,
            trade_proof,
            order_id,
            clock,
            ctx,
        );
    }

    /// The cancel body. Returns the escrow this cancel retained.
    ///
    /// `defer_recognition` is what the batch entry points set. Recognition is
    /// where the hub's share is computed, and it *floors* — so recognizing each
    /// order separately floors once per order, on the smallest figure in the
    /// system: one order's escrow, already narrowed by `cancel_retention_bps`.
    /// At any rate below the ceiling that rounds to zero for most orders, and a
    /// market maker pulling a hundred quotes would floor a hundred times and be
    /// credited nothing. Summing the batch first and recognizing once floors
    /// once, on a figure a hundred times larger.
    ///
    /// Deferring is safe because recognition only ever *lowers* encumbrance:
    /// holding the escrow in `locked_maker_fees` for the rest of the loop keeps
    /// `encumbered()` at the value it already had before the first cancel, which
    /// the reserve already covered. The refunds inside the loop are unaffected —
    /// they decrement both the reserve and `locked_maker_fees` themselves — and a
    /// transaction that aborts mid-batch rolls the whole thing back regardless.
    ///
    /// When false, the cancel recognizes on its own and resolves the rate
    /// lazily — only when it actually retained escrow, so an ask cancel never
    /// walks the policy at all.
    fun cancel_order_int<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        defer_recognition: bool,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_id: u128,
        clock: &Clock,
        ctx: &mut TxContext,
    ): u64 {
        let pool_inner = self.load_inner_mut();
        let mut order = pool_inner.book.cancel_order(order_id);
        assert!(order.trading_account_id() == trading_account.id(), EInvalidOrderTradingAccount);
        let (settled, owed, fee_release) = pool_inner
            .state
            .process_cancel(
                &mut order,
                trading_account.id(),
                pool_inner.book.price_scaling(),
            );
        // The refund is already in `settled`, so it must reach the pool balance
        // before settlement pays it out.
        pool_inner
            .vault
            .unlock_quote_fees(
                pool_inner.pool_id,
                order_id,
                trading_account.id(),
                fee_release.release_refunded(),
                clock.timestamp_ms(),
            );
        pool_inner
            .vault
            .settle_trading_account(
                settled,
                owed,
                trading_account,
                trade_proof,
                option::none(),
                ctx,
            );
        pool_inner
            .state
            .fold_pending_turnover<QuoteAsset>(pool_inner.pool_id, trading_account, ctx);
        // The retained share stops being a user claim and becomes revenue —
        // split between hub and treasury at this instant's rate. In a batch the
        // caller does this once over the sum; see `defer_recognition`.
        let retained = fee_release.release_retained();
        if (!defer_recognition) {
            let operator_bps = if (retained == 0) {
                0
            } else {
                policy.operator_share_bps_at(pool_inner.collection_id, ctx.epoch())
            };
            pool_inner.vault.recognize_locked_maker_fees(retained, operator_bps);
        };

        order.emit_order_canceled(
            pool_inner.pool_id,
            ctx.sender(),
            fee_release.release_refunded(),
            fee_release.release_retained(),
            clock.timestamp_ms(),
        );

        // Per-order either way: what the batch defers is recognition, not the
        // attribution the event reports.
        retained
    }

    /// Cancel all orders for a trading_account.
    /// #ref:functions #ref:order_cancel
    public fun cancel_all_orders<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        let inner = self.load_inner_mut();
        let collection_id = inner.collection_id;
        let mut open_orders = vector[];
        if (inner.state.account_exists(trading_account.id())) {
            open_orders = inner.state.account(trading_account.id()).open_orders().into_keys();
        };

        let num_orders = open_orders.length();
        if (num_orders == 0) return;
        let mut retained = 0;
        let mut i = 0;
        while (i < num_orders) {
            let order_id = open_orders[i];
            retained =
                retained +
                self.cancel_order_int(
                    policy,
                    true,
                    trading_account,
                    trade_proof,
                    order_id,
                    clock,
                    ctx,
                );
            i = i + 1;
        };

        // One recognition for the whole batch. That is one dynamic-field walk
        // instead of N — the rule the fill path documents — and, more to the
        // point, one flooring instead of N; see `cancel_order_int`. The sum
        // cannot overflow: every term was escrow inside `locked_maker_fees`,
        // itself bounded by the reserve.
        if (retained == 0) return;
        let operator_bps = policy.operator_share_bps_at(collection_id, ctx.epoch());
        self.load_inner_mut().vault.recognize_locked_maker_fees(retained, operator_bps);
    }

    /// Cancel multiple orders within a vector. The orders must be owned by the trading_account.
    /// If any order fails to cancel, no orders will be cancelled.
    /// #ref:functions #ref:order_cancel
    public fun cancel_orders<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_ids: vector<u128>,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        let num_orders = order_ids.length();
        if (num_orders == 0) return;
        // See `cancel_all_orders`: one rate resolution, and one flooring, for
        // the whole batch.
        let collection_id = self.load_inner().collection_id;
        let mut retained = 0;
        let mut i = 0;
        while (i < num_orders) {
            let order_id = order_ids[i];
            retained =
                retained +
                self.cancel_order_int(
                    policy,
                    true,
                    trading_account,
                    trade_proof,
                    order_id,
                    clock,
                    ctx,
                );
            i = i + 1;
        };

        if (retained == 0) return;
        let operator_bps = policy.operator_share_bps_at(collection_id, ctx.epoch());
        self.load_inner_mut().vault.recognize_locked_maker_fees(retained, operator_bps);
    }

    /// Remove expired orders from the book on their owners' behalf. Permissionless:
    /// the order's owner is credited exactly as when a taker's match expires it —
    /// principal back to their settled balance, a bid's escrow split on cancel
    /// terms — and the caller receives nothing. `withdraw_settled_amounts_permissionless`
    /// then moves the proceeds into the owner's trading account.
    ///
    /// Ids that are not on the book or have not expired (`now <= expire_timestamp`)
    /// are skipped, never aborted on, so concurrent sweeps of the same orders both
    /// succeed. At most `constants::max_fills()` ids per call — the budget one match
    /// may spend. Returns how many orders were removed.
    ///
    /// Takes `&FeePolicy` for the hub's share of the retained escrow, resolved
    /// once for the batch and only when something was retained; see
    /// `cancel_order_int`.
    /// #ref:functions
    public fun clean_expired_orders<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        order_ids: vector<u128>,
        clock: &Clock,
        ctx: &TxContext,
    ): u64 {
        assert!(order_ids.length() <= constants::max_fills(), ETooManyOrders);
        let timestamp = clock.timestamp_ms();
        let pool_inner = self.load_inner_mut();
        let mut fills = pool_inner.book.expire_orders(&order_ids, timestamp);
        let removed = fills.length();
        if (removed == 0) return 0;

        let fee_flows = pool_inner.state.process_expired_fills(&mut fills, ctx);
        pool_inner.unlock_expiry_refunds(&fee_flows, timestamp);
        // Expired fills earn nothing, so all that is recognized is the retained
        // share of the escrow they released.
        let retained = fee_flows.recognized();
        if (retained > 0) {
            let operator_bps = policy.operator_share_bps_at(pool_inner.collection_id, ctx.epoch());
            pool_inner.vault.recognize_locked_maker_fees(retained, operator_bps);
        };

        let pool_id = pool_inner.pool_id;
        fills.do_ref!(
            |fill| order_info::emit_order_expired(pool_id, ctx.sender(), fill, timestamp),
        );

        removed
    }

    /// Withdraw settled amounts to the trading_account, folding this pool's
    /// pending maker turnover into its ring on the way — the client's sweep
    /// calls this for every pool with proceeds, which is every pool a maker has
    /// filled on.
    /// #ref:functions
    public fun withdraw_settled_amounts<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        ctx: &mut TxContext,
    ) {
        let pool_inner = self.load_inner_mut();
        let (settled, owed) = pool_inner.state.withdraw_settled_amounts(trading_account.id());
        pool_inner
            .vault
            .settle_trading_account(
                settled,
                owed,
                trading_account,
                trade_proof,
                option::none(),
                ctx,
            );
        pool_inner
            .state
            .fold_pending_turnover<QuoteAsset>(pool_inner.pool_id, trading_account, ctx);
    }

    /// Withdraw settled amounts permissionlessly to the `trading_account`.
    /// Folds pending maker turnover too, which only ever credits fees the account
    /// actually paid, so a third party calling it can only help the trader.
    public fun withdraw_settled_amounts_permissionless<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        trading_account: &mut TradingAccount,
        ctx: &mut TxContext,
    ) {
        let self = self.load_inner_mut();
        let (settled, owed) = self.state.withdraw_settled_amounts(trading_account.id());
        self.vault.settle_trading_account_permissionless(settled, owed, trading_account, ctx);
        self.state.fold_pending_turnover<QuoteAsset>(self.pool_id, trading_account, ctx);
    }

    /// Fold the maker-fee credits this pool holds for `trading_account` into its
    /// exchange-wide turnover ring, so every pool on this quote prices against
    /// them — not only this one.
    ///
    /// For clients that know credits are pending here (see
    /// `account_pending_fee_turnover`) to add to any PTB that holds the trading
    /// account, without trading, withdrawing or cancelling on this pool.
    /// Permissionless: it only ever credits fees the account actually paid, so a
    /// third party calling it can only help the trader. A no-op, never an abort,
    /// when nothing is pending.
    /// #ref:functions
    public fun fold_pending_turnover<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        trading_account: &mut TradingAccount,
        ctx: &TxContext,
    ) {
        let inner = self.load_inner_mut();
        inner.state.fold_pending_turnover<QuoteAsset>(inner.pool_id, trading_account, ctx);
    }

    // === Public-Mutative Functions * ADMIN * ===

    /// Admin function to announce that this pool moves to another pricing class
    /// — the only per-pool policy operation left. Rates themselves are set on the
    /// shared `FeePolicy` object, one transaction per class, never per pool.
    ///
    /// Nothing changes yet. The move is recorded on the policy and emitted as
    /// `PoolFeeClassStaged`, and `apply_pool_fee_class` can only carry it out from
    /// the next epoch on, so a pool is never re-priced without notice. Staging
    /// again replaces the pending move and restarts its clock.
    /// #ref:functions
    public fun stage_pool_fee_class<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &mut FeePolicy,
        fee_class: u16,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        policy.stage_pool_fee_class(
            self.load_inner().pool_id,
            fee_class,
            type_name::with_defining_ids<QuoteAsset>(),
            ctx,
        );
    }

    /// Admin function to carry out the move staged by `stage_pool_fee_class`.
    /// Aborts if nothing is staged or if the staged epoch has not arrived.
    /// Emits `PoolFeeClassSet`; from this transaction on the pool prices under
    /// its new class.
    /// #ref:functions
    public fun apply_pool_fee_class<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &mut FeePolicy,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        let pool_inner = self.load_inner_mut();
        pool_inner.fee_class = policy.take_due_pool_fee_class(pool_inner.pool_id, ctx);
    }

    /// Unregister a pool in case it needs to be redeployed.
    public fun unregister_pool_admin<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        registry: &mut Registry,
        _cap: &TriexAdminCap,
    ) {
        let pool_inner = self.load_inner_mut();
        assert!(pool_inner.registered_pool, EPoolNotRegistered);
        pool_inner.registered_pool = false;
        let collection_id = pool_inner.collection_id;
        let asset_id = pool_inner.asset_id;
        registry.unregister_multicoin_pool<QuoteAsset>(collection_id, asset_id);
    }

    /// Update allowed versions from registry.
    public fun update_allowed_versions<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        registry: &Registry,
        _cap: &TriexAdminCap,
    ) {
        let allowed_versions = registry.allowed_versions();
        let inner: &mut MultiCoinPoolInner<QuoteAsset> = self.inner.load_value_mut();
        inner.allowed_versions = allowed_versions;
    }

    /// Permissionless version of update_allowed_versions.
    public fun update_pool_allowed_versions<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        registry: &Registry,
    ) {
        let allowed_versions = registry.allowed_versions();
        let inner: &mut MultiCoinPoolInner<QuoteAsset> = self.inner.load_value_mut();
        inner.allowed_versions = allowed_versions;
    }

    /// Sweep `amount` of earned quote fees to the treasury, paying out the hub
    /// operator's accrued share in the same transaction.
    ///
    /// Both legs land in address balances (`send_funds`): the treasury's at
    /// `Registry.treasury_address()`, not a `Coin` returned to the cap holder.
    /// This is not a guard against a compromised `TriexAdminCap`, which can
    /// call `registry::set_treasury_address` first; a redirect emits
    /// `TreasuryAddressSet`.
    ///
    /// The hub leg comes first: if `operator_owed > 0` and a beneficiary is
    /// configured, it is paid before the treasury takes anything, so a sweep by
    /// either party settles both. An absent beneficiary skips the leg rather
    /// than aborting — the share stays encumbered, the treasury still cannot
    /// touch it, and a misconfigured hub does not block the admin sweep.
    ///
    /// With the split applied at recognition there is nothing to settle first:
    /// `withdrawable_pool_fees()` is exact, not a ceiling-rate holdback.
    public fun withdraw_pool_fees<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        payouts: &OperatorPayouts,
        triex_registry: &Registry,
        _cap: &TriexAdminCap,
        amount: u64,
        clock: &Clock,
        // Unused today; kept so a later upgrade can read the sender or mint
        // without changing this public signature.
        _ctx: &mut TxContext,
    ) {
        let now = clock.timestamp_ms();
        let pool_inner = self.load_inner_mut();
        // The sweep must not be blockable by a misconfigured hub, so an absent
        // beneficiary skips the leg: the share stays encumbered, and the
        // treasury still cannot touch it.
        pool_inner.pay_operator_share(payouts, false, now);

        let pool_id = pool_inner.pool_id;
        let fees = pool_inner.vault.withdraw_quote_fees_balance(amount);
        vault::emit_pool_fees_withdrawn<QuoteAsset>(pool_id, amount, now);
        if (fees.value() == 0) fees.destroy_zero()
        else balance::send_funds(fees, triex_registry.treasury_address());
    }

    // === Public-Mutative Functions * HUB REVENUE SHARE * ===

    /// The one payout leg both sweep entry points share: claim the accrued
    /// share out of the reserve and send it to the collection's registered
    /// beneficiary. Returns the amount paid — zero when nothing is owed, and
    /// zero when no beneficiary is registered and `must_have_beneficiary` is
    /// false; with it true, an absent mapping aborts instead, so the share
    /// stays encumbered until a registration restores it.
    ///
    /// The share lands in the beneficiary's address balance (`send_funds`)
    /// rather than as a new `Coin`: a coin object is ~1.3M MIST of storage per
    /// payout that nobody is refunded until it is merged, and it is most of the
    /// cost of a claim. `OperatorShareClaimed` records the payout.
    fun pay_operator_share<QuoteAsset>(
        pool_inner: &mut MultiCoinPoolInner<QuoteAsset>,
        payouts: &OperatorPayouts,
        must_have_beneficiary: bool,
        timestamp: u64,
    ): u64 {
        let owed = pool_inner.vault.operator_owed();
        if (owed == 0) return 0;

        let beneficiary = payouts.operator_beneficiary(pool_inner.collection_id);
        if (beneficiary.is_none()) {
            assert!(!must_have_beneficiary, ENoOperatorBeneficiary);
            return 0
        };
        let beneficiary = beneficiary.destroy_some();

        let share = pool_inner
            .vault
            .claim_operator_share(pool_inner.pool_id, beneficiary, timestamp);
        balance::send_funds(share, beneficiary);
        owed
    }

    /// Pay the hub operator's accrued share to the collection's configured
    /// beneficiary, and the treasury's remainder to the treasury address — one
    /// claim, both parties, atomically.
    ///
    /// Both legs are delivered to address balances with `send_funds`, so a
    /// claim mints no objects and its storage cost does not grow with the
    /// number of pools batched into one PTB. With no coins to follow, the
    /// events are the record: `OperatorShareClaimed` (pool, collection,
    /// beneficiary, amount) for the hub leg and `PoolFeesWithdrawn` (pool,
    /// quote type, amount) for the treasury leg, each emitted only when that
    /// leg pays.
    ///
    /// No capability required. Both destinations come from configuration —
    /// `OperatorPayouts` records the beneficiary the adapter witness registered, and
    /// `Registry.treasury_address()` the treasury — not from the caller, so
    /// there is nothing to redirect by calling this. That lets Triex run a
    /// payout cron, lets an operator self-serve, and lets either batch many
    /// pools into one PTB.
    ///
    /// Returns `(hub_amount, treasury_amount)`.
    public fun claim_operator_share<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        payouts: &OperatorPayouts,
        triex_registry: &Registry,
        clock: &Clock,
        // Kept for upgrade compatibility: nothing is minted any more.
        _ctx: &mut TxContext,
    ): (u64, u64) {
        let now = clock.timestamp_ms();
        let pool_inner = self.load_inner_mut();
        // With money actually owed, an absent mapping means no one has
        // registered yet, or the admin destroyed it. Abort rather than burn
        // the share or bank it for the treasury: `operator_owed` stays
        // encumbered until claimed, so a registration restoring the mapping
        // still pays.
        let hub_amount = pool_inner.pay_operator_share(payouts, true, now);

        // The remainder is exact — no holdback, no unsettled basis — so the
        // treasury leg empties the earned revenue completely. Zero is normal for
        // an idle pool in a batched PTB, so it skips rather than aborts.
        let treasury_amount = pool_inner.vault.withdrawable_quote_fees();
        if (treasury_amount > 0) {
            let fees = pool_inner.vault.withdraw_quote_fees_balance(treasury_amount);
            vault::emit_pool_fees_withdrawn<QuoteAsset>(
                pool_inner.pool_id,
                treasury_amount,
                now,
            );
            balance::send_funds(fees, triex_registry.treasury_address());
        };

        (hub_amount, treasury_amount)
    }

    // === Public-View Functions ===

    public fun registered_pool<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): bool {
        self.load_inner().registered_pool
    }

    /// Returns the collection_id this pool trades.
    public fun collection_id<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): ID {
        self.load_inner().collection_id
    }

    /// Returns the asset_id this pool trades.
    public fun asset_id<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u64 {
        self.load_inner().asset_id
    }

    /// Returns the mid price of the pool.
    /// #ref:mid_price
    public fun mid_price<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>, clock: &Clock): u64 {
        self.load_inner().book.mid_price(clock.timestamp_ms())
    }

    /// Dry run to determine the quantity out for a given base or quote quantity.
    /// Only one out of base or quote quantity should be non-zero.
    /// Returns the (base_quantity_out, quote_quantity_out, cred_quantity_required).
    /// Uses quote-denominated fees.
    public fun get_quantity_out<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        base_quantity: u64,
        quote_quantity: u64,
        clock: &Clock,
        ctx: &TxContext,
    ): (u64, u64) {
        self.get_quantity_out_input_fee(policy, base_quantity, quote_quantity, clock, ctx)
    }

    /// Dry run to determine the quantity out for a given base or quote quantity.
    /// Only one out of base or quote quantity should be non-zero.
    /// Returns the (base_quantity_out, quote_quantity_out, cred_quantity_required) using quote-denominated fees.
    public fun get_quantity_out_input_fee<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        base_quantity: u64,
        quote_quantity: u64,
        clock: &Clock,
        ctx: &TxContext,
    ): (u64, u64) {
        let self_inner = self.load_inner();
        let (_tier, taker_fee, _maker_fee) = policy.resolve(self_inner.fee_class, 0, ctx.epoch());
        self_inner
            .book
            .get_quantity_out(
                base_quantity,
                quote_quantity,
                taker_fee,
                clock.timestamp_ms(),
            )
    }

    /// Dry run priced at the rate this trading account actually trades at, rather
    /// than the entry rung. See `pool::get_quantity_out_for_account`.
    public fun get_quantity_out_for_account<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &TradingAccount,
        base_quantity: u64,
        quote_quantity: u64,
        clock: &Clock,
        ctx: &TxContext,
    ): (u64, u64) {
        let self_inner = self.load_inner();
        let (_tier, taker_fee, _maker_fee) = policy.resolve(
            self_inner.fee_class,
            self_inner.account_turnover_int(trading_account, ctx),
            ctx.epoch(),
        );
        self_inner
            .book
            .get_quantity_out(
                base_quantity,
                quote_quantity,
                taker_fee,
                clock.timestamp_ms(),
            )
    }

    /// Returns the order_id for all open orders for the trading_account in the pool.
    public fun account_open_orders<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
    ): VecSet<u128> {
        let pool_inner = self.load_inner();
        if (!pool_inner.state.account_exists(trading_account.id())) {
            return vec_set::empty()
        };
        pool_inner.state.account(trading_account.id()).open_orders()
    }

    /// Returns the (price_vec, quantity_vec) for the level2 order book.
    /// #ref:level2
    public fun get_level2_range<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        price_low: u64,
        price_high: u64,
        is_bid: bool,
        clock: &Clock,
    ): (vector<u64>, vector<u64>) {
        self
            .load_inner()
            .book
            .get_level2_range_and_ticks(
                price_low,
                price_high,
                constants::max_u64(),
                is_bid,
                clock.timestamp_ms(),
            )
    }

    /// Returns level2 data from mid price.
    /// #ref:level2
    public fun get_level2_ticks_from_mid<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        ticks: u64,
        clock: &Clock,
    ): (vector<u64>, vector<u64>, vector<u64>, vector<u64>) {
        let pool_inner = self.load_inner();
        let (bid_price, bid_quantity) = pool_inner
            .book
            .get_level2_range_and_ticks(
                constants::min_price(),
                constants::max_price(),
                ticks,
                true,
                clock.timestamp_ms(),
            );
        let (ask_price, ask_quantity) = pool_inner
            .book
            .get_level2_range_and_ticks(
                constants::min_price(),
                constants::max_price(),
                ticks,
                false,
                clock.timestamp_ms(),
            );
        (bid_price, bid_quantity, ask_price, ask_quantity)
    }

    /// Get all balances held in this pool's vault.
    public fun vault_balances<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): (u64, u64, u64) {
        self.load_inner().vault.balances()
    }

    /// Get the accumulated quote-denominated fee reserve held in this pool's vault.
    public fun quote_fee_reserve_balance<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u64 {
        self.load_inner().vault.quote_fee_reserve_balance()
    }

    /// The part of the fee reserve that is bid-maker escrow rather than revenue:
    /// held against open orders and refundable, so not sweepable.
    public fun locked_maker_fees<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u64 {
        self.load_inner().vault.locked_maker_fees()
    }

    /// Earned fee revenue in the reserve: the ceiling on `withdraw_pool_fees`.
    public fun withdrawable_pool_fees<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u64 {
        self.load_inner().vault.withdrawable_quote_fees()
    }

    /// The hub operator's accrued, claimable share. Settled at all times —
    /// credited at recognition, so there is no unsettled remainder beside it.
    /// The amount floors per recognition event; see `operator_owed` on the
    /// vault for what that costs.
    public fun operator_owed<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u64 {
        self.load_inner().vault.operator_owed()
    }

    /// Everything in the fee reserve claimed by someone other than the
    /// treasury. `reserve >= encumbered()` is the vault's solvency invariant;
    /// exposed so callers assert against the one definition rather than
    /// restating the sum.
    public fun encumbered<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u128 {
        self.load_inner().vault.encumbered()
    }

    /// Get the Order struct.
    /// #ref:order_query
    public fun get_order<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>, order_id: u128): Order {
        self.load_inner().book.get_order(order_id)
    }

    /// Get multiple orders given a vector of order_ids.
    /// #ref:order_query
    public fun get_orders<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        order_ids: vector<u128>,
    ): vector<Order> {
        let mut orders = vector[];
        order_ids.do_ref!(|order_id| {
            orders.push_back(self.get_order(*order_id));
        });
        orders
    }

    /// Return a copy of all orders that are in the book for this account.
    /// #ref:order_query
    public fun get_account_order_details<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
    ): vector<Order> {
        let acct_open_orders = self.account_open_orders(trading_account).into_keys();
        self.get_orders(acct_open_orders)
    }

    /// Returns the locked balance for the trading_account in the pool.
    /// Returns (base_quantity, quote_quantity, cred_quantity)
    public fun locked_balance<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
    ): (u64, u64, u64) {
        let account_orders = self.get_account_order_details(trading_account);
        let pool_inner = self.load_inner();
        if (!pool_inner.state.account_exists(trading_account.id())) {
            return (0, 0, 0)
        };

        let mut base_quantity = 0;
        let mut quote_quantity = 0;
        let mut cred_quantity = 0;

        account_orders.do_ref!(|order| {
            let locked_balance = order.locked_balance(
                order.maker_fee_rate(),
                pool_inner.book.price_scaling(),
            );
            base_quantity = base_quantity + locked_balance.base();
            quote_quantity = quote_quantity + locked_balance.quote();
            cred_quantity = cred_quantity + locked_balance.cred();
        });

        let settled_balances = pool_inner.state.account(trading_account.id()).settled_balances();
        base_quantity = base_quantity + settled_balances.base();
        quote_quantity = quote_quantity + settled_balances.quote();
        cred_quantity = cred_quantity + settled_balances.cred();

        (base_quantity, quote_quantity, cred_quantity)
    }

    /// The most significant figures a price may have to rest on this pool right
    /// now: what a `NO_RESTRICTION` or `POST_ONLY` limit order is held to. Set by
    /// the admin on the pool's fee class, not on the pool.
    public fun price_sig_figs<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        ctx: &TxContext,
    ): u8 {
        policy.price_sig_figs(self.load_inner().fee_class, ctx.epoch())
    }

    /// The pricing class this pool belongs to in the shared `FeePolicy`.
    public fun pool_fee_class<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): u16 {
        self.load_inner().fee_class
    }

    /// The class staged for this pool by `stage_pool_fee_class`, and the first
    /// epoch `apply_pool_fee_class` can move it there. When nothing is staged
    /// this is the pool's current class and epoch 0.
    public fun pool_fee_class_next<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
    ): (u16, u64) {
        let pool_inner = self.load_inner();
        policy.staged_pool_fee_class(pool_inner.pool_id, pool_inner.fee_class)
    }

    /// Returns the (taker_fee, maker_fee) entry rung for the pool — what an
    /// account with no turnover pays.
    public fun pool_trade_params<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        ctx: &TxContext,
    ): (u64, u64) {
        let pool_inner = self.load_inner();
        let (_tier, taker_fee, maker_fee) = policy.resolve(pool_inner.fee_class, 0, ctx.epoch());

        (taker_fee, maker_fee)
    }

    /// Returns the ladder pricing this pool's trades right now.
    public fun pool_fee_schedule<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        ctx: &TxContext,
    ): FeeSchedule {
        policy.active_schedule(self.load_inner().fee_class, ctx.epoch())
    }

    /// Returns the ladder this pool's own class has staged to take over, and the
    /// epoch it does. Equal to the active one when nothing is pending.
    ///
    /// This is what prices the pool from the next epoch boundary: a re-pricing
    /// of its class takes over by itself. A staged move to another class does
    /// not. It lands only when `apply_pool_fee_class` runs, and until then this
    /// class, re-priced or not, keeps pricing the pool. The move is reported by
    /// `pool_fee_class_next`, and the destination's ladder by
    /// `fee_policy::next_schedule` of that class.
    public fun pool_fee_schedule_next<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
    ): (FeeSchedule, u64) {
        policy.next_schedule(self.load_inner().fee_class)
    }

    /// Returns the (taker_fee, maker_fee) this trading account currently trades at.
    /// `pool_trade_params` reports the entry rung, which is what an account with no
    /// turnover pays; this reports what *this* account pays.
    public fun trade_params_for_account<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &TradingAccount,
        ctx: &TxContext,
    ): (u64, u64) {
        let pool_inner = self.load_inner();
        let (_tier, taker_fee, maker_fee) = policy.resolve(
            pool_inner.fee_class,
            pool_inner.account_turnover_int(trading_account, ctx),
            ctx.epoch(),
        );

        (taker_fee, maker_fee)
    }

    /// The tier index this trading account currently occupies.
    public fun account_fee_tier<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &TradingAccount,
        ctx: &TxContext,
    ): u64 {
        let pool_inner = self.load_inner();
        let (tier, _taker_fee, _maker_fee) = policy.resolve(
            pool_inner.fee_class,
            pool_inner.account_turnover_int(trading_account, ctx),
            ctx.epoch(),
        );

        tier
    }

    /// Fees this trading account has paid across the trailing window in this
    /// pool's quote — the metric tiers resolve against. Exchange-wide: the ring
    /// on the trading_account counts every pool sharing this quote, plus this pool's
    /// still-pending maker credits.
    public fun account_fee_turnover<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
        ctx: &TxContext,
    ): u128 {
        self.load_inner().account_turnover_int(trading_account, ctx)
    }

    /// Maker-fee credits this pool holds for the trading account that have not
    /// yet folded into its exchange-wide ring — what `fold_pending_turnover`
    /// would land. Zero means there is nothing to fold here.
    public fun account_pending_fee_turnover<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
        ctx: &TxContext,
    ): u128 {
        self.load_inner().state.pending_turnover_total(trading_account.id(), ctx)
    }

    public fun account<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
        trading_account: &TradingAccount,
    ): Account {
        let pool_inner = self.load_inner();
        *pool_inner.state.account(trading_account.id())
    }

    public fun id<QuoteAsset>(self: &MultiCoinPool<QuoteAsset>): ID {
        self.load_inner().pool_id
    }

    // === Public-Package Functions ===

    /// The cold tree of a side. Not the whole side — see `book::bids`.
    public(package) fun bids<QuoteAsset>(self: &MultiCoinPoolInner<QuoteAsset>): &BigVector<Order> {
        self.book.bids()
    }

    public(package) fun asks<QuoteAsset>(self: &MultiCoinPoolInner<QuoteAsset>): &BigVector<Order> {
        self.book.asks()
    }

    /// The book itself, for callers that must walk a side whole — across the inline
    /// top-of-book buffer as well as the tree behind it.
    public(package) fun book<QuoteAsset>(self: &MultiCoinPoolInner<QuoteAsset>): &Book {
        &self.book
    }

    /// Trailing turnover the next trade on this pool resolves against: the
    /// exchange-wide ring on the trading_account plus this pool's still-pending maker
    /// credits, both as of the current epoch.
    fun account_turnover_int<QuoteAsset>(
        self: &MultiCoinPoolInner<QuoteAsset>,
        trading_account: &TradingAccount,
        ctx: &TxContext,
    ): u128 {
        trading_account.fee_turnover<QuoteAsset>(ctx) +
    self.state.pending_turnover_total(trading_account.id(), ctx)
    }

    public(package) fun load_inner<QuoteAsset>(
        self: &MultiCoinPool<QuoteAsset>,
    ): &MultiCoinPoolInner<QuoteAsset> {
        let inner: &MultiCoinPoolInner<QuoteAsset> = self.inner.load_value();
        let package_version = constants::current_version();
        assert!(inner.allowed_versions.contains(&package_version), EPackageVersionDisabled);
        inner
    }

    public(package) fun load_inner_mut<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
    ): &mut MultiCoinPoolInner<QuoteAsset> {
        let inner: &mut MultiCoinPoolInner<QuoteAsset> = self.inner.load_value_mut();
        let package_version = constants::current_version();
        assert!(inner.allowed_versions.contains(&package_version), EPackageVersionDisabled);
        inner
    }

    // === Private Functions ===

    /// Makers whose orders expired get the refundable share of their escrow
    /// credited to settled balances, so it has to leave the reserve for the pool
    /// balance that pays settlements out.
    fun unlock_expiry_refunds<QuoteAsset>(
        self: &mut MultiCoinPoolInner<QuoteAsset>,
        fee_flows: &FeeFlows,
        timestamp: u64,
    ) {
        let refunds = fee_flows.refunded();
        let mut refund_idx = 0;
        while (refund_idx < refunds.length()) {
            let refund = &refunds[refund_idx];
            self
                .vault
                .unlock_quote_fees(
                    self.pool_id,
                    refund.refund_order_id(),
                    refund.refund_trading_account_id(),
                    refund.refund_amount(),
                    timestamp,
                );
            refund_idx = refund_idx + 1;
        };
    }

    fun place_order_int<QuoteAsset>(
        self: &mut MultiCoinPool<QuoteAsset>,
        policy: &FeePolicy,
        trading_account: &mut TradingAccount,
        trade_proof: &TradeProof,
        order_type: u8,
        self_matching_option: u8,
        price: u64,
        quantity: u64,
        is_bid: bool,
        expire_timestamp: u64,
        clock: &Clock,
        market_order: bool,
        ctx: &mut TxContext,
    ): OrderInfo {
        // Every order and every swap on this pool comes through here, so this
        // one check is the whole of the exchange-wide halt for a multicoin pool.
        policy.assert_trading_live();
        let order_info = {
            let pool_inner = self.load_inner_mut();

            // Resolve this trader's tier rates before the order is built, so the
            // maker rate snapshotted onto it is the one they actually pay. The
            // fold lands this pool's pending maker credits in the trader's ring
            // first, and only then is the turnover read — see the twin in `pool`.
            let pending = pool_inner.state.take_pending_turnover(trading_account.id());
            let turnover = trading_account.fold_fee_turnover<QuoteAsset>(
                pool_inner.pool_id,
                pending,
                ctx,
            );
            let (
                _tier,
                taker_fee_rate,
                maker_fee_rate,
                cancel_retention_bps,
                price_sig_figs,
            ) = policy.resolve_for_placement(
                pool_inner.fee_class,
                turnover,
                ctx.epoch(),
            );
            // The hub's share rate, resolved once per transaction and threaded to
            // every recognition below — a fill with N maker matches must not do N
            // dynamic-field walks.
            let operator_bps = policy.operator_share_bps_at(pool_inner.collection_id, ctx.epoch());
            let mut order_info = order_info::new(
                pool_inner.pool_id,
                trading_account.id(),
                ctx.sender(),
                order_type,
                self_matching_option,
                price,
                quantity,
                is_bid,
                ctx.epoch(),
                maker_fee_rate,
                cancel_retention_bps,
                expire_timestamp,
                market_order,
                clock.timestamp_ms(),
                pool_inner.book.price_scaling(),
            );
            pool_inner.book.create_order(&mut order_info, price_sig_figs, clock.timestamp_ms());
            let (settled, owed, fee_flows) = pool_inner
                .state
                .process_create(
                    &mut order_info,
                    taker_fee_rate,
                    maker_fee_rate,
                    ctx,
                );
            pool_inner.unlock_expiry_refunds(&fee_flows, clock.timestamp_ms());
            // Bid fees ride in with the quote the user pays (fee deposit); ask
            // fees were carved out of quote proceeds and are moved to the
            // reserve after settlement below.
            let (taker_fee_amount, maker_fee_amount) = if (order_info.is_bid()) {
                (order_info.paid_fees(), order_info.maker_fees())
            } else {
                (0, 0)
            };
            let fee_deposit = if (taker_fee_amount + maker_fee_amount > 0) {
                option::some(
                    vault::new_quote_fee_deposit(
                        pool_inner.pool_id,
                        trading_account.id(),
                        taker_fee_amount,
                        maker_fee_amount,
                        clock.timestamp_ms(),
                    ),
                )
            } else {
                option::none()
            };
            pool_inner
                .vault
                .settle_trading_account(
                    settled,
                    owed,
                    trading_account,
                    trade_proof,
                    fee_deposit,
                    ctx,
                );
            // The bid taker's fee is recognized revenue the moment it is charged
            // — the deposit above moved it into the reserve, and only the maker
            // half of that deposit is escrow — so the hub is credited its share
            // of the taker half here, exactly.
            pool_inner.vault.credit_operator_share(taker_fee_amount, operator_bps);
            // One deposit per account charged, so each reaches the reserve
            // attributed to whoever paid it: the ask taker for their own fee,
            // each ask maker for the fee taken out of their fill proceeds.
            // Proceeds fees are already-earned revenue, so each credits the hub
            // as it lands.
            let proceeds_fees = fee_flows.proceeds();
            let mut fee_idx = 0;
            while (fee_idx < proceeds_fees.length()) {
                let proceeds_fee = &proceeds_fees[fee_idx];
                pool_inner
                    .vault
                    .move_quote_to_fee_reserve(
                        pool_inner.pool_id,
                        proceeds_fee.trading_account_id(),
                        proceeds_fee.amount(),
                        clock.timestamp_ms(),
                    );
                pool_inner.vault.credit_operator_share(proceeds_fee.amount(), operator_bps);
                fee_idx = fee_idx + 1;
            };
            // Escrow these fills earned out, plus the share retained from any
            // expiries, is revenue now and sweepable — the hub's share of the
            // actual decrement is credited inside.
            pool_inner.vault.recognize_locked_maker_fees(fee_flows.recognized(), operator_bps);
            // The taker fee is revenue the moment it is charged, so it counts
            // toward this trader's tier — credited into the exchange-wide ring on
            // their own trading_account, after pricing, so the order never discounts
            // itself.
            trading_account.record_fee_turnover<QuoteAsset>(order_info.paid_fees(), ctx);
            // Maker credits this order earned against its own resting orders were
            // queued like any maker's; the trading_account is right here, so land
            // them now rather than leave them to the next touch of this pool.
            pool_inner
                .state
                .fold_pending_turnover<QuoteAsset>(pool_inner.pool_id, trading_account, ctx);
            order_info.emit_order_info();
            order_info.emit_orders_filled(clock.timestamp_ms());
            order_info.emit_order_fully_filled_if_filled(clock.timestamp_ms());

            order_info
        };

        order_info
    }
}
