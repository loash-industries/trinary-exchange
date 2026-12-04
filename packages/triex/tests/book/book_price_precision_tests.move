/// Price precision on the book: a limit price may carry only so many
/// significant figures.
///
/// The precision is not the book's. It belongs to the pool's fee class, and the
/// pool hands it to `create_order` with each order; these tests hand it in
/// directly. Every limit order that can rest is held to it, whether or not it
/// goes on to rest. An order that never rests is exempt: an immediate-or-cancel
/// or fill-or-kill order, whose price is only a bound, and a market order,
/// which carries a sentinel price. All three fill at each maker's price. An
/// order already resting is never checked again, so it outlives a tighter
/// precision.
///
/// Both pool kinds share the one check, so each case runs on the coin book and
/// on the multicoin book.
#[test_only]
module triex::book_price_precision_tests {
    use std::unit_test::assert_eq;
    use sui::test_scenario::begin;
    use triex::{book::{Self, Book}, constants, math, order_info::{Self, OrderInfo}};

    const OWNER: address = @0x1;
    const MAKER: address = @0xACC7;
    const TAKER: address = @0x7A4E;

    const EXPIRE: u64 = 100;

    /// Four significant figures. `PRICE` has seven digits, so prices around it
    /// move in steps of `STEP`, a thousand raw units.
    const SIG_FIGS: u8 = 4;
    const PRICE: u64 = 5_000_000;
    const STEP: u64 = 1_000;
    /// A coin book divides `quantity * price` by 1e9, so this is large enough
    /// that a level near `PRICE` is worth whole quote units there, and small
    /// enough that the bare product fits a `u64` on a multicoin book.
    const QTY: u64 = 1_000_000_000;

    fun new_book(coin: bool, ctx: &mut TxContext): Book {
        if (coin) book::empty(ctx) else book::empty_multicoin(ctx)
    }

    fun order(
        book: &Book,
        account: address,
        order_type: u8,
        price: u64,
        is_bid: bool,
        market_order: bool,
    ): OrderInfo {
        order_info::new(
            object::id_from_address(@0xB00C),
            object::id_from_address(account),
            OWNER,
            order_type,
            constants::self_matching_allowed(),
            price,
            QTY,
            is_bid,
            0,
            0,
            0,
            EXPIRE,
            market_order,
            0,
            book.price_scaling(),
        )
    }

    /// Submit a limit order at time zero, held to `sig_figs`.
    fun submit(
        book: &mut Book,
        account: address,
        order_type: u8,
        price: u64,
        is_bid: bool,
        sig_figs: u8,
    ): OrderInfo {
        let mut info = order(book, account, order_type, price, is_bid, false);
        book.create_order(&mut info, sig_figs, 0);

        info
    }

    fun rest(book: &mut Book, price: u64, is_bid: bool, sig_figs: u8): u128 {
        let info = submit(book, MAKER, constants::no_restriction(), price, is_bid, sig_figs);
        assert!(info.order_inserted());

        info.order_id()
    }

    /// A market order as the pools build one: immediate-or-cancel, flagged as a
    /// market order, and carrying the sentinel price for its side.
    fun market(book: &mut Book, is_bid: bool, sig_figs: u8): OrderInfo {
        let price = if (is_bid) constants::max_price() else constants::min_price();
        let mut info = order(book, TAKER, constants::immediate_or_cancel(), price, is_bid, true);
        book.create_order(&mut info, sig_figs, 0);

        info
    }

    // === Limit orders are held to the precision ===

