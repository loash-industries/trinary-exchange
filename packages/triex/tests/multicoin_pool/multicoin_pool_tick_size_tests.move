/// Tick size on a multicoin pool, end to end.
///
/// The rule itself is pinned on the book in `book_tick_size_tests`. These pin
/// what the pool adds around it: both creation paths take a tick and hand it to
/// the book, the pool and its `MultiCoinPoolCreated` event report it, limit
/// orders are held to it, and a market order, which reaches the book with a
/// sentinel price, still trades.
///
/// A multicoin price is raw quote units per one unit of the asset, so the tick is
/// in raw quote units too: against 6-decimal USDC, a tick of 10,000 is one cent.
#[test_only]
module triex::integration_multicoin_pool_tick_size_tests {
    use multicoin::multicoin::{Self, Collection, CollectionCap};
    use std::unit_test::{assert_eq, destroy};
    use sui::{
        clock::Clock,
        coin::mint_for_testing,
        event,
        test_scenario::{Scenario, begin, return_shared}
    };
    use token::cred::CRED;
    use triex::{
        book,
        constants,
        fee_policy::{Self, FeePolicy},
        integration_multicoin_test_utils as mc_utils,
        multicoin_pool::{Self, MultiCoinPool, MultiCoinPoolCreated},
        order_info::{Self, OrderInfo},
        registry::{Self, Registry},
        trading_account::{TradingAccount, TradeCap},
        trading_account_tests::USDC
    };

    const OWNER: address = @0x1;
    const ALICE: address = @0xAAAA;
    const BOB: address = @0xBBBB;

    const ASSET_GOLD: u64 = 1;

    /// One cent, and 2 USDC per unit of gold.
    const TICK: u64 = 10_000;
    const PRICE: u64 = 2_000_000;
    const QTY: u64 = 100;

    /// A gold/USDC pool created by the admin with `tick_size`. Returns the pool and
    /// the tick its `MultiCoinPoolCreated` event reported.
    fun create_admin(registry_id: ID, tick_size: u64, test: &mut Scenario): (ID, u64) {
        test.next_tx(OWNER);
        let admin_cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let collection = test.take_shared<Collection>();
        let pool_id = multicoin_pool::create_pool_admin<USDC>(
            &mut registry,
            &policy,
            &collection,
            ASSET_GOLD,
            tick_size,
            &admin_cap,
            test.ctx(),
        );
        let reported = created_tick(pool_id);
        return_shared(registry);
        return_shared(policy);
        return_shared(collection);
        destroy(admin_cap);

        (pool_id, reported)
    }

    /// The same pool through the permissionless path.
    fun create_permissionless(registry_id: ID, tick_size: u64, test: &mut Scenario): (ID, u64) {
        test.next_tx(OWNER);
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let collection = test.take_shared<Collection>();
        let pool_id = multicoin_pool::create_permissionless_pool<USDC>(
            &mut registry,
            &policy,
            &collection,
            ASSET_GOLD,
            tick_size,
            mint_for_testing<CRED>(constants::pool_creation_fee(), test.ctx()),
            test.ctx(),
        );
        let reported = created_tick(pool_id);
        return_shared(registry);
        return_shared(policy);
        return_shared(collection);

        (pool_id, reported)
    }

    /// The tick on the one `MultiCoinPoolCreated` this transaction emitted, checked
    /// to be for `pool_id`.
    fun created_tick(pool_id: ID): u64 {
        let created = event::events_by_type<MultiCoinPoolCreated<USDC>>();
        assert_eq!(created.length(), 1);
        let (event_pool_id, tick_size) = created[0].created_event_parts();
        assert_eq!(event_pool_id, pool_id);

        tick_size
    }

    fun pool_tick(pool_id: ID, test: &mut Scenario): u64 {
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<MultiCoinPool<USDC>>(pool_id);
        let tick_size = pool.tick_size();
        return_shared(pool);

        tick_size
    }

    /// A pool on the `TICK` grid, an account with USDC for ALICE, and one with
    /// USDC and gold for BOB.
    fun setup(test: &mut Scenario): (ID, ID, ID, CollectionCap) {
        let (registry_id, _, collection_cap) = mc_utils::setup_registry_with_multicoin(test);
        let (pool_id, _) = create_admin(registry_id, TICK, test);
        let funds = 1_000_000 * constants::float_scaling();
        let alice = mc_utils::create_trading_account_with_funds(ALICE, funds, funds, test);
        let bob = mc_utils::create_trading_account_with_funds(BOB, funds, funds, test);

        test.next_tx(BOB);
        let mut collection = test.take_shared<Collection>();
        let gold = multicoin::mint_and_keep(
            &collection_cap,
            &mut collection,
            ASSET_GOLD,
            1_000 * QTY,
            test.ctx(),
        );
        return_shared(collection);
        let gate = fee_policy::gate_for_testing(test.ctx());
        let mut account = test.take_shared_by_id<TradingAccount>(bob);
        account.deposit_multicoin(&gate, gold, test.ctx());
        return_shared(account);
        destroy(gate);

        (pool_id, alice, bob, collection_cap)
    }

