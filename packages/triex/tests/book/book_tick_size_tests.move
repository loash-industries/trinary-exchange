/// A book's tick size is the grid its limit prices sit on.
///
/// The tick is chosen when the book is built and never changes. Every limit
/// order's price must be a whole multiple of it, for makers and takers alike. A
/// market order is exempt: it carries a sentinel price and fills at each maker's
/// price, which is on the grid already. A tick has to be a power of ten no larger
/// than `MAX_PRICE`, and a tick of 1 admits every price.
///
/// Both pool kinds share the one check, so each case runs on the coin book and on
/// the multicoin book.
#[test_only]
module triex::book_tick_size_tests {
    use std::unit_test::assert_eq;
    use sui::test_scenario::begin;
    use triex::{book::{Self, Book}, constants, math, order_info::{Self, OrderInfo}};

    const OWNER: address = @0x1;
    const MAKER: address = @0xACC7;
    const TAKER: address = @0x7A4E;

    const EXPIRE: u64 = 100;

    /// One grid for both books. A coin book divides `quantity * price` by 1e9, so
    /// `QTY` is large enough that a level near `PRICE` is worth whole quote units
    /// there, and small enough that the bare product fits a `u64` on a multicoin
    /// book.
    const TICK: u64 = 1_000;
    const PRICE: u64 = 5_000;
    const QTY: u64 = 1_000_000_000;

    /// The largest tick there is: 10^18. The next power of ten still fits a `u64`
    /// but is past `MAX_PRICE`.
    const MAX_TICK: u64 = 1_000_000_000_000_000_000;

    fun new_book(coin: bool, tick_size: u64, ctx: &mut TxContext): Book {
        if (coin) book::empty(tick_size, ctx) else book::empty_multicoin(tick_size, ctx)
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

    /// Submit a limit order from the maker at time zero.
    fun submit(book: &mut Book, order_type: u8, price: u64, is_bid: bool): OrderInfo {
        let mut info = order(book, MAKER, order_type, price, is_bid, false);
        book.create_order(&mut info, 0);

        info
    }

    fun rest(book: &mut Book, price: u64, is_bid: bool): u128 {
        let info = submit(book, constants::no_restriction(), price, is_bid);
        assert!(info.order_inserted());

        info.order_id()
    }

    /// A market order as the pools build one: immediate-or-cancel, flagged as a
    /// market order, and carrying the sentinel price for its side.
    fun market(book: &mut Book, is_bid: bool): OrderInfo {
        let price = if (is_bid) constants::max_price() else constants::min_price();
        let mut info = order(book, TAKER, constants::immediate_or_cancel(), price, is_bid, true);
        book.create_order(&mut info, 0);

        info
    }

    // === Which ticks a book can be built with ===

    #[test]
    fun every_power_of_ten_up_to_max_price_is_a_valid_tick() {
        let mut test = begin(OWNER);

        let mut tick = 1;
        while (tick <= MAX_TICK) {
            let coin = new_book(true, tick, test.ctx());
            let multicoin = new_book(false, tick, test.ctx());
            assert_eq!(coin.tick_size(), tick);
            assert_eq!(multicoin.tick_size(), tick);
            coin.drop_for_testing();
            multicoin.drop_for_testing();
            tick = tick * 10;
        };

        test.end();
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    /// Zero is on no grid, and would divide by zero on every limit order.
    fun a_zero_tick_is_rejected_coin() {
        let mut test = begin(OWNER);
        let _book = new_book(true, 0, test.ctx());

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    fun a_zero_tick_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let _book = new_book(false, 0, test.ctx());

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    /// A round number, but not a power of ten.
    fun a_tick_that_is_not_a_power_of_ten_is_rejected_coin() {
        let mut test = begin(OWNER);
        let _book = new_book(true, 500, test.ctx());

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    fun a_tick_that_is_not_a_power_of_ten_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let _book = new_book(false, 3, test.ctx());

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    /// 10^19 is a power of ten a `u64` can hold, but no price up to `MAX_PRICE`
    /// is a multiple of it, so the book could never take a limit order.
    fun a_tick_above_max_price_is_rejected_coin() {
        let mut test = begin(OWNER);
        let _book = new_book(true, MAX_TICK * 10, test.ctx());

        abort 0
    }

    #[test, expected_failure(abort_code = book::EInvalidTickSize)]
    fun a_tick_above_max_price_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let _book = new_book(false, MAX_TICK * 10, test.ctx());

        abort 0
    }

    // === Limit orders sit on the grid ===

    fun on_tick_orders_rest(coin: bool) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, TICK, test.ctx());

        let bid = rest(&mut book, PRICE - TICK, true);
        let ask = rest(&mut book, PRICE + TICK, false);
        assert_eq!(book.get_order(bid).price(), PRICE - TICK);
        assert_eq!(book.get_order(ask).price(), PRICE + TICK);

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun on_tick_orders_rest_coin() { on_tick_orders_rest(true) }

    #[test]
    fun on_tick_orders_rest_multicoin() { on_tick_orders_rest(false) }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_bid_one_above_a_tick_is_rejected_coin() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, TICK, test.ctx());

        submit(&mut book, constants::no_restriction(), PRICE + 1, true);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun a_bid_one_above_a_tick_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, TICK, test.ctx());

