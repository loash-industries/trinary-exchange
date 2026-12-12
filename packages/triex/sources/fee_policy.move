/// Fee policy module holds every fee schedule on the exchange in one shared
/// object, read (immutably) by every trade. Pools store a 2-byte class id and
/// nothing else; a class is any pricing group — "standard CRED-quoted pools",
/// "multicoin pools", or a single negotiated market-maker deal, which is just a
/// class with one pool in it.
///
/// INVARIANT: only the admin ever writes `FeePolicy`. Admin writes are rare by
/// design — pricing at epoch cadence, and the emergency halt — and no function
/// a user can call takes it `&mut`. Immutable reads of a shared object commute,
/// so arbitrarily many trades read this object in parallel, but a user-reachable
/// write would let any sender serialize every trade on the exchange behind
/// their own transaction. That is why the one piece of fee configuration users
/// do write — where a hub's operator share is paid — lives in a separate
/// shared object, `OperatorPayouts`, which no order reads. Pool creation reads
/// immutably.
///
/// What Move cannot prevent: Sui lets any transaction declare a shared input
/// mutable even if it only passes it to functions taking `&FeePolicy`, and
/// schedules that transaction as a write. A sender willing to keep paying for
/// it can still crowd this object, and with it all trading, at the cost of gas
/// on every such transaction. Removing that exposure would mean taking the
/// shared read off the trading path altogether (a per-pool copy of the
/// schedule, or frozen epoch snapshots); see TRIEX-149.
///
/// Nothing here can re-price a live pool without notice. There are exactly two
/// ways a pool's pricing changes, and both are announced on-chain at least one
/// epoch boundary before they can take effect:
///
/// - **Its class is re-priced.** `update_class` writes `next` (the ladder and
///   the cancel retention together) with `effective_epoch = now + 1`, and reads
///   pick `next` once its epoch arrives. This lands exactly on the boundary, for
///   every pool of the class, with no per-pool promotion machinery.
/// - **It is moved to another class.** `stage_pool_fee_class` records the move
///   here, and the pool's `apply_pool_fee_class` can only carry it out once the
///   staged epoch has arrived. The pool keeps a single class id and reads
///   nothing extra on the trading path, so the move lands when the admin applies
///   it rather than on the boundary itself — never earlier than announced.
///
/// A class that is *created* is live immediately: it has no pools, so there is
/// nobody to surprise, and a pool can only reach it through one of the two
/// staged routes above (or by being born into a default class).
///
/// Rates are capped at `MAX_TAKER_FEE` / `MAX_MAKER_FEE`, which bounds what any
/// of the above can ever charge.
///
/// A class also carries its pools' **price precision**: the most significant
/// figures a price may have to rest on the book. It is not a fee, but it is a
/// rule every order that can rest on the class is held to (one that cannot, an
/// IOC, FOK or market order, is exempt), read in the same borrow as the rates,
/// and it changes the same way: `update_class_price_sig_figs` stages it for the
/// next epoch, on the class's one clock. See `ClassSchedule`.
///
/// Because every order on every pool already reads this object, it is also
/// where the exchange-wide halt lives: `halt_trading` flips one flag and the
/// next order, swap or permissionless pool creation anywhere aborts, with no
/// per-pool step. See `halt_trading` for what a halt does and does not stop.
///
/// For the same reason it carries the version gate. `allowed_versions` names
/// the package versions allowed to take on new exposure, to write this object,
/// and to create, trade from or mint caps for a `TradingAccount`, so
/// `disable_version` takes all of that away from a version in one transaction,
/// on every pool and every account at once. Deposits to and withdrawals from
/// an account are deliberately outside it: they must not queue behind this
/// object. See `disable_version` for what it reaches and what it leaves.
module triex::fee_policy {
    use std::type_name::{Self, TypeName};
    use sui::{
        address,
        dynamic_field as df,
        event,
        package::{Self, UpgradeCap},
        table::{Self, Table},
        vec_set::{Self, VecSet}
    };
    use triex::{constants, fee_schedule::{Self, FeeSchedule}, registry::{Registry, TriexAdminCap}};

    // === Errors ===
    const EClassAlreadyExists: u64 = 0;
    const EClassDoesNotExist: u64 = 1;
    const EInvalidCancelRetention: u64 = 2;
    const ENoDefaultClassForQuote: u64 = 3;
    const EClassQuoteMismatch: u64 = 4;
    const EDuplicateGenesisClass: u64 = 5;
    const EInvalidQuoteUnit: u64 = 6;
    const EOperatorShareAboveCeiling: u64 = 7;
    const EOperatorShareClassDoesNotExist: u64 = 8;
    const ENoAuthorizedAdapter: u64 = 9;
    const EUnauthorizedAdapter: u64 = 10;
    const EAdapterPinned: u64 = 11;
    const EOperatorBeneficiaryNotRegistered: u64 = 12;
    /// No class move is staged for this pool.
    const ENoStagedPoolFeeClass: u64 = 13;
    /// The staged class move's epoch has not arrived yet.
    const EPoolFeeClassNotYetEffective: u64 = 14;
    /// Trading is halted exchange-wide: no new orders, swaps or pools.
    const ETradingHalted: u64 = 15;
    /// No hub adapter has been pinned yet. Multicoin pricing cannot be set up,
    /// and registration cannot be reopened, until one is.
    const ENoPinnedAdapter: u64 = 16;
    /// The `UpgradeCap` handed to `pin_operator_adapter` does not point at the
    /// package version that defines the witness type: it is another package's,
    /// or its package has been upgraded past that version.
    const EAdapterUpgradeCapMismatch: u64 = 17;
    /// The package version running this call has been retired with
    /// `disable_version`. Call the current package instead.
    const EPackageVersionDisabled: u64 = 18;
    /// A class's price precision must be between
    /// `constants::min_price_sig_figs()` and `constants::max_price_sig_figs()`.
    const EInvalidPriceSigFigs: u64 = 19;

    // === Constants ===
    /// Rates are quoted in whole basis points. The scaled representation is finer
    /// than that, but nothing is allowed to use the extra resolution: a resting
    /// order stores its snapshotted maker rate in basis points, and a whole-bp
    /// floor is what lets that field be a `u16` across the full 0–100% range.
    const FEE_MULTIPLE: u64 = 100000; // 1 basis point
    const MIN_TAKER_FEE: u64 = 100000; // 1 basis point
    // Maker rates may be zero; only takers keep a floor. The caps bound what the
    // admin can ever set, on any class, by any route: they are checked on every
    // ladder `create_class` and `update_class` accept. They sit well above launch
    // pricing (2.20% is the highest genesis rate) so the ladder can move without a
    // redeploy, and far enough below 100% that a mis-typed or hostile schedule
    // still behaves like a fee rather than taking the trade.
    const MAX_TAKER_FEE: u64 = 200000000; // 2,000 basis points (20%)
    const MAX_MAKER_FEE: u64 = 200000000; // 2,000 basis points (20%)

    /// Share of released bid-maker escrow the protocol keeps on cancel, modify-down
    /// or expiry. Full basis points, so the cap is a 100% retention (no refund).
    const MAX_CANCEL_RETENTION_BPS: u64 = 10000;

    // === Genesis ladder ===
    // Launch pricing, written by `bootstrap_quote`. Eight tiers, hand-specified
    // rather than derived from a single discount formula — each column decreases
    // on its own curve, rounded to the nearest 0.01% — one basis point, which is
    // exactly `FEE_MULTIPLE` and the finest rate the schedule admits.
    // Multicoin prices at exactly double the coin-pool entry rate — that
    // relationship is deliberate and pinned by a test — but the two ladders are
    // not proportional tier-for-tier above the entry rung; each rate above tier 0
    // was chosen independently.
    const GENESIS_CANCEL_RETENTION_BPS: u64 = 2000; // 20% retained

    /// Share of recognized multicoin fee revenue a trade hub's operator is paid
    /// at launch, for every collection the admin has not assigned a class of its
    /// own. Live from the first fill on a freshly published policy, so it is a
    /// deploy-time commitment rather than an opt-in — see `new_policy`.
    const GENESIS_OPERATOR_SHARE_BPS: u64 = 2000; // 20% to the hub operator

    /// Launch price precision, written by `bootstrap_quote`. Four significant
    /// figures holds a multicoin pool's price to steps of 0.01% to 0.1% of
    /// itself. It is the rule EVE Online's market applies to standing orders, and
    /// for the reason it matters here: on a thin item book, a finer grid lets an
    /// order be outbid by a rounding error. Coin pools trade token against token,
    /// where finer pricing is usual, and get one figure more.
    const GENESIS_COIN_PRICE_SIG_FIGS: u8 = 5;
    const GENESIS_MULTICOIN_PRICE_SIG_FIGS: u8 = 4;

    /// Coin pools: 1.10% taker / 0.90% maker at the entry tier, down to
    /// 0.55% / 0.45% at the top.
    fun coin_taker_fees(): vector<u64> {
        vector[
            11_000_000,
            10_500_000,
            9_900_000,
            9_100_000,
            8_300_000,
            7_200_000,
            6_100_000,
            5_500_000,
        ]
    }

