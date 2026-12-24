///|
async fn load_snapshot(path : String) -> Map[String, @lib.Record] {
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
  @lib.parse_snapshot(text)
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
      "Usage: moon run --target native cmd/main -- BEFORE.json AFTER.json",
    )
    println(
      "Exit status: 0 identical, 1 different, 2 invalid or unreadable input",
    )
    return
  }
  if args.length() != 3 {
    fail_cli("Expected two snapshot filenames; use --help", 2)
    return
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
  let report = @lib.snapshot_report(before, after)
  println(report.stringify(indent=2))
  let differences = @lib.diff_snapshots(before, after)
  if !differences.is_empty() {
    @env.exit(1)
  }
}
