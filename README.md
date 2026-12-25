# MoonMigrateLab v0.4.2

[简体中文使用指南](README.zh-CN.md) · [Changelog](CHANGELOG.md)

Offline validator for normalized before/after data snapshots. The program detects accidental changes during a migration or export/import process by comparing records with stable keys, rather than comparing file order, row counts or aggregate totals alone.

The MoonBit core compares **exported JSON snapshots** and imports CSV. The optional SQLite migration harness introduced in v0.4 runs user-supplied SQL on fresh in-memory SQLite databases, invokes the MoonBit comparator for data and schema checks, and produces JSON and HTML path reports. The MoonBit core still has no external package dependency. The adapter uses Python 3.11+ with its standard-library sqlite3 module (SQLite 3.37+); it is not a general database migration engine.

## Reviewer quick demo

From the extracted Windows x64 package, double-click Run-Demo.cmd to run four Native CLI checks covering three synthetic business scenarios and both SQLite scenarios, then open the verified demo index in the default browser. The launcher looks for an installed Python 3.11+ with SQLite 3.37+ and does not change PATH or PowerShell execution policy. Alternatively, from the package folder:

    python -I -B .\demo_sqlite.py

The command succeeds only when every Native CLI case identifies its expected result (order customer mutation, equal-total inventory replacement, configuration reorder and missing threshold), and the SQLite normal migration/rollback pass while the deliberate corruption is rejected without affecting the independent second path. It creates a new directory each run and prints the index.html location. The generated index links to the Native CLI case dashboard, both SQLite path reports and their machine-readable JSON. The [Chinese guide](README.zh-CN.md) documents commands, architecture, expected results, limitations and packaging. A separate demo ZIP from CI contains already-generated reports (no Python required to view); extract it and open index.html. BUILD.txt identifies the tested revision. These are synthetic-data results, not proof of a production migration.

![Verified reviewer demo with three business scenarios and SQLite upgrade/rollback](docs/demo-overview.png)

From source, build the Native CLI first:

    moon build --target native cmd/main
    python -I -B .\scripts\demo_sqlite.py

Use the full path to an installed Python interpreter if it is not on PATH. PowerShell 7 users may also run pwsh -File .\scripts\demo.ps1 -Open; the double-click launcher does not rely on PowerShell script execution permissions.

## Quick start (Windows)

Requirements: MoonBit CLI with an installed Windows native C toolchain. Tested with moon 0.1.20261218 and moonc v1.0.0-rc3+59b6157b9.

From the repository root:

    moon run --target native cmd/main -- examples/config_before.json examples/config_after.json

The JSON report contains status, before/after counts, five blocking difference counts by kind, and a deterministic list of differences. Exit codes:

- 0: all enabled checks pass (identical snapshots by default).
- 1: valid inputs, but a difference, expectation, or minimum-record check fails.
- 2: malformed, ambiguous, missing or unreadable input.

Test other included scenarios:

    moon run --target native cmd/main -- examples/orders_before.json examples/orders_after.json
    moon run --target native cmd/main -- examples/inventory_before.json examples/inventory_after.json

Expect 3 and 2 differences respectively and exit code 1. The configuration example compares differently ordered snapshots and should pass.

## SQLite upgrade and rollback verification (v0.4)

This optional harness runs only a fresh in-memory test database per historical version. It never takes a production database as an input. Use trusted, local SQL scripts written for SQLite and a plan JSON; no package installation is required if Python 3.11+ with SQLite 3.37+ is already installed.

Build and run the shipped synthetic example in PowerShell 7:

    moon build --target native cmd/main
    $exe = ".\_build\native\debug\build\cmd\main\main.exe"
    python -I -B .\scripts\run_sqlite.py --moon $exe --plan .\sqlite_examples\plan.json --out .\_build\sqlite-demo

Choose a new output directory each time. If Python is not on PATH, use the full path to an installed interpreter instead of python. The Windows ZIP includes the same runner (run_sqlite.py at the package root), SQL fixtures and plan; pass its extracted MoonMigrateLab.exe as --moon.

Open report.html in a browser; report.json contains the same stage-level data. A second shipped plan intentionally changes the customer while both intended prices are correct:

    python -I -B .\scripts\run_sqlite.py --moon $exe --plan .\sqlite_examples\plan_failure.json --out .\_build\sqlite-demo-failure

This plan must return 1: the first path detects the customer mismatch and failed data restoration, while the independent second path passes. Exit status 0 means all paths passed, 1 means at least one valid test path failed, and 2 indicates invalid plan/input or invocation error. Neither output file contains business cell values, but record identifiers, physical table names and field names may be sensitive. Scratch snapshots are generated only during a run and removed afterwards.

The included example uses two independently seeded historical versions of an orders database. Both upgrade to the same independently prepared target version. The first version renames columns, the second changes two order amounts, and both add the expected index. The MoonBit comparer checks exact expected amounts; the unchanged customer mapping must also match. The supplied down scripts are then executed against each upgraded database (not a recreated seed). The original structure and selected data must be restored.

