/// Shared setup for the adapter suites: a real cycle-8 world (Entities with a
/// power grid and an Inventory, owner `AccessCap`s, the game's admin actions),
/// real warehouse_receipts vaults and `OperatorCap`s, and a triex `FeePolicy`
/// / `OperatorPayouts` / `Registry` / `Clock` with a multicoin fee class for
/// `HUB_USD`.
///
/// The world is built the way `warehouse_receipts::receipt_tests` builds it,
/// which is the way the game server sets it up: power and bridge actions are
/// admin actions, structures have no owner actions, and structure caps are
/// transferable. Every vault here is created with the owner cap held in the
/// owner's wallet (`create_vault_with_held_cap`); the operator cap goes to
/// that wallet too.
#[test_only]
module triex_hub_operator_adapter::test_world {
    use core::{
        access,
        access_cap::{Self, AccessCap},
        action,
        admin_service::{Self, AdminACL},
        entity::{Self, Entity},
        requirement::Requirement,
        test_helpers::{Self as world, claim, take_acl, take_registry, tenant}
    };
    use inventory::inventory as inv;
    use multicoin::multicoin::{Balance, Collection};
    use power::{grid_fuel, grid_generator, grid_load, grid_scenario, power_grid};
    use std::{string, unit_test};
    use sui::{clock, test_scenario::{Self as ts, Scenario}};
    use triex::{fee_policy::{Self, OperatorPayouts}, registry::{Self, Registry}};
    use triex_hub_operator_adapter::hub_adapter::{Self, HubAdapterWitness};
    use variant::variant::{Self, Variant, VariantRegistry};
    use warehouse_receipts::{
        port,
        receipt,
        vault::{Self, OperatorCap, VaultConfig, VaultRegistry}
    };

    /// The quote every hub pool here trades in.
    public struct HUB_USD has drop {}

    // World admin and sponsor (`core::test_helpers::admin`); also signs as the
    // Triex admin.
    const ADMIN: address = @0xA;
    // Where the treasury leg of a claim is paid. Signs nothing else.
    const TREASURY: address = @0x7EA5;

    // Component ids on every Creation built here.
    const INV: u64 = 0x51;
    const GENERATOR_ID: u64 = 0x71;
    const FUEL_BAY_ID: u64 = 0x72;
    const DRAW: u64 = 1_000_000_000;
    const CAPACITY: u64 = 1_000_000;

    // The in-game item the receipts represent: a unit item, so one receipt
    // unit is one item.
    const LENS: u64 = 55;
    const LENS_VARIANT: u64 = 7;
    const LENS_VOLUME: u64 = 2;
    const LENS_ASSET: u64 = (7 << 32) | 55;

    // World entity ids (`claim`'s in-game id): hubs from 100, ships from 200.
    const HUB_BASE: u64 = 100;
    const SHIP_BASE: u64 = 200;

    const COIN_CLASS: u16 = 1;
    const MULTICOIN_CLASS: u16 = 2;
    const SIX_DP: u128 = 1_000_000;

    public fun admin(): address { ADMIN }

    public fun treasury(): address { TREASURY }

    /// The receipt asset id, and the asset id of every hub pool here.
    public fun lens_asset(): u64 { LENS_ASSET }

    /// A hub entity and the wallet holding its caps. `vault_config`,
    /// `collection` and `operator_cap` are set once its vault exists.
    public struct Site has copy, drop {
        owner: address,
        hub: ID,
        vault_config: Option<ID>,
        collection: Option<ID>,
        operator_cap: Option<ID>,
    }

    public fun owner(self: &Site): address { self.owner }

    public fun hub(self: &Site): ID { self.hub }

    public fun vault_config(self: &Site): ID { *self.vault_config.borrow() }

    public fun collection(self: &Site): ID { *self.collection.borrow() }

    public fun operator_cap(self: &Site): ID { *self.operator_cap.borrow() }

    // === Bootstrap ===

