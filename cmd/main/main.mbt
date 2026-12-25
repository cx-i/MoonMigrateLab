///|
async fn load_text(path : String) -> String {
  // Limit memory use for this deliberately small offline tool.
  if @fs.kind(path[:]) != @fs.Regular {
    raise @lib.InvalidSnapshot("Input must be a regular file")
  }
  if @fs.file_size(path[:]) > 8388608L {
    raise @lib.InvalidSnapshot("Input exceeds 8 MiB limit")
  }
  let bytes = @fs.read_binary(path[:])
  if bytes.length() > 8388608 {
    raise @lib.InvalidSnapshot("Input exceeds 8 MiB limit")
  }
  let text = @utf8.decode(bytes[:], ignore_bom=true) catch {
    _ => raise @lib.InvalidSnapshot("Input must be valid UTF-8")
  }
  text
}

///|
async fn load_snapshot(path : String) -> Map[String, @lib.Record] {
  @lib.parse_snapshot(load_text(path))
}

///|
fn describe_error(err : Error) -> String {
  match err {
    @lib.InvalidSnapshot(message) => message
    _ => "Unable to read input file"
  }
}

///|
fn fail_cli(message : String, code : Int32) -> Unit {
  println(
    Json::object(
      Map([
        ("status", Json::string("error")),
        ("message", Json::string(message)),
      ]),
    ).stringify(),
  )
  @env.exit(code)
}

///|
fn parse_minimum(text : String) -> Int32 {
  if text.is_empty() {
    return 0
  }
  let mut value = 0
  for ch in text {
    if ch < '0' || ch > '9' {
      return 0
    }
    let digit = ch.to_int() - '0'.to_int()
    if value > (2147483647 - digit) / 10 {
      return 0
    }
    value = value * 10 + digit
  }
  value
}

///|
async fn validate_cli(args : Array[String]) -> Unit {
  let mut min_records = 0
  if args.length() != 3 && args.length() != 5 {
    fail_cli("Expected --validate FILE.json [--min-records N]", 2)
    return
  }
  if args.length() == 5 {
    min_records = parse_minimum(args[4])
    if args[3] != "--min-records" || min_records <= 0 {
      fail_cli(
        "Expected --min-records and a positive 32-bit decimal integer", 2,
      )
      return
    }
  }
  let snapshot = load_snapshot(args[2]) catch {
    e => {
      fail_cli("Invalid snapshot: \{describe_error(e)}", 2)
      return
    }
  }
  println(@lib.snapshot_profile(snapshot, min_records~).stringify(indent=2))
  if snapshot.length() < min_records {
    @env.exit(1)
  }
}

///|
async fn import_csv_cli(args : Array[String]) -> Unit {
  if args.length() != 4 {
    fail_cli("Expected --import-csv FILE.csv KEY_COLUMN", 2)
    return
  }
  let snapshot = @lib.csv_snapshot(load_text(args[2]), args[3]) catch {
    e => {
      fail_cli("Invalid CSV: \{describe_error(e)}", 2)
      return
    }
  }
  let output = snapshot.stringify()
  if @utf8.encode(output[:]).length() > 8388608 {
    fail_cli("Converted snapshot exceeds 8 MiB limit", 2)
    return
  }
  println(output)
}

///|
async fn main {
  let args = @env.args()
  if args.length() == 2 && (args[1] == "--help" || args[1] == "-h") {
    println("MoonMigrateLab: offline migration snapshot comparison")
    println(
      "Usage: MoonMigrateLab BEFORE.json AFTER.json [--allow-change KEY FIELD]... [--expect-values POLICY.json] [--min-records N] [--summary-only]",
    )
    println("       MoonMigrateLab --validate FILE.json [--min-records N]")
    println("       MoonMigrateLab --import-csv FILE.csv KEY_COLUMN")
    println("Exit status: 0 checks pass, 1 checks fail, 2 invalid input")
    return
  }
  if args.length() >= 2 && args[1] == "--import-csv" {
    import_csv_cli(args)
    return
  }
  if args.length() >= 2 && args[1] == "--validate" {
    validate_cli(args)
    return
  }
  if args.length() < 3 {
    fail_cli("Expected two snapshot filenames; use --help", 2)
    return
  }
  let allowed : Array[@lib.AllowedChange] = []
  let mut index = 3
  let mut summary_only = false
  let mut policy_path : String? = None
  let mut min_records = 0
  while index < args.length() {
    if args[index] == "--summary-only" {
      if summary_only {
        fail_cli("Duplicate --summary-only option", 2)
        return
      }
      summary_only = true
      index = index + 1
      continue
    }
    if args[index] == "--min-records" {
      if min_records > 0 || index + 1 >= args.length() {
        fail_cli("Expected one --min-records N option", 2)
        return
      }
      min_records = parse_minimum(args[index + 1])
      if min_records <= 0 {
        fail_cli(
          "Expected a positive 32-bit decimal integer for --min-records", 2,
        )
        return
      }
      index = index + 2
      continue
    }
    if args[index] == "--expect-values" {
      if policy_path is Some(_) || index + 1 >= args.length() {
        fail_cli("Expected one --expect-values POLICY.json option", 2)
        return
      }
      policy_path = Some(args[index + 1])
      index = index + 2
      continue
    }
    if args[index] != "--allow-change" || index + 2 >= args.length() {
      fail_cli("Unknown or incomplete comparison option; use --help", 2)
      return
    }
    let key = args[index + 1]
    let field = args[index + 2]
    if key.is_empty() || field.is_empty() || allowed.length() >= 64 {
      fail_cli("Each rule needs a nonempty key and field; maximum 64 rules", 2)
      return
    }
    let rule : @lib.AllowedChange = { key, field, }
    for existing in allowed {
      if existing == rule {
        fail_cli("Duplicate allowed-change rule", 2)
        return
      }
    }
    allowed.push(rule)
    index = index + 3
  }
  let before = load_snapshot(args[1]) catch {
    e => {
      fail_cli("Invalid before snapshot: \{describe_error(e)}", 2)
      return
    }
  }
  let after = load_snapshot(args[2]) catch {
    e => {
      fail_cli("Invalid after snapshot: \{describe_error(e)}", 2)
      return
    }
  }
  let expected : Array[@lib.ExpectedValue] = match policy_path {
    None => []
    Some(path) =>
      @lib.parse_expectations(load_text(path)) catch {
        e => {
          fail_cli("Invalid expected-value policy: \{describe_error(e)}", 2)
          return
        }
      }
  }
  for rule in expected {
    for allowance in allowed {
      if allowance.key == rule.key && allowance.field == rule.field {
        fail_cli(
          "An expected-value rule cannot overlap an allow-change rule", 2,
        )
        return
      }
    }
  }
  let comparison = @lib.compare_snapshots(before, after, allowed, expected~)
  let report = @lib.comparison_report(
    before.length(),
    after.length(),
    comparison,
    summary_only~,
    min_records~,
  )
  println(report.stringify(indent=2))
  if !comparison.passed() ||
    before.length() < min_records ||
    after.length() < min_records {
    @env.exit(1)
  }
}
