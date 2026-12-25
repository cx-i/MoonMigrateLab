///|
/// A JSON report includes identifiers and difference types, not field contents.
pub fn difference_json(diff : Difference) -> Json {
  let (kind, key, field) = match diff {
    MissingRecord(k) => ("missing_record", k, None)
    AddedRecord(k) => ("added_record", k, None)
    MissingField(k, f) => ("missing_field", k, Some(f))
    AddedField(k, f) => ("added_field", k, Some(f))
    ChangedField(k, f) => ("changed_field", k, Some(f))
  }
  let fields : Map[String, Json] = Map([
    ("kind", Json::string(kind)),
    ("key", Json::string(key)),
  ])
  if field is Some(name) {
    fields.set("field", Json::string(name))
  }
  Json::object(fields)
}

///|
/// An exact rule authorizes only a value change at one record/field pair.
#derive(Eq)
pub(all) struct AllowedChange {
  key : String
  field : String
}

///|
/// Required exact target cell, independent of whether the old value changed.
#derive(Eq)
pub(all) struct ExpectedValue {
  key : String
  field : String
  value : Cell
}

///|
pub(all) struct ExpectationFailure {
  key : String
  field : String
  reason : String
}

///|
/// Convert a sparse snapshot to ordered, nonempty expectation rules.
pub fn parse_expectations(source : String) -> Array[ExpectedValue] raise {
  let records = parse_snapshot(source)
  let rules : Array[ExpectedValue] = []
  let keys = records.keys().to_array()
  keys.sort_by((a, b) => a.lexical_compare(b))
  for key in keys {
    let fields = records[key].fields
    guard !fields.is_empty() else {
      raise InvalidSnapshot("Expected-value record must contain a field")
    }
    let names = fields.keys().to_array()
    names.sort_by((a, b) => a.lexical_compare(b))
    for field in names {
      guard rules.length() < 256 else {
        raise InvalidSnapshot("Maximum 256 expected-value rules")
      }
      rules.push({ key, field, value: fields[field], })
    }
  }
  guard !rules.is_empty() else {
    raise InvalidSnapshot("Expected-value policy must contain a rule")
  }
  rules
}

///|
pub(all) struct Comparison {
  differences : Array[Difference]
  allowed_changes : Array[Difference]
  unused_rules : Array[AllowedChange]
  expectation_count : Int32
  expectation_failures : Array[ExpectationFailure]
}

///|
pub fn Comparison::passed(self : Comparison) -> Bool {
  self.differences.is_empty() && self.expectation_failures.is_empty()
}

///|
/// Compare once, retain both blocking and explicitly allowed changes. Structural
/// additions/removals always remain blocking differences.
pub fn compare_snapshots(
  before : Map[String, Record],
  after : Map[String, Record],
  allowed : Array[AllowedChange],
  expected~ : Array[ExpectedValue] = [],
) -> Comparison {
  let differences : Array[Difference] = []
  let allowed_changes : Array[Difference] = []
  let used = Array::make(allowed.length(), false)
  let expectation_failures : Array[ExpectationFailure] = []
  let satisfied : Map[String, Map[String, Cell]] = Map([])
  for rule in expected {
    let reason = match after.get(rule.key) {
      None => Some("missing_record")
      Some(record) =>
        match record.fields.get(rule.field) {
          None => Some("missing_field")
          Some(value) =>
            if value == rule.value {
              None
            } else {
              Some("value_mismatch")
            }
        }
    }
    match reason {
      Some(reason) =>
        expectation_failures.push({ key: rule.key, field: rule.field, reason, })
      None => {
        let fields = match satisfied.get(rule.key) {
          Some(fields) => fields
          None => {
            let fields : Map[String, Cell] = Map([])
            satisfied.set(rule.key, fields)
            fields
          }
        }
        fields.set(rule.field, rule.value)
      }
    }
  }
  for diff in diff_snapshots(before, after) {
    let mut matched = false
    if diff is ChangedField(key, field) {
      for i, rule in allowed {
        if rule.key == key && rule.field == field {
          used[i] = true
          matched = true
        }
      }
    }
    if diff is ChangedField(key, field) {
      if satisfied.get(key) is Some(fields) && fields.get(field) is Some(_) {
        matched = true
      }
    }
    if matched {
      allowed_changes.push(diff)
    } else {
      differences.push(diff)
    }
  }
  let unused_rules : Array[AllowedChange] = []
  for i, rule in allowed {
    if !used[i] {
      unused_rules.push(rule)
    }
  }
  {
    differences,
    allowed_changes,
    unused_rules,
    expectation_count: expected.length(),
    expectation_failures,
  }
}

///|
fn rule_json(rule : AllowedChange) -> Json {
  Json::object(
    Map([("key", Json::string(rule.key)), ("field", Json::string(rule.field))]),
  )
}

