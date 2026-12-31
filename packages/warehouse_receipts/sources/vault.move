/// Warehouse receipt vaults on world-contracts v1 with ADR 0007 access control.
///
/// One `VaultConfig` per world `Entity` (TRIEX-160): its UID is derived from the
/// shared `VaultRegistry` under the entity id, so a second vault for the same
/// entity aborts and anyone can derive the config's address without an index.
///
/// The config custodies two things: the MultiCoin `CollectionCap`, and the
/// entity's owner `AccessCap`, which sits on the config as a child object. Only
/// this package can lend it out (`access_cap::receive` needs the config's
/// `&mut UID`), and every loan is returned before the call ends.
///
/// A receipt's `asset_id` is `(variant_id << 32) | type_id`, the same composed
/// key the game client and the app already use, so no reverse table is needed.
///
/// Receipts are exact, 1:1 bearer claims. One receipt unit is the smallest
/// amount the world moves: 0.0001 kg for a mass item (10^5 base units at 9
/// decimals), one item for a unit item. Every Item the world creates is a whole
/// number of those, so a deposit converts exactly and any receipt amount is a
/// quantity the world accepts. The world's 0.01 kg minimum still applies to
/// every redemption and to what it leaves in the vault (ADR 0006), so holders of
/// the last few receipts of an item may need to join them to redeem.
///
/// `warehouse_receipts::custody` can hand the owner cap back at any time, unless
/// the operator has renounced that for good (`reclaim_renounced`). The config is
/// then *reclaimed*: it is
/// shared for good, so it stays, but its `entity_id` is 0x0, which no entity
/// has. Every mint, redemption and upkeep call checks `entity_id` first, in
/// every published version of this package, so none of them works until
/// `custody::resume_vault` binds the config to its entity again.
///
/// Versions. Every function added since version 1 takes the `VaultRegistry` and
/// aborts once the registry's `min_version` is above the `VERSION` it was
/// published with. `retire_older_versions` raises it to the newest version
/// published, so an upgrade can retire the code it replaces, e.g. a `reclaim`
/// without notice. Functions version 1 already had keep their version 1
/// signatures and cannot take the registry: those of every version stay
/// callable (they mint, redeem and run upkeep, and nothing else).
///
/// The config stores nothing per asset. A deposit reads the item's decimals
/// from the `Item`, which the world copies from the item's frozen `Variant`, and
/// records them on the receipt `Collection`, in multicoin's per-asset metadata
/// (`record_decimals`). A batch redemption reads them back, so it needs no
/// `Variant`. Multicoin deletes the record when the asset's supply reaches zero,
/// and the next deposit records it again. A record is never overwritten.
module warehouse_receipts::vault;

use core::access_cap::{Self, AccessCap, ReturnReceipt};
use multicoin::multicoin::{Self, Balance, Collection, CollectionCap};
use std::string::String;
use sui::{derived_object, dynamic_field as df, event, transfer::Receiving};
use variant::variant::{Self, Variant, VariantKey};

// === Errors ===

#[error(code = 0)]
const EWrongCollection: vector<u8> = b"Receipt is not from this vault's collection";
#[error(code = 1)]
const EVaultExists: vector<u8> = b"This entity already has a warehouse receipt vault";
#[error(code = 2)]
const EIdTooLarge: vector<u8> = b"type_id and variant_id must each fit in 32 bits";
#[error(code = 3)]
const EWrongCap: vector<u8> = b"AccessCap is not the one this vault custodies";
#[error(code = 4)]
const EWrongOperator: vector<u8> = b"OperatorCap belongs to a different vault";
#[error(code = 5)]
const EWrongTenant: vector<u8> = b"Item is from a different tenant than the vault";
#[error(code = 6)]
const ENotWholeUnit: vector<u8> = b"Item quantity is not a whole number of receipt units";
#[error(code = 7)]
const EWrongVariant: vector<u8> = b"Variant is not the item variant of this receipt";
#[error(code = 8)]
const ENotReclaimed: vector<u8> = b"Vault still holds its entity's owner cap";
#[error(code = 9)]
const EVersionRetired: vector<u8> =
    b"This version of warehouse_receipts is retired: call the latest one";
