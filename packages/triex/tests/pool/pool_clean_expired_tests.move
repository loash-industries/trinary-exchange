/// Coin-pool twin of `multicoin_pool_clean_expired_tests`: `clean_expired_orders`
/// (TRIEX-159) retires expired orders on anyone's call and credits the owner
/// exactly as a matched expiry does.
#[test_only]
module triex::pool_clean_expired_tests {
    use sui::{clock::Clock, event, sui::SUI, test_scenario::{Scenario, begin, end, return_shared}};
    use token::cred::CRED;
    use triex::{
        constants,
        order_info::{Self, OrderInfo},
        pool::Pool,
        pool_test_utils,
        quote_fee,
        trading_account::TradingAccount,
        trading_account_tests::{USDC, create_acct_and_share_with_funds},
        vault
    };

    const OWNER: address = @0x1;
    const ALICE: address = @0xAAAA;
    const BOB: address = @0xBBBB;
    /// Holds no trading account: the cleanup caller is a stranger to every order.
    const CHARLIE: address = @0xCCCC;

    const RETENTION_BPS: u64 = 2000;

    public struct Fixture has drop {
        pool_id: ID,
        alice: ID,
        bob: ID,
    }

    /// The order an `OrderExpired` reports on, and who it names as expiring it.
    public struct Expired has copy, drop {
        order_id: u128,
        trading_account_id: ID,
        trader: address,
        is_bid: bool,
        original_quantity: u64,
        canceled_quantity: u64,
    }

    fun setup(test: &mut Scenario): Fixture {
        let registry_id = pool_test_utils::setup_test(OWNER, test);
        let funds = 1000000 * constants::float_scaling();
        let alice = create_acct_and_share_with_funds(ALICE, funds, test);
        let pool_id = pool_test_utils::setup_pool_with_default_fees_and_reference_pool<
            SUI,
            USDC,
            SUI,
            CRED,
        >(ALICE, registry_id, alice, test);
        let bob = create_acct_and_share_with_funds(BOB, funds, test);

        Fixture { pool_id, alice, bob }
    }

    fun price(): u64 { 2 * constants::float_scaling() }

    fun quantity(): u64 { 100 * constants::float_scaling() }

    fun set_clock(ms: u64, test: &mut Scenario) {
        test.next_tx(OWNER);
        let mut clock = test.take_shared<Clock>();
        clock.set_for_testing(ms);
        return_shared(clock);
    }

    fun place(
        test: &mut Scenario,
        sender: address,
        f: &Fixture,
        trading_account_id: ID,
        price: u64,
        is_bid: bool,
        expire_timestamp: u64,
    ): OrderInfo {
        place_sized(
            test,
            sender,
            f,
            trading_account_id,
            price,
            quantity(),
            is_bid,
            expire_timestamp,
        )
    }

    fun place_sized(
        test: &mut Scenario,
        sender: address,
        f: &Fixture,
        trading_account_id: ID,
        price: u64,
        quantity: u64,
        is_bid: bool,
        expire_timestamp: u64,
    ): OrderInfo {
        pool_test_utils::place_limit_order<SUI, USDC>(
            sender,
            f.pool_id,
            trading_account_id,
            constants::no_restriction(),
            constants::self_matching_allowed(),
            price,
            quantity,
            is_bid,
            expire_timestamp,
            test,
        )
    }

    /// Run the cleanup as CHARLIE in its own transaction, so the events it
    /// emitted are the only ones `events_by_type` sees until the next one.
    fun clean(test: &mut Scenario, f: &Fixture, order_ids: vector<u128>): u64 {
        test.next_tx(CHARLIE);
        let mut pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
        let clock = test.take_shared<Clock>();
        let removed = pool.clean_expired_orders(order_ids, &clock, test.ctx());
        return_shared(clock);
        return_shared(pool);

        removed
    }

    fun is_resting(test: &mut Scenario, f: &Fixture, trading_account_id: ID, order_id: u128): bool {
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
        let ta = test.take_shared_by_id<TradingAccount>(trading_account_id);
        let resting = pool.account_open_orders(&ta).contains(&order_id);
        return_shared(ta);
        return_shared(pool);

        resting
    }

    /// The owner's settled (base, quote) on the pool, before any withdraw.
    fun settled(test: &mut Scenario, f: &Fixture, trading_account_id: ID): (u64, u64) {
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
        let ta = test.take_shared_by_id<TradingAccount>(trading_account_id);
        let balances = pool.account(&ta).settled_balances();
        return_shared(ta);
        return_shared(pool);

        (balances.base(), balances.quote())
    }

