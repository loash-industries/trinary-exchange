/// The operator adapter `triex::fee_policy` trusts to say who a collection's
/// hub share is paid to.
///
/// `fee_policy::OperatorPayouts` records a `collection_id -> address` payout
/// mapping, written and
/// re-pointed only through a witness of the single adapter type the admin
/// pinned with `pin_operator_adapter`. The witness proves nothing by itself —
/// Triex cannot read a payload off it — so the binding between the collection
/// and the person writing is checked here, on every write, before
/// `HubAdapterWitness` is minted: the caller's warehouse_receipts
/// `OperatorCap` is the one `receipt::create_vault` issued for the
/// `VaultConfig` that custodies the collection.
///
/// Cycle 8: the world entity's owner `AccessCap` is parked on the
/// `VaultConfig` for good when the vault is created, so nobody holds a
/// structure cap for a vault hub any more. The `OperatorCap` is what stands
/// for "runs this hub": warehouse_receipts mints exactly one per vault, in
/// `create_vault`, and has no other constructor.
///
/// `collection_id` is read off the config rather than taken as an argument, so
/// there is no way to present one vault's operator cap and write another
/// collection's mapping.
///
/// The cap holder chooses the payout address — themselves, a partner, an
/// armature `TreasuryVault` — and can re-point it at any time. Rotation is what
/// keeps the payee under the *current* operator's control: an `OperatorCap` is
/// `store`, so it can be transferred or sold, and afterwards the old holder can
/// no longer write while the new one can. The mapping does not follow the cap
/// by itself, and accrued `operator_owed` follows the mapping at claim time, so
/// a clean hand-over is one PTB by the seller: `update_operator(buyer's
/// address)` → transfer the `OperatorCap`. A seller who wants the backlog
/// claims every pool first.
///
/// Every write emits an event carrying the world entity, the vault config, the
/// operator cap that authorized it and the signer, alongside `fee_policy`'s
/// own `OperatorBeneficiaryRegistered` / `OperatorBeneficiaryChanged`, so a
/// collection's payout history and who authorized each step read off the
/// event stream alone.
///
/// Trust: the `OperatorCap` holder is the only *user* who can write, but these
/// parties can also re-point a hub, and the guarantee holds only as far as
/// they are trusted:
/// - nobody through this package's `UpgradeCap`: an upgrade could mint
///   `HubAdapterWitness` freely, so `fee_policy::pin_operator_adapter` takes
///   that cap and deletes it in the same transaction as the pin. A pinned
///   adapter is always immutable;
/// - the warehouse_receipts `UpgradeCap` — the binding rests on one
///   `OperatorCap` per vault and on `OperatorCap.vault_id` never changing,
///   which only its code guarantees.
///
/// World no longer appears here: a vault's collection stays registrable as
/// long as its `OperatorCap` exists, whatever happens to the entity. The one
/// dead end is losing the cap (sent to an address nobody controls, wrapped
/// for good): the collection's payout address is then frozen at its last
/// value, and if the admin destroys it, nobody can register again.
///
/// Lifecycle: the pin lives on one `OperatorPayouts` for good, and it only
/// accepts the warehouse_receipts types this package was linked against. An
/// immutable adapter also keeps calling the `fee_policy` version it was linked
/// against. So this package is published and pinned once per
/// `OperatorPayouts`; a cycle that fresh-publishes triex gets a new one, and
/// this package is republished against it and pinned there. Fresh-publishing
/// warehouse_receipts *without* a fresh triex leaves new vaults unable to
/// register until triex itself is republished or upgraded.
module triex_hub_operator_adapter::hub_adapter {
    use sui::event;
    use triex::fee_policy::OperatorPayouts;
    use warehouse_receipts::{receipt::PendingVault, vault::{OperatorCap, VaultConfig}};

    // === Errors ===
    const ENotVaultOperator: u64 = 0;
    const EAlreadyRegistered: u64 = 1;

    // === Structs ===

    /// The witness `fee_policy::pin_operator_adapter` pins. Constructible only
    /// in this module, and only after `assert_vault_operator`.
    public struct HubAdapterWitness has drop {}

    // === Events ===

    /// A collection's first payout address, or its first after an admin
    /// destroy.
    public struct HubOperatorRegistered has copy, drop {
        collection_id: ID,
        entity_id: ID,
        vault_config_id: ID,
        operator_cap_id: ID,
        beneficiary: address,
        registered_by: address,
    }

