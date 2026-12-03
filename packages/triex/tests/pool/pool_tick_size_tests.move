/// Tick size on a coin pool, end to end.
///
/// The rule itself — which ticks are valid, which prices are on the grid, that
/// market orders are exempt — is pinned on the book in `book_tick_size_tests`.
/// These pin what the pool adds around it: both creation paths take a tick and
/// hand it to the book, the pool and its `PoolCreated` event report it, limit
/// orders are held to it, and market orders and swaps, which reach the book with
/// a sentinel price, still trade.
#[test_only]
module triex::pool_tick_size_tests {
    use std::unit_test::{assert_eq, destroy};
    use sui::{
        clock::Clock,
        coin::mint_for_testing,
        coin_registry::Currency,
        event,
        sui::SUI,
        test_scenario::{Scenario, begin, return_shared}
    };
    use token::cred::CRED;
    use triex::{
        book,
        coin_dec15::{Self, COIN_DEC15},
        coin_dec6::{Self, COIN_DEC6},
        constants,
        fee_policy::{Self, FeePolicy},
        order_info,
        pool::{Self, Pool, PoolCreated},
        pool_test_utils,
        registry::{Self, Registry},
        trading_account_tests::{create_acct_and_share_with_funds, USDC}
    };

    const OWNER: address = @0x1;
    const ALICE: address = @0xAAAA;
    const BOB: address = @0xBBBB;

    /// SUI/USDC prices as `P_human * 10^(6 - 9 + 9)`: 1e6 is one whole USDC per
    /// SUI, so this tick is one cent and `PRICE` is 2 USDC.
    const TICK: u64 = 10_000;
    const PRICE: u64 = 2_000_000;
    /// One whole SUI.
    const QTY: u64 = 1_000_000_000;

    /// A SUI/USDC pool created by the admin with `tick_size`. Returns the pool and
    /// the tick its `PoolCreated` event reported.
    fun create_admin(registry_id: ID, tick_size: u64, test: &mut Scenario): (ID, u64) {
        test.next_tx(OWNER);
        let admin_cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let pool_id = pool::create_pool_admin_for_testing<SUI, USDC>(
            &mut registry,
            &policy,
            9,
            6,
            tick_size,
            &admin_cap,
            test.ctx(),
        );
        let reported = created_tick<SUI, USDC>(pool_id);
        return_shared(registry);
        return_shared(policy);
        destroy(admin_cap);

        (pool_id, reported)
    }

    /// The same pool through the permissionless path.
    fun create_permissionless(registry_id: ID, tick_size: u64, test: &mut Scenario): (ID, u64) {
        test.next_tx(OWNER);
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let pool_id = pool::create_permissionless_pool_for_testing<SUI, USDC>(
            &mut registry,
            &policy,
            9,
            6,
            tick_size,
            mint_for_testing<CRED>(constants::pool_creation_fee(), test.ctx()),
            test.ctx(),
        );
        let reported = created_tick<SUI, USDC>(pool_id);
        return_shared(registry);
        return_shared(policy);

        (pool_id, reported)
    }

    /// The tick on the one `PoolCreated` this transaction emitted, checked to be
    /// for `pool_id`.
    fun created_tick<BaseAsset, QuoteAsset>(pool_id: ID): u64 {
        let created = event::events_by_type<PoolCreated<BaseAsset, QuoteAsset>>();
        assert_eq!(created.length(), 1);
        let (event_pool_id, tick_size) = created[0].created_event_parts();
        assert_eq!(event_pool_id, pool_id);

        tick_size
    }

    fun pool_tick<BaseAsset, QuoteAsset>(pool_id: ID, test: &mut Scenario): u64 {
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<BaseAsset, QuoteAsset>>(pool_id);
        let tick_size = pool.tick_size();
        return_shared(pool);

        tick_size
    }

    /// A registry approving `COIN_DEC6` as a quote, and a shared policy pricing it.
    fun setup_currency_registry(test: &mut Scenario): ID {
        test.next_tx(OWNER);
        let registry_id = registry::test_registry(test.ctx());
        test.next_tx(OWNER);
        let admin_cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        registry.add_approved_quote_unchecked<COIN_DEC6>(&admin_cap);
        return_shared(registry);

        let mut policy = fee_policy::create_for_testing(test.ctx());
        policy.create_class<COIN_DEC6>(
            0,
            vector[0],
            vector[11_000_000],
            vector[9_000_000],
            2_000,
            &admin_cap,
            test.ctx(),
        );
        policy.set_default_class<COIN_DEC6>(0, &admin_cap);
        fee_policy::share_for_testing(policy);
        destroy(admin_cap);

        registry_id
    }