    fun coin_maker_fees(): vector<u64> {
        vector[
            9_000_000,
            8_600_000,
            8_100_000,
            7_500_000,
            6_800_000,
            5_900_000,
            5_000_000,
            4_500_000,
        ]
    }

    /// Multicoin pools: exactly double the coin-pool entry rate — 2.20% taker /
    /// 1.80% maker — down to 1.10% / 0.90% at the top.
    fun multicoin_taker_fees(): vector<u64> {
        vector[
            22_000_000,
            20_900_000,
            19_800_000,
            18_300_000,
            16_500_000,
            14_300_000,
            12_100_000,
            11_000_000,
        ]
    }

    fun multicoin_maker_fees(): vector<u64> {
        vector[
            18_000_000,
            17_100_000,
            16_200_000,
            14_900_000,
            13_500_000,
            11_700_000,
            9_900_000,
            9_000_000,
        ]
    }

    /// Tier thresholds, scaled to a quote whose smallest unit is `quote_unit`
    /// (10^decimals).
    ///
    /// Denominated in fees *paid*, not notional traded: the turnover ring
    /// accumulates fee revenue, so reading these as trade size understates them by
    /// roughly the entry rate — 20k of fees is on the order of 1.8M of actual
    /// trading at 1.1%.
    ///
    /// Set two orders of magnitude above TRIEX-137 §11's ladder carried through the
    /// entry rate, so the rungs target sustained institutional flow rather than
    /// retail activity. The upper rungs are deliberately far out; they are headroom,
    /// and `update_class` can pull the whole ladder down for the next epoch without
    /// touching a single trader's accrued turnover.
    fun genesis_thresholds(quote_unit: u128): vector<u128> {
        vector[
            0,
            20_000 * quote_unit,
            100_000 * quote_unit,
            500_000 * quote_unit,
            2_000_000 * quote_unit,
            10_000_000 * quote_unit,
            50_000_000 * quote_unit,
            200_000_000 * quote_unit,
        ]
    }

    // === Structs ===
    /// The one shared object all fee policy lives in.
    public struct FeePolicy has key {
        id: UID,
        /// class_id → schedule for that class.
        classes: Table<u16, ClassSchedule>,
        /// Quote type → class a permissionless coin pool of that quote is born
        /// into. Creators must not choose their own pricing, so creation reads
        /// this rather than taking a class argument.
        default_classes: Table<TypeName, u16>,
        /// Same, for multicoin pools, which price differently from coin pools
        /// with the same quote.
        multicoin_default_classes: Table<TypeName, u16>,
        /// The exchange-wide halt. A plain field rather than a dynamic field:
        /// every order reads it, and this object is already loaded when it does.
        trading_halted: bool,
        /// Package versions allowed past the version gate. Always equal to the
        /// registry's set: `enable_version` and `disable_version` below are
        /// the only writers of either, and change both together. A plain field
        /// for the same reason as `trading_halted`.
        allowed_versions: VecSet<u64>,
    }

    /// One class's pricing. `quote` pins the unit the schedule's turnover
    /// thresholds are denominated in; a pool may only join a class whose quote
    /// matches its own.
    public struct ClassSchedule has store {
        quote: TypeName,
        current: FeeSchedule,
        next: FeeSchedule,
        /// Epoch at which `next` and `next_cancel_retention_bps` take over.
        /// Reads compare against the running epoch, so promotion needs no write.
        effective_epoch: u64,
        cancel_retention_bps: u64,
        /// Retention staged alongside `next`. An order snapshots its retention
        /// at placement, so this is what orders placed from `effective_epoch`
        /// on are held to; applying it any sooner would re-price placements
        /// mid-epoch, which the ladder is staged precisely to avoid.
        next_cancel_retention_bps: u64,
        /// The most significant figures a limit price on this class's pools may
        /// have: see `order_info::validate_inputs`.
        /// `constants::max_price_sig_figs()` admits every price.
        price_sig_figs: u8,
        /// Precision staged to take over at `effective_epoch`, the one clock all
        /// of a class's staged values share. Only new orders are checked, so a
        /// change never touches an order already resting.
        next_price_sig_figs: u8,
    }

    /// Dynamic-field key for a pool's staged move to another class.
    public struct StagedPoolFeeClassKey has copy, drop, store { pool_id: ID }

    /// A pool's staged move: the class it goes to, and the first epoch in which
    /// the pool may apply it.
    public struct StagedPoolFeeClass has copy, drop, store {
        class_id: u16,
        effective_epoch: u64,
    }

    // === Events ===
    /// Schedule history lives in these events rather than on-chain: one event per
    /// class change, instead of one per pool.
    public struct FeeClassUpdated has copy, drop {
        class_id: u16,
        quote: TypeName,
        schedule: FeeSchedule,
        effective_epoch: u64,
        cancel_retention_bps: u64,
    }

    /// The price precision of `class_id` was set: at its creation, effective at
    /// once, or by `update_class_price_sig_figs`, effective at `effective_epoch`.
    public struct ClassPriceSigFigsUpdated has copy, drop {
        class_id: u16,
        quote: TypeName,
        price_sig_figs: u8,
        effective_epoch: u64,
    }

    /// The class new pools of `quote` are born into changed. `multicoin`
    /// separates the multicoin default table from the coin-pool one.
    public struct DefaultFeeClassSet has copy, drop {
        quote: TypeName,
        class_id: u16,
        multicoin: bool,
    }

    /// A pool joined `class_id`, effective at once: at creation, into its quote's
    /// default class, or when a staged move is applied. Emitted for both pool
    /// flavors, so a pool's class history is on the event stream rather than only
    /// in its inner object.
    public struct PoolFeeClassSet has copy, drop {
        pool_id: ID,
        class_id: u16,
    }

    /// The exchange-wide halt was switched on or off. Emitted only on a change.
    public struct TradingHaltChanged has copy, drop {
        halted: bool,
    }

    /// A pool's move to `class_id` was announced. Nothing changes yet: the pool
    /// keeps trading under its current class until the move is applied, which
    /// cannot happen before `effective_epoch`. A later announcement for the same
    /// pool replaces this one. `PoolFeeClassSet` follows when the move lands.
    public struct PoolFeeClassStaged has copy, drop {
        pool_id: ID,
        class_id: u16,
        effective_epoch: u64,
    }

    // === Init ===
    /// The fee tables ship empty — classes are created by the admin after
    /// publish, and pool creation requires a default class for the pool's quote,
    /// so the bootstrap order is: approve quote, create class, create pools. The
    /// hub-share side ships configured instead: see `new_policy`.
    fun init(ctx: &mut TxContext) {
        transfer::share_object(new_policy(ctx));
        transfer::share_object(new_payouts(ctx));
    }

    /// The payout object ships empty and closed: no adapter, so no beneficiary
    /// can be registered until the admin pins one.
    fun new_payouts(ctx: &mut TxContext): OperatorPayouts {
        OperatorPayouts {
            id: object::new(ctx),
            beneficiaries: table::new(ctx),
            pinned_adapter: option::none(),
            authorized_adapter: option::none(),
        }
    }

    /// The one constructor. Seeds the genesis hub-share state
    /// `operator_share_class` resolves through: class 0 at
    /// `GENESIS_OPERATOR_SHARE_BPS`, registered as the default class. Neither
    /// field has a removal path, so on an object built here resolution always
    /// lands on a real class — and class 0 has one defined meaning, "the class
    /// unassigned collections pay", rather than being a free id that happens to
    /// double as a fallback.
    ///
    /// The genesis rate is live from the first fill, not staged: there is no
    /// earlier epoch for it to be announced in, and a launch rate every hub is
    /// told about up front is announced by publication. Note what that obliges
    /// on deploy — the share is credited whether or not the collection has a
    /// beneficiary registered yet, and `withdrawable_quote_fees` subtracts
    /// `operator_owed` in full, so until a hub registers through the pinned
    /// adapter, this fraction of its multicoin revenue is neither claimable nor
    /// sweepable. It is encumbered, not lost: a later registration still pays
    /// the whole accrued balance. No share can accrue before the adapter itself
    /// is pinned, because multicoin pricing cannot be set up until it is (see
    /// `bootstrap_quote`). An admin who wants the feature dark at launch stages
    /// class 0 to zero before the first multicoin pool is created.
    ///
    /// This runs from `init`, so it seeds a *fresh publish* only. An upgrade
    /// keeps the already-shared `FeePolicy`, which never passed through here;
    /// `seed_operator_share_genesis` is the admin call that brings such an
    /// object up to this state, and the resolvers stay total in the meantime.
    fun new_policy(ctx: &mut TxContext): FeePolicy {
        let mut policy = FeePolicy {
            id: object::new(ctx),
            classes: table::new(ctx),
            default_classes: table::new(ctx),
            multicoin_default_classes: table::new(ctx),
            trading_halted: false,
            allowed_versions: vec_set::singleton(constants::current_version()),
        };

        df::add(
            &mut policy.id,
            OperatorShareClassKey { class_id: 0 },
            OperatorShareClass {
                current_bps: GENESIS_OPERATOR_SHARE_BPS,
                next_bps: GENESIS_OPERATOR_SHARE_BPS,
                effective_epoch: 0,
            },
        );
        df::add(&mut policy.id, DefaultOperatorShareKey {}, 0u16);

        emit_operator_share_genesis_class(0);
        event::emit(DefaultOperatorShareClassSet { class_id: 0 });

        policy
    }