    /// A registered payout address re-pointed by the vault's operator.
    public struct HubOperatorChanged has copy, drop {
        collection_id: ID,
        entity_id: ID,
        vault_config_id: ID,
        operator_cap_id: ID,
        previous: address,
        beneficiary: address,
        changed_by: address,
    }

    // === Public Functions ===

    /// Set the hub-share payout address for the collection `vault_config`
    /// custodies. One registration covers every multicoin pool in the
    /// collection, including pools created later, and releases any share
    /// already accrued on them to the next claim.
    ///
    /// Aborts if an address is already registered — `OperatorPayouts` would
    /// otherwise keep the first one silently; re-pointing is
    /// `update_operator`.
    public fun register_operator(
        payouts: &mut OperatorPayouts,
        vault_config: &VaultConfig,
        operator: &OperatorCap,
        beneficiary: address,
        ctx: &mut TxContext,
    ) {
        assert_vault_operator(vault_config, operator);

        let collection_id = vault_config.collection_id();
        assert!(payouts.operator_beneficiary(collection_id).is_none(), EAlreadyRegistered);

        payouts.register_operator_beneficiary_with_witness(
            collection_id,
            beneficiary,
            HubAdapterWitness {},
        );

        event::emit(HubOperatorRegistered {
            collection_id,
            entity_id: vault_config.entity_id(),
            vault_config_id: object::id(vault_config),
            operator_cap_id: object::id(operator),
            beneficiary,
            registered_by: ctx.sender(),
        });
    }

    /// `register_operator` for a vault created earlier in the same PTB by
    /// `warehouse_receipts::receipt::create_vault` and not yet shared — the
    /// hub's first-time setup, in one transaction:
    /// `create_vault` → `register_operator_for_new_vault` → `share_vault`.
    public fun register_operator_for_new_vault(
        payouts: &mut OperatorPayouts,
        pending: &PendingVault,
        operator: &OperatorCap,
        beneficiary: address,
        ctx: &mut TxContext,
    ) {
        register_operator(payouts, pending.pending_vault_config(), operator, beneficiary, ctx);
    }

    /// Re-point the collection's payout address. Only the current holder of
    /// the vault's `OperatorCap` can call it, so after the cap changes hands
    /// the new holder — and only the new holder — can take over the payee.
    ///
    /// `fee_policy` aborts if nothing is registered (registration is
    /// `register_operator`). If `beneficiary` is already the payee the call is
    /// a no-op with no events, so every `HubOperatorChanged` is a real change
    /// and the hand-over PTB above never fails on an unchanged payee.
    public fun update_operator(
        payouts: &mut OperatorPayouts,
        vault_config: &VaultConfig,
        operator: &OperatorCap,
        beneficiary: address,
        ctx: &mut TxContext,
    ) {
        assert_vault_operator(vault_config, operator);

        let collection_id = vault_config.collection_id();
        let previous = payouts.update_operator_beneficiary_with_witness(
            collection_id,
            beneficiary,
            HubAdapterWitness {},
        );
        if (previous == beneficiary) return;

        event::emit(HubOperatorChanged {
            collection_id,
            entity_id: vault_config.entity_id(),
            vault_config_id: object::id(vault_config),
            operator_cap_id: object::id(operator),
            previous,
            beneficiary,
            changed_by: ctx.sender(),
        });
    }

    // === Private Functions ===

    /// The whole access-control surface: the operator cap is the one issued
    /// for this vault. (`vault::assert_operator` checks the same, under
    /// warehouse_receipts' abort code; this keeps the adapter's own.)
    fun assert_vault_operator(vault_config: &VaultConfig, operator: &OperatorCap) {
        assert!(operator.operator_vault_id() == object::id(vault_config), ENotVaultOperator);
    }

    // === Test Functions ===

    #[test_only]
    public fun hub_operator_registered_parts(
        self: &HubOperatorRegistered,
    ): (ID, ID, ID, ID, address, address) {
        (
            self.collection_id,
            self.entity_id,
            self.vault_config_id,
            self.operator_cap_id,
            self.beneficiary,
            self.registered_by,
        )
    }

    #[test_only]
    public fun hub_operator_changed_parts(
        self: &HubOperatorChanged,
    ): (ID, ID, ID, ID, address, address, address) {
        (
            self.collection_id,
            self.entity_id,
            self.vault_config_id,
            self.operator_cap_id,
            self.previous,
            self.beneficiary,
            self.changed_by,
        )
    }
}
