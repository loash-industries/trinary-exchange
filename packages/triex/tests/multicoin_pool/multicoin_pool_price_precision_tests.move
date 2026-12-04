/// Price precision on a multicoin pool, end to end.
///
/// The rule itself is pinned on the book in `book_price_precision_tests`, and
/// how a class stages a change in `fee_policy_price_precision_tests`. These pin
/// what joins them on a multicoin pool: it holds its limit orders to the
/// precision of its fee class, through both limit entry points; a change binds
/// from the epoch it was staged for and not before; an order already resting is
/// left alone, whether it fills, is cancelled or is modified; market orders,
/// swaps and immediate-or-cancel limit orders trade whatever the precision; and
/// a pool moved to another class takes that class's precision when the move
/// lands.
///
/// A multicoin price is raw quote units per one unit of the asset. Against
/// 6-decimal USDC, 2,000,000 is 2 USDC, and at four significant figures prices
/// around it move in steps of 0.001 USDC.
#[test_only]
module triex::integration_multicoin_pool_price_precision_tests {
    use multicoin::multicoin::{Self, Collection, CollectionCap};
    use std::unit_test::{assert_eq, destroy};
    use sui::{
        clock::Clock,
        coin::mint_for_testing,
        test_scenario::{Scenario, begin, end, return_shared}
    };
    use token::cred::CRED;
    use triex::{
        constants,
        fee_policy::{Self, FeePolicy},
        integration_multicoin_test_utils as mc_utils,
        math,
        multicoin_pool::MultiCoinPool,
        order_info::{Self, OrderInfo},
        pool_test_utils::{Self, multicoin_class},
        registry,
        trading_account::{TradingAccount, TradeCap},
        trading_account_tests::USDC
    };

    const OWNER: address = @0x1;
    const ALICE: address = @0xAAAA;
    const BOB: address = @0xBBBB;

    const ASSET_GOLD: u64 = 1;

    const SIG_FIGS: u8 = 4;
    const PRICE: u64 = 2_000_000;
    const STEP: u64 = 1_000;
    const QTY: u64 = 100;

    /// A class id clear of the ones the shared test policy seeds.
    const OTHER_CLASS: u16 = 77;

    /// The trading entry points `act` can reach, besides cancelling.
    const LIMIT: u8 = 0;
    const LIMIT_WITH_QUOTE_FEES: u8 = 1;
    const MARKET: u8 = 2;
    /// An immediate-or-cancel limit order: how a client places a market order
    /// with a slippage limit.
    const LIMIT_IOC: u8 = 3;

    public struct Market {
        pool_id: ID,
        alice: ID,
        bob: ID,
        collection_cap: CollectionCap,
    }

    /// A gold/USDC pool, born into the multicoin USDC class, which the shared
    /// test policy creates at full precision. ALICE has USDC; BOB has USDC and
    /// gold.
    fun market(test: &mut Scenario): Market {
        let (registry_id, collection_id, collection_cap) = mc_utils::setup_registry_with_multicoin(
            test,
        );
        let pool_id = mc_utils::setup_multicoin_pool(
            OWNER,
            registry_id,
            collection_id,
            ASSET_GOLD,
            test,
        );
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

        Market { pool_id, alice, bob, collection_cap }
    }

    fun finish(m: Market, test: Scenario) {
        let Market { pool_id: _, alice: _, bob: _, collection_cap } = m;
        destroy(collection_cap);
        end(test);
    }

    /// Stage `sig_figs` on the pool's class. It binds from the next epoch.
    fun stage(test: &mut Scenario, sig_figs: u8) {
        test.next_tx(OWNER);
        let cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut policy = test.take_shared<FeePolicy>();
        policy.update_class_price_sig_figs(multicoin_class<USDC>(), sig_figs, &cap, test.ctx());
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
        let pool = test.take_shared_by_id<MultiCoinPool<USDC>>(pool_id);
        let policy = test.take_shared<FeePolicy>();
        let sig_figs = pool.price_sig_figs(&policy, test.ctx());
        return_shared(policy);
        return_shared(pool);

        sig_figs
    }

