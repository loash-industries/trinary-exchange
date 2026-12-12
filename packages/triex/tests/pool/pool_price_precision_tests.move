/// Price precision on a coin pool, end to end.
///
/// The rule itself — which prices fit a precision, that market orders are
/// exempt — is pinned on the book in `book_price_precision_tests`, and how a
/// class stages a change in `fee_policy_price_precision_tests`. These pin what
/// joins them: a pool holds its limit orders to the precision of its fee class,
/// through both limit entry points; a change binds from the epoch it was staged
/// for and not before; an order already resting is left alone, whether it fills,
/// is cancelled or is modified; market orders, swaps and immediate-or-cancel
/// limit orders trade whatever the precision; and a pool moved to another class
/// takes that class's precision when the move lands.
#[test_only]
module triex::pool_price_precision_tests {
    use std::unit_test::{assert_eq, destroy};
    use sui::{
        clock::Clock,
        coin::mint_for_testing,
        sui::SUI,
        test_scenario::{Scenario, begin, end, return_shared}
    };
    use token::cred::CRED;
    use triex::{
        constants,
        fee_policy::FeePolicy,
        math,
        order_info::{Self, OrderInfo},
        pool::Pool,
        pool_test_utils::{Self, standard_class},
        registry,
        trading_account::{TradingAccount, TradeCap},
        trading_account_tests::{create_acct_and_share_with_funds, USDC}
    };

    const OWNER: address = @0x1;
    const ALICE: address = @0xAAAA;
    const BOB: address = @0xBBBB;

    /// The test pair is 9-decimal SUI against 6-decimal USDC, which prices as
    /// `P_human * 10^6`: `PRICE` is 2 USDC per SUI. It has seven digits, so at
    /// four significant figures prices around it move in steps of `STEP`.
    const SIG_FIGS: u8 = 4;
    const PRICE: u64 = 2_000_000;
    const STEP: u64 = 1_000;
    /// One whole SUI.
    const QTY: u64 = 1_000_000_000;

    /// A class id clear of the ones the shared test policy seeds.
    const OTHER_CLASS: u16 = 77;

    public struct Market has drop {
        pool_id: ID,
        alice: ID,
        bob: ID,
    }

    /// A SUI/USDC pool, born into the standard USDC class, which the shared test
    /// policy creates at full precision, and two funded accounts.
    fun market(test: &mut Scenario): Market {
        let registry_id = pool_test_utils::setup_test(OWNER, test);
        let funds = 1_000_000 * QTY;
        let alice = create_acct_and_share_with_funds(ALICE, funds, test);
        let bob = create_acct_and_share_with_funds(BOB, funds, test);
        let pool_id = pool_test_utils::setup_pool_with_default_fees<SUI, USDC>(
            OWNER,
            registry_id,
            test,
        );

        Market { pool_id, alice, bob }
    }

    /// Stage `sig_figs` on the pool's class. It binds from the next epoch.
    fun stage(test: &mut Scenario, sig_figs: u8) {
        test.next_tx(OWNER);
        let cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut policy = test.take_shared<FeePolicy>();
        policy.update_class_price_sig_figs(standard_class<USDC>(), sig_figs, &cap, test.ctx());
        return_shared(policy);
        destroy(cap);
    }

    /// A market whose class has been at `sig_figs` since the start of this epoch.
    fun market_at(test: &mut Scenario, sig_figs: u8): Market {
        let m = market(test);
        stage(test, sig_figs);
        test.next_epoch(OWNER);

        m
    }

    /// The precision the pool reports right now.
    fun precision(test: &mut Scenario, pool_id: ID): u8 {
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(pool_id);
        let policy = test.take_shared<FeePolicy>();
        let sig_figs = pool.price_sig_figs(&policy, test.ctx());
        return_shared(policy);
        return_shared(pool);

        sig_figs
    }

    fun limit(
        test: &mut Scenario,
        trader: address,
        m: &Market,
        account: ID,
        price: u64,
        is_bid: bool,
    ): OrderInfo {
        pool_test_utils::place_limit_order<SUI, USDC>(
            trader,
            m.pool_id,
            account,
            constants::no_restriction(),
            constants::self_matching_allowed(),
            price,
            QTY,
            is_bid,
            constants::max_u64(),
            test,
        )
    }

    /// An immediate-or-cancel limit order for `QTY` as BOB, bounded at `price`:
    /// how a client places a market order with a slippage limit.
    fun ioc(test: &mut Scenario, m: &Market, price: u64, is_bid: bool): OrderInfo {
        pool_test_utils::place_limit_order<SUI, USDC>(
            BOB,
            m.pool_id,
            m.bob,
            constants::immediate_or_cancel(),
            constants::self_matching_allowed(),
            price,
            QTY,
            is_bid,
            constants::max_u64(),
            test,
        )
    }

    fun market_order(test: &mut Scenario, m: &Market, is_bid: bool): OrderInfo {
        pool_test_utils::place_market_order<SUI, USDC>(
            BOB,
            m.pool_id,
            m.bob,
            constants::self_matching_allowed(),
            QTY,
            is_bid,
            test,
        )
    }

