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
pub fn snapshot_report(
  before : Map[String, Record],
  after : Map[String, Record],
) -> Json {
  let differences = diff_snapshots(before, after)
  Json::object(
    Map([
      (
        "status",
        Json::string(if differences.is_empty() { "pass" } else { "fail" }),
      ),
      ("before_records", Json::number(before.length().to_double())),
      ("after_records", Json::number(after.length().to_double())),
      ("difference_count", Json::number(differences.length().to_double())),
      ("differences", Json::array(differences.map(difference_json))),
    ]),
  )
}