///|
/// Counts by kind are safe to share when row identifiers should be omitted.
fn count_by_kind(differences : Array[Difference]) -> Json {
  let mut missing_records = 0
  let mut added_records = 0
  let mut missing_fields = 0
  let mut added_fields = 0
  let mut changed_fields = 0
  for diff in differences {
    match diff {
      MissingRecord(_) => missing_records = missing_records + 1
      AddedRecord(_) => added_records = added_records + 1
      MissingField(_, _) => missing_fields = missing_fields + 1
      AddedField(_, _) => added_fields = added_fields + 1
      ChangedField(_, _) => changed_fields = changed_fields + 1
    }
  }
  Json::object(
    Map([
      ("missing_record", Json::number(missing_records.to_double())),
      ("added_record", Json::number(added_records.to_double())),
      ("missing_field", Json::number(missing_fields.to_double())),
      ("added_field", Json::number(added_fields.to_double())),
      ("changed_field", Json::number(changed_fields.to_double())),
    ]),
  )
}

///|
/// Preflight checks input shape and summarizes its declared data, not values.
pub fn snapshot_profile(
  records : Map[String, Record],
  min_records~ : Int32 = 0,
) -> Json {
  let mut cells = 0
  let mut null_cells = 0
  let mut empty_string_cells = 0
  let mut empty_records = 0
  let names : Map[String, Bool] = Map([])
  for _, record in records {
    if record.fields.is_empty() {
      empty_records = empty_records + 1
    }
    for field, cell in record.fields {
      names.set(field, true)
      cells = cells + 1
      match cell {
        NullCell => null_cells = null_cells + 1
        TextCell(text) =>
          if text.is_empty() {
            empty_string_cells = empty_string_cells + 1
          }
      }
    }
  }
  let below = records.length() < min_records
  Json::object(
    Map([
      ("status", Json::string(if below { "fail" } else { "pass" })),
      ("mode", Json::string("validate")),
      ("record_count", Json::number(records.length().to_double())),
      ("field_count", Json::number(cells.to_double())),
      ("distinct_field_count", Json::number(names.length().to_double())),
      ("null_count", Json::number(null_cells.to_double())),
      ("empty_string_count", Json::number(empty_string_cells.to_double())),
      ("empty_record_count", Json::number(empty_records.to_double())),
      ("minimum_records", Json::number(min_records.to_double())),
      ("below_minimum", Json::boolean(below)),
    ]),
  )
}

///|
pub fn comparison_report(
  before_count : Int32,
  after_count : Int32,
  comparison : Comparison,
  summary_only~ : Bool = false,
  min_records~ : Int32 = 0,
) -> Json {
  let differences = comparison.differences
  let before_below = before_count < min_records
  let after_below = after_count < min_records
  let result : Map[String, Json] = Map([
    (
      "status",
      Json::string(
        if comparison.passed() && !before_below && !after_below {
          "pass"
        } else {
          "fail"
        },
      ),
    ),
    ("minimum_records", Json::number(min_records.to_double())),
    ("before_below_minimum", Json::boolean(before_below)),
    ("after_below_minimum", Json::boolean(after_below)),
    ("before_records", Json::number(before_count.to_double())),
    ("after_records", Json::number(after_count.to_double())),
    ("difference_count", Json::number(differences.length().to_double())),
    ("difference_counts", count_by_kind(differences)),
    (
      "expectation_count",
      Json::number(comparison.expectation_count.to_double()),
    ),
    (
      "expectation_failure_count",
      Json::number(comparison.expectation_failures.length().to_double()),
    ),
    (
      "allowed_change_count",
      Json::number(comparison.allowed_changes.length().to_double()),
    ),
    (
      "unused_rule_count",
      Json::number(comparison.unused_rules.length().to_double()),
    ),
  ])
  if summary_only {
    result.set("mode", Json::string("summary"))
  } else {
    result.set("differences", Json::array(differences.map(difference_json)))
    result.set(
      "expectation_failures",
      Json::array(
        comparison.expectation_failures.map(failure => {
          Json::object(
            Map([
              ("key", Json::string(failure.key)),
              ("field", Json::string(failure.field)),
              ("reason", Json::string(failure.reason)),
            ]),
          )
        }),
      ),
    )
    result.set(
      "allowed_changes",
      Json::array(comparison.allowed_changes.map(difference_json)),
    )
    result.set(
      "unused_rules",
      Json::array(comparison.unused_rules.map(rule_json)),
    )
  }
  Json::object(result)
}

///|
pub fn snapshot_report(
  before : Map[String, Record],
  after : Map[String, Record],
) -> Json {
  comparison_report(
    before.length(),
    after.length(),
    compare_snapshots(before, after, []),
  )
}
