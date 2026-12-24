///|
fn order_row(id : Int64, customer : Int64, cents : Int64) -> OrderRow {
  { id, customer_id: customer, amount_cents: cents, }
}

///|
test "keyed comparison ignores return order" {
  let before = [order_row(1L, 10L, 1000L), order_row(2L, 20L, 2000L)]
  let after = [order_row(2L, 20L, 2000L), order_row(1L, 10L, 1000L)]
  assert_eq(compare_order_rows(before, after).length(), 0)
}

///|
test "compensating amount corruption preserves aggregate but changes two orders" {
  let before = [order_row(1L, 10L, 1000L), order_row(2L, 20L, 2000L)]
  let after = [order_row(1L, 10L, 900L), order_row(2L, 20L, 2100L)]
  let findings = compare_order_rows(before, after)
  assert_eq(findings.length(), 2)
  assert_true(findings[0] == OrderAmountChanged(1L, 1000L, 900L))
  assert_true(findings[1] == OrderAmountChanged(2L, 2000L, 2100L))
}

///|
test "valid foreign key reassignment violates relationship contract" {
  let before = [order_row(1L, 10L, 1000L)]
  let after = [order_row(1L, 20L, 1000L)]
  let findings = compare_order_rows(before, after)
  assert_eq(findings.length(), 1)
  assert_true(findings[0] == CustomerChanged(1L, 10L, 20L))
}

///|
test "same count and total may conceal replaced identity" {
  let before = [order_row(1L, 10L, 1000L)]
  let after = [order_row(2L, 10L, 1000L)]
  let findings = compare_order_rows(before, after)
  assert_eq(findings.length(), 2)
  assert_true(findings[0] == MissingOrder(1L))
  assert_true(findings[1] == UnexpectedOrder(2L))
}

///|
test "duplicate evidence must not silently overwrite values" {
  let before = [order_row(1L, 10L, 1000L), order_row(1L, 20L, 2000L)]
  let after = [order_row(2L, 10L, 3000L), order_row(2L, 10L, 3000L)]
  let findings = compare_order_rows(before, after)
  assert_eq(findings.length(), 2)
  assert_true(findings[0] == DuplicateBefore(1L))
  assert_true(findings[1] == DuplicateAfter(2L))
}