#[error(code = 10)]
const EDecimalsNotRecorded: vector<u8> =
    b"No item decimals recorded for this receipt asset: call receipt::record_decimals";
#[error(code = 11)]
const EDecimalsMismatch: vector<u8> = b"Item decimals differ from those recorded for this asset";
#[error(code = 12)]
const EVaultReclaimed: vector<u8> =
    b"Its owner has taken this vault's structure back: nothing deposits, redeems or runs upkeep until they resume it";

// === Versions ===

/// This version of the package. Raise it in every upgrade.
const VERSION: u64 = 2;

// === Constants ===

const MAX_U32: u64 = 0xFFFF_FFFF;
/// Decimals the game keeps (world `inventory::item`): finer base units move only
/// in whole steps of 10^(decimals - 4).
const GAME_DECIMALS: u8 = 4;
/// First byte of a decimals record in the collection's metadata: its format.
const DECIMALS_RECORD: u8 = 1;

// === Structs ===

/// Shared registry the vault configs derive from. Created once at publish.
public struct VaultRegistry has key {
    id: UID,
}

/// Dynamic-field key on the `VaultRegistry`, holding the oldest package version
/// whose functions still work (a `u64`). Absent until the first
/// `retire_older_versions`.
public struct MinVersionKey() has copy, drop, store;

/// Dynamic-field key on a `VaultConfig`, holding the package version that
/// created it (a `u64`). Absent on a vault created by version 1.
public struct CreatedByKey() has copy, drop, store;

/// Derivation key: the world entity a vault is bound to.
public struct VaultKey(ID) has copy, drop, store;

/// Dynamic-field key on a reclaimed `VaultConfig`, holding a `Reclaimed`.
public struct ReclaimedKey() has copy, drop, store;

public struct Reclaimed has drop, store {
    /// The entity the config was bound to.
    entity_id: ID,
}

/// Dynamic-field key on a `VaultConfig` whose operator gave up reclaiming it.
/// Nothing removes it.
public struct ReclaimRenouncedKey() has copy, drop, store;

/// The vault bound to one world entity. Shared. No `store`.
public struct VaultConfig has key {
    id: UID,
    /// World entity the receipts are backed by; 0x0 while reclaimed.
    entity_id: ID,
    /// The primary Inventory: the only one version 1's calls use. Every enabled
    /// Inventory backs the receipts equally; batch calls name theirs.
    inventory_id: u64,
    /// The entity's tenant; every receipt asset is a variant in it.
    tenant: String,
    /// The entity's owner cap, parked on this object.
    access_cap_id: ID,
    collection_cap: CollectionCap,
}

/// Held by whoever runs the hub. Replaces "holds the storage unit's OwnerCap"
/// for hub-operator registration, operator-only upkeep and `custody::reclaim`.
/// At most one exists per vault: `reclaim` deletes it, `resume_vault` issues a new one.
public struct OperatorCap has key, store {
    id: UID,
    vault_id: ID,
}

// === Events ===

/// Functions of every version below `min_version` abort from now on.
public struct VersionsRetiredEvent has copy, drop {
    min_version: u64,
}

// === Init ===

fun init(ctx: &mut TxContext) {
    transfer::share_object(VaultRegistry { id: object::new(ctx) });
}

// === Package Functions ===

public(package) fun create(
    registry: &mut VaultRegistry,
    entity_id: ID,
    tenant: String,
    inventory_id: u64,
    access_cap_id: ID,
    ctx: &mut TxContext,
): (VaultConfig, Collection, OperatorCap) {
    registry.assert_current();
    assert!(!derived_object::exists(&registry.id, VaultKey(entity_id)), EVaultExists);
    let id = derived_object::claim(&mut registry.id, VaultKey(entity_id));
    let (collection, collection_cap) = multicoin::new_collection(ctx);
    let operator = OperatorCap { id: object::new(ctx), vault_id: id.to_inner() };
    let mut config = VaultConfig {
        id,
        entity_id,
        inventory_id,
        tenant,
        access_cap_id,
        collection_cap,
    };
    df::add(&mut config.id, CreatedByKey(), VERSION);
    (config, collection, operator)
}

