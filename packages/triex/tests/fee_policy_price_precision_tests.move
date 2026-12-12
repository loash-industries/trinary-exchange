/// A fee class carries the price precision of its pools: the most significant
/// figures a limit price may have.
///
/// These pin the policy side. A class is created with a precision that is live
/// at once. `update_class_price_sig_figs` changes it for the next epoch, never
/// the running one. It shares the class's one staging clock with the ladder and
/// the cancel retention, and staging any of them leaves the others exactly as
/// they were, pending changes included. What the precision does to an order is
/// pinned in `book_price_precision_tests` and on the two pool kinds.
#[test_only]
module triex::fee_policy_price_precision_tests {
    use std::unit_test::{assert_eq, destroy};
    use sui::{event, test_scenario::{Scenario, begin, end}};
    use triex::{
        constants,
        fee_policy::{Self, FeePolicy, ClassPriceSigFigsUpdated},
        registry::{Self, TriexAdminCap},
        trading_account_tests::USDC
    };

    const OWNER: address = @0x1;
    const CLASS: u16 = 1;
    const MISSING: u16 = 99;

    const TAKER: u64 = 11_000_000;
    const MAKER: u64 = 9_000_000;
    const RETENTION: u64 = 2_000;

    fun new_policy(test: &mut Scenario): (FeePolicy, TriexAdminCap) {
        (
            fee_policy::create_for_testing(test.ctx()),
            registry::get_admin_cap_for_testing(test.ctx()),
        )
    }

    fun create(policy: &mut FeePolicy, sig_figs: u8, cap: &TriexAdminCap, test: &mut Scenario) {
        policy.create_class<USDC>(
            CLASS,
            vector[0],
            vector[TAKER],
            vector[MAKER],
            RETENTION,
            sig_figs,
            cap,
            test.ctx(),
        );
    }

    /// Re-price the class, leaving its precision to itself.
    fun reprice(
        policy: &mut FeePolicy,
        taker: u64,
        retention: u64,
        cap: &TriexAdminCap,
        test: &mut Scenario,
    ) {
        policy.update_class(
            CLASS,
            vector[0],
            vector[taker],
            vector[MAKER],
            retention,
            cap,
            test.ctx(),
        );
    }

    /// (taker rate, cancel retention, price precision) an order placed in `epoch`
    /// resolves.
    fun placement(policy: &FeePolicy, epoch: u64): (u64, u64, u8) {
        let (_, taker, _, retention, sig_figs) = policy.resolve_for_placement(CLASS, 0, epoch);

        (taker, retention, sig_figs)
    }

    /// The last `ClassPriceSigFigsUpdated` this transaction emitted.
    fun last_update(): (u16, u8, u64) {
        let updates = event::events_by_type<ClassPriceSigFigsUpdated>();

        updates[updates.length() - 1].class_price_sig_figs_updated_parts()
    }

    // === Creation ===

    #[test]
    /// A new class has nobody trading in it, so its precision is live at once,
    /// and announced with the epoch it was created in.
    fun a_new_class_is_held_to_its_precision_at_once() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        let epoch = test.ctx().epoch();

        create(&mut policy, 4, &cap, &mut test);

        assert_eq!(policy.price_sig_figs(CLASS, epoch), 4);
        assert_eq!(policy.price_sig_figs(CLASS, epoch + 1), 4);
        let (_, _, sig_figs) = placement(&policy, epoch);
        assert_eq!(sig_figs, 4);