    // === Public-Mutative Functions * ADMIN * ===
    /// Stand up the launch pricing for `QuoteAsset`: create its coin and multicoin
    /// classes on the genesis ladder and genesis price precision, and register
    /// both as the defaults new pools of that quote are born into. The entire
    /// post-publish fee setup for one quote, in one transaction.
    ///
    /// This is not optional plumbing. `FeePolicy` ships empty and `create_pool`
    /// resolves `default_class` for its quote, so until this has run for a quote,
    /// every attempt to create a pool of that quote aborts with
    /// `ENoDefaultClassForQuote`. Run it once per approved quote immediately after
    /// publish, before any pool creation.
    ///
    /// `quote_unit` is 10^decimals of `QuoteAsset` — 1_000_000 for CRED and USDC,
    /// 1_000_000_000 for SUI. Thresholds are quote-unit sums, so the ladder has to
    /// be scaled to the quote it prices; passing the wrong scale silently misprices
    /// every tier above the first, which is why it is an explicit argument rather
    /// than a guess.
    ///
    /// Class ids are the caller's to allocate and must not collide with an existing
    /// class — `create_class` aborts on a duplicate, so a mistake here fails the
    /// transaction rather than overwriting live pricing.
    ///
    /// Aborts with `ENoPinnedAdapter` until a hub adapter is pinned on `payouts`
    /// (see `pin_operator_adapter`). This sets the multicoin default class, and
    /// without it no multicoin pool can exist, so the hub operator share — live
    /// from the first fill — can never accrue before the adapter that decides
    /// who it is paid to is fixed and public.
    public fun bootstrap_quote<QuoteAsset>(
        self: &mut FeePolicy,
        payouts: &OperatorPayouts,
        coin_class_id: u16,
        multicoin_class_id: u16,
        quote_unit: u128,
        cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        assert!(coin_class_id != multicoin_class_id, EDuplicateGenesisClass);
        assert!(quote_unit > 0, EInvalidQuoteUnit);

        let thresholds = genesis_thresholds(quote_unit);

        self.create_class<QuoteAsset>(
            coin_class_id,
            thresholds,
            coin_taker_fees(),
            coin_maker_fees(),
            GENESIS_CANCEL_RETENTION_BPS,
            GENESIS_COIN_PRICE_SIG_FIGS,
            cap,
            ctx,
        );
        self.set_default_class<QuoteAsset>(coin_class_id, cap);

        self.create_class<QuoteAsset>(
            multicoin_class_id,
            thresholds,
            multicoin_taker_fees(),
            multicoin_maker_fees(),
            GENESIS_CANCEL_RETENTION_BPS,
            GENESIS_MULTICOIN_PRICE_SIG_FIGS,
            cap,
            ctx,
        );
        self.set_multicoin_default_class<QuoteAsset>(payouts, multicoin_class_id, cap);
    }

    /// **The protocol's kill switch.** One transaction, and from the next one on
    /// every order placement, every swap and every permissionless pool creation
    /// on every pool aborts with `ETradingHalted` — without touching a single
    /// pool, because they all read this object already.
    ///
    /// A halt stops new activity and nothing else. Cancels, modifies (which can
    /// only reduce an order), settled-balance withdrawals, expired-order cleanup
    /// and operator-share claims stay open, as do deposits to and withdrawals
    /// from a `TradingAccount`, which never touch a pool at all: a halt must not
    /// trap anyone's funds, and nothing a user can still do while halted takes
    /// on new exposure. Admin functions are not restricted either.
    ///
    /// The full freeze is a separate lever: `disable_version` on the running
    /// version. It closes every `TradeProof` too, so funds resting in orders
    /// stay there until they expire; see there. Reach for the halt first.
    ///
    /// Idempotent, so a halt can never fail because someone already halted.
    /// Like the two version switches, and unlike every other write here, it is
    /// not version-gated: it can only stop trading, so it should work from
    /// whichever package version the operator's tooling happens to call.
    public fun halt_trading(self: &mut FeePolicy, _cap: &TriexAdminCap) {
        self.set_trading_halted(true);
    }

    /// Lift the halt. Idempotent.
    public fun resume_trading(self: &mut FeePolicy, _cap: &TriexAdminCap) {
        self.assert_version_enabled();
        self.set_trading_halted(false);
    }

    fun set_trading_halted(self: &mut FeePolicy, halted: bool) {
        if (self.trading_halted == halted) return;
        self.trading_halted = halted;

        event::emit(TradingHaltChanged { halted });
    }

    /// Allow package `version` to use the exchange: the registry, this object,
    /// every `TradingAccount`, and each pool once its cached set is refreshed
    /// (`update_pool_allowed_versions`, permissionless, one call per pool).
    /// After an upgrade, call this from the new package.
    ///
    /// The registry's set and this object's change together, here and only
    /// here, so the two can never disagree. Like `disable_version`, this is
    /// deliberately not version-gated: it is how a disabled version comes back.
    public fun enable_version(
        self: &mut FeePolicy,
        registry: &mut Registry,
        version: u64,
        cap: &TriexAdminCap,
    ) {
        registry.enable_version(version, cap);
        self.allowed_versions.insert(version);
    }

    /// Retire package `version`, which may be the one running. From the moment
    /// this runs, later in the same transaction included, code from that
    /// version can no longer:
    ///
    /// - take on new exposure anywhere: orders, swaps and pool creation on
    ///   every pool read this object (`assert_trading_live`);
    /// - write this object (every writer is gated except `halt_trading` and
    ///   the two version switches);
    /// - create or trade from any `TradingAccount`, or mint its caps: every
    ///   account entry point that does any of that, proof generation
    ///   included, reads this set. Revoking a cap stays open, and so do
    ///   deposits and withdrawals, which read no shared object at all so that
    ///   crowding this one can never hold funds in an account.
    ///
    /// What it still reaches is a pool whose own cached set has not been
    /// refreshed since: there, everything that takes on no new exposure.
    /// That means cancels, modifications and settled-balance withdrawals
    /// (given a proof from a version still allowed), permissionless
    /// settlement, expired-order cleanup, turnover folding and the admin fee
    /// sweep. Operator-share claims also read the registry, whose own gate
    /// stops them whenever they have a treasury leg to pay. So retirement on a
    /// pool is complete only once `update_pool_allowed_versions` has run for
    /// it after this call: an upgrade ends with one more pass over every pool.
    ///
    /// Retiring an old version after an upgrade leaves the new one running.
    /// Retiring the running one is the full freeze, and unlike the halt it
    /// traps funds that are in a pool: no proof works until a version is
    /// enabled again, so no cancel or settled-balance withdrawal does either.
    /// Balances already in a `TradingAccount` are not trapped: deposits and
    /// withdrawals take no part in this gate.
    ///
    /// Retiring a version another package is still linked against cuts that
    /// package off from trading the same way: a package calling into Triex
    /// keeps calling the version it was published or upgraded against, so
    /// upgrade it first. A package that can no longer be upgraded is cut off
    /// for good: the pinned hub adapter by design, or any immutable package
    /// owning accounts through `new_with_uid_owner_and_caps`, which can still
    /// move those accounts' balances but never trade from them again. The
    /// adapter is why `OperatorPayouts` takes no part in this gate.
    ///
    /// Not version-gated, so it works from any version, and `enable_version`
    /// undoes it.
    public fun disable_version(
        self: &mut FeePolicy,
        registry: &mut Registry,
        version: u64,
        cap: &TriexAdminCap,
    ) {
        registry.disable_version(version, cap);
        self.allowed_versions.remove(&version);
    }

    /// Create a pricing class denominated in `QuoteAsset`, effective immediately —
    /// a new class has no traders to surprise. Takes columns rather than tier
    /// structs because entry functions cannot accept Move structs as arguments.
    /// `price_sig_figs` is the price precision its pools hold limit orders to;
    /// `constants::max_price_sig_figs()` restricts nothing.
    public fun create_class<QuoteAsset>(
        self: &mut FeePolicy,
        class_id: u16,
        min_turnovers: vector<u128>,
        taker_fees: vector<u64>,
        maker_fees: vector<u64>,
        cancel_retention_bps: u64,
        price_sig_figs: u8,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        assert!(!self.classes.contains(class_id), EClassAlreadyExists);
        let schedule = validated_schedule(min_turnovers, taker_fees, maker_fees);
        assert!(cancel_retention_bps <= MAX_CANCEL_RETENTION_BPS, EInvalidCancelRetention);
        assert_valid_price_sig_figs(price_sig_figs);

        let quote = type_name::with_defining_ids<QuoteAsset>();
        self
            .classes
            .add(
                class_id,
                ClassSchedule {
                    quote,
                    current: schedule,
                    next: schedule,
                    effective_epoch: ctx.epoch(),
                    cancel_retention_bps,
                    next_cancel_retention_bps: cancel_retention_bps,
                    price_sig_figs,
                    next_price_sig_figs: price_sig_figs,
                },
            );

        event::emit(FeeClassUpdated {
            class_id,
            quote,
            schedule,
            effective_epoch: ctx.epoch(),
            cancel_retention_bps,
        });
        event::emit(ClassPriceSigFigsUpdated {
            class_id,
            quote,
            price_sig_figs,
            effective_epoch: ctx.epoch(),
        });
    }