public(package) fun share(config: VaultConfig) {
    transfer::share_object(config);
}

/// Lend the custodied owner cap. The receipt is return-only: the caller must
/// hand both back to `take_back_cap` before the transaction ends.
public(package) fun lend_cap(
    config: &mut VaultConfig,
    ticket: Receiving<AccessCap>,
): (AccessCap, ReturnReceipt) {
    let (cap, receipt) = access_cap::receive(&mut config.id, ticket);
    assert!(object::id(&cap) == config.access_cap_id, EWrongCap);
    (cap, receipt)
}

public(package) fun take_back_cap(
    config: &mut VaultConfig,
    cap: AccessCap,
    receipt: ReturnReceipt,
) {
    access_cap::return_to(&mut config.id, cap, receipt);
}

/// Give the custodied owner cap to `new_owner` and unbind the config from its
/// entity. Receipts still out stay as they are.
public(package) fun release_cap(
    config: &mut VaultConfig,
    cap: AccessCap,
    receipt: ReturnReceipt,
    new_owner: address,
) {
    access_cap::transfer_from(&mut config.id, cap, receipt, new_owner);
    df::add(&mut config.id, ReclaimedKey(), Reclaimed { entity_id: config.entity_id });
    config.entity_id = @0x0.to_id();
}

/// Bind a reclaimed config to its entity again, over primary Inventory
/// `inventory_id` and owner cap `access_cap_id`. Returns the new `OperatorCap`.
public(package) fun rebind(
    config: &mut VaultConfig,
    inventory_id: u64,
    access_cap_id: ID,
    ctx: &mut TxContext,
): OperatorCap {
    assert!(config.is_reclaimed(), ENotReclaimed);
    let Reclaimed { entity_id } = df::remove(&mut config.id, ReclaimedKey());
    config.entity_id = entity_id;
    config.inventory_id = inventory_id;
    config.access_cap_id = access_cap_id;
    // `reclaim` deleted the last one.
    OperatorCap { id: object::new(ctx), vault_id: object::id(config) }
}

public(package) fun destroy_operator(cap: OperatorCap) {
    let OperatorCap { id, vault_id: _ } = cap;
    id.delete();
}

public(package) fun renounce_reclaim(config: &mut VaultConfig) {
    df::add(&mut config.id, ReclaimRenouncedKey(), true);
}

/// Mint receipts for `quantity` base units of `key`, an item with `decimals`.
/// Returns the receipt, worth exactly `quantity / unit_for_decimals(decimals)` units.
public(package) fun mint(
    config: &VaultConfig,
    collection: &mut Collection,
    key: VariantKey,
    quantity: u64,
    decimals: u8,
    ctx: &mut TxContext,
): Balance {
    assert!(key.tenant() == config.tenant, EWrongTenant);
    let asset_id = asset_id(&key);
    let unit = unit_for_decimals(decimals);
    // The world only creates whole steps, so this never rounds.
    assert!(quantity % unit == 0, ENotWholeUnit);
    multicoin::mint_balance(&config.collection_cap, collection, asset_id, quantity / unit, ctx)
}

/// Burn a receipt from this vault's collection. `variant` must be the world
/// record of the receipt's item variant. Returns `(key, quantity, amount)`: the
/// item variant, the base units it frees, and the receipt units burned.
public(package) fun burn(
    config: &VaultConfig,
    collection: &mut Collection,
    receipt: Balance,
    variant: &Variant,
    ctx: &TxContext,
): (VariantKey, u64, u64) {
    assert!(receipt.collection_id() == collection_id(config), EWrongCollection);
    let key = asset_key(config, receipt.asset_id());
    assert!(variant.key() == key, EWrongVariant);
    let unit = receipt_unit(variant);
    let amount = multicoin::burn(collection, receipt, ctx);
    // Overflows only for a claim larger than any u64 stack, whose withdraw would abort anyway.
    (key, amount * unit, amount)
}

/// Abort while the vault is reclaimed, with an error that says so. Version 1's
/// code meets the same state as a wrong entity.
public(package) fun assert_not_reclaimed(config: &VaultConfig) {
    assert!(!config.is_reclaimed(), EVaultReclaimed);
}