### Plan format and checks

See sqlite_examples/plan.json for a complete example. Version 1 requires:

- target: setup (canonical latest database SQL) and datasets (the final logical record mapping).
- paths: up to eight named historical test paths; each provides setup, datasets (its original logical mapping), upgrade and rollback arrays of named SQL steps, an optional expected_values policy file and min_records (default 1). Each phase has 1–16 steps, run in the declared order on the same test database. Each path is isolated from the others.
- A dataset specifies name, table, key, and fields: a mapping from logical field names to physical column names. Keep dataset names and logical fields stable across renamed columns. The normalized record key is dataset-name:business-key; dataset names must not contain colons. The adapter uses exact identifier matching and quotes physical identifiers. A missing column or duplicate normalized key fails rather than fabricating data.
- SQLite integers and text are normalized to exact strings, null remains null; blank text remains blank. The adapter rejects BLOB and REAL values rather than silently coercing them. Normalize those values to text yourself in source SQL if needed. Integer/text storage type is not separately compared as business data.
- The comparator checks original-to-upgraded data (using optional expected target-value rules), upgraded-to-canonical target data and schema, then restored-to-original data and schema. Original-to-upgraded schema changes are reported as informational: legitimate structural changes are verified against the canonical target. A minimum count is a floor across the exported datasets, not a proof of completeness.
- Table structure is captured from SQLite table_list, table_xinfo, foreign_key_list, index_list and index_xinfo: table flags, column ordering/type/nullability/default/PK/hidden attributes, declared foreign keys and index metadata. The harness checks declared SQLite foreign-key violations after each script, with enforcement on. It does not infer undeclared relationships, compare trigger/view definitions, or prove equivalence of CHECK, generated-column, expression-index or partial-index expressions.
- Each SQL script is limited to 256 KiB and has an approximate 10-second SQLite progress-handler deadline. File references must resolve inside the plan directory. ATTACH/DETACH, script PRAGMAs, virtual tables and extension/file SQL functions are disallowed. Scripts must finish any explicit transaction. A failed SQL step ends that path without continuing to later steps; other paths still run. These limits and isolation are not a general security sandbox for hostile SQL. Use trusted synthetic migration fixtures. Do not run arbitrary external scripts or connect production data.
- JSON report stages distinguish SQL execution, capture, comparison and rollback. HTML escapes report text and shows each path, failing stage, difference type, record/field identifiers and declared relationships. A final data mismatch is attributed to the verification stage, not an unproven individual SQL statement.

Test the adapter with the same native CLI:

    python -I -B .\scripts\test_sqlite.py --moon $exe

The suite exercises success across historical versions, an unintended customer change, schema drift, foreign-key enforcement, incorrect rollback data/schema, wrong expected value, missing column, duplicate key, disallowed SQL, path boundaries and HTML safety.

## Expected changes (optional)

By default all differences fail. If a migration deliberately changes a known value, allow that exact record key and field, not every field with the same name:

    moon run --target native cmd/main -- examples/orders_before.json examples/orders_after.json --allow-change O-101 amount_cents

This example reports two blocking differences and one allowed value change (exit 1). Repeat the option for additional expected value changes, up to 64 unique pairs. A rule never hides an inserted/deleted record or field. The report separately includes allowed_changes, allowed_change_count, and unused_rules in detailed mode. An unused rule is visible but is not itself a failure; remaining unexpected changes still fail. Never use an allowance without verifying the intended transformation independently: the rule permits any value change at that exact pair, not a particular target value.

## Exact target-value policies

When intended target values are known, prefer a sparse policy file of up to 256 exact cells, using the same JSON record shape as the inputs. For example:

    [{"key":"O-101","fields":{"amount_cents":"900"}}]

Run:

    moon run --target native cmd/main -- examples/orders_before.json examples/orders_after.json --expect-values examples/orders_expected.json

All three intended mutations pass. The policy permits only a changed cell whose new value exactly matches the expected string or explicit null. A missing record, missing field, or wrong value fails even if there is no before/after difference. Structural additions/removals still fail. Duplicate or ambiguous policy entries, an empty policy, empty policy records, and overlap with an allow-change rule are rejected. The detailed report lists expectation failures with key, field, and reason (not expected or actual values). Both modes include expectation_count and expectation_failure_count. Difference counts and expectation failures may refer to the same cell: do not add them as a count of unique defects. The policy is an independent target assertion, not a proof that a transformation was performed.

## Summary reports

Use `--summary-only` to produce a smaller report without record identifiers or field names:

    moon run --target native cmd/main -- examples/orders_before.json examples/orders_after.json --summary-only

The exit code is unchanged. The JSON contains the five per-kind blocking counts under difference_counts, the total blocking count, allowed-change, unused-rule and expectation counts, and mode=summary. Detailed difference arrays are omitted, not silently cleared. Only use the summary for high-level reporting; keep full reports for diagnosis. Counts themselves can still be sensitive.

