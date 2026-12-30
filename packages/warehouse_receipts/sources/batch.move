/// Rows of a batch call, grouped so that each Inventory is used once.
///
/// A batch names one Inventory per row. The world moves many items in or out of
/// one Inventory under a single request (`inventory::deposit_batch`,
/// `withdraw_batch`), which costs far less than one request per item, so rows
/// are grouped by Inventory first and the `Item`s put back in row order after.
module warehouse_receipts::batch;

use inventory::item::Item;

// === Errors ===

#[error(code = 0)]
const ELengthMismatch: vector<u8> = b"Every row needs a value in each of the batch's vectors";
#[error(code = 1)]
const EEmptyBatch: vector<u8> = b"A batch needs at least one row";

// === Package Functions ===

/// Abort unless the batch has at least one row and every vector has one value per row.
public(package) fun assert_rows(lengths: vector<u64>) {
    assert!(lengths[0] > 0, EEmptyBatch);
    lengths.do!(|length| assert!(length == lengths[0], ELengthMismatch));
}

/// `ids`' distinct values, in the order they first appear, and the rows holding each.
public(package) fun group(ids: &vector<u64>): (vector<u64>, vector<vector<u64>>) {
    let mut keys: vector<u64> = vector[];
    let mut rows: vector<vector<u64>> = vector[];
    ids.length().do!(|row| {
        let (found, index) = keys.index_of(&ids[row]);
        if (found) (&mut rows[index]).push_back(row)
        else {
            keys.push_back(ids[row]);
            rows.push_back(vector[row]);
        }
    });
    (keys, rows)
}

/// `values` at `rows`, in that order.
public(package) fun pick<T: copy>(values: &vector<T>, rows: &vector<u64>): vector<T> {
    rows.map_ref!(|row| values[*row])
}

/// One empty slot per row.
public(package) fun slots(count: u64): vector<Option<Item>> {
    vector::tabulate!(count, |_| option::none())
}

/// Put `items`, one per row of `rows`, in their slots.
public(package) fun scatter(
    slots: &mut vector<Option<Item>>,
    rows: &vector<u64>,
    items: vector<Item>,
) {
    let mut i = 0;
    items.do!(|item| {
        slots[rows[i]].fill(item);
        i = i + 1;
    });
}

/// Take the items of `rows` out of their slots, in that order.
public(package) fun take(slots: &mut vector<Option<Item>>, rows: &vector<u64>): vector<Item> {
    rows.map_ref!(|row| slots[*row].extract())
}

/// Every slot's item, in row order. Every slot must be filled.
public(package) fun collect(slots: vector<Option<Item>>): vector<Item> {
    slots.map!(|slot| slot.destroy_some())
}

/// Destroy slots whose items were all taken.
public(package) fun destroy_empty(slots: vector<Option<Item>>) {
    slots.do!(|slot| slot.destroy_none());
}