    /// World (object registry, AdminACL with `ADMIN` as admin and sponsor),
    /// the warehouse_receipts `VaultRegistry`, `FeePolicy` (multicoin class
    /// for `HUB_USD`), `OperatorPayouts` with this package's adapter pinned
    /// and registration closed, `Registry` with `TREASURY` as treasury, and a
    /// shared `Clock`.
    ///
    /// Multicoin pricing can only be set up once an adapter is pinned, so the
    /// deploy order is: publish, pin, bootstrap. Registration is then closed
    /// again so each test decides when the path goes live, with `pin_adapter`.
    public fun setup(sc: &mut Scenario) {
        ts::next_tx(sc, ADMIN);
        world::setup(sc);
        vault::init_for_testing(sc.ctx());

        ts::next_tx(sc, ADMIN);
        {
            let mut acl = take_acl(sc);
            admin_service::add_sponsors(&mut acl, vector[ADMIN], sc.ctx());
            ts::return_shared(acl);

            let mut policy = fee_policy::create_for_testing(sc.ctx());
            let cap = registry::get_admin_cap_for_testing(sc.ctx());
            let mut payouts = fee_policy::create_payouts_for_testing(sc.ctx());
            payouts.pin_operator_adapter_for_testing<HubAdapterWitness>(&cap, sc.ctx());
            payouts.clear_operator_adapter(&cap);
            policy.bootstrap_quote<HUB_USD>(
                &payouts,
                COIN_CLASS,
                MULTICOIN_CLASS,
                SIX_DP,
                &cap,
                sc.ctx(),
            );
            policy.share_for_testing();
            fee_policy::share_payouts_for_testing(payouts);
            unit_test::destroy(cap);
            clock::create_for_testing(sc.ctx()).share_for_testing();
        };

        // `test_registry` makes its sender the treasury.
        ts::next_tx(sc, TREASURY);
        registry::test_registry(sc.ctx());

        ts::next_tx(sc, ADMIN);
        {
            let mut reg = ts::take_shared<Registry>(sc);
            let cap = registry::get_admin_cap_for_testing(sc.ctx());
            reg.add_approved_quote_unchecked<HUB_USD>(&cap);
            unit_test::destroy(cap);
            ts::return_shared(reg);
        };
    }

    // === World ===

    /// A hub for `owner` with no vault. `seed` keeps entity ids distinct.
    /// `online` fuels it and switches it on, which deposits need.
    public fun create_site(sc: &mut Scenario, owner: address, seed: u64, online: bool): Site {
        let hub = build_creation(sc, HUB_BASE + seed, owner);
        if (online) power_up(sc, hub, owner);
        Site {
            owner,
            hub,
            vault_config: option::none(),
            collection: option::none(),
            operator_cap: option::none(),
        }
    }

    /// A powered ship for `owner`, carrying `lens` LENS and docked at
    /// `site`'s hub. Returns its entity id.
    public fun docked_ship(
        sc: &mut Scenario,
        site: &Site,
        owner: address,
        seed: u64,
        lens: u64,
    ): ID {
        let ship = build_creation(sc, SHIP_BASE + seed, owner);
        power_up(sc, ship, owner);
        stock_lens(sc, ship, owner, lens);
        dock(sc, site.hub, ship);
        ship
    }

    /// `owner` checks `quantity` LENS in from their docked `ship` and gets the
    /// receipt back.
    public fun check_in(
        sc: &mut Scenario,
        site: &Site,
        ship: ID,
        owner: address,
        quantity: u64,
    ): Balance {
        ts::next_tx(sc, owner);
        let config = ts::take_shared_by_id<VaultConfig>(sc, site.vault_config());
        let mut collection = ts::take_shared_by_id<Collection>(sc, site.collection());
        let mut hub = ts::take_shared_by_id<Entity>(sc, site.hub);
        let mut ship_entity = ts::take_shared_by_id<Entity>(sc, ship);
        let cap = take_access_cap(sc, &ship_entity);
        let clock = clock::create_for_testing(sc.ctx());
        let receipts = port::check_in(
            &config,
            &mut collection,
            &mut hub,
            &mut ship_entity,
            &cap,
            INV,
            LENS_ASSET,
            quantity,
            &clock,
            sc.ctx(),
        );
        clock.destroy_for_testing();
        ts::return_to_sender(sc, cap);
        ts::return_shared(ship_entity);
        ts::return_shared(hub);
        ts::return_shared(collection);
        ts::return_shared(config);
        receipts
    }

