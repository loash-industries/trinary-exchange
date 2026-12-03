/// Price precision on a multicoin pool, end to end.
///
/// The rule itself is pinned on the book in `book_price_precision_tests`, and
/// how a class stages a change in `fee_policy_price_precision_tests`. These pin
/// what joins them on a multicoin pool: it holds its limit orders to the
/// precision of its fee class, a change binds from the epoch it was staged for
/// and not before, an order already resting is left alone, and market orders
/// trade whatever the precision.
///
/// A multicoin price is raw quote units per one unit of the asset. Against
/// 6-decimal USDC, 2,000,000 is 2 USDC, and at four significant figures prices
/// around it move in steps of 0.001 USDC.
#[test_only]
module triex::integration_multicoin_pool_price_precision_tests {
    use multicoin::multicoin::{Self, Collection, CollectionCap};
    use std::unit_test::{assert_eq, destroy};
    use sui::{clock::Clock, test_scenario::{Scenario, begin, end, return_shared}};
    use triex::{
        constants,
        fee_policy::{Self, FeePolicy},
        integration_multicoin_test_utils as mc_utils,
        multicoin_pool::MultiCoinPool,
        order_info::{Self, OrderInfo},
        pool_test_utils::multicoin_class,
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
        test.next_tx(trader);
        let mut pool = test.take_shared_by_id<MultiCoinPool<USDC>>(m.pool_id);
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

    // === Market orders ===

    #[test]
    /// `place_market_order` prices a bid at `MAX_PRICE`, which has nineteen
    /// figures. At one figure, the coarsest precision a class can have, it still
    /// trades, and so does a market ask.
    fun market_orders_trade_under_the_coarsest_precision() {
        let mut test = begin(OWNER);
        let m = market_at(&mut test, 1);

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
}