    /// Re-price an existing class, staged for the next epoch: the ladder and the
    /// cancel retention move together, and neither touches an order placed before
    /// `effective_epoch`. One transaction re-prices every pool of the class; no
    /// per-pool fan-out exists. The class's price precision is left as it is,
    /// pending change included: see `update_class_price_sig_figs`.
    public fun update_class(
        self: &mut FeePolicy,
        class_id: u16,
        min_turnovers: vector<u128>,
        taker_fees: vector<u64>,
        maker_fees: vector<u64>,
        cancel_retention_bps: u64,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let schedule = validated_schedule(min_turnovers, taker_fees, maker_fees);
        assert!(cancel_retention_bps <= MAX_CANCEL_RETENTION_BPS, EInvalidCancelRetention);

        let class = self.classes.borrow_mut(class_id);
        class.restage(ctx.epoch());
        class.next = schedule;
        class.next_cancel_retention_bps = cancel_retention_bps;

        event::emit(FeeClassUpdated {
            class_id,
            quote: class.quote,
            schedule,
            effective_epoch: class.effective_epoch,
            cancel_retention_bps,
        });
    }

    /// Change the price precision of an existing class, staged for the next
    /// epoch. From then on a limit order that can rest, on any pool of the class,
    /// may carry at most `price_sig_figs` significant figures in its price;
    /// `constants::max_price_sig_figs()` lifts the restriction. One transaction
    /// covers every pool of the class. Orders that never rest (IOC, FOK, market)
    /// are not held to it: see `order_info::validate_inputs`.
    ///
    /// Only new orders are checked. An order resting at a price the new
    /// precision would refuse stays on the book, and fills, expires and cancels
    /// as before.
    ///
    /// The class's ladder and cancel retention are left as they are, pending
    /// change included.
    public fun update_class_price_sig_figs(
        self: &mut FeePolicy,
        class_id: u16,
        price_sig_figs: u8,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        assert_valid_price_sig_figs(price_sig_figs);

        let class = self.classes.borrow_mut(class_id);
        class.restage(ctx.epoch());
        class.next_price_sig_figs = price_sig_figs;

        event::emit(ClassPriceSigFigsUpdated {
            class_id,
            quote: class.quote,
            price_sig_figs,
            effective_epoch: class.effective_epoch,
        });
    }

    /// Point permissionless coin-pool creation for `QuoteAsset` at `class_id`.
    public fun set_default_class<QuoteAsset>(
        self: &mut FeePolicy,
        class_id: u16,
        _cap: &TriexAdminCap,
    ) {
        self.assert_version_enabled();
        let quote = type_name::with_defining_ids<QuoteAsset>();
        self.assert_class_matches_quote(class_id, quote);
        if (self.default_classes.contains(quote)) {
            self.default_classes.remove(quote);
        };
        self.default_classes.add(quote, class_id);

        event::emit(DefaultFeeClassSet { quote, class_id, multicoin: false });
    }

    /// Same, for multicoin pools. Aborts with `ENoPinnedAdapter` until a hub
    /// adapter is pinned, for the reason given on `bootstrap_quote`. Coin pools
    /// carry no operator share, so `set_default_class` has no such gate.
    public fun set_multicoin_default_class<QuoteAsset>(
        self: &mut FeePolicy,
        payouts: &OperatorPayouts,
        class_id: u16,
        _cap: &TriexAdminCap,
    ) {
        self.assert_version_enabled();
        assert!(payouts.pinned_adapter.is_some(), ENoPinnedAdapter);
        let quote = type_name::with_defining_ids<QuoteAsset>();
        self.assert_class_matches_quote(class_id, quote);
        if (self.multicoin_default_classes.contains(quote)) {
            self.multicoin_default_classes.remove(quote);
        };
        self.multicoin_default_classes.add(quote, class_id);

        event::emit(DefaultFeeClassSet { quote, class_id, multicoin: true });
    }

    // === Public-View Functions ===
    /// Whether the exchange-wide halt is on.
    public fun trading_halted(self: &FeePolicy): bool {
        self.trading_halted
    }

    /// Package versions allowed past the version gate; always equal to the
    /// registry's set.
    public fun allowed_versions(self: &FeePolicy): VecSet<u64> {
        self.allowed_versions
    }

    public fun class_exists(self: &FeePolicy, class_id: u16): bool {
        self.classes.contains(class_id)
    }

    /// The schedule pricing trades of `class_id` in `epoch`.
    public fun active_schedule(self: &FeePolicy, class_id: u16, epoch: u64): FeeSchedule {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        if (epoch >= class.effective_epoch) class.next else class.current
    }

    /// The schedule staged to take over, and when. Equal to the active one when
    /// nothing is pending.
    public fun next_schedule(self: &FeePolicy, class_id: u16): (FeeSchedule, u64) {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        (class.next, class.effective_epoch)
    }

    public fun class_quote(self: &FeePolicy, class_id: u16): TypeName {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        self.classes[class_id].quote
    }

    /// The cancel retention an order placed under `class_id` in `epoch` is held
    /// to. Staged with the ladder, so asking for the epoch after a pending
    /// `update_class` takes effect shows what is coming.
    public fun cancel_retention_bps(self: &FeePolicy, class_id: u16, epoch: u64): u64 {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        if (epoch >= class.effective_epoch) {
            class.next_cancel_retention_bps
        } else {
            class.cancel_retention_bps
        }
    }

    /// The price precision a limit order placed under `class_id` in `epoch` is
    /// held to. Staged like the ladder, so asking for the epoch after a pending
    /// `update_class_price_sig_figs` takes effect shows what is coming.
    public fun price_sig_figs(self: &FeePolicy, class_id: u16, epoch: u64): u8 {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        if (epoch >= class.effective_epoch) class.next_price_sig_figs else class.price_sig_figs
    }

    /// The class staged for `pool_id` and the first epoch it can be applied in.
    /// When nothing is staged this is `current` and epoch 0 — mirroring
    /// `next_schedule`, which reports the active ladder when nothing is pending —
    /// so a caller can read "what is this pool about to become" without a
    /// separate existence check.
    public fun staged_pool_fee_class(self: &FeePolicy, pool_id: ID, current: u16): (u16, u64) {
        let key = StagedPoolFeeClassKey { pool_id };
        if (!df::exists_with_type<StagedPoolFeeClassKey, StagedPoolFeeClass>(&self.id, key)) {
            return (current, 0)
        };
        let staged = df::borrow<StagedPoolFeeClassKey, StagedPoolFeeClass>(&self.id, key);

        (staged.class_id, staged.effective_epoch)
    }

    // === Public-Package Functions ===
    /// The tier an account with `turnover` occupies under `class_id` in `epoch`,
    /// and its (taker, maker) rates. This is the single resolution path every
    /// trade prices through.
    public(package) fun resolve(
        self: &FeePolicy,
        class_id: u16,
        turnover: u128,
        epoch: u64,
    ): (u64, u64, u64) {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        let schedule = if (epoch >= class.effective_epoch) &class.next else &class.current;

        schedule.resolve(turnover)
    }

    /// Everything order placement reads from its class, out of a single
    /// class-table borrow: the same resolution as `resolve`, plus the class's
    /// cancel retention rate and its price precision. Resolving them separately
    /// would borrow the same class three times.
    public(package) fun resolve_for_placement(
        self: &FeePolicy,
        class_id: u16,
        turnover: u128,
        epoch: u64,
    ): (u64, u64, u64, u64, u8) {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        let class = &self.classes[class_id];
        // One comparison decides all three, so an order can never be priced off
        // the new ladder and the old retention, or held to a precision from the
        // other side of the boundary.
        let (schedule, cancel_retention_bps, price_sig_figs) = if (epoch >= class.effective_epoch) {
            (&class.next, class.next_cancel_retention_bps, class.next_price_sig_figs)
        } else {
            (&class.current, class.cancel_retention_bps, class.price_sig_figs)
        };
        let (tier, taker_fee, maker_fee) = schedule.resolve(turnover);

        (tier, taker_fee, maker_fee, cancel_retention_bps, price_sig_figs)
    }

    /// The gate every path that takes on new exposure passes through: order
    /// placement (and so every swap) and permissionless pool creation. It
    /// checks the version gate first, which is what retires a disabled
    /// version's trading on every pool at once, refreshed or not.
    public(package) fun assert_trading_live(self: &FeePolicy) {
        self.assert_version_enabled();
        assert!(!self.trading_halted, ETradingHalted);
    }

    /// The version gate: aborts unless the package version running this code
    /// is allowed. Every `TradingAccount` entry point that creates an account,
    /// mints a cap, or produces a proof calls it, as does every
    /// write to this object except `halt_trading` and the version switches.
    public(package) fun assert_version_enabled(self: &FeePolicy) {
        assert!(
            self.allowed_versions.contains(&constants::current_version()),
            EPackageVersionDisabled,
        );
    }