    /// A pool on the `TICK` grid and a funded account each for ALICE and BOB.
    fun setup(test: &mut Scenario): (ID, ID, ID) {
        let registry_id = pool_test_utils::setup_test(OWNER, test);
        let (pool_id, _) = create_admin(registry_id, TICK, test);
        let alice = create_acct_and_share_with_funds(ALICE, 1_000_000 * QTY, test);
        let bob = create_acct_and_share_with_funds(BOB, 1_000_000 * QTY, test);

        (pool_id, alice, bob)
    }

    fun limit(
        trader: address,
        pool_id: ID,
        account_id: ID,
        price: u64,
        is_bid: bool,
        test: &mut Scenario,
    ): order_info::OrderInfo {
        pool_test_utils::place_limit_order<SUI, USDC>(
            trader,
            pool_id,
            account_id,
            constants::no_restriction(),
            constants::self_matching_allowed(),
            price,
            QTY,
            is_bid,
            constants::max_u64(),
            test,
        )
    }

    // === Creation ===

    #[test]
    fun an_admin_pool_reports_the_tick_it_was_created_with() {
        let mut test = begin(OWNER);
        let registry_id = pool_test_utils::setup_test(OWNER, &mut test);

        let (pool_id, reported) = create_admin(registry_id, TICK, &mut test);
        assert_eq!(reported, TICK);
        assert_eq!(pool_tick<SUI, USDC>(pool_id, &mut test), TICK);

        test.end();
    }

    #[test]
    fun a_permissionless_pool_reports_the_tick_it_was_created_with() {
        let mut test = begin(OWNER);
        let registry_id = pool_test_utils::setup_test(OWNER, &mut test);

        let (pool_id, reported) = create_permissionless(registry_id, TICK, &mut test);
        assert_eq!(reported, TICK);
        assert_eq!(pool_tick<SUI, USDC>(pool_id, &mut test), TICK);

        test.end();
    }

