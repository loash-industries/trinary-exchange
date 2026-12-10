module triex::math {
    /// scaling setting for float
    const FLOAT_SCALING: u64 = 1_000_000_000;
    const FLOAT_SCALING_U128: u128 = 1_000_000_000;
    const MAX_U64: u128 = 0xFFFFFFFFFFFFFFFF;
    /// `10^0` to `10^19`, every power of ten a `u64` holds. `fits_sig_figs` runs
    /// on every limit order, and reading the power here is several times cheaper
    /// than computing it.
    const POW10: vector<u64> = vector[
        1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
        10_000_000_000, 100_000_000_000, 1_000_000_000_000, 10_000_000_000_000, 100_000_000_000_000,
        1_000_000_000_000_000, 10_000_000_000_000_000, 100_000_000_000_000_000,
        1_000_000_000_000_000_000, 10_000_000_000_000_000_000,
    ];

    /// Error codes
    const EInvalidPrecision: u64 = 0;
    const EOverflow: u64 = 1;

    /// Convert a base quantity to a raw quote quantity using pool-specific price scaling.
    ///
    /// - Normal pools (price_scaling = FLOAT_SCALING): equivalent to mul(base_qty, price),
    ///   i.e. base_qty × price / FLOAT_SCALING.
    /// - Multicoin pools (price_scaling = 1): direct product base_qty × price with no
    ///   division, since the price is already encoded as human_price × QUOTE_UNIT.
    public fun qty_to_quote(base_qty: u64, price: u64, price_scaling: u64): u64 {
        if (price_scaling == FLOAT_SCALING) {
            mul(base_qty, price)
        } else {
            let result = (base_qty as u128) * (price as u128);
            assert!(result <= MAX_U64, EOverflow);
            result as u64
        }
    }

    /// Whether `qty_to_quote` can represent `base_qty` at `price`: true exactly
    /// when that call returns, false exactly when it aborts with `EOverflow`.
    ///
    /// `qty_to_quote` asserts that its result fits in a `u64`, which is right for
    /// a conversion and the wrong shape for a check. A caller that wants to
    /// *reject* an unrepresentable order has to ask the question without
    /// aborting, so it can answer with an error of its own. The intermediate is at
    /// most (2^64-1)^2 < 2^128, so this is total over the whole `u64` domain.
    public fun qty_to_quote_fits(base_qty: u64, price: u64, price_scaling: u64): bool {
        let product = (base_qty as u128) * (price as u128);
        let quote = if (price_scaling == FLOAT_SCALING) {
            product / FLOAT_SCALING_U128
        } else {
            product
        };

        quote <= MAX_U64
    }

    /// Convert a raw quote quantity to a base quantity using pool-specific price scaling.
    /// Inverse of qty_to_quote: base = quote × price_scaling / price.
    ///
    /// Truncates toward zero (buyer-conservative): the caller cannot acquire more base
    /// than the quote strictly covers. Any unspent quote remainder stays with the taker.
    ///
    /// - Normal pools (price_scaling = FLOAT_SCALING): equivalent to div(quote_qty, price).
    /// - Multicoin pools (price_scaling = 1): integer division quote_qty / price.
    public fun quote_to_qty(quote_qty: u64, price: u64, price_scaling: u64): u64 {
        if (price_scaling == FLOAT_SCALING) {
            div(quote_qty, price)
        } else {
            quote_qty / price
        }
    }

    /// `quote_to_qty`, clamped to `cap`, and total over the whole `u64` domain.
    ///
    /// Use this wherever the result is about to be bounded by something anyway —
    /// a book level's remaining size, say. `quote_to_qty` scales the dividend by
    /// FLOAT_SCALING and asserts the quotient fits in `u64`, which means a caller
    /// writing `quote_to_qty(..).min(cap)` never gets to apply its cap: the
    /// intermediate has to exist as a `u64` first, and against a price near
    /// MIN_PRICE it does not. A level resting at price 1 would abort every quote
    /// above ~1.8e10 raw quote units on a conversion whose answer was only ever
    /// going to be `cap`.
    ///
    /// Taking the cap as an argument puts the clamp ahead of the downcast. The
    /// dividend is at most (2^64-1) * 1e9 < 2^128, so no `u64` input can overflow
    /// the intermediate, and the clamp guarantees the result fits. Rounding is
    /// identical to `quote_to_qty` — both floor — so this returns the same value
    /// wherever that one does not abort.
    public fun quote_to_qty_capped(quote_qty: u64, price: u64, price_scaling: u64, cap: u64): u64 {
        let qty = if (price_scaling == FLOAT_SCALING) {
            (quote_qty as u128) * FLOAT_SCALING_U128 / (price as u128)
        } else {
            (quote_qty as u128) / (price as u128)
        };

        qty.min(cap as u128) as u64
    }

    /// The smallest base quantity that converts to a non-zero raw quote amount at
    /// `price` — a minimum order size, derived from the price instead of configured.
    ///
    /// `qty_to_quote` floors, so a fill of fewer base units than this settles for
    /// zero quote: the taker would receive base without paying for it, and the
    /// maker's `filled_quantity` would advance uncompensated. An order below this
    /// bound can never produce a fill the matcher will accept, so placement rejects
    /// it rather than letting it rest as permanently unfillable dust. Deriving the
    /// bound from the order's own price is what makes it work for a base priced at
    /// 0.000000001 quote and one priced at 10 billion quote without anyone choosing a
    /// per-pool constant.
    ///
    /// Under multicoin scaling (`price_scaling == 1`) the conversion is a bare
    /// product, so any non-zero quantity already yields non-zero quote and the
    /// answer is 1 — the zero-quote case is specific to the coin pools' fixed-point
    /// division.
    public fun min_qty_for_nonzero_quote(price: u64, price_scaling: u64): u64 {
        // Unreachable for a resting order — `MIN_PRICE` is 1 — but the fixed-point
        // reciprocal below would divide by zero, so it is guarded rather than
        // assumed. Quantizing to 1 is the identity, matching the multicoin branch.
        if (price == 0) return 1;
        if (price_scaling == FLOAT_SCALING) {
            // ceil(FLOAT_SCALING / price): the reciprocal of the price, rounded up.
            div_round_up(1, price)
        } else {
            1
        }
    }

    /// Whether `value` can be written with at most `sig_figs` significant decimal
    /// digits: every digit after its first `sig_figs` is zero.
    ///
    /// This is a tick that scales with the value. A number of `d` digits is held
    /// to steps of `10^(d - sig_figs)`, so the step is always between
    /// `10^-sig_figs` and `10^-(sig_figs - 1)` of the value itself, whatever its
    /// magnitude. A value with no more than `sig_figs` digits always fits: its
    /// smallest step is the raw unit, and nothing is finer than that.
    ///
    /// `sig_figs` must be at most 19, and anything above aborts: `10^20` does not
    /// fit a `u64`, and 19 is already every digit a value below `10^19` can have.
    public fun fits_sig_figs(value: u64, sig_figs: u8): bool {
        let powers = POW10;
        let bound = powers[sig_figs as u64];
        let mut rest = value;
        while (rest >= bound) {
            if (rest % 10 != 0) return false;
            rest = rest / 10;
        };

        true
    }

    /// Multiply two floating numbers.
    /// This function will round down the result.
    public fun mul(x: u64, y: u64): u64 {
        let (_, result) = mul_internal(x, y);

        result
    }

    /// Multiply two floating numbers.
    /// This function will round up the result.
    public fun mul_round_up(x: u64, y: u64): u64 {
        let (is_round_down, result) = mul_internal(x, y);

        result + is_round_down
    }

    /// Divide two floating numbers.
    /// This function will round down the result.
    public fun div(x: u64, y: u64): u64 {
        let (_, result) = div_internal(x, y);

        result
    }

    /// Divide two floating numbers.
    /// This function will round up the result.
    public fun div_round_up(x: u64, y: u64): u64 {
        let (is_round_down, result) = div_internal(x, y);

        result + is_round_down
    }

    /// Computes the integer square root of a scaled u64 value, assuming the
    /// original value
    /// is scaled by precision. The result will be in the same floating-point
    /// representation.
    public fun sqrt(x: u64, precision: u64): u64 {
        assert!(precision <= FLOAT_SCALING, EInvalidPrecision);
        let multiplier = (FLOAT_SCALING / precision) as u128;
        let scaled_x: u128 = (x as u128) * multiplier * FLOAT_SCALING_U128;
        let sqrt_scaled_x: u128 = std::u128::sqrt(scaled_x);

        (sqrt_scaled_x / multiplier) as u64
    }

    public fun is_power_of_ten(n: u64): bool {
        let mut num = n;

        if (num < 1) {
            false
        } else {
            while (num % 10 == 0) {
                num = num / 10;
            };

            num == 1
        }
    }

    fun mul_internal(x: u64, y: u64): (u64, u64) {
        let x = x as u128;
        let y = y as u128;
        let round = if ((x * y) % FLOAT_SCALING_U128 == 0) 0 else 1;
        let result = x * y / FLOAT_SCALING_U128;
        assert!(result <= MAX_U64, EOverflow);

        (round, result as u64)
    }

    fun div_internal(x: u64, y: u64): (u64, u64) {
        let x = x as u128;
        let y = y as u128;
        let round = if ((x * FLOAT_SCALING_U128 % y) == 0) 0 else 1;
        let result = x * FLOAT_SCALING_U128 / y;
        assert!(result <= MAX_U64, EOverflow);

        (round, result as u64)
    }

    #[test]
    /// `quote_to_qty_capped` agrees with `quote_to_qty` wherever the latter is
    /// defined, clamps where it is asked to, and stays total where the latter
    /// aborts.
    fun test_quote_to_qty_capped() {
        let max_u64 = 0xFFFFFFFFFFFFFFFF;
        let max_price = ((1u128 << 63) - 1) as u64;
        let uncapped = max_u64;

        // Parity with the uncapped form in the ordinary range.
        assert!(
            quote_to_qty_capped(1_000_000_000, 2_000_000_000, FLOAT_SCALING, uncapped) ==
            quote_to_qty(1_000_000_000, 2_000_000_000, FLOAT_SCALING),
            0,
        );
        assert!(
            quote_to_qty_capped(1_000_000_000, 2_000_000_000, FLOAT_SCALING, uncapped) ==
            500_000_000,
            1,
        );

        // The cap binds when it is the smaller of the two.
        assert!(quote_to_qty_capped(1_000_000_000, 2_000_000_000, FLOAT_SCALING, 100) == 100, 2);

        // A level at MIN_PRICE: the uncapped form overflows here, this clamps.
        assert!(quote_to_qty_capped(max_u64, 1, FLOAT_SCALING, 7) == 7, 3);
        assert!(quote_to_qty_capped(max_u64, 1, FLOAT_SCALING, 0) == 0, 4);

        // A level at MAX_PRICE: the exact quotient, no clamp needed.
        assert!(
            quote_to_qty_capped(max_u64, max_price, FLOAT_SCALING, uncapped) == 2_000_000_000,
            5,
        );

        // Multicoin scaling is a plain division, capped the same way.
        assert!(quote_to_qty_capped(1_000, 7, 1, 999) == 142, 6);
        assert!(quote_to_qty_capped(1_000, 7, 1, 100) == 100, 7);
        assert!(quote_to_qty_capped(1_000, 7, 1, uncapped) == quote_to_qty(1_000, 7, 1), 8);

        // Nothing in, nothing out.
        assert!(quote_to_qty_capped(0, 1, FLOAT_SCALING, uncapped) == 0, 9);
    }

    #[test]
    /// `fits_sig_figs` draws a grid that scales with the value, admits anything
    /// shorter than the precision, and is total over the whole `u64` domain.
    fun test_fits_sig_figs() {
        // Four figures: steps of 1 up to 9,999, of 10 up to 99,990, and so on.
        assert!(fits_sig_figs(0, 4));
        assert!(fits_sig_figs(1, 4));
        assert!(fits_sig_figs(9_999, 4));
        assert!(fits_sig_figs(10_000, 4));
        assert!(!fits_sig_figs(10_001, 4));
        assert!(fits_sig_figs(10_010, 4));
        assert!(!fits_sig_figs(12_345, 4));
        assert!(fits_sig_figs(12_340, 4));
        assert!(fits_sig_figs(1_234_000, 4));
        assert!(!fits_sig_figs(1_234_500, 4));
        assert!(!fits_sig_figs(1_234_001, 4));

        // One figure: a single digit followed by zeros.
        assert!(fits_sig_figs(9, 1));
        assert!(fits_sig_figs(10, 1));
        assert!(!fits_sig_figs(11, 1));
        assert!(fits_sig_figs(7_000_000, 1));
        assert!(!fits_sig_figs(7_100_000, 1));

        // Nineteen admits every value below 10^19, which is every valid price:
        // `MAX_PRICE` is 9,223,372,036,854,775,807.
        let max_price = ((1u128 << 63) - 1) as u64;
        assert!(fits_sig_figs(max_price, 19));
        assert!(!fits_sig_figs(max_price, 18));

        // The table behind it is ten to the power of its index, all the way up.
        let powers = POW10;
        assert!(powers.length() == 20);
        let mut power = 1;
        let mut exponent = 0;
        while (exponent < powers.length()) {
            assert!(powers[exponent] == power);
            assert!(fits_sig_figs(power, 1));
            exponent = exponent + 1;
            if (exponent < powers.length()) power = power * 10;
        };

        // Twenty-digit values, past any price, still get an answer and no abort.
        let max_u64 = MAX_U64 as u64;
        assert!(!fits_sig_figs(max_u64, 19));
        assert!(!fits_sig_figs(max_u64, 1));
        assert!(fits_sig_figs(10_000_000_000_000_000_000, 1));
        assert!(fits_sig_figs(10_000_000_000_000_000_000, 19));
    }

    #[test]
    /// Test sqrt function
    fun test_sqrt() {
        let scaling = 1_000_000;
        let precision_6 = 1_000_000;
        let precision_9 = 1_000_000_000;

        assert!(sqrt(0, precision_6) == 0, 0);
        assert!(sqrt(1 * scaling, precision_6) == 1 * scaling, 0);
        assert!(sqrt(2 * scaling, precision_6) == 1_414_213, 0);
        assert!(sqrt(25 * scaling, precision_6) == 5 * scaling, 0);
        assert!(sqrt(59 * scaling, precision_6) == 7_681_145, 0);
        assert!(sqrt(100_000 * scaling, precision_6) == 316_227_766, 0);
        assert!(sqrt(300_000 * scaling, precision_6) == 547_722_557, 0);
        assert!(sqrt(100_000_000, precision_6) == 10_000_000, 0);

        assert!(sqrt(0, precision_9) == 0, 0);
        assert!(sqrt(1_000 * scaling, precision_9) == 1_000 * scaling, 0);
        assert!(sqrt(2_000 * scaling, precision_9) == 1_414_213_562, 0);
        assert!(sqrt(2_250 * scaling, precision_9) == 1_500 * scaling, 0);
        assert!(sqrt(25_000 * scaling, precision_9) == 5_000 * scaling, 0);
        assert!(sqrt(59_000 * scaling, precision_9) == 7_681_145_747, 0);
        assert!(sqrt(100_000_000 * scaling, precision_9) == 316_227_766_016, 0);
        assert!(sqrt(300_000_000 * scaling, precision_9) == 547_722_557_505, 0);
        assert!(sqrt(100_000_000_000, precision_9) == 10_000_000_000, 0);
    }

    #[test]
    /// Test is_power_of_ten function
    fun test_is_power_of_ten() {
        assert!(is_power_of_ten(1), 0);
        assert!(is_power_of_ten(10), 0);
        assert!(is_power_of_ten(100), 0);
        assert!(is_power_of_ten(1000), 0);
        assert!(is_power_of_ten(10000), 0);
        assert!(is_power_of_ten(100000), 0);
        assert!(!is_power_of_ten(0), 0);
        assert!(!is_power_of_ten(2), 0);
        assert!(!is_power_of_ten(3), 0);
        assert!(!is_power_of_ten(20), 0);
        assert!(!is_power_of_ten(1001), 0);
    }
}