    /// Place an order for `QTY` as `trader`: a market order if `price` is `none`,
    /// a good-till-cancelled limit order at it otherwise.
    fun place(
        trader: address,
        pool_id: ID,
        account_id: ID,
        price: Option<u64>,
        is_bid: bool,
        test: &mut Scenario,
    ): OrderInfo {
        test.next_tx(trader);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();
        let mut account = test.take_shared_by_id<TradingAccount>(account_id);
        let trade_cap = test.take_from_sender<TradeCap>();
        let proof = account.generate_proof_as_trader(&policy, &trade_cap, test.ctx());

        let info = if (price.is_some()) {
            pool.place_limit_order(
                &policy,
                &mut account,
                &proof,
                constants::no_restriction(),
                constants::self_matching_allowed(),
                price.destroy_some(),
                QTY,
                is_bid,
                constants::max_u64(),
                &clock,
                test.ctx(),
            )
        } else {
            pool.place_market_order(
                &policy,
                &mut account,
                &proof,
                constants::self_matching_allowed(),
                QTY,
                is_bid,
                &clock,
                test.ctx(),
            )
        };

        return_shared(pool);
        return_shared(policy);
        return_shared(clock);
        return_shared(account);
        test.return_to_sender(trade_cap);

        info
    }

    // === Creation ===

    #[test]
    fun an_admin_pool_reports_the_tick_it_was_created_with() {
        let mut test = begin(OWNER);
        let (registry_id, _, collection_cap) = mc_utils::setup_registry_with_multicoin(&mut test);

        let (pool_id, reported) = create_admin(registry_id, TICK, &mut test);
        assert_eq!(reported, TICK);
        assert_eq!(pool_tick(pool_id, &mut test), TICK);

        destroy(collection_cap);
        test.end();
    }

    #[test]
    fun a_permissionless_pool_reports_the_tick_it_was_created_with() {
        let mut test = begin(OWNER);
        let (registry_id, _, collection_cap) = mc_utils::setup_registry_with_multicoin(&mut test);

        let (pool_id, reported) = create_permissionless(registry_id, TICK, &mut test);
        assert_eq!(reported, TICK);
        assert_eq!(pool_tick(pool_id, &mut test), TICK);

        destroy(collection_cap);
        test.end();
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    fun an_admin_pool_with_a_zero_tick_is_rejected() {
        let mut test = begin(OWNER);
        let (registry_id, _, _collection_cap) = mc_utils::setup_registry_with_multicoin(&mut test);

        create_admin(registry_id, 0, &mut test);

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    /// A creator picks the tick, but not any tick: it has to be a power of ten.
    fun a_permissionless_pool_with_a_tick_that_is_not_a_power_of_ten_is_rejected() {
        let mut test = begin(OWNER);
        let (registry_id, _, _collection_cap) = mc_utils::setup_registry_with_multicoin(&mut test);

        create_permissionless(registry_id, 25_000, &mut test);

        abort 0
    }

    // === Orders ===

    #[test]
    fun limit_orders_on_the_grid_rest_and_fill() {
        let mut test = begin(OWNER);
        let (pool_id, alice, bob, collection_cap) = setup(&mut test);

        let bid = place(ALICE, pool_id, alice, option::some(PRICE - TICK), true, &mut test);
        assert_eq!(bid.status(), constants::live());
        let ask = place(BOB, pool_id, bob, option::some(PRICE + TICK), false, &mut test);
        assert_eq!(ask.status(), constants::live());

        // ALICE crosses the ask one tick further out; the fill is at the maker's price.
        let taker = place(ALICE, pool_id, alice, option::some(PRICE + 2 * TICK), true, &mut test);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(taker.cumulative_quote_quantity(), (PRICE + TICK) * QTY);

        destroy(collection_cap);
        test.end();
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_limit_bid_off_the_grid_is_rejected() {
        let mut test = begin(OWNER);
        let (pool_id, alice, _, _collection_cap) = setup(&mut test);

        place(ALICE, pool_id, alice, option::some(PRICE + 1), true, &mut test);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_limit_ask_off_the_grid_is_rejected() {
        let mut test = begin(OWNER);
        let (pool_id, _, bob, _collection_cap) = setup(&mut test);

        place(BOB, pool_id, bob, option::some(PRICE + TICK - 1), false, &mut test);

        abort 0
    }

    #[test]
    /// `place_market_order` prices a bid at `MAX_PRICE` and an ask at `MIN_PRICE`.
    /// Neither is a multiple of the tick, and both sides trade.
    fun market_orders_trade_on_a_pool_with_a_tick() {
        let mut test = begin(OWNER);
        let (pool_id, alice, bob, collection_cap) = setup(&mut test);

        place(BOB, pool_id, bob, option::some(PRICE + TICK), false, &mut test);
        let buy = place(ALICE, pool_id, alice, option::none(), true, &mut test);
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(buy.cumulative_quote_quantity(), (PRICE + TICK) * QTY);

        place(ALICE, pool_id, alice, option::some(PRICE - TICK), true, &mut test);
        let sell = place(BOB, pool_id, bob, option::none(), false, &mut test);
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(sell.cumulative_quote_quantity(), (PRICE - TICK) * QTY);

        destroy(collection_cap);
        test.end();
    }
}
