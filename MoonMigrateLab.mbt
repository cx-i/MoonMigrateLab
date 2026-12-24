///|
/// A small, deterministic data-contract snapshot for the order demo.
/// Counts and amounts are integers; no floating point currency arithmetic.
pub(all) struct Snapshot {
  row_count : Int64
  amount_cents : Int64
  foreign_key_violations : Int32
}

///|
#derive(Eq)
pub(all) enum Finding {
  RowCountChanged(Int64, Int64)
  AmountChanged(Int64, Int64)
  ForeignKeyViolations(Int32)
}

///|
/// Report changes in invariants the migration explicitly promises to preserve.
/// This compares evidence; it does not execute SQL or open a database.
pub fn compare(before : Snapshot, after : Snapshot) -> Array[Finding] {
  let findings : Array[Finding] = []
  if before.row_count != after.row_count {
    findings.push(RowCountChanged(before.row_count, after.row_count))
  }
  if before.amount_cents != after.amount_cents {
    findings.push(AmountChanged(before.amount_cents, after.amount_cents))
  }
  if after.foreign_key_violations > 0 {
    findings.push(ForeignKeyViolations(after.foreign_key_violations))
  }
  findings
}
