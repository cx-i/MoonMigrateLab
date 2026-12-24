///|
/// The deliberately small v0.1 format stores exact strings or explicit nulls.
#derive(Eq)
pub(all) enum Cell {
  NullCell
  TextCell(String)
}

///|
pub(all) struct Record {
  key : String
  fields : Map[String, Cell]
}

///|
pub(all) suberror SnapshotError {
  InvalidSnapshot(String)
}

///|
/// Parse a JSON array of {key, fields} records; reject malformed or
/// ambiguous data rather than silently normalizing it.
pub fn parse_snapshot(source : String) -> Map[String, Record] raise {
  let root = @json.parse(source[:], reject_duplicate_keys=true) catch {
    _ => raise InvalidSnapshot("Malformed JSON or duplicate JSON object key")
  }
  guard root is Array(rows) else {
    raise InvalidSnapshot("Expected a JSON array of records")
  }
  let records : Map[String, Record] = Map([], capacity=rows.length())
  for index, item in rows {
    guard item is Object(object) else {
      raise InvalidSnapshot("Record \{index + 1}: expected an object")
    }
    guard object.length() == 2 else {
      raise InvalidSnapshot(
        "Record \{index + 1}: expected exactly key and fields",
      )
    }
    guard object.get("key") is Some(String(key)) && !key.is_empty() else {
      raise InvalidSnapshot(
        "Record \{index + 1}: key must be a nonempty string",
      )
    }
    guard records.get(key) is None else {
      raise InvalidSnapshot("Record \{index + 1}: duplicate record key")
    }
    guard object.get("fields") is Some(Object(fields)) else {
      raise InvalidSnapshot("Record \{index + 1}: fields must be an object")
    }
    let exact : Map[String, Cell] = Map([], capacity=fields.length())
    for name, value in fields {
      guard !name.is_empty() else {
        raise InvalidSnapshot("Record \{index + 1}: empty field name")
      }
      match value {
        Null => exact.set(name, NullCell)
        String(text) => exact.set(name, TextCell(text))
        _ =>
          raise InvalidSnapshot(
            "Record \{index + 1}: field values must be strings or null",
          )
      }
    }
    records.set(key, { key, fields: exact, })
  }
  records
}

///|
#derive(Eq)
pub(all) enum Difference {
  MissingRecord(String)
  AddedRecord(String)
  MissingField(String, String)
  AddedField(String, String)
  ChangedField(String, String)
}

///|
/// Match keys and fields, not array positions. Output ordering is deterministic
/// regardless of the order in either input file.
pub fn diff_snapshots(
  before : Map[String, Record],
  after : Map[String, Record],
) -> Array[Difference] {
  let differences : Array[Difference] = []
  let old_keys = before.keys().to_array()
  old_keys.sort_by((a, b) => a.lexical_compare(b))
  let new_keys = after.keys().to_array()
  new_keys.sort_by((a, b) => a.lexical_compare(b))
  for key in old_keys {
    let old_record = before[key]
    match after.get(key) {
      None => differences.push(MissingRecord(key))
      Some(new_record) => {
        let old_names = old_record.fields.keys().to_array()
        old_names.sort_by((a, b) => a.lexical_compare(b))
        let new_names = new_record.fields.keys().to_array()
        new_names.sort_by((a, b) => a.lexical_compare(b))
        for field in old_names {
          match new_record.fields.get(field) {
            None => differences.push(MissingField(key, field))
            Some(value) =>
              if old_record.fields[field] != value {
                differences.push(ChangedField(key, field))
              }
          }
        }
        for field in new_names {
          if old_record.fields.get(field) is None {
            differences.push(AddedField(key, field))
          }
        }
      }
    }
  }
  for key in new_keys {
    if before.get(key) is None {
      differences.push(AddedRecord(key))
    }
  }
  differences
}
