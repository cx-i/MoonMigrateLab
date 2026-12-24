///|
/// Business data for the synthetic order scenario. Values are exact integers.
pub(all) struct OrderRow {
  id : Int64
  customer_id : Int64
  amount_cents : Int64
}

///|
#derive(Eq)
pub(all) enum RowFinding {
  DuplicateBefore(Int64)
  DuplicateAfter(Int64)
  MissingOrder(Int64)
  UnexpectedOrder(Int64)
  CustomerChanged(Int64, Int64, Int64)
  OrderAmountChanged(Int64, Int64, Int64)
}

///|
/// Compare individual order records by their declared business key.
/// Duplicate keys invalidate the evidence; do not compare ambiguous records.
/// Use a stable SQL order in the loader to make finding order reproducible.
pub fn compare_order_rows(
  before : Array[OrderRow],
  after : Array[OrderRow],
) -> Array[RowFinding] {
  let findings : Array[RowFinding] = []
  let old_by_id : Map[Int64, OrderRow] = Map([], capacity=before.length())
  let new_by_id : Map[Int64, OrderRow] = Map([], capacity=after.length())
  for row in before {
    match old_by_id.get(row.id) {
      Some(_) => findings.push(DuplicateBefore(row.id))
      None => old_by_id.set(row.id, row)
    }
  }
  for row in after {
    match new_by_id.get(row.id) {
      Some(_) => findings.push(DuplicateAfter(row.id))
      None => new_by_id.set(row.id, row)
    }
  }
  if findings.length() > 0 {
    return findings
  }
  for row in before {
    match new_by_id.get(row.id) {
      None => findings.push(MissingOrder(row.id))
      Some(updated) => {
        if row.customer_id != updated.customer_id {
          findings.push(
            CustomerChanged(row.id, row.customer_id, updated.customer_id),
          )
        }
        if row.amount_cents != updated.amount_cents {
          findings.push(
            OrderAmountChanged(row.id, row.amount_cents, updated.amount_cents),
          )
        }
      }
    }
  }
  for row in after {
    if old_by_id.get(row.id) is None {
      findings.push(UnexpectedOrder(row.id))
    }
  }
  findings
}
