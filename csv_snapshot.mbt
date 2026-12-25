///|
priv enum CsvState {
  FieldStart
  Unquoted
  Quoted
  QuoteClosed
}

///|
/// Small strict comma-separated dialect: LF/CRLF, optional double quotes,
/// escaped quotes and embedded line breaks. No silent trimming or coercion.
fn csv_rows(source : String) -> Array[Array[String]] raise {
  let rows : Array[Array[String]] = []
  let mut row : Array[String] = []
  let field = StringBuilder()
  let mut state = FieldStart
  let mut pending_cr = false
  let mut touched = false
  let mut cells = 0
  for ch in source {
    if pending_cr {
      guard ch == '\n' else {
        raise InvalidSnapshot("CSV requires LF or CRLF record endings")
      }
      pending_cr = false
      guard rows.length() < 100001 else {
        raise InvalidSnapshot("CSV exceeds 100000 data records")
      }
      rows.push(row)
      row = []
      touched = false
      continue
    }
    touched = true
    if state is Quoted {
      if ch == '"' {
        state = QuoteClosed
      } else {
        field.write_char(ch)
      }
      continue
    }
    if state is QuoteClosed && ch == '"' {
      field.write_char(ch)
      state = Quoted
      continue
    }
    if ch == ',' || ch == '\n' || ch == '\r' {
      guard row.length() < 1024 && cells < 1000000 else {
        raise InvalidSnapshot("CSV exceeds 1024 columns or 1000000 cells")
      }
      cells = cells + 1
      row.push(field.to_string())
      field.reset()
      state = FieldStart
      if ch == '\n' {
        guard rows.length() < 100001 else {
          raise InvalidSnapshot("CSV exceeds 100000 data records")
        }
        rows.push(row)
        row = []
        touched = false
      } else if ch == '\r' {
        pending_cr = true
      }
      continue
    }
    match state {
      FieldStart =>
        if ch == '"' {
          state = Quoted
        } else {
          field.write_char(ch)
          state = Unquoted
        }
      Unquoted => {
        guard ch != '"' else {
          raise InvalidSnapshot("Unexpected quote in unquoted CSV field")
        }
        field.write_char(ch)
      }
      QuoteClosed =>
        raise InvalidSnapshot("Unexpected text after closing CSV quote")
      Quoted => ()
    }
  }
  guard !(state is Quoted) && !pending_cr else {
    raise InvalidSnapshot("Unterminated quoted field or CRLF record")
  }
  if touched {
    guard row.length() < 1024 && cells < 1000000 && rows.length() < 100001 else {
      raise InvalidSnapshot("CSV exceeds row, column or cell limit")
    }
    row.push(field.to_string())
    rows.push(row)
  }
  rows
}

///|
/// Convert a header-based CSV to normalized JSON. The selected header is the
/// unique record key; all other cells remain exact strings, including blanks.
pub fn csv_snapshot(source : String, key_column : String) -> Json raise {
  let rows = csv_rows(source)
  guard !rows.is_empty() && !key_column.is_empty() else {
    raise InvalidSnapshot("CSV requires a header and nonempty key column")
  }
  let header = rows[0]
  let names : Map[String, Bool] = Map([])
  let mut key_index = -1
  for index, name in header {
    guard !name.is_empty() && names.get(name) is None else {
      raise InvalidSnapshot("CSV header names must be nonempty and unique")
    }
    names.set(name, true)
    if name == key_column {
      key_index = index
    }
  }
  guard key_index >= 0 else {
    raise InvalidSnapshot("CSV key column is absent")
  }
  let keys : Map[String, Bool] = Map([])
  let result : Array[Json] = []
  let mut output_bytes = 2
  for index in 1..<rows.length() {
    let row = rows[index]
    guard row.length() == header.length() else {
      raise InvalidSnapshot(
        "CSV record \{index}: column count differs from header",
      )
    }
    let key = row[key_index]
    guard !key.is_empty() && keys.get(key) is None else {
      raise InvalidSnapshot("CSV record \{index}: key is empty or duplicate")
    }
    keys.set(key, true)
    let fields : Map[String, Json] = Map([])
    for column, name in header {
      if column != key_index {
        fields.set(name, Json::string(row[column]))
      }
    }
    let record = Json::object(
      Map([("key", Json::string(key)), ("fields", Json::object(fields))]),
    )
    let record_text = record.stringify()
    // Account for commas, brackets and each escaped UTF-8 record before
    // retaining it, so long repeated headers cannot explode output size.
    output_bytes = output_bytes +
      @utf8.encode(record_text[:]).length() +
      (if result.is_empty() { 0 } else { 1 })
    guard output_bytes <= 8388603 else {
      raise InvalidSnapshot("Converted snapshot exceeds 8 MiB limit")
    }
    result.push(record)
  }
  Json::array(result)
}
