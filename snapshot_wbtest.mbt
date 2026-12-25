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

///|
test "allowed changes are exact, auditable, and do not hide structural changes" {
  let before = parse_snapshot(
    (
      #|[{"key":"a","fields":{"status":"old","note":"old","removed":"yes"}},{"key":"b","fields":{"status":"old"}},{"key":"gone","fields":{}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"a","fields":{"status":"new","note":"new","added":"yes"}},{"key":"b","fields":{"status":"new"}},{"key":"fresh","fields":{}}]
    ),
  )
  let rules : Array[AllowedChange] = [
    { key: "a", field: "status", },
    { key: "a", field: "removed", },
    { key: "a", field: "added", },
    { key: "gone", field: "status", },
  ]
  let comparison = compare_snapshots(before, after, rules)
  assert_eq(comparison.differences.length(), 6)
  assert_eq(comparison.allowed_changes.length(), 1)
  assert_true(comparison.allowed_changes[0] == ChangedField("a", "status"))
  assert_eq(comparison.unused_rules.length(), 3)
  assert_true(comparison.unused_rules[0] == rules[1])
  assert_true(comparison.differences.contains(ChangedField("b", "status")))
}

///|
test "all intended value changes may pass without concealing them in the report" {
  let before = parse_snapshot(
    (
      #|[{"key":"a","fields":{"status":"old"}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"a","fields":{"status":"new"}}]
    ),
  )
  let comparison = compare_snapshots(before, after, [
    { key: "a", field: "status", },
  ])
  assert_true(comparison.differences.is_empty())
  assert_eq(comparison.allowed_changes.length(), 1)
  let report = comparison_report(1, 1, comparison)
  assert_true(
    report is Object(fields) &&
    fields.get("status") == Some(Json::string("pass")),
  )
}

///|
test "summary omits identifiers but preserves counts and result status" {
  let before = parse_snapshot(
    (
      #|[{"key":"private-a","fields":{"secret-field":"old","remove":"1"}},{"key":"gone","fields":{}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"private-a","fields":{"secret-field":"new","add":"2"}},{"key":"fresh","fields":{}}]
    ),
  )
  let comp = compare_snapshots(before, after, [
    { key: "private-a", field: "secret-field", },
  ])
  let report = comparison_report(2, 2, comp, summary_only=true)
  guard report is Object(fields) else { fail("Expected summary object") }
  assert_eq(fields["status"], Json::string("fail"))
  assert_eq(fields["difference_count"], Json::number(4.0))
  assert_eq(fields["allowed_change_count"], Json::number(1.0))
  assert_true(fields.get("differences") is None)
  assert_true(fields.get("allowed_changes") is None)
  assert_true(fields.get("unused_rules") is None)
  guard fields["difference_counts"] is Object(counts) else {
    fail("Expected count object")
  }
  assert_eq(counts["missing_record"], Json::number(1.0))
  assert_eq(counts["added_record"], Json::number(1.0))
  assert_eq(counts["missing_field"], Json::number(1.0))
  assert_eq(counts["added_field"], Json::number(1.0))
  assert_eq(counts["changed_field"], Json::number(0.0))
}
