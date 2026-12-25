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

///|
test "exact target policy passes only matching changes" {
  let before = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"100","note":"old","unrelated":"x"}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"90","note":null,"unrelated":"y"}}]
    ),
  )
  let policy = parse_expectations(
    (
      #|[{"key":"a","fields":{"note":null,"amount":"90"}}]
    ),
  )
  let comp = compare_snapshots(before, after, [], expected=policy)
  assert_eq(comp.allowed_changes.length(), 2)
  assert_eq(comp.differences.length(), 1)
  assert_eq(comp.expectation_failures.length(), 0)
  assert_false(comp.passed())
}

///|
test "wrong or absent expected values fail even on identical snapshots" {
  let snapshot = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"100","note":null}}]
    ),
  )
  let policy = parse_expectations(
    (
      #|[{"key":"a","fields":{"amount":"90","note":"","missing":null}},{"key":"b","fields":{"amount":"0"}}]
    ),
  )
  let comp = compare_snapshots(snapshot, snapshot, [], expected=policy)
  assert_eq(comp.differences.length(), 0)
  assert_eq(comp.expectation_failures.length(), 4)
  assert_false(comp.passed())
  assert_eq(comp.expectation_failures[0].reason, "value_mismatch")
  assert_eq(comp.expectation_failures[1].reason, "missing_field")
  assert_eq(comp.expectation_failures[2].reason, "value_mismatch")
  assert_eq(comp.expectation_failures[3].reason, "missing_record")
  let report = comparison_report(1, 1, comp, summary_only=true)
  guard report is Object(fields) else { fail("Expected report") }
  assert_eq(fields["expectation_count"], Json::number(4.0))
  assert_eq(fields["expectation_failure_count"], Json::number(4.0))
  assert_eq(fields["status"], Json::string("fail"))
  assert_true(fields.get("expectation_failures") is None)
}

///|
test "a matching target cannot hide a newly added field or record" {
  let before = parse_snapshot(
    (
      #|[{"key":"a","fields":{}}]
    ),
  )
  let after = parse_snapshot(
    (
      #|[{"key":"a","fields":{"amount":"90"}},{"key":"b","fields":{"amount":"0"}}]
    ),
  )
  let policy = parse_expectations(
    (
      #|[{"key":"a","fields":{"amount":"90"}},{"key":"b","fields":{"amount":"0"}}]
    ),
  )
  let comp = compare_snapshots(before, after, [], expected=policy)
  assert_eq(comp.differences.length(), 2)
  assert_true(comp.allowed_changes.is_empty())
  assert_true(comp.expectation_failures.is_empty())
  assert_false(comp.passed())
}

///|
test "empty, ambiguous and overlarge expectation policies are rejected" {
  for
    source in [
      "[]",
      (
        #|[{"key":"a","fields":{}}]
      ),
      (
        #|[{"key":"a","fields":{"x":null}},{"key":"a","fields":{"x":"empty"}}]
      ),
      (
        #|[{"key":"a","fields":{"x":"0","x":"1"}}]
      ),
      (
        #|[{"key":"a","fields":{"x":0}}]
      ),
    ] {
    let result = Some(parse_expectations(source)) catch { _ => None }
    assert_true(result is None)
  }
  let fields : Map[String, Json] = Map([])
  for i in 0..<257 {
    fields.set(i.to_string(), Json::null())
  }
  let source = Json::array([
    Json::object(
      Map([("key", Json::string("a")), ("fields", Json::object(fields))]),
    ),
  ]).stringify()
  let result = Some(parse_expectations(source)) catch { _ => None }
  assert_true(result is None)
}

///|
test "snapshot profile distinguishes null, empty strings, and empty records" {
  let snapshot = parse_snapshot(
    (
      #|[{"key":"a","fields":{"shared":null,"empty":""}},{"key":"b","fields":{"shared":"ok"}},{"key":"c","fields":{}}]
    ),
  )
  let profile = snapshot_profile(snapshot, min_records=3)
  guard profile is Object(fields) else { fail("Expected profile") }
  assert_eq(fields["status"], Json::string("pass"))
  assert_eq(fields["record_count"], Json::number(3.0))
  assert_eq(fields["field_count"], Json::number(3.0))
  assert_eq(fields["distinct_field_count"], Json::number(2.0))
  assert_eq(fields["null_count"], Json::number(1.0))
  assert_eq(fields["empty_string_count"], Json::number(1.0))
  assert_eq(fields["empty_record_count"], Json::number(1.0))
}

///|
test "minimum-record guard catches equal but empty or short exports" {
  let snapshot = parse_snapshot("[]")
  let comp = compare_snapshots(snapshot, snapshot, [])
  assert_true(comp.passed())
  let profile = snapshot_profile(snapshot, min_records=1)
  guard profile is Object(fields) else { fail("Expected profile") }
  assert_eq(fields["status"], Json::string("fail"))
  assert_eq(fields["below_minimum"], Json::boolean(true))
  for summary in [false, true] {
    let report = comparison_report(
      0,
      0,
      comp,
      min_records=1,
      summary_only=summary,
    )
    guard report is Object(fields) else { fail("Expected report") }
    assert_eq(fields["status"], Json::string("fail"))
    assert_eq(fields["before_below_minimum"], Json::boolean(true))
    assert_eq(fields["after_below_minimum"], Json::boolean(true))
    assert_eq(fields["difference_count"], Json::number(0.0))
  }
}