    fun admin_action(
        e: &mut Entity,
        acl: &AdminACL,
        name: vector<u8>,
        reqs: vector<Requirement>,
        ctx: &mut TxContext,
    ) {
        let mut req = e.enable_admin_action(string::utf8(name), action::new(reqs), ctx);
        admin_service::verify_admin(&mut req, acl, ctx);
        e.complete_request(req);
    }

    /// A Creation with a power grid, generator, fuel bay and one Inventory,
    /// the game's admin actions, and a transferable owner cap minted to
    /// `owner`.
    fun build_creation(sc: &mut Scenario, id: u64, owner: address): ID {
        ts::next_tx(sc, ADMIN);
        let mut registry = take_registry(sc);
        let acl = take_acl(sc);
        let clock = clock::create_for_testing(sc.ctx());
        let mut e = claim(&mut registry, &acl, id, sc.ctx());

        let mut req = power_grid::install(&mut e, false, &clock, sc.ctx());
        admin_service::verify_admin(&mut req, &acl, sc.ctx());
        e.complete_request(req);
        let mut req = inv::install(
            &mut e,
            INV,
            1,
            option::none(),
            CAPACITY,
            DRAW,
            power_grid::firm(),
            0,
            0,
            false,
            &clock,
            sc.ctx(),
        );
        admin_service::verify_admin(&mut req, &acl, sc.ctx());
        e.complete_request(req);
        let mut req = grid_generator::install(
            &mut e,
            GENERATOR_ID,
            option::none(),
            7,
            vector[],
            grid_scenario::mw(10),
            100_000_000_000,
            5_000_000_000,
            false,
            &clock,
            sc.ctx(),
        );
        admin_service::verify_admin(&mut req, &acl, sc.ctx());
        e.complete_request(req);
        let mut req = grid_fuel::install(
            &mut e,
            FUEL_BAY_ID,
            option::none(),
            1_000 * grid_scenario::kg(),
            0,
            false,
            &clock,
            sc.ctx(),
        );
        admin_service::verify_admin(&mut req, &acl, sc.ctx());
        e.complete_request(req);

        let any = option::none<u64>();
        let operate = power_grid::operate_grid_requirement();
        admin_action(&mut e, &acl, b"set_power_grid", vector[operate], sc.ctx());
        let operate = power_grid::operate_grid_requirement();
        admin_action(&mut e, &acl, b"set_generator", vector[operate], sc.ctx());
        let operate = power_grid::operate_grid_requirement();
        admin_action(&mut e, &acl, b"set_fuel_bay", vector[operate], sc.ctx());
        let operate = power_grid::operate_grid_requirement();
        admin_action(&mut e, &acl, b"set_desired_state", vector[operate], sc.ctx());
        admin_action(
            &mut e,
            &acl,
            b"deposit_fuel",
            vector[power_grid::deposit_fuel_requirement(vector[], any, any, any, any)],
            sc.ctx(),
        );
        admin_action(
            &mut e,
            &acl,
            b"bridge_in",
            vector[
                access_cap::owner_requirement(),
                inv::bridge_in_requirement(INV, any, any, any, any),
            ],
            sc.ctx(),
        );

        let mut req = e.mint_access(owner, true, sc.ctx());
        admin_service::verify_admin(&mut req, &acl, sc.ctx());
        e.complete_request(req);

        let entity_id = e.id();
        entity::share(e);
        clock.destroy_for_testing();
        ts::return_shared(acl);
        ts::return_shared(registry);
        entity_id
    }

    /// Next tx: `signer` signs, the game (`ADMIN`) sponsors.
    fun next_tx_game_sponsored(sc: &mut Scenario, signer: address) {
        let epoch = sc.ctx().epoch();
        let timestamp = sc.ctx().epoch_timestamp_ms();
        let rgp = sc.ctx().reference_gas_price();
        let builder = ts::ctx_builder_from_sender(signer)
            .set_epoch(epoch)
            .set_epoch_timestamp(timestamp)
            .set_reference_gas_price(rgp)
            .set_sponsor(ADMIN);
        ts::next_with_context(sc, builder);
    }