    /// Place an order for `QTY` as `trader`: a market order if `price` is `none`,
    /// a good-till-cancelled limit order at it otherwise.
    fun place(
        test: &mut Scenario,
        trader: address,
        m: &Market,
        account_id: ID,
        price: Option<u64>,
        is_bid: bool,
    ): OrderInfo {
        if (price.is_some()) {
            order(test, trader, m, account_id, LIMIT, price.destroy_some(), is_bid)
        } else {
            order(test, trader, m, account_id, MARKET, 0, is_bid)
        }
    }

    /// Place an order for `QTY` as `trader` through `entry`. A market order
    /// ignores `price`; a limit order is good till cancelled, except through
    /// `LIMIT_IOC`.
    fun order(
        test: &mut Scenario,
        trader: address,
        m: &Market,
        account_id: ID,
        entry: u8,
        price: u64,
        is_bid: bool,
    ): OrderInfo {
        test.next_tx(trader);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(m.pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();
        let mut account = test.take_shared_by_id<TradingAccount>(account_id);
        let trade_cap = test.take_from_sender<TradeCap>();
        let proof = account.generate_proof_as_trader(&policy, &trade_cap, test.ctx());

        let info = if (entry == LIMIT || entry == LIMIT_IOC) {
            pool.place_limit_order(
                &policy,
                &mut account,
                &proof,
                if (entry == LIMIT) constants::no_restriction()
                else constants::immediate_or_cancel(),
                constants::self_matching_allowed(),
                price,
                QTY,
                is_bid,
                constants::max_u64(),
                &clock,
                test.ctx(),
            )
        } else if (entry == LIMIT_WITH_QUOTE_FEES) {
            pool.place_limit_order_with_quote_fees(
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

        finish(m, test);
    }

    #[test]
    fun limit_orders_within_the_precision_rest_and_fill() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        let bid = place(&mut test, ALICE, &m, m.alice, option::some(PRICE - STEP), true);
        assert_eq!(bid.status(), constants::live());
        let ask = place(&mut test, BOB, &m, m.bob, option::some(PRICE + STEP), false);
        assert_eq!(ask.status(), constants::live());

        // ALICE crosses the ask two steps out; the fill is at the maker's price.
        let taker = place(&mut test, ALICE, &m, m.alice, option::some(PRICE + 2 * STEP), true);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(taker.cumulative_quote_quantity(), (PRICE + STEP) * QTY);

        finish(m, test);
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun a_limit_bid_past_the_precision_is_rejected() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        place(&mut test, ALICE, &m, m.alice, option::some(PRICE + 1), true);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun a_limit_ask_past_the_precision_is_rejected() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        place(&mut test, BOB, &m, m.bob, option::some(PRICE + STEP / 2), false);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// Paying fees in quote is the same check: a price on the step rests, one
    /// past it is refused.
    fun the_quote_fee_entry_point_holds_the_precision_too() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        let bid = order(&mut test, ALICE, &m, m.alice, LIMIT_WITH_QUOTE_FEES, PRICE - STEP, true);
        assert_eq!(bid.status(), constants::live());

        order(&mut test, ALICE, &m, m.alice, LIMIT_WITH_QUOTE_FEES, PRICE - 1, true);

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

        let ask = place(&mut test, BOB, &m, m.bob, option::some(PRICE + 1_234), false);
        assert_eq!(ask.status(), constants::live());

        finish(m, test);
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// And from the next epoch on the same price is refused.
    fun a_staged_precision_binds_from_its_epoch() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        place(&mut test, BOB, &m, m.bob, option::some(PRICE + 1_234), false);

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

        place(&mut test, BOB, &m, m.bob, option::some(precise_ask), false);
        let bid = place(&mut test, ALICE, &m, m.alice, option::some(precise_bid), true);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        let taker = place(&mut test, ALICE, &m, m.alice, option::some(PRICE + 2 * STEP), true);
        assert_eq!(taker.status(), constants::filled());
        assert_eq!(taker.cumulative_quote_quantity(), precise_ask * QTY);

        test.next_tx(ALICE);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(m.pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();
        let mut account = test.take_shared_by_id<TradingAccount>(m.alice);
        let trade_cap = test.take_from_sender<TradeCap>();
        let proof = account.generate_proof_as_trader(&policy, &trade_cap, test.ctx());
        pool.cancel_order(&policy, &mut account, &proof, bid.order_id(), &clock, test.ctx());
        assert_eq!(pool.account_open_orders(&account).length(), 0);
        return_shared(pool);
        return_shared(policy);
        return_shared(clock);
        return_shared(account);
        test.return_to_sender(trade_cap);

        finish(m, test);
    }

    #[test]
    /// Modifying keeps the order's price, so it is not checked again: an order
    /// resting at a price the class no longer admits can still be cut down.
    fun an_order_the_precision_no_longer_fits_can_be_modified() {
        let mut test = begin(OWNER);
        let m = market(&mut test);
        let precise_bid = PRICE - 1_234;
        let bid = place(&mut test, ALICE, &m, m.alice, option::some(precise_bid), true);

        stage(&mut test, SIG_FIGS);
        test.next_epoch(OWNER);

        test.next_tx(ALICE);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(m.pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();
        let mut account = test.take_shared_by_id<TradingAccount>(m.alice);
        let trade_cap = test.take_from_sender<TradeCap>();
        let proof = account.generate_proof_as_trader(&policy, &trade_cap, test.ctx());
        pool.modify_order(
            &policy,
            &mut account,
            &proof,
            bid.order_id(),
            QTY / 2,
            &clock,
            test.ctx(),
        );
        let order = pool.get_order(bid.order_id());
        assert_eq!(order.price(), precise_bid);
        assert_eq!(order.quantity(), QTY / 2);
        return_shared(pool);
        return_shared(policy);
        return_shared(clock);
        return_shared(account);
        test.return_to_sender(trade_cap);

        finish(m, test);
    }

    #[test]
    /// Loosening is staged the same way, and full precision admits a price that
    /// four figures refused.
    fun lifting_the_precision_readmits_every_price() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, SIG_FIGS);

        stage(&mut test, constants::max_price_sig_figs());
        test.next_epoch(OWNER);

        let ask = place(&mut test, BOB, &m, m.bob, option::some(PRICE + 1), false);
        assert_eq!(ask.status(), constants::live());

        finish(m, test);
    }

    // === Orders that never rest: market orders, swaps, immediate-or-cancel ===

    #[test]
    /// `place_market_order` prices a bid at `MAX_PRICE`, which has nineteen
    /// figures. At three figures, the coarsest precision a class can have, it
    /// still trades, and so does a market ask.
    fun market_orders_trade_under_the_coarsest_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, constants::min_price_sig_figs());

        place(&mut test, BOB, &m, m.bob, option::some(3_000_000), false);
        let buy = place(&mut test, ALICE, &m, m.alice, option::none(), true);
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(buy.cumulative_quote_quantity(), 3_000_000 * QTY);

        place(&mut test, ALICE, &m, m.alice, option::some(1_000_000), true);
        let sell = place(&mut test, BOB, &m, m.bob, option::none(), false);
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(sell.cumulative_quote_quantity(), 1_000_000 * QTY);

        finish(m, test);
    }