    /// Class a permissionless coin pool quoted in `quote` is born into.
    public(package) fun default_class(self: &FeePolicy, quote: TypeName): u16 {
        assert!(self.default_classes.contains(quote), ENoDefaultClassForQuote);
        self.default_classes[quote]
    }

    public(package) fun multicoin_default_class(self: &FeePolicy, quote: TypeName): u16 {
        assert!(self.multicoin_default_classes.contains(quote), ENoDefaultClassForQuote);
        self.multicoin_default_classes[quote]
    }

    /// A pool may only join a class denominated in its own quote — thresholds are
    /// quote-unit sums, so a mismatch would price against a meaningless number.
    public(package) fun assert_class_matches_quote(
        self: &FeePolicy,
        class_id: u16,
        quote: TypeName,
    ) {
        assert!(self.classes.contains(class_id), EClassDoesNotExist);
        assert!(self.classes[class_id].quote == quote, EClassQuoteMismatch);
    }

    /// Record that `pool_id` now trades under `class_id`. Called by both pool
    /// flavors on creation; a later move emits it from `take_due_pool_fee_class`.
    public(package) fun emit_pool_fee_class_set(pool_id: ID, class_id: u16) {
        event::emit(PoolFeeClassSet { pool_id, class_id });
    }

    /// Announce that `pool_id` moves to `class_id`, no earlier than the next
    /// epoch. This is the only way an existing pool changes class, and it changes
    /// nothing by itself: the pool keeps its class until `take_due_pool_fee_class`
    /// consumes the announcement.
    ///
    /// Staging again replaces the pending move and restarts its clock, so an
    /// announcement can be corrected but never brought forward. Staging the
    /// pool's present class is how a pending move is called off: applying it is
    /// then a no-op.
    public(package) fun stage_pool_fee_class(
        self: &mut FeePolicy,
        pool_id: ID,
        class_id: u16,
        quote: TypeName,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        self.assert_class_matches_quote(class_id, quote);
        let effective_epoch = ctx.epoch() + 1;
        upsert(
            &mut self.id,
            StagedPoolFeeClassKey { pool_id },
            StagedPoolFeeClass { class_id, effective_epoch },
        );

        event::emit(PoolFeeClassStaged { pool_id, class_id, effective_epoch });
    }

    /// Consume the move staged for `pool_id` and return the class the pool now
    /// belongs to. Aborts if nothing is staged, or if the staged epoch has not
    /// arrived — the gate that makes the announcement mean something.
    public(package) fun take_due_pool_fee_class(
        self: &mut FeePolicy,
        pool_id: ID,
        ctx: &TxContext,
    ): u16 {
        self.assert_version_enabled();
        let key = StagedPoolFeeClassKey { pool_id };
        assert!(
            df::exists_with_type<StagedPoolFeeClassKey, StagedPoolFeeClass>(&self.id, key),
            ENoStagedPoolFeeClass,
        );
        let StagedPoolFeeClass { class_id, effective_epoch } = df::remove(&mut self.id, key);
        assert!(ctx.epoch() >= effective_epoch, EPoolFeeClassNotYetEffective);

        event::emit(PoolFeeClassSet { pool_id, class_id });

        class_id
    }

    // === Private Functions ===
    /// Open the class's staging slot for a change that takes effect next epoch.
    ///
    /// The ladder, the cancel retention and the price precision each have a
    /// `next`, and share one `effective_epoch`. A `next` that has already come
    /// due is the running value, so it is promoted first: the caller then
    /// overwrites the future, never the present. A change staged earlier in this
    /// same epoch is not due and is left pending, on the same boundary the clock
    /// is about to be set to, so staging one value never delays or drops another.
    fun restage(class: &mut ClassSchedule, epoch: u64) {
        if (epoch >= class.effective_epoch) {
            class.current = class.next;
            class.cancel_retention_bps = class.next_cancel_retention_bps;
            class.price_sig_figs = class.next_price_sig_figs;
        };
        class.effective_epoch = epoch + 1;
    }

    /// No coarser than `constants::min_price_sig_figs()`, and no more figures
    /// than a price can have. The lower bound keeps a mistyped or hostile value
    /// behaving like a price grid, as the rate caps do for a fee: see the
    /// constant. The upper bound is also what keeps `math::fits_sig_figs` in
    /// range: it looks up ten to this power, and `10^20` does not fit a `u64`.
    fun assert_valid_price_sig_figs(price_sig_figs: u8) {
        assert!(
            price_sig_figs >= constants::min_price_sig_figs() &&
            price_sig_figs <= constants::max_price_sig_figs(),
            EInvalidPriceSigFigs,
        );
    }

    fun validated_schedule(
        min_turnovers: vector<u128>,
        taker_fees: vector<u64>,
        maker_fees: vector<u64>,
    ): FeeSchedule {
        let schedule = fee_schedule::from_vectors(min_turnovers, taker_fees, maker_fees);
        schedule.validate(MIN_TAKER_FEE, MAX_TAKER_FEE, MAX_MAKER_FEE, FEE_MULTIPLE);

        schedule
    }

    // === Test Functions ===
    #[test_only]
    public fun init_for_testing(ctx: &mut TxContext) {
        init(ctx)
    }

    #[test_only]
    public fun create_for_testing(ctx: &mut TxContext): FeePolicy {
        new_policy(ctx)
    }

    #[test_only]
    public fun share_for_testing(self: FeePolicy) {
        transfer::share_object(self)
    }

    #[test_only]
    /// A `FeePolicy` carrying nothing but a version gate that allows the
    /// running version: no classes, no hub-share state, no events. For fixtures
    /// that create or trade from a `TradingAccount` without the shared
    /// policy at hand, since the account entry points read nothing else from
    /// it. Tests of the gate itself go through the shared policy.
    public fun gate_for_testing(ctx: &mut TxContext): FeePolicy {
        FeePolicy {
            id: object::new(ctx),
            classes: table::new(ctx),
            default_classes: table::new(ctx),
            multicoin_default_classes: table::new(ctx),
            trading_halted: false,
            allowed_versions: vec_set::singleton(constants::current_version()),
        }
    }

    #[test_only]
    public fun create_payouts_for_testing(ctx: &mut TxContext): OperatorPayouts {
        new_payouts(ctx)
    }

    #[test_only]
    /// A stand-in hub adapter witness for fixtures that need *a* pinned adapter
    /// (multicoin pricing requires one) without testing a particular one.
    public struct TestAdapter has drop {}

    #[test_only]
    public fun test_adapter_witness(): TestAdapter {
        TestAdapter {}
    }

    #[test_only]
    /// `pin_operator_adapter` with the `UpgradeCap` a publish of `W`'s package
    /// would have produced.
    public fun pin_operator_adapter_for_testing<W: drop>(
        self: &mut OperatorPayouts,
        cap: &TriexAdminCap,
        ctx: &mut TxContext,
    ) {
        let adapter_upgrade_cap = package::test_publish(defining_package<W>(), ctx);
        self.pin_operator_adapter<W>(cap, adapter_upgrade_cap);
    }

    #[test_only]
    /// A payouts object with `TestAdapter` pinned, so multicoin pricing can be
    /// set up against it.
    public fun create_pinned_payouts_for_testing(
        cap: &TriexAdminCap,
        ctx: &mut TxContext,
    ): OperatorPayouts {
        let mut payouts = new_payouts(ctx);
        payouts.pin_operator_adapter_for_testing<TestAdapter>(cap, ctx);
        payouts
    }

    #[test_only]
    public fun share_payouts_for_testing(self: OperatorPayouts) {
        transfer::share_object(self)
    }

    #[test_only]
    /// (class, precision, epoch it takes effect).
    public fun class_price_sig_figs_updated_parts(self: &ClassPriceSigFigsUpdated): (u16, u8, u64) {
        (self.class_id, self.price_sig_figs, self.effective_epoch)
    }

    #[test_only]
    public fun default_fee_class_set_parts(self: &DefaultFeeClassSet): (TypeName, u16, bool) {
        (self.quote, self.class_id, self.multicoin)
    }

    #[test_only]
    public fun pool_fee_class_set_parts(self: &PoolFeeClassSet): (ID, u16) {
        (self.pool_id, self.class_id)
    }

    #[test_only]
    public fun operator_adapter_authorized_adapter(
        self: &OperatorAdapterAuthorized,
    ): Option<TypeName> {
        self.adapter
    }

    #[test_only]
    public fun trading_halt_changed_halted(self: &TradingHaltChanged): bool {
        self.halted
    }

    #[test_only]
    public fun pool_fee_class_staged_parts(self: &PoolFeeClassStaged): (ID, u16, u64) {
        (self.pool_id, self.class_id, self.effective_epoch)
    }

    #[test_only]
    public fun default_operator_share_class_set_class_id(self: &DefaultOperatorShareClassSet): u16 {
        self.class_id
    }

    #[test_only]
    public fun operator_share_class_updated_parts(
        self: &OperatorShareClassUpdated,
    ): (u16, u64, u64) {
        (self.class_id, self.bps, self.from_epoch)
    }

    #[test_only]
    public fun operator_beneficiary_registered_parts(
        self: &OperatorBeneficiaryRegistered,
    ): (ID, address) {
        (self.collection_id, self.beneficiary)
    }