    /// The owner refuels and switches everything on, through the game's
    /// actions.
    fun power_up(sc: &mut Scenario, entity_id: ID, owner: address) {
        let fuel_id = grid_scenario::fuel_variant(
            sc,
            7,
            90_000_000_000,
            14_000_000_000,
            5_000_000_000,
            0,
        );

        next_tx_game_sponsored(sc, owner);
        let mut e = ts::take_shared_by_id<Entity>(sc, entity_id);
        let cap = take_access_cap(sc, &e);
        let acl = take_acl(sc);
        let fuel = ts::take_immutable_by_id<Variant>(sc, fuel_id);
        let clock = clock::create_for_testing(sc.ctx());
        let mut req = e.interact(string::utf8(b"deposit_fuel"), sc.ctx());
        grid_fuel::deposit_fuel(&mut e, &mut req, FUEL_BAY_ID, &fuel, 100 * grid_scenario::kg(), &clock);
        access::verify_owner(&e, &mut req, &cap);
        admin_service::verify_sponsor(&mut req, &acl, sc.ctx());
        e.complete_request(req);
        ts::return_immutable(fuel);
        ts::return_shared(acl);

        let mut req = e.interact(string::utf8(b"set_fuel_bay"), sc.ctx());
        grid_fuel::set_fuel_bay(&mut e, &mut req, FUEL_BAY_ID, true, &clock);
        access::verify_owner(&e, &mut req, &cap);
        e.complete_request(req);
        let mut req = e.interact(string::utf8(b"set_power_grid"), sc.ctx());
        power_grid::set_power_grid(&mut e, &mut req, true, &clock);
        access::verify_owner(&e, &mut req, &cap);
        e.complete_request(req);
        let mut req = e.interact(string::utf8(b"set_generator"), sc.ctx());
        grid_generator::set_generator(&mut e, &mut req, GENERATOR_ID, true, &clock);
        access::verify_owner(&e, &mut req, &cap);
        e.complete_request(req);
        let mut req = e.interact(string::utf8(b"set_desired_state"), sc.ctx());
        grid_load::set_desired_state(&mut e, &mut req, INV, true, &clock);
        access::verify_owner(&e, &mut req, &cap);
        e.complete_request(req);

        clock.destroy_for_testing();
        ts::return_to_sender(sc, cap);
        ts::return_shared(e);
    }

    /// The game bridges `quantity` LENS into `ship` (owner signs, game
    /// sponsors).
    fun stock_lens(sc: &mut Scenario, ship: ID, owner: address, quantity: u64) {
        ts::next_tx(sc, ADMIN);
        let mut registry = ts::take_shared<VariantRegistry>(sc);
        let key = variant::new_key(tenant(), LENS, LENS_VARIANT);
        if (!registry.exists(key)) {
            registry.register_for_testing(
                tenant(),
                LENS,
                LENS_VARIANT,
                variant::units(),
                LENS_VOLUME,
                vector[],
                vector[],
                vector[],
            );
        };
        let record_id = object::id_from_address(registry.derive_id(key));
        ts::return_shared(registry);

        next_tx_game_sponsored(sc, owner);
        let mut e = ts::take_shared_by_id<Entity>(sc, ship);
        let cap = take_access_cap(sc, &e);
        let acl = take_acl(sc);
        let record = ts::take_immutable_by_id<Variant>(sc, record_id);
        let clock = clock::create_for_testing(sc.ctx());
        let mut req = e.interact(string::utf8(b"bridge_in"), sc.ctx());
        e.verify_owner(&mut req, &cap);
        inv::game_item_to_chain_inventory(&mut e, &mut req, &record, quantity);
        admin_service::verify_sponsor(&mut req, &acl, sc.ctx());
        grid_load::assert_online(&mut e, &mut req, &clock);
        access::verify_owner(&e, &mut req, &cap);
        e.complete_request(req);
        clock.destroy_for_testing();
        ts::return_immutable(record);
        ts::return_shared(acl);
        ts::return_to_sender(sc, cap);
        ts::return_shared(e);
    }

