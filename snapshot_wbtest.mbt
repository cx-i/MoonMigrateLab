///|
test "generic snapshots compare by key and field independent of input order" {
  let before = parse_snapshot(
    (
      #|[{"key":"b","fields":{"status":"ok","note":null}},{"key":"a","fields":{"price":"9007199254740993"}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"a","fields":{"price":"9007199254740993"}},{"key":"b","fields":{"note":null,"status":"ok"}}]
    ),
  )
  assert_eq(diff_snapshots(before, after).length(), 0)
}

///|
test "removed and inserted records, changed fields, and null versus missing" {
  let before = parse_snapshot(
    (
      #|[{"key":"x","fields":{"amount":"100","parent":"a","note":null}},{"key":"gone","fields":{}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"x","fields":{"amount":"99","parent":"b","new":null}},{"key":"fresh","fields":{}}]
    ),
  )
  let differences = diff_snapshots(before, after)
  assert_eq(differences.length(), 6)
  assert_true(differences[0] == MissingRecord("gone"))
  assert_true(differences[1] == ChangedField("x", "amount"))
  assert_true(differences[2] == MissingField("x", "note"))
  assert_true(differences[3] == ChangedField("x", "parent"))
  assert_true(differences[4] == AddedField("x", "new"))
  assert_true(differences[5] == AddedRecord("fresh"))
}

///|
test "large integer values encoded as exact text do not lose precision" {
  let left = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"9007199254740992"}}]
    ),
  )
  let right = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"9007199254740993"}}]
    ),
  )
  let differences = diff_snapshots(left, right)
  assert_eq(differences.length(), 1)
  assert_true(differences[0] == ChangedField("a", "amount"))
}

///|
test "duplicate record keys are rejected" {
  let result = Some(
    parse_snapshot(
      (
        #|[{"key":"a","fields":{}},{"key":"a","fields":{}}]
      ),
    ),
  ) catch {
    _ => None
  }
  assert_true(result is None)
}

///|
test "duplicate JSON fields are rejected" {
  let result = Some(
    parse_snapshot(
      (
        #|[{"key":"a","fields":{"x":"1","x":"2"}}]
      ),
    ),
  ) catch {
    _ => None
  }
  assert_true(result is None)
}

///|
test "strict value and shape validation" {
  for
    input in [
      "{}", "[1]", "[{\"key\":\"\",\"fields\":{}}]", "[{\"key\":\"x\",\"fields\":{},\"extra\":\"y\"}]",
      "[{\"key\":\"x\",\"fields\":{\"numeric\":1}}]", "[{\"key\":\"x\",\"fields\":{\"\":null}}]",
      "[",
    ] {
    let result = Some(parse_snapshot(input)) catch { _ => None }
    assert_true(result is None)
  }
}

///|
test "empty snapshot is handled explicitly" {
  let before = parse_snapshot("[]")
  let after = parse_snapshot("[]")
  assert_eq(diff_snapshots(before, after).length(), 0)
}