    #[test_only]
    public fun operator_beneficiary_changed_parts(
        self: &OperatorBeneficiaryChanged,
    ): (ID, address, address) {
        (self.collection_id, self.previous, self.beneficiary)
    }

    #[test_only]
    public fun operator_beneficiary_destroyed_collection_id(
        self: &OperatorBeneficiaryDestroyed,
    ): ID {
        self.collection_id
    }

    // === Operator revenue share ===
    //
    // `FeePolicy` has a `UID` but no versioned inner, so its struct cannot gain
    // fields on an upgrade — dynamic fields on its `id` can. Everything below is
    // additive.
    //
    // EXTENDING THIS LATER: add a new *key* struct. Never store a new value type
    // under a key that already exists. Field identity is
    // `hash(parent || name || Name-type)` — the value type is not part of it —
    // so a `V2` value under `OperatorShareClassKey` aborts `df::add` with
    // `EFieldAlreadyExists` (`upsert` included, since its `exists_with_type`
    // probe misses and it falls through to `add`), and every read misses the
    // same way, which resolves `operator_share_bps_at` to zero and pays every
    // hub nothing — silently, with no abort and no event. Nothing undoes that:
    // the no-removal invariant below is deliberate and
    // `strip_operator_share_genesis_for_testing` is test-only. `OperatorShareClass`
    // itself is frozen either way, since a compatible upgrade cannot add a field
    // to an existing struct, and Move's upgrade checker accepts the broken
    // version happily — so this paragraph is the only guard rail there is.
    //
    // The beneficiary write path has a second constraint: the pinned adapter is
    // published immutable and keeps calling the version of this module it was
    // linked against, for the life of the payouts object. Any later change to how
    // `OperatorPayouts` is read or written must stay compatible with that
    // frozen caller — an upgrade here does not reach hub registrations.
    //
    // It is also why nothing on `OperatorPayouts` sits behind the version gate:
    // the first `disable_version` after an upgrade would cut that frozen caller
    // off for good. Registration's off switch is `clear_operator_adapter`
    // instead. It changes the object rather than the code, so it closes the
    // witness path in every package version at once.
    //
    // The rates are admin-written at epoch cadence, which is what the
    // module invariant allows. The payout address is written and re-pointed
    // only on presentation of the registered adapter's witness — the adapter
    // package is what binds each write to the storage unit's `OwnerCap`, so the
    // address is always one the storage unit's current owner chose, not
    // whichever sender deployed a pool first — and destroyed only by the admin
    // cap. Rotation exists because a storage unit's `OwnerCap` is transferable:
    // a write-once mapping would keep paying the previous owner after a sale,
    // with the new owner unable to stop it. The admin cap still cannot
    // re-point a mapping: the pinned adapter is the only writer, and the cap
    // cannot swap in a witness of its own.
    //
    // The rate is applied eagerly, at the moment revenue is recognized — see
    // `docs/trade-hub-revenue-share.md`, "Revision: split at recognition".
    // Recognition and pricing being the same instant is what lets a class hold a
    // plain staged pair instead of an append-only history: there is never a
    // deferred basis that could ask "what was the rate in epoch N?" after N.

    /// class_id -> the staged rate pair for that class.
    public struct OperatorShareClassKey has copy, drop, store { class_id: u16 }

    /// collection_id -> the class that collection's hubs are priced in.
    public struct OperatorShareAssignmentKey has copy, drop, store { collection_id: ID }

    /// Class a collection nobody has configured falls into. Written at genesis
    /// to class 0 and never removed, only re-pointed.
    public struct DefaultOperatorShareKey has copy, drop, store {}

    /// Where each collection's hub-operator share is paid, and which adapter is
    /// trusted to say so — the one piece of fee configuration a user
    /// transaction writes, kept out of `FeePolicy` so that no user can ever take
    /// the object every order reads `&mut` (TRIEX-149). Only claims and the
    /// admin fee sweep read it. Shared once, at publish, beside `FeePolicy`.
    public struct OperatorPayouts has key {
        id: UID,
        /// collection_id -> the address that collection's share is paid to.
        /// Registered and rotated only through the registered adapter's
        /// witness; destroyed only via the admin cap. Absent means a claim
        /// aborts rather than guessing.
        beneficiaries: Table<ID, address>,
        /// The first adapter type ever registered, kept forever. Clearing the
        /// adapter closes registration but never unpins it, so the cap cannot
        /// swap in a witness of its own, destroy a mapping and re-register it
        /// elsewhere.
        pinned_adapter: Option<TypeName>,
        /// The one witness type allowed to write a beneficiary. `none` until
        /// the admin registers an adapter, which is the shipping state: no
        /// registration path exists at all until the adapter package has been
        /// audited and named.
        authorized_adapter: Option<TypeName>,
    }

    /// A hub-share class's pricing, in `ClassSchedule`'s shape: `next` takes over
    /// at `effective_epoch`, and reads compare against the running epoch so
    /// promotion needs no write.
    ///
    /// The `effective_epoch` gate is written here deliberately rather than
    /// inherited by analogy, because a hub rate must be pre-announced: it is
    /// what an operator underwrites a hosting decision with. (The fee classes
    /// now stage their cancel retention with their ladder for the same reason;
    /// it used to apply at once.)
    public struct OperatorShareClass has copy, drop, store {
        current_bps: u64,
        next_bps: u64,
        effective_epoch: u64,
    }

    public struct OperatorShareClassUpdated has copy, drop {
        class_id: u16,
        bps: u64,
        from_epoch: u64,
    }

    public struct OperatorShareClassAssigned has copy, drop {
        collection_id: ID,
        class_id: u16,
    }

    /// The class collections without an assignment fall into changed. Also
    /// emitted when genesis points it at class 0.
    public struct DefaultOperatorShareClassSet has copy, drop {
        class_id: u16,
    }

    public struct OperatorBeneficiaryRegistered has copy, drop {
        collection_id: ID,
        beneficiary: address,
    }

    public struct OperatorBeneficiaryDestroyed has copy, drop {
        collection_id: ID,
    }

    /// A registered mapping re-pointed through the adapter witness. Carries
    /// both ends so the payout history of a collection reads off the event
    /// stream alone.
    public struct OperatorBeneficiaryChanged has copy, drop {
        collection_id: ID,
        previous: address,
        beneficiary: address,
    }

    public struct OperatorAdapterAuthorized has copy, drop {
        adapter: Option<TypeName>,
    }

    /// Re-price a hub-share class, effective next epoch.
    ///
    /// Next epoch, never this one: a rate an operator has not had the chance to
    /// read cannot apply to revenue they host after it lands. With the split
    /// applied at recognition, that staging is the whole timing story — there is
    /// no settlement step whose caller could gain by moving it.
    ///
    /// Class 0 exists from genesis as the default class, so staging class 0 is
    /// the explicit "re-price every unassigned collection" operation — never a
    /// fresh negotiated class that quietly doubles as a fallback.
    public fun stage_operator_share_class(
        self: &mut FeePolicy,
        class_id: u16,
        bps: u64,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        assert!(bps <= constants::max_operator_share_bps(), EOperatorShareAboveCeiling);

        let from_epoch = ctx.epoch() + 1;
        let key = OperatorShareClassKey { class_id };

        if (!df::exists_with_type<OperatorShareClassKey, OperatorShareClass>(&self.id, key)) {
            // A new class starts at zero and the staged rate arrives next epoch:
            // no hub can be paid at a rate that was never announced.
            df::add(
                &mut self.id,
                key,
                OperatorShareClass { current_bps: 0, next_bps: bps, effective_epoch: from_epoch },
            );
        } else {
            let class: &mut OperatorShareClass = df::borrow_mut(&mut self.id, key);
            // A pending `next` that has already come due is the running rate;
            // promote it before overwriting, so the stage below replaces the
            // future, never the present.
            if (ctx.epoch() >= class.effective_epoch) {
                class.current_bps = class.next_bps;
            };
            class.next_bps = bps;
            class.effective_epoch = from_epoch;
        };

        event::emit(OperatorShareClassUpdated { class_id, bps, from_epoch });
    }

    /// Point a collection's hubs at a share class, effective immediately.
    ///
    /// Immediate is safe here in a way it was not under deferred settlement:
    /// with the split applied at recognition, an assignment can only affect
    /// revenue that has not happened yet. There is no unsettled basis for it to
    /// re-price retroactively. One write re-prices every pool of every asset in
    /// the collection, from now on.
    public fun assign_operator_share_class(
        self: &mut FeePolicy,
        collection_id: ID,
        class_id: u16,
        _cap: &TriexAdminCap,
    ) {
        self.assert_version_enabled();
        // An unconfigured class resolves to zero, so a mistyped id would leave the
        // hub silently earning nothing — the one failure this configuration can have
        // that nobody notices until an operator asks where their payment is.
        assert!(self.operator_share_class_exists(class_id), EOperatorShareClassDoesNotExist);

        upsert(&mut self.id, OperatorShareAssignmentKey { collection_id }, class_id);

        event::emit(OperatorShareClassAssigned { collection_id, class_id });
    }

