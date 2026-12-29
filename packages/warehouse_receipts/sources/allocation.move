/// How an amount of one item is divided over a vault's Inventories.
///
/// The world moves no less than a smallest amount of an item (`min`: 0.01 kg for
/// mass, 1 for unit items) and leaves no smaller stack behind. These functions
/// only do the arithmetic: `receipt` reads the Inventories and moves the items.
module warehouse_receipts::allocation;

// === Package Functions ===

/// Divide `amount` over Inventories with `rooms` left, filling them in order.
/// Returns the part for each, 0 or at least `min`; `none` if there is no way.
public(package) fun place(rooms: &vector<u64>, amount: u64, min: u64): Option<vector<u64>> {
    // More parts than this could not all reach `min`.
    let most_parts = amount / min;
    let mut chosen = vector<u64>[];
    let mut total = 0u128;
    let mut i = 0;
    while (total < (amount as u128) && i < rooms.length()) {
        if (rooms[i] >= min) {
            chosen.push_back(i);
            total = total + (rooms[i] as u128);
            if (chosen.length() > most_parts) {
                let mut smallest = 0;
                chosen.length().do!(
                    |j| if (rooms[chosen[j]] < rooms[chosen[smallest]]) smallest = j,
                );
                total = total - (rooms[chosen.remove(smallest)] as u128);
            }
        };
        i = i + 1;
    };
    if (amount == 0 || total < (amount as u128)) return option::none();

    let mut parts = vector::tabulate!(rooms.length(), |_| 0);
    let mut extra = amount - chosen.length() * min;
    chosen.do!(|j| {
        let more = extra.min(rooms[j] - min);
        *&mut parts[j] = min + more;
        extra = extra - more;
    });
    option::some(parts)
}

/// Divide `amount`, at least `min`, over Inventories holding `stocks`. One that
/// can pay everything still due does; otherwise they are drained in order.
/// Returns what to take from each, which the world allows, and what is left
/// unpaid. If `stocks` add up to `amount`, or to at least `min` more, that is
/// less than `3 * min`, and what stays behind can pay it as a single stack.
public(package) fun draw(stocks: &vector<u64>, amount: u64, min: u64): (vector<u64>, u64) {
    let mut parts = vector::tabulate!(stocks.length(), |_| 0);
    let mut due = amount;
    let mut i = 0;
    loop {
        let mut j = 0;
        while (j < stocks.length()) {
            if (parts[j] == 0 && can_pay(stocks[j], due, min)) {
                *&mut parts[j] = due;
                return (parts, 0)
            };
            j = j + 1;
        };
        if (i == stocks.length()) return (parts, due);

        let stock = stocks[i];
        let smaller = stock.min(due);
        let part = if (stock >= min && stock < due && due - stock >= min) stock
        // `stock` and `due` are within `min` of each other. Take a little less,
        // so that what stays behind and what is still due both reach `min`.
        else if (smaller >= 2 * min) smaller - min
        else 0;
        *&mut parts[i] = part;
        due = due - part;
        i = i + 1;
    }
}

/// The world lets `amount` be taken from a stack of `stock`.
public(package) fun can_pay(stock: u64, amount: u64, min: u64): bool {
    amount >= min && (stock == amount || (stock > amount && stock - amount >= min))
}
