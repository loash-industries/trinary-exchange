/// `allocation` against every small case, compared with a search of all splits.
#[test_only]
module warehouse_receipts::allocation_tests;

use warehouse_receipts::allocation;

const MIN: u64 = 3;

/// A part the world lets move into an Inventory with `room`.
fun can_place(room: u64, part: u64): bool { part == 0 || (part >= MIN && part <= room) }

/// `amount` can be divided over three Inventories with `rooms`.
fun can_place_all(rooms: &vector<u64>, amount: u64): bool {
    let mut found = false;
    (amount + 1).do!(|a| if (!found && can_place(rooms[0], a)) (amount + 1 - a).do!(|b| {
        let c = amount - a - b;
        if (can_place(rooms[1], b) && can_place(rooms[2], c)) found = true
    }));
    found
}

fun assert_place(rooms: vector<u64>, amount: u64) {
    let parts = allocation::place(&rooms, amount, MIN);
    assert!(parts.is_some() == can_place_all(&rooms, amount));
    parts.do!(|parts| {
        let mut total = 0;
        rooms.zip_do!(parts, |room, part| {
            assert!(can_place(room, part));
            total = total + part;
        });
        assert!(total == amount);
    });
}

#[test]
fun place_finds_a_split_whenever_there_is_one() {
    7u64.do!(|a| 7u64.do!(|b| 7u64.do!(
        |c| 6u64.do!(|k| assert_place(vector[a + 2, b + 2, c + 2], 2 + k * 2)),
    )));
}

#[test]
fun place_fills_in_order() {
    assert!(allocation::place(&vector[9, 9, 9], 7, MIN) == option::some(vector[7, 0, 0]));
    assert!(allocation::place(&vector[4, 2, 9], 9, MIN) == option::some(vector[4, 0, 5]));
    assert!(allocation::place(&vector[8, 9], 10, MIN) == option::some(vector[7, 3]));
    // Two parts of 5 are impossible at a minimum of 3, one is not.
    assert!(allocation::place(&vector[4, 4, 5], 5, MIN) == option::some(vector[0, 0, 5]));
    let max = std::u64::max_value!();
    assert!(allocation::place(&vector[max, max], max, 1) == option::some(vector[max, 0]));
}

/// Whatever can be paid from the stacks taken together is paid, but for a rest
/// that what stays behind can pay as one stack.
fun assert_draw(stocks: vector<u64>, amount: u64) {
    let held = stocks.fold!(0, |sum, stock| sum + stock);
    if (!allocation::can_pay(held, amount, MIN)) return;
    let (parts, unpaid) = allocation::draw(&stocks, amount, MIN);
    let mut paid = 0;
    stocks.zip_do!(parts, |stock, part| {
        assert!(part == 0 || allocation::can_pay(stock, part, MIN));
        paid = paid + part;
    });
    assert!(paid + unpaid == amount);
    assert!(unpaid < 3 * MIN);
    assert!(unpaid == 0 || allocation::can_pay(held - paid, unpaid, MIN));
    // One stack that can pay is enough.
    if (stocks.any!(|stock| allocation::can_pay(*stock, amount, MIN))) {
        assert!(unpaid == 0 && parts.count!(|part| *part > 0) == 1);
    }
}

/// A stack the world would leave: none, or at least the minimum.
fun stack(i: u64): u64 { if (i == 0) 0 else i + MIN - 1 }

#[test]
fun draw_pays_whatever_the_stacks_hold() {
    9u64.do!(|a| 9u64.do!(|b| 9u64.do!(
        |c| 12u64.do!(|k| assert_draw(vector[stack(a), stack(b), stack(c)], MIN + k * 2)),
    )));
}

#[test]
fun draw_takes_in_order() {
    let (parts, unpaid) = allocation::draw(&vector[10, 0, 20, 30], 25, MIN);
    assert!(parts == vector[0, 0, 0, 25] && unpaid == 0);
    let (parts, unpaid) = allocation::draw(&vector[10, 0, 20, 20], 35, MIN);
    assert!(parts == vector[10, 0, 20, 5] && unpaid == 0);
    let (parts, unpaid) = allocation::draw(&vector[10, 10], 11, MIN);
    assert!(parts == vector[7, 4] && unpaid == 0);
}