        submit(&mut book, constants::no_restriction(), PRICE + 1, true);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun an_ask_one_below_a_tick_is_rejected_coin() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, TICK, test.ctx());

        submit(&mut book, constants::no_restriction(), PRICE - 1, false);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun an_ask_one_below_a_tick_is_rejected_multicoin() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, TICK, test.ctx());

        submit(&mut book, constants::no_restriction(), PRICE - 1, false);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    /// The grid starts at one tick, not at `MIN_PRICE`: a positive price smaller
    /// than the tick is a multiple of nothing.
    fun a_price_below_the_first_tick_is_rejected() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, TICK, test.ctx());

        submit(&mut book, constants::no_restriction(), TICK - 1, false);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    /// Each book judges a price by its own tick: `PRICE` is on the `TICK` grid and
    /// off the one ten times coarser.
    fun a_price_on_a_finer_grid_is_off_a_coarser_one() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, TICK * 10, test.ctx());

        submit(&mut book, constants::no_restriction(), PRICE, true);

        abort 0
    }

    #[test]
    /// The unit grid: the coarsest and the finest prices, and two primes between.
    fun a_tick_of_one_admits_every_price() {
        let mut test = begin(OWNER);

        vector[true, false].do!(|coin| {
            let mut book = new_book(coin, 1, test.ctx());
            rest(&mut book, 3, true);
            rest(&mut book, 7, false);
            rest(&mut book, 1_000_003, false);
            book.drop_for_testing();
        });

        // `MIN_PRICE` and `MAX_PRICE` themselves. `QTY` at `MAX_PRICE` is worth more
        // quote than a book can hold, so that one is validated rather than rested.
        let mut multicoin = new_book(false, 1, test.ctx());
        rest(&mut multicoin, constants::min_price(), true);
        order(
            &multicoin,
            MAKER,
            constants::no_restriction(),
            constants::max_price(),
            false,
            false,
        ).validate_inputs(multicoin.tick_size(), 0);
        multicoin.drop_for_testing();

        test.end();
    }

    // === Takers are held to the grid too ===

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    /// An immediate-or-cancel order priced through the book never rests, and is
    /// still a limit order with a limit price.
    fun an_off_tick_ioc_taker_is_rejected() {
        let mut test = begin(OWNER);
        let mut book = new_book(false, TICK, test.ctx());
        rest(&mut book, PRICE, false);

        submit(&mut book, constants::immediate_or_cancel(), PRICE + 1, true);

        abort 0
    }

    #[test, expected_failure(abort_code = order_info::EOrderPriceNotOnTick)]
    fun an_off_tick_fok_taker_is_rejected() {
        let mut test = begin(OWNER);
        let mut book = new_book(true, TICK, test.ctx());
        rest(&mut book, PRICE, true);

        submit(&mut book, constants::fill_or_kill(), PRICE - 1, false);

        abort 0
    }

    // === Market orders are exempt ===

    /// Neither sentinel price is a multiple of `TICK`, and both market orders go
    /// through — filling in full at the resting maker's on-grid price.
    fun market_orders_ignore_the_grid(coin: bool) {
        let mut test = begin(OWNER);
        let mut book = new_book(coin, TICK, test.ctx());
        assert!(constants::max_price() % TICK != 0);
        assert!(constants::min_price() % TICK != 0);

        rest(&mut book, PRICE + TICK, false);
        let buy = market(&mut book, true);
        assert_eq!(buy.executed_quantity(), QTY);
        assert_eq!(
            buy.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE + TICK, book.price_scaling()),
        );

        rest(&mut book, PRICE - TICK, true);
        let sell = market(&mut book, false);
        assert_eq!(sell.executed_quantity(), QTY);
        assert_eq!(
            sell.cumulative_quote_quantity(),
            math::qty_to_quote(QTY, PRICE - TICK, book.price_scaling()),
        );

        book.drop_for_testing();
        test.end();
    }

    #[test]
    fun market_orders_ignore_the_grid_coin() { market_orders_ignore_the_grid(true) }

    #[test]
    fun market_orders_ignore_the_grid_multicoin() { market_orders_ignore_the_grid(false) }
}
