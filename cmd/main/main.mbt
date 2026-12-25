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
async fn main {
  let args = @env.args()
  if args.length() == 2 && (args[1] == "--help" || args[1] == "-h") {
    println("MoonMigrateLab: offline migration snapshot comparison")
    println(
      "Usage: MoonMigrateLab BEFORE.json AFTER.json [--allow-change KEY FIELD]... [--expect-values POLICY.json] [--summary-only]",
    )
    println(
      "Exit status: 0 no blocking differences, 1 blocking differences, 2 invalid input",
    )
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
      fail_cli(
        "Expected --allow-change KEY FIELD, --expect-values POLICY.json or --summary-only after filenames",
        2,
      )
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
  )
  println(report.stringify(indent=2))
  if !comparison.passed() {
    @env.exit(1)
  }
}