    /// A good-till-cancelled limit order for `QTY` through
    /// `place_limit_order_with_quote_fees`, the other entry point that reaches
    /// the precision check.
    fun limit_with_quote_fees(
        test: &mut Scenario,
        trader: address,
        m: &Market,
        account_id: ID,
        price: u64,
        is_bid: bool,
    ): OrderInfo {
        test.next_tx(trader);
        let mut pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();
        let mut account = test.take_shared_by_id<TradingAccount>(account_id);
        let trade_cap = test.take_from_sender<TradeCap>();
        let proof = account.generate_proof_as_trader(&policy, &trade_cap, test.ctx());

        let info = pool.place_limit_order_with_quote_fees(
            &policy,
            &mut account,
            &proof,
            constants::no_restriction(),
            constants::self_matching_allowed(),
            price,
            QTY,
            is_bid,
            constants::max_u64(),
            &clock,
            test.ctx(),
        );

        return_shared(pool);
        return_shared(policy);
        return_shared(clock);
        return_shared(account);
        test.return_to_sender(trade_cap);

        info
    }

    /// The quote one `QTY` trades for at `price`.
    fun quote_at(price: u64): u64 { QTY * price / constants::float_scaling() }

    // === The pool reads its class ===

    #[test]
    /// The pool has no precision of its own. It reports its class's, and a
    /// change shows up in the epoch it was staged for, not the one it was
    /// staged in.
    fun a_pool_reports_its_classs_precision() {
        let mut test = begin(OWNER);
        let m = market(&mut test);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        stage(&mut test, SIG_FIGS);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        test.next_epoch(OWNER);
        assert_eq!(precision(&mut test, m.pool_id), SIG_FIGS);

        end(test);
    }

    #[test]
    fun limit_orders_within_the_precision_rest_and_fill() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        let bid = limit(&mut test, ALICE, &m, m.alice, PRICE - STEP, true);
        assert_eq!(bid.status(), constants::live());
        let ask = limit(&mut test, ALICE, &m, m.alice, PRICE + STEP, false);
        assert_eq!(ask.status(), constants::live());

        // BOB crosses the ask two steps out; the fill is at the maker's price.
        let taker = limit(&mut test, BOB, &m, m.bob, PRICE + 2 * STEP, true);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(taker.cumulative_quote_quantity(), quote_at(PRICE + STEP));

        end(test);
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun a_limit_bid_past_the_precision_is_rejected() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        limit(&mut test, ALICE, &m, m.alice, PRICE + 1, true);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun a_limit_ask_past_the_precision_is_rejected() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        limit(&mut test, ALICE, &m, m.alice, PRICE + STEP / 2, false);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// Paying fees in quote is the same check: a price on the step rests, one
    /// past it is refused.
    fun the_quote_fee_entry_point_holds_the_precision_too() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        let bid = limit_with_quote_fees(&mut test, ALICE, &m, m.alice, PRICE - STEP, true);
        assert_eq!(bid.status(), constants::live());

        limit_with_quote_fees(&mut test, ALICE, &m, m.alice, PRICE - 1, true);