/// Abort if this version of the package is retired.
public(package) fun assert_current(registry: &VaultRegistry) {
    assert!(registry.min_version() <= VERSION, EVersionRetired);
}

// === Public Functions ===

/// Retire every version of this package older than this one: their functions
/// that take the registry abort from now on. Anyone may call it, as it only
/// ever moves to code the package's publisher has published. Does nothing if
/// they are retired already.
public fun retire_older_versions(registry: &mut VaultRegistry) {
    if (registry.min_version() >= VERSION) return;
    if (df::exists(&registry.id, MinVersionKey())) {
        *df::borrow_mut(&mut registry.id, MinVersionKey()) = VERSION;
    } else {
        df::add(&mut registry.id, MinVersionKey(), VERSION);
    };
    event::emit(VersionsRetiredEvent { min_version: VERSION });
}

/// Record that receipt `asset_id` is for an item with `decimals`, unless it is
/// recorded already, in which case they must match. `decimals` must come from a
/// world `Item` or `Variant` of the asset.
public(package) fun record_decimals(
    config: &VaultConfig,
    collection: &mut Collection,
    asset_id: u64,
    decimals: u8,
) {
    if (multicoin::has_metadata(collection, asset_id)) {
        assert!(config.recorded_decimals(collection, asset_id) == decimals, EDecimalsMismatch);
    } else {
        multicoin::set_metadata(
            &config.collection_cap,
            collection,
            asset_id,
            vector[DECIMALS_RECORD, decimals],
        );
    }
}

/// `burn` with the item decimals recorded for the receipt's asset, for a caller
/// with no `Variant`. Returns `(key, quantity, amount, decimals)`.
public(package) fun burn_recorded(
    config: &VaultConfig,
    collection: &mut Collection,
    receipt: Balance,
    ctx: &TxContext,
): (VariantKey, u64, u64, u8) {
    assert!(receipt.collection_id() == collection_id(config), EWrongCollection);
    let asset_id = receipt.asset_id();
    let key = asset_key(config, asset_id);
    // Before burning: burning the last receipt deletes the record.
    let decimals = config.recorded_decimals(collection, asset_id);
    let unit = unit_for_decimals(decimals);
    let amount = multicoin::burn(collection, receipt, ctx);
    (key, amount * unit, amount, decimals)
}

// === View Functions ===

/// Whether item decimals are recorded for receipt `asset_id`.
public fun has_recorded_decimals(
    config: &VaultConfig,
    collection: &Collection,
    asset_id: u64,
): bool {
    assert!(object::id(collection) == collection_id(config), EWrongCollection);
    multicoin::has_metadata(collection, asset_id)
}

/// The item decimals recorded for receipt `asset_id`.
public fun recorded_decimals(config: &VaultConfig, collection: &Collection, asset_id: u64): u8 {
    assert!(config.has_recorded_decimals(collection, asset_id), EDecimalsNotRecorded);
    let record = multicoin::get_metadata(collection, asset_id);
    assert!(record.length() == 2 && record[0] == DECIMALS_RECORD, EDecimalsNotRecorded);
    record[1]
}

/// The oldest package version whose functions still work. Version 1 has no
/// version check, so 1 means every version works.
public fun min_version(registry: &VaultRegistry): u64 {
    if (df::exists(&registry.id, MinVersionKey())) *df::borrow(&registry.id, MinVersionKey())
    else 1
}

/// The package version that created the vault.
public fun created_by(config: &VaultConfig): u64 {
    if (df::exists(&config.id, CreatedByKey())) *df::borrow(&config.id, CreatedByKey()) else 1
}

/// The entity backing the receipts; 0x0 while the vault is reclaimed.
public fun entity_id(config: &VaultConfig): ID { config.entity_id }

/// The owner took the entity's cap back: the vault does nothing until resumed.
public fun is_reclaimed(config: &VaultConfig): bool {
    df::exists(&config.id, ReclaimedKey())
}