    fun dock(sc: &mut Scenario, hub_id: ID, ship_id: ID) {
        ts::next_tx(sc, ADMIN);
        let mut hub = ts::take_shared_by_id<Entity>(sc, hub_id);
        let mut ship = ts::take_shared_by_id<Entity>(sc, ship_id);
        let acl = take_acl(sc);
        let (mut hub_req, mut ship_req) = hub.dock(&mut ship);
        admin_service::verify_admin(&mut hub_req, &acl, sc.ctx());
        admin_service::verify_admin(&mut ship_req, &acl, sc.ctx());
        hub.complete_request(hub_req);
        ship.complete_request(ship_req);
        ts::return_shared(acl);
        ts::return_shared(ship);
        ts::return_shared(hub);
    }

    /// The sender's owner cap for `e`.
    fun take_access_cap(sc: &Scenario, e: &Entity): AccessCap {
        ts::take_from_sender_by_id<AccessCap>(sc, *e.access_cap_id().borrow())
    }

    // === Vaults ===

    /// Vault setup with no registration: `create_vault_with_held_cap`, then
    /// `share_vault`.
    public fun initialize_vault(sc: &mut Scenario, site: &mut Site) {
        ts::next_tx(sc, site.owner);
        let mut registry = ts::take_shared<VaultRegistry>(sc);
        let mut hub = ts::take_shared_by_id<Entity>(sc, site.hub);
        let cap = take_access_cap(sc, &hub);
        let (pending, operator) = receipt::create_vault_with_held_cap(
            &mut registry,
            &mut hub,
            cap,
            INV,
            sc.ctx(),
        );
        pending.share_vault();
        transfer::public_transfer(operator, site.owner);
        ts::return_shared(hub);
        ts::return_shared(registry);

        record_vault(sc, site);
    }

    /// The first-time setup PTB the app sends: `create_vault`, register
    /// `beneficiary` against the unshared vault with the operator cap it just
    /// returned, then `share_vault` — one transaction, one signature.
    public fun initialize_vault_and_register(
        sc: &mut Scenario,
        site: &mut Site,
        beneficiary: address,
    ) {
        initialize_vault_and_register_only(sc, site, beneficiary);
        record_vault(sc, site);
    }

    /// The setup PTB alone, leaving its events readable to the caller; follow
    /// with `record_vault`.
    public fun initialize_vault_and_register_only(
        sc: &mut Scenario,
        site: &Site,
        beneficiary: address,
    ) {
        ts::next_tx(sc, site.owner);
        let mut registry = ts::take_shared<VaultRegistry>(sc);
        let mut hub = ts::take_shared_by_id<Entity>(sc, site.hub);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let cap = take_access_cap(sc, &hub);

        let (pending, operator) = receipt::create_vault_with_held_cap(
            &mut registry,
            &mut hub,
            cap,
            INV,
            sc.ctx(),
        );
        hub_adapter::register_operator_for_new_vault(
            &mut payouts,
            &pending,
            &operator,
            beneficiary,
            sc.ctx(),
        );
        pending.share_vault();
        transfer::public_transfer(operator, site.owner);

        ts::return_shared(payouts);
        ts::return_shared(hub);
        ts::return_shared(registry);
    }

    /// Pick up the vault the previous transaction created. Only one vault is
    /// created per transaction, so the most recent config is this one, and
    /// its operator cap is the most recent one sent to the owner.
    public fun record_vault(sc: &mut Scenario, site: &mut Site) {
        ts::next_tx(sc, site.owner);
        let config = ts::take_shared<VaultConfig>(sc);
        assert!(config.entity_id() == site.hub);
        let operator = ts::take_from_sender<OperatorCap>(sc);
        config.assert_operator(&operator);
        site.vault_config = option::some(object::id(&config));
        site.collection = option::some(config.collection_id());
        site.operator_cap = option::some(object::id(&operator));
        ts::return_to_sender(sc, operator);
        ts::return_shared(config);
    }

    // === Adapter calls, as the cap holder's PTB makes them ===