        abort 0
    }

    // === A change has notice, and leaves resting orders alone ===

    #[test]
    /// Staging changes nothing in the epoch it happens in: a price the new
    /// precision will refuse still rests.
    fun a_staged_precision_does_not_bind_until_its_epoch() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        stage(&mut test, SIG_FIGS);

        let ask = limit(&mut test, ALICE, &m, m.alice, PRICE + 1_234, false);
        assert_eq!(ask.status(), constants::live());

        end(test);
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// And from the next epoch on the same price is refused.
    fun a_staged_precision_binds_from_its_epoch() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        limit(&mut test, ALICE, &m, m.alice, PRICE + 1_234, false);

        abort 0
    }

    #[test]
    /// Two orders rest at seven-figure prices, and the precision then tightens
    /// to four. Neither is touched: the ask fills at its own price when a taker
    /// reaches it, and the bid's owner cancels it as usual.
    fun resting_orders_outlive_a_tighter_precision() {
        let mut test = begin(OWNER);
        let m = market(&mut test);
        let precise_ask = PRICE + 1_234;
        let precise_bid = PRICE - 1_234;

        limit(&mut test, ALICE, &m, m.alice, precise_ask, false);
        let bid = limit(&mut test, ALICE, &m, m.alice, precise_bid, true);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        let taker = limit(&mut test, BOB, &m, m.bob, PRICE + 2 * STEP, true);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(taker.cumulative_quote_quantity(), quote_at(precise_ask));

        pool_test_utils::cancel_order<SUI, USDC>(
            ALICE,
            m.pool_id,
            m.alice,
            bid.order_id(),
            &mut test,
        );
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
        let account = test.take_shared_by_id<TradingAccount>(m.alice);
        assert_eq!(pool.account_open_orders(&account).length(), 0);
        return_shared(account);
        return_shared(pool);

        end(test);
    }

    #[test]
    /// Modifying keeps the order's price, so it is not checked again: an order
    /// resting at a price the class no longer admits can still be cut down.
    fun an_order_the_precision_no_longer_fits_can_be_modified() {
        let mut test = begin(OWNER);
        let m = market(&mut test);
        let precise_bid = PRICE - 1_234;
        let bid = limit(&mut test, ALICE, &m, m.alice, precise_bid, true);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        pool_test_utils::modify_order<SUI, USDC>(
            ALICE,
            m.pool_id,
            m.alice,
            bid.order_id(),
            QTY / 2,
            &mut test,
        );
        test.next_tx(OWNER);
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
        let order = pool.get_order(bid.order_id());
        assert_eq!(order.price(), precise_bid);
        assert_eq!(order.quantity(), QTY / 2);
        return_shared(pool);

        end(test);
    }

    #[test]
    /// Loosening is staged the same way, and full precision admits a price that
    /// four figures refused.
    fun lifting_the_precision_readmits_every_price() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        stage(&mut test, constants::max_price_sig_figs());
        test.next_epoch(OWNER);

        let ask = limit(&mut test, ALICE, &m, m.alice, PRICE + 1, false);
        assert_eq!(ask.status(), constants::live());

        end(test);
    }

    // === Orders that never rest: market orders, swaps, immediate-or-cancel ===

    #[test]
    /// `place_market_order` prices a bid at `MAX_PRICE`, which has nineteen
    /// figures. At three figures, the coarsest precision a class can have, it
    /// still trades, and so does a market ask.
    fun market_orders_trade_under_the_coarsest_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, constants::min_price_sig_figs());

        limit(&mut test, ALICE, &m, m.alice, 3_000_000, false);
        let buy = market_order(&mut test, &m, true);
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(buy.cumulative_quote_quantity(), quote_at(3_000_000));

        limit(&mut test, ALICE, &m, m.alice, 1_000_000, true);
        let sell = market_order(&mut test, &m, false);
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(sell.cumulative_quote_quantity(), quote_at(1_000_000));

        end(test);
    }

    #[test]
    /// Swaps are market orders underneath, in both directions.
    fun swaps_trade_under_the_coarsest_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, constants::min_price_sig_figs());
        limit(&mut test, ALICE, &m, m.alice, 1_000_000, true);
        limit(&mut test, ALICE, &m, m.alice, 3_000_000, false);

        test.next_tx(BOB);
        let mut pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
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
            mint_for_testing<USDC>(4_000_000, test.ctx()),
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
        end(test);
    }

    #[test]
    /// A client that wants a market order with a slippage limit places an
    /// immediate-or-cancel limit order priced half a percent through the best
    /// maker. That bound has seven figures on a four-figure pool. The order can
    /// never rest, so it is not held to the precision: it fills in full, at the
    /// maker's price.
    fun slippage_bounded_ioc_orders_trade_whatever_the_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        limit(&mut test, ALICE, &m, m.alice, PRICE + STEP, false);
        let bound = (PRICE + STEP) * 10_050 / 10_000;
        assert!(!math::fits_sig_figs(bound, SIG_FIGS));
        let buy = ioc(&mut test, &m, bound, true);
        assert_eq!(buy.status(), constants::filled());
        assert_eq!(buy.cumulative_quote_quantity(), quote_at(PRICE + STEP));

        limit(&mut test, ALICE, &m, m.alice, PRICE - STEP, true);
        let bound = (PRICE - STEP) * 9_950 / 10_000;
        assert!(!math::fits_sig_figs(bound, SIG_FIGS));
        let sell = ioc(&mut test, &m, bound, false);
        assert_eq!(sell.status(), constants::filled());
        assert_eq!(sell.cumulative_quote_quantity(), quote_at(PRICE - STEP));

        end(test);
    }

    // === Moving class ===

    #[test]
    /// One pool can be given a precision of its own by moving it to a class
    /// that has one. Like the class's rates, the precision arrives when the
    /// move is applied: not when it is staged, and not at the epoch boundary.
    fun a_pool_moved_to_another_class_takes_that_classs_precision() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        test.next_tx(OWNER);
        let cap = registry::get_admin_cap_for_testing(test.ctx());
        let pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
        let mut policy = test.take_shared<FeePolicy>();
        policy.create_class<USDC>(
            OTHER_CLASS,
            vector[0],
            vector[pool_test_utils::default_taker_fee()],
            vector[pool_test_utils::default_maker_fee()],
            pool_test_utils::default_cancel_retention_bps(),
            3,
            &cap,
            test.ctx(),
        );
        pool.stage_pool_fee_class(&mut policy, OTHER_CLASS, &cap, test.ctx());
        return_shared(policy);
        return_shared(pool);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        test.next_epoch(OWNER);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        test.next_tx(OWNER);
        let mut pool = test.take_shared_by_id<Pool<SUI, USDC>>(m.pool_id);
        let mut policy = test.take_shared<FeePolicy>();
        pool.apply_pool_fee_class(&mut policy, &cap, test.ctx());
        return_shared(policy);
        return_shared(pool);
        destroy(cap);
        assert_eq!(precision(&mut test, m.pool_id), 3);

        end(test);
    }
}