    fun prices_within_the_precision_rest(coin: bool) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, test.ctx());

        let bid = rest(&mut book, PRICE - STEP, true, SIG_FIGS);
        let ask = rest(&mut book, PRICE + STEP, false, SIG_FIGS);
        assert_eq!(book.get_order(bid).price(), PRICE - STEP);
        assert_eq!(book.get_order(ask).price(), PRICE + STEP);

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun prices_within_the_precision_rest_coin() { prices_within_the_precision_rest(true) }

    #[test]
    fun prices_within_the_precision_rest_multicoin() { prices_within_the_precision_rest(false) }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// One raw unit above a four-figure price is a seven-figure price.
    fun a_bid_one_unit_past_the_precision_is_rejected_coin() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, test.ctx());

        submit(&mut book, MAKER, constants::no_restriction(), PRICE + 1, true, SIG_FIGS);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun a_bid_one_unit_past_the_precision_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());

        submit(&mut book, MAKER, constants::no_restriction(), PRICE + 1, true, SIG_FIGS);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// Half a step is a fifth figure.
    fun an_ask_with_one_figure_too_many_is_rejected_coin() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, test.ctx());

        submit(&mut book, MAKER, constants::no_restriction(), PRICE + STEP / 2, false, SIG_FIGS);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    fun an_ask_with_one_figure_too_many_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());

        submit(&mut book, MAKER, constants::no_restriction(), PRICE + STEP / 2, false, SIG_FIGS);

        abort 0
    }

    #[test]
    /// The step is a fraction of the price, not a fixed amount: the same four
    /// figures allow steps of 1 below 10,000, of 10 below 100,000, and of a
    /// million at ten digits. Checked through `validate_inputs`, which is all a
    /// price has to pass.
    fun the_step_follows_the_price() {
        let mut test = begin(OWNER);
        let book = new_book(false, test.ctx());

        vector[1, 7, 999, 9_999, 12_340, 99_990, 1_234_000, 5_001_000, 1_234_000_000].do!(|price| {
            order(&book, MAKER, constants::no_restriction(), price, true, false).validate_inputs(
                SIG_FIGS,
                0,
            );
        });

        book.drop_for_testing();
        test.end();
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// The same step of 10 that `PRICE + 10` fails at seven digits is exactly
    /// what a five-digit price is allowed, and one unit is not.
    fun a_short_price_is_held_to_its_own_step() {
        let mut test = begin(OWNER);
        let book = new_book(false, test.ctx());

        order(&book, MAKER, constants::no_restriction(), 12_345, true, false).validate_inputs(
            SIG_FIGS,
            0,
        );

        abort 0
    }

    #[test]
    /// Nineteen figures is every digit a price can have, so it refuses nothing:
    /// awkward primes rest, and `MAX_PRICE` itself validates. (A whole `QTY` at
    /// `MAX_PRICE` is worth more quote than a book can hold, so that one is
    /// validated rather than rested.)
    fun full_precision_admits_every_price() {
        let mut test = begin(OWNER);
        let full = constants::max_price_sig_figs();

        vector[true, false].do!(|coin| {
            let mut book = new_book(coin, test.ctx());
            rest(&mut book, 3, true, full);
            rest(&mut book, 7, false, full);
            rest(&mut book, 1_000_003, false, full);
            order(
                &book,
                MAKER,
                constants::no_restriction(),
                constants::max_price(),
                false,
                false,
            ).validate_inputs(full, 0);
            book.drop_for_testing();
        });

        test.end();
    }

    #[test, expected_failure(abort_code = order_info::EOrderInvalidPrice)]
    /// A price past `MAX_PRICE` is out of range before it is too precise, and
    /// says so: the range is checked first.
    fun a_price_out_of_range_reports_the_range() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());

        submit(
            &mut book,
            MAKER,
            constants::no_restriction(),
            constants::max_u64(),
            true,
            SIG_FIGS,
        );

        abort 0
    }

    // === An order that can rest is held to it even when it does not ===

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// A good-till-cancelled bid priced through the ask would fill in full and
    /// never rest. It is refused all the same: whether it rests depends on the
    /// book, and the check does not.
    fun an_imprecise_crossing_limit_order_is_rejected() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());
        rest(&mut book, PRICE, false, SIG_FIGS);

        submit(&mut book, TAKER, constants::no_restriction(), PRICE + 1, true, SIG_FIGS);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceTooPrecise)]
    /// A post-only order does nothing but rest.
    fun an_imprecise_post_only_order_is_rejected() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, test.ctx());

        submit(&mut book, MAKER, constants::post_only(), PRICE - 1, true, SIG_FIGS);

        abort 0
    }

    // === Orders that never rest are exempt ===

    /// An immediate-or-cancel or fill-or-kill order of `order_type`, priced one
    /// raw unit through the best maker on each side: a seven-figure bound under
    /// a four-figure precision. Both go through and fill in full at the maker's
    /// price, and neither joins the book.
    fun a_taker_that_never_rests_ignores_the_precision(coin: bool, order_type: u8) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, test.ctx());

        rest(&mut book, PRICE + STEP, false, SIG_FIGS);
        let buy = submit(&mut book, TAKER, order_type, PRICE + STEP + 1, true, SIG_FIGS);
        assert!(!buy.order_inserted());
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(
            buy.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE + STEP, book.price_scaling()),
        );

        rest(&mut book, PRICE - STEP, true, SIG_FIGS);
        let sell = submit(&mut book, TAKER, order_type, PRICE - STEP - 1, false, SIG_FIGS);
        assert!(!sell.order_inserted());
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(
            sell.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE - STEP, book.price_scaling()),
        );

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun an_ioc_taker_ignores_the_precision_coin() {
        a_taker_that_never_rests_ignores_the_precision(true, constants::immediate_or_cancel())
    }

    #[test]
    fun an_ioc_taker_ignores_the_precision_multicoin() {
        a_taker_that_never_rests_ignores_the_precision(false, constants::immediate_or_cancel())
    }

    #[test]
    fun a_fok_taker_ignores_the_precision_coin() {
        a_taker_that_never_rests_ignores_the_precision(true, constants::fill_or_kill())
    }

    #[test]
    fun a_fok_taker_ignores_the_precision_multicoin() {
        a_taker_that_never_rests_ignores_the_precision(false, constants::fill_or_kill())
    }

    #[test]
    /// An immediate-or-cancel order that finds nothing to fill is cancelled, not
    /// rested: its off-precision price never reaches the book.
    fun an_unfilled_imprecise_ioc_order_leaves_nothing_on_the_book() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());
        rest(&mut book, PRICE + STEP, false, SIG_FIGS);

        let bid = submit(
            &mut book,
            TAKER,
            constants::immediate_or_cancel(),
            PRICE + 1,
            true,
            SIG_FIGS,
        );
        assert_eq!(bid.executed_quantity(), 0);
        assert_eq!(bid.status(), constants::canceled());
        assert!(!bid.order_inserted());

        book.drop_for_testing();
        test.end();
    }

    #[test, expected_failure(abort_code = order_info::EOrderInvalidPrice)]
    /// The exemption is from the precision only. The price range still applies.
    fun a_taker_that_never_rests_is_still_held_to_the_price_range() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, test.ctx());

        submit(
            &mut book,
            TAKER,
            constants::immediate_or_cancel(),
            constants::max_u64(),
            true,
            SIG_FIGS,
        );

        abort 0
    }

    // === Market orders are exempt ===

    /// Held to one significant figure, the coarsest precision there is, a market
    /// bid's sentinel `MAX_PRICE` would be refused as a limit price. (A market
    /// ask's `MIN_PRICE` is 1, a single figure.) Both market orders go through,
    /// and fill in full at the resting maker's price.
    fun market_orders_ignore_the_precision(coin: bool) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, test.ctx());
        assert!(!math::fits_sig_figs(constants::max_price(), 1));

        rest(&mut book, PRICE + STEP, false, SIG_FIGS);
        let buy = market(&mut book, true, 1);
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(
            buy.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE + STEP, book.price_scaling()),
        );

        rest(&mut book, PRICE - STEP, true, SIG_FIGS);
        let sell = market(&mut book, false, 1);
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(
            sell.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE - STEP, book.price_scaling()),
        );

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun market_orders_ignore_the_precision_coin() { market_orders_ignore_the_precision(true) }

    #[test]
    fun market_orders_ignore_the_precision_multicoin() { market_orders_ignore_the_precision(false) }

    // === Resting orders are not checked again ===

    /// An ask rests at a seven-figure price while the precision allows it. The
    /// precision then tightens to two figures. The ask is still on the book at
    /// its own price, and a taker priced to the new precision fills it there.
    fun a_resting_order_outlives_a_tighter_precision(coin: bool) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, test.ctx());
        let precise = PRICE + 1_234;

        let ask = rest(&mut book, precise, false, constants::max_price_sig_figs());

        let taker = submit(
            &mut book,
            TAKER,
            constants::no_restriction(),
            PRICE + 100 * STEP,
            true,
            2,
        );
        assert_eq!(taker.executed_quantity(), QTY);
        assert_eq!(
            taker.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, precise, book.price_scaling()),
        );
        let fills = taker.fills();
        assert_eq!(fills.length(), 1);
        assert_eq!(fills[0].maker_order_id(), ask);

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun a_resting_order_outlives_a_tighter_precision_coin() {
        a_resting_order_outlives_a_tighter_precision(true)
    }

    #[test]
    fun a_resting_order_outlives_a_tighter_precision_multicoin() {
        a_resting_order_outlives_a_tighter_precision(false)
    }
}