/// The entity's owner cap can never leave this vault: only a redemption frees
/// the items behind its receipts (see `receipt` for what no vault can stop).
/// True when the operator renounced reclaim, and for every vault version 1
/// created: its receipts were sold before reclaim existed.
public fun reclaim_renounced(config: &VaultConfig): bool {
    df::exists(&config.id, ReclaimRenouncedKey()) || config.created_by() == 1
}

/// The entity this vault belongs to, reclaimed or not.
public fun home_entity_id(config: &VaultConfig): ID {
    if (config.is_reclaimed()) config.reclaimed().entity_id else config.entity_id
}

public fun inventory_id(config: &VaultConfig): u64 { config.inventory_id }

public fun tenant(config: &VaultConfig): String { config.tenant }

public fun access_cap_id(config: &VaultConfig): ID { config.access_cap_id }

/// Address the custodied owner cap is parked on.
public fun custody_address(config: &VaultConfig): address { config.id.to_address() }

public fun collection_id(config: &VaultConfig): ID {
    multicoin::cap_collection_id(&config.collection_cap)
}

public fun total_supply(collection: &Collection, asset_id: u64): u64 {
    multicoin::total_supply(collection, asset_id)
}

/// Base units of an item with `decimals` per receipt unit: 10^(decimals - 4)
/// for mass items (10^5, 0.0001 kg), 1 for unit items.
public fun unit_for_decimals(decimals: u8): u64 {
    if (decimals > GAME_DECIMALS) std::u64::pow(10, decimals - GAME_DECIMALS) else 1
}

/// Display decimals of a receipt for an item with `decimals`: 4 for mass items
/// (12_345 units is 1.2345 kg), 0 for unit items.
public fun receipt_decimals_for(decimals: u8): u8 {
    if (decimals > GAME_DECIMALS) GAME_DECIMALS else decimals
}

/// Base units per receipt unit of the item variant `variant` records.
public fun receipt_unit(variant: &Variant): u64 { unit_for_decimals(variant.decimals()) }

public fun operator_vault_id(cap: &OperatorCap): ID { cap.vault_id }

public fun assert_operator(config: &VaultConfig, cap: &OperatorCap) {
    assert!(cap.vault_id == object::id(config), EWrongOperator);
}

/// Receipt asset id for item variant `key`: `(variant_id << 32) | type_id`.
public fun asset_id(key: &VariantKey): u64 {
    let type_id = key.type_id();
    let variant_id = key.variant_id();
    assert!(type_id <= MAX_U32 && variant_id <= MAX_U32, EIdTooLarge);
    (variant_id << 32) | type_id
}

/// The item variant behind receipt `asset_id` in this vault's tenant.
public fun asset_key(config: &VaultConfig, asset_id: u64): VariantKey {
    variant::new_key(config.tenant, asset_id & MAX_U32, asset_id >> 32)
}

public fun has_vault(registry: &VaultRegistry, entity_id: ID): bool {
    derived_object::exists(&registry.id, VaultKey(entity_id))
}

/// The address `entity_id`'s `VaultConfig` has (or will have).
public fun vault_address(registry: &VaultRegistry, entity_id: ID): address {
    derived_object::derive_address(object::id(registry), VaultKey(entity_id))
}

// === Private Functions ===

fun reclaimed(config: &VaultConfig): &Reclaimed {
    df::borrow(&config.id, ReclaimedKey())
}

// === Test Functions ===

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}

/// Make `config` look created by version 1.
#[test_only]
public fun as_version_1_for_testing(config: &mut VaultConfig) {
    let _: u64 = df::remove(&mut config.id, CreatedByKey());
}

/// Retire every version below `min_version`, as a later upgrade would.
#[test_only]
public fun set_min_version_for_testing(registry: &mut VaultRegistry, min_version: u64) {
    if (df::exists(&registry.id, MinVersionKey())) {
        *df::borrow_mut(&mut registry.id, MinVersionKey()) = min_version;
    } else {
        df::add(&mut registry.id, MinVersionKey(), min_version);
    }
}

#[test_only]
public fun version(): u64 { VERSION }

#[test_only]
public fun retired_min_version(e: &VersionsRetiredEvent): u64 { e.min_version }
