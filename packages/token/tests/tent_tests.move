#[test_only]
module tent::tent_tests {
    use std::unit_test::{assert_eq, destroy};
    use sui::{
        coin::{Self, Coin, TreasuryCap},
        coin_registry::{Currency, MetadataCap},
        test_scenario::{Self as ts, Scenario}
    };
    use tent::TENT::{Self as tent, TENT};

    const PUBLISHER: address = @0xA;
    const HOLDER: address = @0xB;
    const COIN_REGISTRY: address = @0xc;

    fun publish(): Scenario {
        let mut s = ts::begin(PUBLISHER);
        tent::init_for_testing(s.ctx());
        s.next_tx(PUBLISHER);
        s
    }

    #[test]
    fun publish_gives_the_publisher_every_cap_and_the_initial_supply() {
        let s = publish();
        let treasury = s.take_from_sender<TreasuryCap<TENT>>();
        let metadata = s.take_from_sender<MetadataCap<TENT>>();
        let minted = s.take_from_sender<Coin<TENT>>();
        assert_eq!(tent::initial_supply(), 100_000 * 1_000_000);
        assert_eq!(minted.value(), tent::initial_supply());
        assert_eq!(treasury.total_supply(), tent::initial_supply());

        let currency = ts::take_from_address<Currency<TENT>>(&s, COIN_REGISTRY);
        assert_eq!(currency.symbol(), b"TENT".to_string());
        assert_eq!(currency.name(), b"Trinary Exchange Network Token".to_string());
        assert_eq!(currency.symbol(), tent::symbol().to_string());
        assert_eq!(currency.name(), tent::name().to_string());
        assert_eq!(currency.decimals(), tent::decimals());
        assert_eq!(currency.icon_url(), tent::icon_url().to_string());
        assert!(!currency.is_regulated());
        assert!(currency.is_metadata_cap_claimed());
        assert_eq!(currency.treasury_cap_id(), option::some(object::id(&treasury)));
        assert_eq!(currency.deny_cap_id(), option::none());
        assert_eq!(currency.metadata_cap_id(), option::some(object::id(&metadata)));

        destroy(currency);
        s.return_to_sender(treasury);
        s.return_to_sender(metadata);
        s.return_to_sender(minted);
        s.end();
    }

    #[test]
    fun the_supply_is_never_fixed() {
        let s = publish();
        let currency = ts::take_from_address<Currency<TENT>>(&s, COIN_REGISTRY);
        assert!(!currency.is_supply_fixed());
        assert!(!currency.is_supply_burn_only());
        destroy(currency);
        s.end();
    }

    #[test]
    fun the_treasury_cap_keeps_minting_and_burning() {
        let mut s = publish();
        let mut treasury = s.take_from_sender<TreasuryCap<TENT>>();
        let initial = tent::initial_supply();

        coin::mint_and_transfer(&mut treasury, 1_000, HOLDER, s.ctx());
        let mut kept = treasury.mint(500, s.ctx());
        assert_eq!(treasury.total_supply(), initial + 1_500);

        let burned = kept.split(200, s.ctx());
        assert_eq!(treasury.burn(burned), 200);
        assert_eq!(treasury.total_supply(), initial + 1_300);

        // Minting goes on after a burn.
        kept.join(treasury.mint(700, s.ctx()));
        assert_eq!(treasury.total_supply(), initial + 2_000);
        assert_eq!(treasury.burn(kept), 1_000);
        assert_eq!(treasury.total_supply(), initial + 1_000);

        // The initial supply burns like any other coin.
        let minted = s.take_from_sender<Coin<TENT>>();
        assert_eq!(treasury.burn(minted), initial);
        assert_eq!(treasury.total_supply(), 1_000);

        s.return_to_sender(treasury);
        s.end();
    }
}