## Snapshot preflight and coverage guard

Validate an export on its own before starting the migration:

    moon run --target native cmd/main -- --validate examples/config_before.json --min-records 2

The same strict parser checks all records and returns an identifier-free JSON profile: record count, total fields (cells), distinct field names, nulls, empty strings and empty records. The optional minimum rejects an unexpectedly short export; valid empty snapshots are accepted without a minimum.

For a migration comparison, set the floor for both exports:

    moon run --target native cmd/main -- examples/config_before.json examples/config_after.json --min-records 2

If either side is below the provided positive integer, the result fails (exit 1), even when both snapshots are identical. The report includes minimum_records, before_below_minimum and after_below_minimum in both report modes. Malformed input or invalid command options return 2. A record floor only guards against insufficient counts; it is not a substitute for verifying export completeness.

## Import a CSV export

For data from a spreadsheet or database CSV export, the CLI can normalize a UTF-8 CSV file with a header and unique key column into the snapshot schema. The other columns remain exact strings; blank cells are empty strings, not null. For JSON null or other explicit domain normalization, prepare a JSON snapshot directly.

In PowerShell 7, from the repository root (or use the executable from the Windows ZIP):

    moon build --target native cmd/main
    $exe = ".\_build\native\debug\build\cmd\main\main.exe"
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $data = & $exe --import-csv examples/orders_before.csv id
    if ($LASTEXITCODE -ne 0) { throw "Before import failed" }
    $data | Set-Content -Encoding utf8 before.json
    $data = & $exe --import-csv examples/orders_after.csv id
    if ($LASTEXITCODE -ne 0) { throw "After import failed" }
    $data | Set-Content -Encoding utf8 after.json
    & $exe before.json after.json
    & $exe before.json after.json --expect-values examples/orders_expected.json

The first comparison detects three changes; the second passes with the exact target policy. Only use output from a successful import (check the exit code after each import); invalid CSV returns 2 and a JSON error, not a snapshot. Accepted dialect: commas, exact case-sensitive headers, LF or CRLF record endings, optional double-quoted fields with doubled-quote escapes and embedded line breaks. Ragged rows, ambiguous headers, empty/duplicate keys, malformed quotes and lone CR record endings are rejected. No automatic delimiter detection, Excel formula interpretation, trimming, numeric conversion, or SQL connection. Both source input and normalized snapshot are limited to 8 MiB (reserving space for output line ending and BOM); CSV additionally permits up to 100000 data records, 1024 columns, and 1000000 cells including the header.

## Input format

Two UTF-8 JSON files, each containing an array of records such as:

    [
      {"key":"A-001","fields":{"customer":"C-9","amount_cents":"1000","note":null}}
    ]

Requirements:

- Use a stable, unique, nonempty string key per record; prefix with a table/entity name if combining datasets.
- Each record contains exactly key and fields; field names are nonempty and case-sensitive.
- Field values are exact strings or JSON null. Export integer, decimal, timestamp, and other domain values as normalized exact strings, using the same export convention before and after. Numbers are deliberately not accepted to avoid silent floating-point coercion; null is different from an empty string or missing field.
- Duplicate keys or JSON object members cause an input error. Limit each input file to 8 MiB.
- Neither input is changed. The report records changed keys and field names, not field contents; still avoid sharing reports with sensitive identifiers publicly.

If exporting snapshots manually, select the same stable key and named business fields in both snapshots. A snapshot comparison alone does not prove foreign-key correctness, database integrity, backwards compatibility, or correctness of an intended business transformation. The optional SQLite harness additionally checks declared foreign-key constraints and the specified schema metadata; undeclared invariants and unselected data are still outside its scope.

## Tests

    moon test --target native
    moon test --target wasm
    .\scripts\verify.ps1

The Windows verification script builds the actual CLI, checks both targets without warnings, and exercises pass, data mutation, record replacement, invalid input, missing input, UTF-8 BOM and invalid encoding scenarios. All fixtures use synthetic data. No external MoonBit package is required.

## Windows package

After a successful GitHub Actions run, the Artifacts section contains the Windows x64 ZIP, source ZIP, and completed demo-report ZIP for that exact revision (GitHub login may be required; artifacts expire). Extract the Windows ZIP and run the examples in RUN.txt. BUILD.txt records the revision and toolchain.

To build and smoke-test both packages locally from a clean tracked checkout:

    pwsh -File .\scripts\package-windows.ps1 -Python python

The script tests the extracted executable using absolute paths containing Chinese characters and spaces, and checks exit codes 0, 1, and 2 with a minimal process PATH. This is a build-machine smoke test, not an independent clean-Windows qualification. The package contains the executable, tracked synthetic JSON/CSV and SQLite SQL examples, optional Python runner and demo launcher, license, and usage/build information. Running the optional SQLite harness requires a separately installed Python interpreter; the native JSON/CSV CLI does not.

## License

Apache-2.0. MoonBit standard library packages are used for parsing, file I/O and runtime.