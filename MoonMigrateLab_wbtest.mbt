///|
test "healthy migration preserves count and integer amount" {
  let before : Snapshot = {
    row_count: 3L,
    amount_cents: 6000L,
    foreign_key_violations: 0,
  }
  let after : Snapshot = {
    row_count: 3L,
    amount_cents: 6000L,
    foreign_key_violations: 0,
  }
  assert_eq(compare(before, after).length(), 0)
}

///|
test "silent data loss reports both changed invariants" {
  let before : Snapshot = {
    row_count: 3L,
    amount_cents: 6000L,
    foreign_key_violations: 0,
  }
  let after : Snapshot = {
    row_count: 2L,
    amount_cents: 3000L,
    foreign_key_violations: 0,
  }
  let findings = compare(before, after)
  assert_eq(findings.length(), 2)
  assert_true(findings[0] == RowCountChanged(3L, 2L))
  assert_true(findings[1] == AmountChanged(6000L, 3000L))
}

///|
test "foreign key violation detected even if business totals match" {
  let before : Snapshot = {
    row_count: 3L,
    amount_cents: 6000L,
    foreign_key_violations: 0,
  }
  let after : Snapshot = {
    row_count: 3L,
    amount_cents: 6000L,
    foreign_key_violations: 1,
  }
  let findings = compare(before, after)
  assert_eq(findings.length(), 1)
  assert_true(findings[0] == ForeignKeyViolations(1))
}