    /// The `[fee_refunded, fee_retained]` of each `OrderExpired` emitted in the
    /// current transaction.
    fun expired_events(): vector<vector<u64>> {
        event::events_by_type<order_info::OrderExpired>().map!(|e| {
            let (_, refunded, retained) = e.expired_event_parts();
            vector[refunded, retained]
        })
    }

    /// The order and parties of each `OrderExpired` emitted in the current
    /// transaction.
    fun expired_orders(): vector<Expired> {
        event::events_by_type<order_info::OrderExpired>().map!(|e| {
            let (order_id, _, _) = e.expired_event_parts();
            let (
                trading_account_id,
                trader,
                is_bid,
                original_quantity,
                canceled_quantity,
            ) = e.expired_event_order_parts();
            Expired {
                order_id,
                trading_account_id,
                trader,
                is_bid,
                original_quantity,
                canceled_quantity,
            }
        })
    }

    /// Two identical bids, one cleaned and one expired by a crossing ask, settle
    /// the same refund and report the same split.
    #[test]
    fun cleaned_bid_settles_like_a_matched_expiry() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let expire = pool_test_utils::get_time(&mut test) + 100;

        let cleaned = place(&mut test, ALICE, &f, f.alice, price(), true, expire);
        let matched = place(&mut test, ALICE, &f, f.alice, price(), true, expire);
        let escrow = cleaned.maker_fees();
        assert!(escrow > 0 && matched.maker_fees() == escrow);
        let (refund, retained) = quote_fee::split_released_fee(escrow, RETENTION_BPS);
        let (_, quote_before) = settled(&mut test, &f, f.alice);

        set_clock(expire + 1, &mut test);
        assert!(clean(&mut test, &f, vector[cleaned.order_id()]) == 1);
        let refunds = event::events_by_type<vault::PoolFeesRefunded>();
        assert!(refunds.length() == 1);
        let (refund_order_id, refund_amount, refund_ta) = vault::refunded_event_parts(&refunds[0]);
        assert!(refund_order_id == cleaned.order_id());
        assert!(refund_amount == refund);
        assert!(refund_ta == f.alice);
        let cleaned_events = expired_events();
        assert!(cleaned_events == vector[vector[refund, retained]]);
        // Still reported as Alice's bid; the trader is whoever swept it.
        assert!(
            expired_orders() == vector[
                Expired {
                    order_id: cleaned.order_id(),
                    trading_account_id: f.alice,
                    trader: CHARLIE,
                    is_bid: true,
                    original_quantity: quantity(),
                    canceled_quantity: quantity(),
                },
            ],
        );
        let (_, quote_after_clean) = settled(&mut test, &f, f.alice);
        // 100 at a price of 2.
        let principal = 200 * constants::float_scaling();
        assert!(quote_after_clean - quote_before == principal + refund);
        assert!(!is_resting(&mut test, &f, f.alice, cleaned.order_id()));

        place(&mut test, BOB, &f, f.bob, price(), false, constants::max_u64());
        assert!(expired_events() == cleaned_events);
        assert!(
            expired_orders() == vector[
                Expired {
                    order_id: matched.order_id(),
                    trading_account_id: f.alice,
                    trader: BOB,
                    is_bid: true,
                    original_quantity: quantity(),
                    canceled_quantity: quantity(),
                },
            ],
        );
        let (_, quote_after_match) = settled(&mut test, &f, f.alice);
        assert!(quote_after_match - quote_after_clean == principal + refund);

        test.next_tx(OWNER);
        {
            let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
            assert!(pool.locked_maker_fees() == 0);
            assert!(pool.quote_fee_reserve_balance() == 2 * retained);
            return_shared(pool);
        };

