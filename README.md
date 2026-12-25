# MoonMigrateLab v0.3

Offline validator for normalized before/after data snapshots. The program detects accidental changes during a migration or export/import process by comparing records with stable keys, rather than comparing file order, row counts or aggregate totals alone.

The current version compares **exported JSON snapshots**. It does not execute SQL or open SQLite databases. SQL migration execution, database schema validation, and an HTML report are explicitly outside this release.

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

If exporting from SQLite or another database, select the same stable key and named business fields in both snapshots. Do not claim that this proves foreign-key correctness, database integrity, backwards compatibility, or correctness of an intended business transformation. It checks equality of the declared exported records only.

## Tests

    moon test --target native
    moon test --target wasm
    .\scripts\verify.ps1

The Windows verification script builds the actual CLI, checks both targets without warnings, and exercises pass, data mutation, record replacement, invalid input, missing input, UTF-8 BOM and invalid encoding scenarios. All fixtures use synthetic data. No external MoonBit package is required.

## Windows package

After a successful GitHub Actions run, the Artifacts section contains the Windows x64 ZIP and source ZIP for that exact revision (GitHub login may be required; artifacts expire). Extract the Windows ZIP and run the examples in RUN.txt. BUILD.txt records the revision and toolchain.

To build and smoke-test both packages locally from a clean tracked checkout:

    pwsh -File .\scripts\package-windows.ps1

The script tests the extracted executable using absolute paths containing Chinese characters and spaces, and checks exit codes 0, 1, and 2 with a minimal process PATH. This is a build-machine smoke test, not an independent clean-Windows qualification. The package contains only the executable, tracked synthetic JSON and CSV examples, license, and usage/build information.

## License

Apache-2.0. MoonBit standard library packages are used for parsing, file I/O and runtime.