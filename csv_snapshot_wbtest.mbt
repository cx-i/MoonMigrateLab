///|
test "CSV preserves quoted commas, embedded CRLF, escaped quotes and exact strings" {
  let source = "id,amount,note,empty\r\na,9007199254740993,\"a,b\"\"c\r\nline\",\r\nb, 01 ,中文,\"\""
  let snapshot = parse_snapshot(csv_snapshot(source, "id").stringify())
  assert_eq(snapshot.length(), 2)
  assert_true(snapshot["a"].fields["amount"] == TextCell("9007199254740993"))
  assert_true(snapshot["a"].fields["note"] == TextCell("a,b\"c\r\nline"))
  assert_true(snapshot["a"].fields["empty"] == TextCell(""))
  assert_true(snapshot["b"].fields["amount"] == TextCell(" 01 "))
  assert_true(snapshot["b"].fields["note"] == TextCell("中文"))
  assert_true(snapshot["b"].fields["empty"] == TextCell(""))
}

///|
test "CSV key column can move; row and column reorder yields equal snapshots" {
  let first = parse_snapshot(
    csv_snapshot("id,a,b\n1,x,y\n2,z,w\n", "id").stringify(),
  )
  let second = parse_snapshot(
    csv_snapshot("b,id,a\nw,2,z\ny,1,x", "id").stringify(),
  )
  assert_true(diff_snapshots(first, second).is_empty())
  let empty = parse_snapshot(csv_snapshot("id,a,b\n", "id").stringify())
  assert_true(empty.is_empty())
}

///|
test "CSV rejects invalid headers, keys, quoting, and record shapes" {
  for
    source in [
      "", "id,id\na,b", "id,\na,b", "other,value\na,b", "id,value\n,empty", "id,value\na,b\na,c",
      "id,value\na", "id,value\na,b,c", "id,value\na,\"missing", "id,value\na,b\"c",
      "id,value\na,\"b\"c", "id,value\na,b\r", "id,value\ra,b", "id,value\na,b\n\n",
    ] {
    let result = Some(csv_snapshot(source, "id")) catch { _ => None }
    assert_true(result is None)
  }
}

///|
test "CSV rejects oversized column count and repeated-header expansion" {
  let too_wide = StringBuilder()
  too_wide.write_string("id")
  for index in 0..<1024 {
    too_wide.write_char(',')
    too_wide.write_string(index.to_string())
  }
  let result = Some(csv_snapshot(too_wide.to_string(), "id")) catch {
    _ => None
  }
  assert_true(result is None)
  let large = StringBuilder()
  large.write_string("id,")
  for _ in 0..<131072 {
    large.write_char('x')
  }
  large.write_char('\n')
  for index in 0..<65 {
    large.write_string(index.to_string())
    large.write_string(",v\n")
  }
  let result = Some(csv_snapshot(large.to_string(), "id")) catch { _ => None }
  assert_true(result is None)
}