    /// Class for collections nobody has configured. Ships pointing at genesis
    /// class 0, which pays `GENESIS_OPERATOR_SHARE_BPS` from the first fill, so
    /// the share is on for every unassigned collection at publication rather
    /// than opted into per collection. Re-pointing this moves every unassigned
    /// collection to another class at once; staging class 0 re-prices them in
    /// place.
    ///
    /// An admin who wants the feature dark at launch stages class 0 to zero
    /// before the first multicoin pool is created — see `new_policy` for what
    /// the non-zero launch rate obliges on deploy.
    public fun set_default_operator_share_class(
        self: &mut FeePolicy,
        class_id: u16,
        _cap: &TriexAdminCap,
    ) {
        self.assert_version_enabled();
        assert!(self.operator_share_class_exists(class_id), EOperatorShareClassDoesNotExist);

        upsert(&mut self.id, DefaultOperatorShareKey {}, class_id);

        event::emit(DefaultOperatorShareClassSet { class_id });
    }

    /// Bring a `FeePolicy` that predates the hub share up to the state
    /// `new_policy` seeds at genesis: class 0 at `GENESIS_OPERATOR_SHARE_BPS`,
    /// pointed at by the default key.
    ///
    /// It seeds the launch rate rather than zero so that an upgraded deployment
    /// and a fresh publish price hubs identically — the alternative leaves the
    /// rate an accident of which deployment a pool happens to live on. The
    /// deploy-time obligation in `new_policy` applies here too, and lands the
    /// moment this is called rather than at publication.
    ///
    /// `init` runs on a first publish, never on an upgrade, so an upgraded
    /// deployment inherits a policy object with neither field. The resolvers
    /// tolerate that — the feature is simply inert — but the admin still needs a
    /// way to switch it on, and `assign_operator_share_class` cannot be the
    /// first call because it requires a class that exists. This is the call
    /// that reproduces genesis. It is not the only way in — staging a class and
    /// pointing the default at it works too — but that route leaves class 0
    /// permanently absent, so the id that means "the class unassigned
    /// collections pay" resolves to nothing on that deployment.
    ///
    /// Idempotent and non-destructive: it only ever adds what is missing, so
    /// running it against an already-seeded policy — or twice — cannot reset a
    /// live rate or re-point a configured default.
    public fun seed_operator_share_genesis(
        self: &mut FeePolicy,
        _cap: &TriexAdminCap,
        ctx: &TxContext,
    ) {
        self.assert_version_enabled();
        let class_key = OperatorShareClassKey { class_id: 0 };
        if (!df::exists_with_type<OperatorShareClassKey, OperatorShareClass>(&self.id, class_key)) {
            df::add(
                &mut self.id,
                class_key,
                OperatorShareClass {
                    current_bps: GENESIS_OPERATOR_SHARE_BPS,
                    next_bps: GENESIS_OPERATOR_SHARE_BPS,
                    effective_epoch: 0,
                },
            );
            emit_operator_share_genesis_class(ctx.epoch());
        };

        let default_key = DefaultOperatorShareKey {};
        if (!df::exists_with_type<DefaultOperatorShareKey, u16>(&self.id, default_key)) {
            df::add(&mut self.id, default_key, 0u16);
            event::emit(DefaultOperatorShareClassSet { class_id: 0 });
        };
    }

    /// Genesis class 0 is written directly rather than staged, so it announces
    /// itself with the same event `stage_operator_share_class` emits. `from_epoch`
    /// is when the rate actually became payable: epoch 0 for `new_policy`, which
    /// has no earlier history, but the seeding epoch for
    /// `seed_operator_share_genesis` — before that call the share resolved to
    /// zero, and rate history must not backdate the genesis rate over it.
    fun emit_operator_share_genesis_class(from_epoch: u64) {
        event::emit(OperatorShareClassUpdated {
            class_id: 0,
            bps: GENESIS_OPERATOR_SHARE_BPS,
            from_epoch,
        });
    }

    /// The share rate applying to revenue this collection's pools recognize in
    /// `epoch`, in bps.
    ///
    /// **Total by design — this must never abort.** It is resolved on the
    /// cancel and modify paths, where an abort would freeze user funds. Every
    /// lookup below is guarded rather than assumed: an unconfigured collection
    /// resolves through the genesis default, a policy object that predates the
    /// feature resolves through `operator_share_class`'s own final fallback to
    /// class 0, and a class id with no class on it resolves to zero here. The
    /// result is clamped to the ceiling as a belt over the write-time assert.
    ///
    /// The guards are not decorative. `init` seeds the genesis state on a first
    /// publish only, so an upgrade inherits a `FeePolicy` with none of these
    /// fields — and the paths that call this are the ones that release user
    /// escrow.
    public fun operator_share_bps_at(self: &FeePolicy, collection_id: ID, epoch: u64): u64 {
        let class_id = self.operator_share_class(collection_id);
        let key = OperatorShareClassKey { class_id };
        if (!df::exists_with_type<OperatorShareClassKey, OperatorShareClass>(&self.id, key)) {
            return 0
        };

        let class: &OperatorShareClass = df::borrow(&self.id, key);
        let bps = if (epoch >= class.effective_epoch) class.next_bps else class.current_bps;

        bps.min(constants::max_operator_share_bps())
    }

    public fun operator_share_class_exists(self: &FeePolicy, class_id: u16): bool {
        df::exists_with_type<OperatorShareClassKey, OperatorShareClass>(
            &self.id,
            OperatorShareClassKey { class_id },
        )
    }

    /// Share class a collection is priced in, falling back to the default
    /// class, and then to class 0.
    ///
    /// **Total, including on a policy object that predates this feature.**
    /// `new_policy` seeds the default key at genesis, but `init` runs only on a
    /// first publish — an upgrade over an already-shared `FeePolicy` inherits an
    /// object with neither the default key nor class 0 on it, and an unguarded
    /// borrow there would abort. That abort would land on `place_order`,
    /// `cancel_all_orders` and any bid `cancel_order`/`modify_order` that
    /// retains escrow, i.e. it would freeze open maker escrow on every multicoin
    /// pool until an admin transaction seeded the field. The final fallback is
    /// what makes the feature inert on such an object rather than fatal:
    /// `operator_share_bps_at` resolves a missing class to zero, so an
    /// unseeded policy pays no hub anything — inert on an object this module
    /// did not construct, until `seed_operator_share_genesis` brings it up to
    /// the genesis rate a fresh publish starts at.
    public fun operator_share_class(self: &FeePolicy, collection_id: ID): u16 {
        let assignment = OperatorShareAssignmentKey { collection_id };
        if (df::exists_with_type<OperatorShareAssignmentKey, u16>(&self.id, assignment)) {
            return *df::borrow<OperatorShareAssignmentKey, u16>(&self.id, assignment)
        };

        let default_key = DefaultOperatorShareKey {};
        if (df::exists_with_type<DefaultOperatorShareKey, u16>(&self.id, default_key)) {
            return *df::borrow<DefaultOperatorShareKey, u16>(&self.id, default_key)
        };

        0
    }

    /// Pin `W` as the one witness type allowed to register beneficiaries, for
    /// good, and open registration for it. Consumes the `UpgradeCap` of the
    /// package that defines `W` and makes that package immutable, in the same
    /// transaction.
    ///
    /// The type is what makes the gate real. A bare `<W: drop>` bound authorizes
    /// nothing — any package can declare a struct with `drop` and mint one — so a
    /// witness only proves anything if the callee pins which type it will accept.
    /// Pinning it by `TypeName` rather than by importing the adapter keeps Triex
    /// free of any dependency on the game world: it compares a name, it does not
    /// link a module.
    ///
    /// The cap is what makes the pin trustworthy (TRIEX-152):
    ///
    /// - The pinned code can never change. A pin survives upgrades of the
    ///   adapter, so a live `UpgradeCap` could add a function that mints the
    ///   witness without the adapter's `OwnerCap` check and re-point every hub.
    ///   Making the package immutable here, rather than trusting a runbook step,
    ///   means "pinned" always implies "immutable".
    /// - Only a type from a package whose cap the pinner holds can be pinned:
    ///   not a primitive (its type name has no package and aborts), and not some
    ///   other publisher's public struct with `drop`, which would let anyone
    ///   register first-write-wins.
    /// - The cap must still point at the package version that defines `W`, so no
    ///   upgrade has replaced the code that mints `W`, and the code auditors read
    ///   at that address is the code that runs. For a witness declared at first
    ///   publish, as `HubAdapterWitness` is, that means the adapter was never
    ///   upgraded. A witness added by an upgrade pins with the cap at that
    ///   version: older versions cannot construct it, and the pin freezes this
    ///   one.
    ///
    /// What it cannot decide is *which* adapter the admin chooses. That stays a
    /// trust in the admin's choice, made reviewable instead: the pin must happen
    /// before any multicoin pool exists (`bootstrap_quote` and
    /// `set_multicoin_default_class` require it), `pinned_operator_adapter` names
    /// it, and the package behind it can no longer change.
    ///
    /// Replacing a pin would let the cap redirect an operator share — authorize
    /// a witness it mints itself, destroy the mapping, re-register its own
    /// address — which is the one power over hub revenue it is promised not to
    /// have. So a second pin aborts with `EAdapterPinned`; moving to a different
    /// adapter takes a fresh publish of Triex.
    public fun pin_operator_adapter<W: drop>(
        self: &mut OperatorPayouts,
        _cap: &TriexAdminCap,
        adapter_upgrade_cap: UpgradeCap,
    ) {
        assert!(self.pinned_adapter.is_none(), EAdapterPinned);
        assert!(
            adapter_upgrade_cap.upgrade_package() == defining_package<W>(),
            EAdapterUpgradeCapMismatch,
        );
        package::make_immutable(adapter_upgrade_cap);

        let adapter = type_name::with_defining_ids<W>();
        self.pinned_adapter = option::some(adapter);
        self.authorized_adapter = option::some(adapter);

        event::emit(OperatorAdapterAuthorized { adapter: option::some(adapter) });
    }