    #[test]
    /// The entry points proper, which read decimals off each coin's `Currency`,
    /// take the tick in the same position and pass it through.
    fun pools_created_from_currencies_report_their_tick() {
        let mut test = begin(OWNER);
        let registry_id = setup_currency_registry(&mut test);
        let base_currency: Currency<COIN_DEC15> = coin_dec15::currency(test.ctx());
        let quote_currency: Currency<COIN_DEC6> = coin_dec6::currency(test.ctx());

        test.next_tx(OWNER);
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let pool_id = pool::create_permissionless_pool<COIN_DEC15, COIN_DEC6>(
            &mut registry,
            &policy,
            &base_currency,
            &quote_currency,
            TICK,
            mint_for_testing<CRED>(constants::pool_creation_fee(), test.ctx()),
            test.ctx(),
        );
        assert_eq!(created_tick<COIN_DEC15, COIN_DEC6>(pool_id), TICK);
        return_shared(registry);
        return_shared(policy);
        assert_eq!(pool_tick<COIN_DEC15, COIN_DEC6>(pool_id, &mut test), TICK);

        // One pool per pair: unregister the first so the admin path can create
        // the same pair again, on a different tick.
        test.next_tx(OWNER);
        let admin_cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut registry = test.take_shared_by_id<Registry>(registry_id);
        let policy = test.take_shared<FeePolicy>();
        let mut pool = test.take_shared_by_id<Pool<COIN_DEC15, COIN_DEC6>>(pool_id);
        pool.unregister_pool_admin(&mut registry, &admin_cap);
        return_shared(pool);
        let admin_pool_id = pool::create_pool_admin<COIN_DEC15, COIN_DEC6>(
            &mut registry,
            &policy,
            &base_currency,
            &quote_currency,
            TICK * 10,
            &admin_cap,
            test.ctx(),
        );
        assert_eq!(created_tick<COIN_DEC15, COIN_DEC6>(admin_pool_id), TICK * 10);
        return_shared(registry);
        return_shared(policy);
        destroy(admin_cap);
        destroy(base_currency);
        destroy(quote_currency);
        assert_eq!(pool_tick<COIN_DEC15, COIN_DEC6>(admin_pool_id, &mut test), TICK * 10);

        test.end();
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    fun an_admin_pool_with_a_zero_tick_is_rejected() {
        let mut test = begin(OWNER);
        let registry_id = pool_test_utils::setup_test(OWNER, &mut test);

        create_admin(registry_id, 0, &mut test);

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    /// A creator picks the tick, but not any tick: it has to be a power of ten.
    fun a_permissionless_pool_with_a_tick_that_is_not_a_power_of_ten_is_rejected() {
        let mut test = begin(OWNER);
        let registry_id = pool_test_utils::setup_test(OWNER, &mut test);

        create_permissionless(registry_id, 25_000, &mut test);

        abort 0
    }

    // === Orders ===

    #[test]
    fun limit_orders_on_the_grid_rest_and_fill() {
        let mut test = begin(OWNER);
        let (pool_id, alice, bob) = setup(&mut test);

        let bid = limit(ALICE, pool_id, alice, PRICE - TICK, true, &mut test);
        assert_eq!(bid.status(), constants::live());
        let ask = limit(ALICE, pool_id, alice, PRICE + TICK, false, &mut test);
        assert_eq!(ask.status(), constants::live());

        // BOB crosses the ask one tick further out; the fill is at the maker's price.
        let taker = limit(BOB, pool_id, bob, PRICE + 2 * TICK, true, &mut test);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(
            taker.cumulative_quote_quantity(),
            (PRICE + TICK) * QTY / constants::float_scaling(),
        );

        test.end();
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_limit_bid_off_the_grid_is_rejected() {
        let mut test = begin(OWNER);
        let (pool_id, alice, _) = setup(&mut test);

        limit(ALICE, pool_id, alice, PRICE + 1, true, &mut test);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_limit_ask_off_the_grid_is_rejected() {
        let mut test = begin(OWNER);
        let (pool_id, alice, _) = setup(&mut test);

        limit(ALICE, pool_id, alice, PRICE + TICK - 1, false, &mut test);

        abort 0
    }

    #[test]
    /// `place_market_order` prices a bid at `MAX_PRICE` and an ask at `MIN_PRICE`.
    /// Neither is a multiple of the tick, and both sides trade.
    fun market_orders_trade_on_a_pool_with_a_tick() {
        let mut test = begin(OWNER);
        let (pool_id, alice, bob) = setup(&mut test);

        limit(ALICE, pool_id, alice, PRICE + TICK, false, &mut test);
        let buy = pool_test_utils::place_market_order<SUI, USDC>(
            BOB,
            pool_id,
            bob,
            constants::self_matching_allowed(),
            QTY,
            true,
            &mut test,
        );
        assert_eq!(buy.executed_quantity(), QTY);

        limit(ALICE, pool_id, alice, PRICE - TICK, true, &mut test);
        let sell = pool_test_utils::place_market_order<SUI, USDC>(
            BOB,
            pool_id,
            bob,
            constants::self_matching_allowed(),
            QTY,
            false,
            &mut test,
        );
        assert_eq!(sell.executed_quantity(), QTY);

        test.end();
    }

    #[test]
    /// Swaps are market orders underneath, in both directions.
    fun swaps_trade_on_a_pool_with_a_tick() {
        let mut test = begin(OWNER);
        let (pool_id, alice, _) = setup(&mut test);
        limit(ALICE, pool_id, alice, PRICE - TICK, true, &mut test);
        limit(ALICE, pool_id, alice, PRICE + TICK, false, &mut test);

        test.next_tx(BOB);
        let mut pool = test.take_shared_by_id<Pool<SUI, USDC>>(pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();

        // Sell one SUI into the bid.
        let (base_out, quote_out, cred_out) = pool.swap_exact_base_for_quote(
            &policy,
            mint_for_testing<SUI>(QTY, test.ctx()),
            mint_for_testing<CRED>(0, test.ctx()),
            0,
            &clock,
            test.ctx(),
        );
        assert_eq!(base_out.value(), 0);
        assert!(quote_out.value() > 0);
        destroy(base_out);
        destroy(quote_out);
        destroy(cred_out);

        // Buy from the ask with more than enough USDC for one SUI and its fee.
        let (base_out, quote_out, cred_out) = pool.swap_exact_quote_for_base(
            &policy,
            mint_for_testing<USDC>(3_000_000, test.ctx()),
            mint_for_testing<CRED>(0, test.ctx()),
            0,
            &clock,
            test.ctx(),
        );
        assert_eq!(base_out.value(), QTY);
        destroy(base_out);
        destroy(quote_out);
        destroy(cred_out);

        return_shared(pool);
        return_shared(policy);
        return_shared(clock);
        test.end();
    }
}
