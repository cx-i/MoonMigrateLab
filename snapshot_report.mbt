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
pub(all) struct Comparison {
  differences : Array[Difference]
  allowed_changes : Array[Difference]
  unused_rules : Array[AllowedChange]
}

///|
/// Compare once, retain both blocking and explicitly allowed changes. Structural
/// additions/removals always remain blocking differences.
pub fn compare_snapshots(
  before : Map[String, Record],
  after : Map[String, Record],
  allowed : Array[AllowedChange],
) -> Comparison {
  let differences : Array[Difference] = []
  let allowed_changes : Array[Difference] = []
  let used = Array::make(allowed.length(), false)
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
  { differences, allowed_changes, unused_rules, }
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
pub fn comparison_report(
  before_count : Int32,
  after_count : Int32,
  comparison : Comparison,
  summary_only~ : Bool = false,
) -> Json {
  let differences = comparison.differences
  let result : Map[String, Json] = Map([
    (
      "status",
      Json::string(if differences.is_empty() { "pass" } else { "fail" }),
    ),
    ("before_records", Json::number(before_count.to_double())),
    ("after_records", Json::number(after_count.to_double())),
    ("difference_count", Json::number(differences.length().to_double())),
    ("difference_counts", count_by_kind(differences)),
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