    /// Open registration for the adapter `setup` pinned. On a real deploy the
    /// pin opens it in the same call; `setup` closes it again so tests can
    /// exercise both states.
    public fun pin_adapter(sc: &mut Scenario) {
        ts::next_tx(sc, ADMIN);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let cap = registry::get_admin_cap_for_testing(sc.ctx());
        payouts.set_operator_adapter<HubAdapterWitness>(&cap);
        unit_test::destroy(cap);
        ts::return_shared(payouts);
    }

    public fun clear_adapter(sc: &mut Scenario) {
        ts::next_tx(sc, ADMIN);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let cap = registry::get_admin_cap_for_testing(sc.ctx());
        payouts.clear_operator_adapter(&cap);
        unit_test::destroy(cap);
        ts::return_shared(payouts);
    }

    public fun destroy_beneficiary(sc: &mut Scenario, collection_id: ID) {
        ts::next_tx(sc, ADMIN);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let cap = registry::get_admin_cap_for_testing(sc.ctx());
        payouts.destroy_operator_beneficiary(collection_id, &cap);
        unit_test::destroy(cap);
        ts::return_shared(payouts);
    }

    /// `caller` presents operator cap `operator_cap` (which it must hold) and
    /// calls `register_operator` with `config_of`'s `VaultConfig`.
    public fun register(
        sc: &mut Scenario,
        caller: address,
        operator_cap: ID,
        config_of: &Site,
        beneficiary: address,
    ) {
        write(sc, caller, operator_cap, config_of, beneficiary, false)
    }

    /// As `register`, but `update_operator`.
    public fun update(
        sc: &mut Scenario,
        caller: address,
        operator_cap: ID,
        config_of: &Site,
        beneficiary: address,
    ) {
        write(sc, caller, operator_cap, config_of, beneficiary, true)
    }

    fun write(
        sc: &mut Scenario,
        caller: address,
        operator_cap: ID,
        config_of: &Site,
        beneficiary: address,
        rotate: bool,
    ) {
        ts::next_tx(sc, caller);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let config = ts::take_shared_by_id<VaultConfig>(sc, config_of.vault_config());
        let operator = ts::take_from_sender_by_id<OperatorCap>(sc, operator_cap);

        if (rotate) {
            hub_adapter::update_operator(&mut payouts, &config, &operator, beneficiary, sc.ctx());
        } else {
            hub_adapter::register_operator(&mut payouts, &config, &operator, beneficiary, sc.ctx());
        };

        ts::return_to_sender(sc, operator);
        ts::return_shared(config);
        ts::return_shared(payouts);
    }

    /// Send `site`'s operator cap to `buyer` — a sale of the hub.
    public fun transfer_operator_cap(sc: &mut Scenario, site: &mut Site, buyer: address) {
        ts::next_tx(sc, site.owner);
        let operator = ts::take_from_sender_by_id<OperatorCap>(sc, site.operator_cap());
        transfer::public_transfer(operator, buyer);
        site.owner = buyer;
    }

    /// The seller's hand-over as one transaction: `update_operator` to
    /// `beneficiary`, then send the same operator cap to `buyer`.
    public fun hand_over(sc: &mut Scenario, site: &mut Site, beneficiary: address, buyer: address) {
        ts::next_tx(sc, site.owner);
        let mut payouts = ts::take_shared<OperatorPayouts>(sc);
        let config = ts::take_shared_by_id<VaultConfig>(sc, site.vault_config());
        let operator = ts::take_from_sender_by_id<OperatorCap>(sc, site.operator_cap());

        hub_adapter::update_operator(&mut payouts, &config, &operator, beneficiary, sc.ctx());
        transfer::public_transfer(operator, buyer);

        ts::return_shared(config);
        ts::return_shared(payouts);
        site.owner = buyer;
    }

    public fun beneficiary(sc: &mut Scenario, collection_id: ID): Option<address> {
        ts::next_tx(sc, ADMIN);
        let payouts = ts::take_shared<OperatorPayouts>(sc);
        let beneficiary = payouts.operator_beneficiary(collection_id);
        ts::return_shared(payouts);
        beneficiary
    }
}