    #[test]
    /// Swaps are market orders underneath, in both directions.
    fun swaps_trade_under_the_coarsest_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, constants::min_price_sig_figs());
        place(&mut test, ALICE, &m, m.alice, option::some(1_000_000), true);
        place(&mut test, BOB, &m, m.bob, option::some(3_000_000), false);

        test.next_tx(BOB);
        let mut collection = test.take_shared<Collection>();
        let gold = multicoin::mint_and_keep(
            &m.collection_cap,
            &mut collection,
            ASSET_GOLD,
            QTY,
            test.ctx(),
        );
        return_shared(collection);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(m.pool_id);
        let policy = test.take_shared<FeePolicy>();
        let clock = test.take_shared<Clock>();

        // Sell `QTY` gold into the bid.
        let (base_out, quote_out, cred_out) = pool.swap_exact_base_for_quote(
            &policy,
            gold,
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

        // Buy from the ask with more than enough USDC for `QTY` and its fee.
        let (base_out, quote_out, cred_out) = pool.swap_exact_quote_for_base(
            &policy,
            mint_for_testing<USDC>(4_000_000 * QTY, test.ctx()),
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
        finish(m, test);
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

        place(&mut test, BOB, &m, m.bob, option::some(PRICE + STEP), false);
        let bound = (PRICE + STEP) * 10_050 / 10_000;
        assert!(!math::fits_sig_figs(bound, SIG_FIGS));
        let buy = order(&mut test, ALICE, &m, m.alice, LIMIT_IOC, bound, true);
        assert_eq!(buy.status(), constants::filled());
        assert_eq!(buy.cumulative_quote_quantity(), (PRICE + STEP) * QTY);

        place(&mut test, ALICE, &m, m.alice, option::some(PRICE - STEP), true);
        let bound = (PRICE - STEP) * 9_950 / 10_000;
        assert!(!math::fits_sig_figs(bound, SIG_FIGS));
        let sell = order(&mut test, BOB, &m, m.bob, LIMIT_IOC, bound, false);
        assert_eq!(sell.status(), constants::filled());
        assert_eq!(sell.cumulative_quote_quantity(), (PRICE - STEP) * QTY);

        finish(m, test);
    }

    // === Moving class ===

    #[test]
    /// One pool can be given a precision of its own by moving it to a class
    /// that has one. Like the class's rates, the precision arrives when the
    /// move is applied: not when it is staged, and not at the epoch boundary.
    fun a_pool_moved_to_another_class_takes_that_classs_precision() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        stage_move_to_class_at(&mut test, m.pool_id, 3);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        test.next_epoch(OWNER);
        assert_eq!(precision(&mut test, m.pool_id), constants::max_price_sig_figs());

        apply_move(&mut test, m.pool_id);
        assert_eq!(precision(&mut test, m.pool_id), 3);

        finish(m, test);
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// After the move, the pool refuses a four-figure price that its old
    /// class, at full precision, would have taken.
    fun a_moved_pool_refuses_what_its_new_class_refuses() {
        let mut test = begin(OWNER);
        let m = market(&mut test);

        stage_move_to_class_at(&mut test, m.pool_id, 3);
        test.next_epoch(OWNER);
        apply_move(&mut test, m.pool_id);

        place(&mut test, BOB, &m, m.bob, option::some(PRICE + STEP), false);

        abort 0
    }

    /// Create `OTHER_CLASS` at `sig_figs` and stage a move of the pool into it.
    fun stage_move_to_class_at(test: &mut Scenario, pool_id: ID, sig_figs: u8) {
        test.next_tx(OWNER);
        let cap = registry::get_admin_cap_for_testing(test.ctx());
        let pool = test.take_shared_by_id<MultiCoinPool<USDC>>(pool_id);
        let mut policy = test.take_shared<FeePolicy>();
        policy.create_class<USDC>(
            OTHER_CLASS,
            vector[0],
            vector[pool_test_utils::default_taker_fee_multicoin()],
            vector[pool_test_utils::default_maker_fee_multicoin()],
            pool_test_utils::default_cancel_retention_bps(),
            sig_figs,
            &cap,
            test.ctx(),
        );
        pool.stage_pool_fee_class(&mut policy, OTHER_CLASS, &cap, test.ctx());
        return_shared(policy);
        return_shared(pool);
        destroy(cap);
    }

    /// Carry out the staged move. Its epoch must have arrived.
    fun apply_move(test: &mut Scenario, pool_id: ID) {
        test.next_tx(OWNER);
        let cap = registry::get_admin_cap_for_testing(test.ctx());
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(pool_id);
        let mut policy = test.take_shared<FeePolicy>();
        pool.apply_pool_fee_class(&mut policy, &cap, test.ctx());
        return_shared(policy);
        return_shared(pool);
        destroy(cap);
    }
}