    /// Re-open registration for the pinned adapter after `clear_operator_adapter`
    /// closed it. Only the pinned type is accepted (`EAdapterPinned` otherwise),
    /// and nothing can be re-opened before a pin exists (`ENoPinnedAdapter`).
    /// Setting it while it is already open is a no-op apart from the event.
    public fun set_operator_adapter<W: drop>(self: &mut OperatorPayouts, _cap: &TriexAdminCap) {
        assert!(self.pinned_adapter.is_some(), ENoPinnedAdapter);
        let adapter = type_name::with_defining_ids<W>();
        assert!(*self.pinned_adapter.borrow() == adapter, EAdapterPinned);
        self.authorized_adapter = option::some(adapter);

        event::emit(OperatorAdapterAuthorized { adapter: option::some(adapter) });
    }

    /// The package version that defines `W` (its defining id). Aborts for a
    /// primitive type, which has none.
    fun defining_package<W>(): ID {
        let package = type_name::with_defining_ids<W>().address_string();
        object::id_from_address(address::from_ascii_bytes(package.as_bytes()))
    }

    /// Set `key` to `value`, present or not — the dynamic-field upsert every
    /// single-valued setter above shares.
    fun upsert<K: copy + drop + store, V: drop + store>(id: &mut UID, key: K, value: V) {
        if (df::exists_with_type<K, V>(id, key)) {
            *df::borrow_mut<K, V>(id, key) = value;
        } else {
            df::add(id, key, value);
        };
    }

    /// Withdraw the adapter, closing the registration path entirely until the
    /// pinned type is registered again. Mappings already written are untouched.
    public fun clear_operator_adapter(self: &mut OperatorPayouts, _cap: &TriexAdminCap) {
        if (self.authorized_adapter.is_some()) {
            self.authorized_adapter = option::none();
            event::emit(OperatorAdapterAuthorized { adapter: option::none() });
        };
    }

    /// The adapter type pinned by the first registration, if any. Registration
    /// can only ever be enabled for this type.
    public fun pinned_operator_adapter(self: &OperatorPayouts): Option<TypeName> {
        self.pinned_adapter
    }

    /// The registered adapter type, if registration is enabled.
    public fun operator_adapter(self: &OperatorPayouts): Option<TypeName> {
        self.authorized_adapter
    }

    /// Record where a collection's operator share is paid, on presentation of
    /// the registered adapter's witness. First write wins: a second
    /// registration is a no-op, and moving an established mapping goes through
    /// `update_operator_beneficiary_with_witness` instead. The admin cap can
    /// destroy a mapping, never redirect one; after a destroy, re-registration
    /// runs through this same gate, so the address can only ever be set by the
    /// storage unit's current owner.
    ///
    /// **What this trusts, stated plainly.** The witness proves the call came
    /// *through* the registered adapter. It does not prove anything about
    /// `collection_id` or `beneficiary`, because a witness cannot carry a payload
    /// Triex could verify — a struct is constructible only in its defining
    /// module, so any field Triex could read is a field the adapter alone can
    /// set, and reading it would be trusting the adapter anyway. The binding is
    /// the adapter's job: it takes the caller's `OwnerCap<StorageUnit>` and the
    /// `VaultConfig`, checks the cap against the config's storage unit and the
    /// config's collection against the one being registered, and only then mints
    /// the witness. That logic is what the admin audits before registering it,
    /// which is why registration is admin-only, single-valued, and revocable.
    public fun register_operator_beneficiary_with_witness<W: drop>(
        self: &mut OperatorPayouts,
        collection_id: ID,
        beneficiary: address,
        _witness: W,
    ) {
        self.assert_authorized_adapter<W>();
        self.register_operator_beneficiary(collection_id, beneficiary);
    }

    /// Re-point a registered collection's operator share, on presentation of
    /// the registered adapter's witness. Trusts the adapter exactly as
    /// registration does: the witness proves the call came through it, and the
    /// adapter is what checks the caller holds the storage unit's `OwnerCap`
    /// now — which is the point, since that cap can change hands and a sale
    /// must not leave the previous owner as payee.
    ///
    /// Only an existing mapping can be rotated, so this is never a second
    /// registration path: an absent mapping (never registered, or destroyed by
    /// the admin) aborts. Re-pointing to the current address is a no-op —
    /// nothing is written and no event is emitted — so every
    /// `OperatorBeneficiaryChanged` is a real change, and a seller's hand-over
    /// PTB never fails just because the buyer is already the payee. Returns the
    /// previous address (equal to `beneficiary` on a no-op). Accrued
    /// `operator_owed` is not split at rotation — the next claim pays whoever
    /// is configured then, as it always has. Clearing the adapter closes this
    /// path too.
    public fun update_operator_beneficiary_with_witness<W: drop>(
        self: &mut OperatorPayouts,
        collection_id: ID,
        beneficiary: address,
        _witness: W,
    ): address {
        self.assert_authorized_adapter<W>();

        assert!(self.beneficiaries.contains(collection_id), EOperatorBeneficiaryNotRegistered);
        let slot = &mut self.beneficiaries[collection_id];
        let previous = *slot;
        if (previous == beneficiary) return previous;
        *slot = beneficiary;

        event::emit(OperatorBeneficiaryChanged { collection_id, previous, beneficiary });
        previous
    }

    /// The witness gate both beneficiary writes share: an adapter must be
    /// registered, and `W` must be exactly its type.
    fun assert_authorized_adapter<W: drop>(self: &OperatorPayouts) {
        assert!(self.authorized_adapter.is_some(), ENoAuthorizedAdapter);
        assert!(
            *self.authorized_adapter.borrow() == type_name::with_defining_ids<W>(),
            EUnauthorizedAdapter,
        );
    }

    /// The set-if-absent write both the witness path above and tests land on.
    /// Set-if-absent is what makes a *second* registration attempt safe: it
    /// cannot capture a beneficiary an earlier registration established.
    /// Private, so no other module in the package can write a beneficiary
    /// without presenting the adapter witness.
    fun register_operator_beneficiary(
        self: &mut OperatorPayouts,
        collection_id: ID,
        beneficiary: address,
    ) {
        if (self.beneficiaries.contains(collection_id)) return;

        self.beneficiaries.add(collection_id, beneficiary);
        event::emit(OperatorBeneficiaryRegistered { collection_id, beneficiary });
    }

    /// Destroy a collection's payout mapping. Accrual continues — the rate is a
    /// property of the share class, not of the mapping — but claims abort until
    /// the storage unit's owner registers again through the adapter, so the
    /// share stays encumbered rather than paying an address the admin has
    /// disowned.
    public fun destroy_operator_beneficiary(
        self: &mut OperatorPayouts,
        collection_id: ID,
        _cap: &TriexAdminCap,
    ) {
        if (self.beneficiaries.contains(collection_id)) {
            self.beneficiaries.remove(collection_id);
            event::emit(OperatorBeneficiaryDestroyed { collection_id });
        };
    }

    public fun operator_beneficiary(self: &OperatorPayouts, collection_id: ID): Option<address> {
        if (self.beneficiaries.contains(collection_id)) {
            option::some(self.beneficiaries[collection_id])
        } else {
            option::none()
        }
    }

    #[test_only]
    /// Strip the genesis hub-share state, standing up the object an upgrade
    /// inherits: a `FeePolicy` shared before this feature existed, which
    /// therefore never ran `new_policy`. The only way to reach that state from
    /// a test, since every constructor seeds it.
    public fun strip_operator_share_genesis_for_testing(self: &mut FeePolicy) {
        let class_key = OperatorShareClassKey { class_id: 0 };
        if (df::exists_with_type<OperatorShareClassKey, OperatorShareClass>(&self.id, class_key)) {
            df::remove<OperatorShareClassKey, OperatorShareClass>(&mut self.id, class_key);
        };

        let default_key = DefaultOperatorShareKey {};
        if (df::exists_with_type<DefaultOperatorShareKey, u16>(&self.id, default_key)) {
            df::remove<DefaultOperatorShareKey, u16>(&mut self.id, default_key);
        };
    }

    #[test_only]
    /// Register a beneficiary without the adapter witness, for tests exercising
    /// the mapping itself rather than the registration gate.
    public fun register_operator_beneficiary_for_testing(
        self: &mut OperatorPayouts,
        collection_id: ID,
        beneficiary: address,
    ) {
        self.register_operator_beneficiary(collection_id, beneficiary);
    }
}