        end(test);
    }

    /// Expired, live, repeated and unknown ids in one call: only the expired bid
    /// and ask are removed, each once. The ask returns its base and releases no
    /// escrow. An order on its exact expiry instant is still live.
    #[test]
    fun mixed_batch_removes_only_expired_orders() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let expire = pool_test_utils::get_time(&mut test) + 100;

        let expired_bid = place(&mut test, ALICE, &f, f.alice, price(), true, expire);
        let live_bid = place(&mut test, ALICE, &f, f.alice, price(), true, constants::max_u64());
        // Priced above the bids, so the two sides never cross. Expires 1ms later
        // than the rest, so it is exactly on its expiry when they have passed theirs.
        let boundary_ask = place(&mut test, BOB, &f, f.bob, 2 * price(), false, expire + 1);
        let (base_before, _) = settled(&mut test, &f, f.bob);

        set_clock(expire + 1, &mut test);
        let unknown = expired_bid.order_id() - 1_000;
        let removed = clean(
            &mut test,
            &f,
            vector[
                expired_bid.order_id(),
                live_bid.order_id(),
                expired_bid.order_id(),
                unknown,
                boundary_ask.order_id(),
            ],
        );
        assert!(removed == 1);
        assert!(expired_events().length() == 1);
        assert!(!is_resting(&mut test, &f, f.alice, expired_bid.order_id()));
        assert!(is_resting(&mut test, &f, f.alice, live_bid.order_id()));
        assert!(is_resting(&mut test, &f, f.bob, boundary_ask.order_id()));

        // Well past its expiry: each test transaction moves the test clock on by
        // 1ms, so it cannot be set to exactly `expire + 2` here.
        set_clock(expire + 100, &mut test);
        assert!(clean(&mut test, &f, vector[boundary_ask.order_id()]) == 1);
        assert!(event::events_by_type<vault::PoolFeesRefunded>().is_empty());
        assert!(expired_events() == vector[vector[0, 0]]);
        assert!(
            expired_orders() == vector[
                Expired {
                    order_id: boundary_ask.order_id(),
                    trading_account_id: f.bob,
                    trader: CHARLIE,
                    is_bid: false,
                    original_quantity: quantity(),
                    canceled_quantity: quantity(),
                },
            ],
        );
        let (base_after, _) = settled(&mut test, &f, f.bob);
        assert!(base_after - base_before == quantity());
        assert!(!is_resting(&mut test, &f, f.bob, boundary_ask.order_id()));

        end(test);
    }

    /// An order is live on its expiry instant, as in matching, so a call that
    /// finds nothing expired removes nothing; one millisecond later it is cleaned.
    /// Each test transaction moves the test clock on by 1ms, so the clock cannot
    /// be set to `expire` and then `expire + 1`: the second order, expiring
    /// later, is the one checked one millisecond past its expiry.
    #[test]
    fun order_is_not_removed_at_its_expire_timestamp() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let expire = pool_test_utils::get_time(&mut test) + 100;
        let later_expire = expire + 100;

        let bid = place(&mut test, ALICE, &f, f.alice, price(), true, expire);
        let later_bid = place(&mut test, ALICE, &f, f.alice, price(), true, later_expire);

        set_clock(expire, &mut test);
        assert!(clean(&mut test, &f, vector[bid.order_id()]) == 0);
        assert!(expired_events().is_empty());
        assert!(event::events_by_type<vault::PoolFeesRefunded>().is_empty());
        assert!(is_resting(&mut test, &f, f.alice, bid.order_id()));

        set_clock(later_expire + 1, &mut test);
        assert!(clean(&mut test, &f, vector[later_bid.order_id()]) == 1);
        assert!(!is_resting(&mut test, &f, f.alice, later_bid.order_id()));
        assert!(clean(&mut test, &f, vector[bid.order_id()]) == 1);
        assert!(!is_resting(&mut test, &f, f.alice, bid.order_id()));

        end(test);
    }

    /// A partially filled bid settles only what is left when it is cleaned: the
    /// principal and the escrow refund on its unfilled half. Settling on the
    /// original quantity would pay the owner back the half they already traded.
    #[test]
    fun cleaned_partially_filled_bid_settles_only_the_remainder() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let expire = pool_test_utils::get_time(&mut test) + 100;

        let bid = place(&mut test, ALICE, &f, f.alice, price(), true, expire);
        // 100 at a price of 2.
        let full_quote = 200 * constants::float_scaling();
        assert!(bid.maker_fees() == quote_fee::fee_from_scaled_rate(bid.maker_fee_rate(), full_quote));
        // Half filled by an ask that leaves nothing resting.
        let remaining = quantity() / 2;
        place_sized(
            &mut test,
            BOB,
            &f,
            f.bob,
            price(),
            quantity() - remaining,
            false,
            constants::max_u64(),
        );
        // 50 at a price of 2.
        let remaining_quote = 100 * constants::float_scaling();
        let escrow_left = quote_fee::fee_from_scaled_rate(bid.maker_fee_rate(), remaining_quote);
        assert!(escrow_left > 0 && escrow_left < bid.maker_fees());
        let (refund, retained) = quote_fee::split_released_fee(escrow_left, RETENTION_BPS);
        let (base_before, quote_before) = settled(&mut test, &f, f.alice);

        set_clock(expire + 1, &mut test);
        assert!(clean(&mut test, &f, vector[bid.order_id()]) == 1);
        let refunds = event::events_by_type<vault::PoolFeesRefunded>();
        assert!(refunds.length() == 1);
        let (_, refund_amount, _) = vault::refunded_event_parts(&refunds[0]);
        assert!(refund_amount == refund);
        assert!(expired_events() == vector[vector[refund, retained]]);
        assert!(
            expired_orders() == vector[
                Expired {
                    order_id: bid.order_id(),
                    trading_account_id: f.alice,
                    trader: CHARLIE,
                    is_bid: true,
                    original_quantity: quantity(),
                    canceled_quantity: remaining,
                },
            ],
        );
        let (base_after, quote_after) = settled(&mut test, &f, f.alice);
        assert!(base_after == base_before);
        assert!(quote_after - quote_before == remaining_quote + refund);
        assert!(!is_resting(&mut test, &f, f.alice, bid.order_id()));

        // The filled half's escrow was charged by the fill and the rest released
        // here, so none is left locked.
        test.next_tx(OWNER);
        {
            let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
            assert!(pool.locked_maker_fees() == 0);
            return_shared(pool);
        };

        end(test);
    }

    /// Orders that are still valid are never touched, however they are passed in:
    /// a bid and an ask with expiries still ahead, and a partially filled bid. The
    /// call removes nothing, emits nothing, and leaves the orders, their escrow
    /// and their owners' balances exactly as they were.
    #[test]
    fun live_orders_are_left_untouched() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let expire = pool_test_utils::get_time(&mut test) + 1_000;

        // Half filled first, by an ask that leaves nothing resting.
        let partial = place(&mut test, ALICE, &f, f.alice, price(), true, constants::max_u64());
        place_sized(
            &mut test,
            BOB,
            &f,
            f.bob,
            price(),
            quantity() / 2,
            false,
            constants::max_u64(),
        );
        let bid = place(&mut test, ALICE, &f, f.alice, price() / 2, true, expire);
        // Priced above the bids, so the two sides never cross.
        let ask = place(&mut test, BOB, &f, f.bob, 2 * price(), false, expire);
        let ids = vector[bid.order_id(), ask.order_id(), partial.order_id()];

        test.next_tx(OWNER);
        let (orders_before, locked_before, reserve_before) = {
            let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
            let orders = ids.map_ref!(|id| pool.get_order(*id));
            assert!(orders[2].filled_quantity() == quantity() / 2);
            let locked = pool.locked_maker_fees();
            let reserve = pool.quote_fee_reserve_balance();
            return_shared(pool);
            (orders, locked, reserve)
        };
        let (alice_base, alice_quote) = settled(&mut test, &f, f.alice);
        let (bob_base, bob_quote) = settled(&mut test, &f, f.bob);

        // Well before expiry, and again on the expiry instant itself.
        assert!(clean(&mut test, &f, ids) == 0);
        assert!(expired_events().is_empty());
        assert!(event::events_by_type<vault::PoolFeesRefunded>().is_empty());
        set_clock(expire, &mut test);
        assert!(clean(&mut test, &f, ids) == 0);
        assert!(expired_events().is_empty());
        assert!(event::events_by_type<vault::PoolFeesRefunded>().is_empty());

        test.next_tx(OWNER);
        {
            let pool = test.take_shared_by_id<Pool<SUI, USDC>>(f.pool_id);
            let mut i = 0;
            while (i < ids.length()) {
                let order = pool.get_order(ids[i]);
                assert!(order.quantity() == orders_before[i].quantity());
                assert!(order.filled_quantity() == orders_before[i].filled_quantity());
                assert!(order.status() == orders_before[i].status());
                i = i + 1;
            };
            assert!(pool.locked_maker_fees() == locked_before);
            assert!(pool.quote_fee_reserve_balance() == reserve_before);
            return_shared(pool);
        };
        let (alice_base_after, alice_quote_after) = settled(&mut test, &f, f.alice);
        assert!(alice_base_after == alice_base && alice_quote_after == alice_quote);
        let (bob_base_after, bob_quote_after) = settled(&mut test, &f, f.bob);
        assert!(bob_base_after == bob_base && bob_quote_after == bob_quote);
        assert!(is_resting(&mut test, &f, f.alice, bid.order_id()));
        assert!(is_resting(&mut test, &f, f.bob, ask.order_id()));
        assert!(is_resting(&mut test, &f, f.alice, partial.order_id()));

        end(test);
    }

    #[test, expected_failure(abort_code = ::triex::pool::ETooManyOrders)]
    fun batch_above_max_fills_aborts() {
        let mut test = begin(OWNER);
        let f = setup(&mut test);
        let order_ids = vector::tabulate!(constants::max_fills() + 1, |i| i as u128);

        clean(&mut test, &f, order_ids);

        abort 0
    }
}