        let (class_id, announced, effective_epoch) = last_update();
        assert_eq!(class_id, CLASS);
        assert_eq!(announced, 4);
        assert_eq!(effective_epoch, epoch);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test]
    /// Three figures is the coarsest precision a class may have, and nineteen,
    /// every digit a price can have, is the finest.
    fun the_narrowest_and_widest_precisions_are_accepted() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        let epoch = test.ctx().epoch();

        assert_eq!(constants::min_price_sig_figs(), 3);
        create(&mut policy, constants::min_price_sig_figs(), &cap, &mut test);
        assert_eq!(policy.price_sig_figs(CLASS, epoch), 3);

        policy.update_class_price_sig_figs(
            CLASS,
            constants::max_price_sig_figs(),
            &cap,
            test.ctx(),
        );
        assert_eq!(policy.price_sig_figs(CLASS, epoch + 1), 19);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    /// No figures at all would admit no price but zero.
    fun a_class_cannot_be_created_with_zero_figures() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 0, &cap, &mut test);
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    /// One figure under the floor: two figures would hold prices to steps of
    /// 1% to 10%.
    fun a_class_cannot_be_created_below_the_floor() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, constants::min_price_sig_figs() - 1, &cap, &mut test);
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    /// A price has at most nineteen digits; twenty is not a precision.
    fun a_class_cannot_be_created_with_twenty_figures() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 20, &cap, &mut test);
        abort 0
    }

    // === Changing it ===

    #[test]
    /// The running epoch keeps the precision it started with. The change is
    /// announced with the epoch it lands in, and is the running value once that
    /// epoch arrives.
    fun a_precision_change_is_staged_for_the_next_epoch() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        let epoch = test.ctx().epoch();

        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());

        assert_eq!(policy.price_sig_figs(CLASS, epoch), 5);
        assert_eq!(policy.price_sig_figs(CLASS, epoch + 1), 3);
        let (_, _, now) = placement(&policy, epoch);
        let (_, _, next) = placement(&policy, epoch + 1);
        assert_eq!(now, 5);
        assert_eq!(next, 3);

        let (class_id, announced, effective_epoch) = last_update();
        assert_eq!(class_id, CLASS);
        assert_eq!(announced, 3);
        assert_eq!(effective_epoch, epoch + 1);

        test.next_epoch(OWNER);
        assert_eq!(policy.price_sig_figs(CLASS, test.ctx().epoch()), 3);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test]
    /// A pending change can be corrected before it lands; the last one wins.
    fun restaging_replaces_the_pending_precision() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        let epoch = test.ctx().epoch();

        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());
        policy.update_class_price_sig_figs(CLASS, 4, &cap, test.ctx());

        assert_eq!(policy.price_sig_figs(CLASS, epoch), 5);
        assert_eq!(policy.price_sig_figs(CLASS, epoch + 1), 4);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    fun a_class_cannot_be_changed_to_zero_figures() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        policy.update_class_price_sig_figs(CLASS, 0, &cap, test.ctx());
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    fun a_class_cannot_be_changed_to_below_the_floor() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        policy.update_class_price_sig_figs(
            CLASS,
            constants::min_price_sig_figs() - 1,
            &cap,
            test.ctx(),
        );
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EInvalidPriceSigFigs)]
    fun a_class_cannot_be_changed_to_twenty_figures() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        policy.update_class_price_sig_figs(CLASS, 20, &cap, test.ctx());
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EClassDoesNotExist)]
    fun changing_the_precision_of_a_missing_class_aborts() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        policy.update_class_price_sig_figs(MISSING, 4, &cap, test.ctx());
        abort 0
    }

    #[test, expected_failure(abort_code = fee_policy::EClassDoesNotExist)]
    fun reading_the_precision_of_a_missing_class_aborts() {
        let mut test = begin(OWNER);
        let (policy, _cap) = new_policy(&mut test);
        policy.price_sig_figs(MISSING, 0);
        abort 0
    }

    // === One clock, three values ===

    #[test]
    /// A precision change staged after a re-pricing in the same epoch leaves the
    /// pending ladder and retention pending, for the same boundary.
    fun staging_a_precision_keeps_a_pending_repricing() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        let epoch = test.ctx().epoch();

        reprice(&mut policy, 2 * TAKER, 5_000, &cap, &mut test);
        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());

        let (taker, retention, sig_figs) = placement(&policy, epoch);
        assert_eq!(taker, TAKER);
        assert_eq!(retention, RETENTION);
        assert_eq!(sig_figs, 5);
        let (taker, retention, sig_figs) = placement(&policy, epoch + 1);
        assert_eq!(taker, 2 * TAKER);
        assert_eq!(retention, 5_000);
        assert_eq!(sig_figs, 3);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test]
    /// And the other way round: a re-pricing staged after a precision change in
    /// the same epoch leaves the pending precision pending.
    fun repricing_keeps_a_pending_precision() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);
        let epoch = test.ctx().epoch();

        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());
        reprice(&mut policy, 2 * TAKER, 5_000, &cap, &mut test);

        let (taker, retention, sig_figs) = placement(&policy, epoch);
        assert_eq!(taker, TAKER);
        assert_eq!(retention, RETENTION);
        assert_eq!(sig_figs, 5);
        let (taker, retention, sig_figs) = placement(&policy, epoch + 1);
        assert_eq!(taker, 2 * TAKER);
        assert_eq!(retention, 5_000);
        assert_eq!(sig_figs, 3);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test]
    /// A precision that has come due is the running one, and stays so when the
    /// class is re-priced afterwards: the re-pricing opens a new staging window,
    /// and must carry the landed precision into the present, not drop back to
    /// the one before it.
    fun a_landed_precision_survives_a_later_repricing() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);

        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());
        test.next_epoch(OWNER);
        let epoch = test.ctx().epoch();
        reprice(&mut policy, 2 * TAKER, 5_000, &cap, &mut test);

        let (taker, _, sig_figs) = placement(&policy, epoch);
        assert_eq!(taker, TAKER);
        assert_eq!(sig_figs, 3);
        let (taker, _, sig_figs) = placement(&policy, epoch + 1);
        assert_eq!(taker, 2 * TAKER);
        assert_eq!(sig_figs, 3);

        destroy(cap);
        destroy(policy);
        end(test);
    }

    #[test]
    /// The same, mirrored: a landed re-pricing survives a later precision change.
    fun a_landed_repricing_survives_a_later_precision_change() {
        let mut test = begin(OWNER);
        let (mut policy, cap) = new_policy(&mut test);
        create(&mut policy, 5, &cap, &mut test);

        reprice(&mut policy, 2 * TAKER, 5_000, &cap, &mut test);
        test.next_epoch(OWNER);
        let epoch = test.ctx().epoch();
        policy.update_class_price_sig_figs(CLASS, 3, &cap, test.ctx());

        let (taker, retention, sig_figs) = placement(&policy, epoch);
        assert_eq!(taker, 2 * TAKER);
        assert_eq!(retention, 5_000);
        assert_eq!(sig_figs, 5);
        let (taker, retention, sig_figs) = placement(&policy, epoch + 1);
        assert_eq!(taker, 2 * TAKER);
        assert_eq!(retention, 5_000);
        assert_eq!(sig_figs, 3);

        destroy(cap);
        destroy(policy);
        end(test);
    }
}
