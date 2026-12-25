"""Offline SQLite migration harness; data and schema checks use MoonMigrateLab."""
import argparse
import contextlib
import html
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time

MAX_SNAPSHOT = 8 * 1024 * 1024
MAX_INPUT = 256 * 1024
MAX_RECORDS = 100_000
MAX_STEPS = 16
MAX_PATHS = 8


class PlanError(Exception):
    """Invalid or unsupported input."""


class CheckError(Exception):
    """A test stage could not be completed."""


def require(condition, message):
    if not condition:
        raise PlanError(message)


def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "Duplicate JSON object key")
        result[key] = value
    return result


def read_text(path, limit=MAX_INPUT):
    require(path.is_file(), "Referenced file is missing or not a regular file")
    with path.open("rb") as stream:
        content = stream.read(limit + 1)
    require(len(content) <= limit, "Referenced file exceeds size limit")
    try:
        return content.decode("utf-8-sig")
    except UnicodeError:
        raise PlanError("Referenced file must be UTF-8") from None


def relative_file(root, value):
    require(isinstance(value, str) and value, "Expected relative file path")
    candidate = Path(value)
    require(not candidate.is_absolute() and not candidate.drive, "Use relative file paths")
    resolved = (root / candidate).resolve()
    require(resolved.is_relative_to(root), "Referenced file must stay inside plan directory")
    require(resolved.is_file(), "Referenced file is missing")
    return resolved


def exact_object(obj, required, optional=()):
    require(isinstance(obj, dict), "Expected JSON object")
    require(set(required) <= obj.keys() <= set(required) | set(optional),
            "Missing or unknown plan field")
    return obj


def label(value):
    require(isinstance(value, str) and 0 < len(value) <= 200 and "\x00" not in value,
            "Expected nonempty identifier (maximum 200 characters)")
    return value


def datasets(spec):
    require(isinstance(spec, list) and 0 < len(spec) <= 16, "Expected 1–16 datasets")
    seen = set()
    result = []
    for entry in spec:
        exact_object(entry, ("name", "table", "key", "fields"))
        name = label(entry["name"])
        require(":" not in name and name not in seen, "Dataset names must be unique and contain no colon")
        seen.add(name)
        table, key = label(entry["table"]), label(entry["key"])
        fields = entry["fields"]
        require(isinstance(fields, dict) and 0 < len(fields) <= 128,
                "Expected 1–128 logical-to-physical field mappings")
        result.append(dict(name=name, table=table, key=key,
                           fields={label(k): label(v) for k, v in fields.items()}))
    return result


def steps(root, value):
    require(isinstance(value, list) and 0 < len(value) <= MAX_STEPS, "Expected 1–16 named SQL steps")
    seen = set()
    result = []
    for entry in value:
        exact_object(entry, ("name", "sql"))
        name = label(entry["name"])
        require(name not in seen, "Duplicate step name")
        seen.add(name)
        result.append((name, read_text(relative_file(root, entry["sql"]))))
    return result


def load_plan(path):
    root = path.resolve().parent
    scheme = json.loads(read_text(path.resolve()), object_pairs_hook=no_duplicates)
    exact_object(scheme, ("version", "target", "paths"))
    require(type(scheme["version"]) is int and scheme["version"] == 1, "Unsupported plan version")
    target = exact_object(scheme["target"], ("setup", "datasets"))
    target = dict(setup=read_text(relative_file(root, target["setup"])),
                  datasets=datasets(target["datasets"]))
    paths = scheme["paths"]
    require(isinstance(paths, list) and 0 < len(paths) <= MAX_PATHS, "Expected 1–8 migration paths")
    path_specs = []
    seen = set()
    for item in paths:
        exact_object(item, ("name", "setup", "datasets", "upgrade", "rollback"),
                     ("expected_values", "min_records"))
        name = label(item["name"])
        require(name not in seen, "Duplicate path name")
        seen.add(name)
        minimum = item.get("min_records", 1)
        require(type(minimum) is int and 1 <= minimum <= MAX_RECORDS, "Invalid minimum record count")
        expected = None
        if "expected_values" in item:
            expected = read_text(relative_file(root, item["expected_values"]), MAX_SNAPSHOT)
        path_specs.append(dict(name=name, setup=read_text(relative_file(root, item["setup"])),
                               datasets=datasets(item["datasets"]),
                               upgrade=steps(root, item["upgrade"]), rollback=steps(root, item["rollback"]),
                               expected_values=expected, min_records=minimum))
    return target, path_specs


@contextlib.contextmanager
def database():
    # Every path owns a new memory database. No live database is opened.
    conn = sqlite3.connect(":memory:", isolation_level=None)
    try:
        conn.execute("PRAGMA foreign_keys = ON")
        conn.execute("PRAGMA trusted_schema = OFF")
        conn.execute("PRAGMA temp_store = MEMORY")
        conn.execute("PRAGMA max_page_count = 4096")
        conn.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, MAX_SNAPSHOT)
        conn.setlimit(sqlite3.SQLITE_LIMIT_SQL_LENGTH, MAX_INPUT)
        conn.setlimit(sqlite3.SQLITE_LIMIT_ATTACHED, 0)
        yield conn
    finally:
        conn.close()


def restricted_sql(action, one, two, database_name, trigger):
    del one, database_name, trigger
    if action in {sqlite3.SQLITE_ATTACH, sqlite3.SQLITE_DETACH, sqlite3.SQLITE_PRAGMA,
                  sqlite3.SQLITE_CREATE_VTABLE, sqlite3.SQLITE_DROP_VTABLE}:
        return sqlite3.SQLITE_DENY
    if action == sqlite3.SQLITE_FUNCTION and (two or "").lower() in {"load_extension", "writefile", "readfile"}:
        return sqlite3.SQLITE_DENY
    return sqlite3.SQLITE_OK


def execute_sql(conn, sql):
    deadline = time.monotonic() + 10
    conn.set_authorizer(restricted_sql)
    conn.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
    try:
        conn.executescript(sql)
        if conn.in_transaction:
            conn.rollback()
            raise CheckError("SQL script left an open transaction")
    finally:
        conn.set_progress_handler(None, 0)
        conn.set_authorizer(None)


def qident(value):
    return '"' + value.replace('"', '""') + '"'


def cell(value):
    if value is None:
        return None
    if type(value) is int:
        return str(value)
    if isinstance(value, str):
        return value
    raise CheckError("Unsupported SQLite value: select integer/text/null; real and BLOB need explicit normalization")


def table_rows(conn):
    return [r[0] for r in conn.execute(
        "SELECT name FROM sqlite_schema WHERE type='table' AND substr(name,1,7) <> 'sqlite_' ORDER BY name"
    )]


def info(conn, pragma, name):
    # pragma is internally selected; the identifier is safely quoted.
    return list(conn.execute(f"PRAGMA {pragma}({qident(name)})"))


def record_key(parts):
    return json.dumps(parts, ensure_ascii=False, separators=(",", ":"))


def add_record(records, key, fields, used):
    record = {"key": key, "fields": {name: cell(value) for name, value in fields.items()}}
    size = len(json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode("utf-8")) + 1
    if len(records) >= MAX_RECORDS or used[0] + size > MAX_SNAPSHOT - 4:
        raise CheckError("Snapshot exceeds supported record or UTF-8 size limit")
    used[0] += size
    records.append(record)


def data_snapshot(conn, specs):
    tables = set(table_rows(conn))
    records = []
    used = [2]
    seen = set()
    for spec in specs:
        if spec["table"] not in tables:
            raise CheckError("Mapped physical table is missing")
        columns = {row[1] for row in info(conn, "table_xinfo", spec["table"])}
        selected = [spec["key"], *spec["fields"].values()]
        if not set(selected) <= columns:
            raise CheckError("Mapped physical column is missing")
        sql = "SELECT " + ", ".join(qident(name) for name in selected) + " FROM " + qident(spec["table"])
        for row in conn.execute(sql):
            key = cell(row[0])
            if key is None or not key:
                raise CheckError("A mapped record key is null or empty")
            identity = spec["name"] + ":" + key
            if identity in seen:
                raise CheckError("Duplicate normalized dataset key")
            seen.add(identity)
            fields = dict(zip(spec["fields"], row[1:]))
            add_record(records, identity, fields, used)
    return records


def schema_snapshot(conn):
    # Compare table structure, column attributes, declared FK and index metadata.
    # Not a complete SQLite schema equivalence proof (see README).
    records, used = [], [2]
    flags = {row[1]: row[3:] for row in conn.execute("PRAGMA table_list") if row[0] == "main"}
    for table in table_rows(conn):
        table_flags = flags.get(table, ())
        add_record(records, record_key(["table", table]),
                   {"ncol": table_flags[0] if table_flags else None,
                    "without_rowid": table_flags[1] if table_flags else None,
                    "strict": table_flags[2] if table_flags else None}, used)
        for cid, name, typ, notnull, default, pk, hidden in info(conn, "table_xinfo", table):
            add_record(records, record_key(["column", table, name]),
                       dict(position=cid, type=typ.upper(), notnull=notnull,
                            default=default, primary_key_position=pk, hidden=hidden), used)
        for fk_id, seq, parent, child_col, parent_col, on_update, on_delete, match in info(conn, "foreign_key_list", table):
            add_record(records, record_key(["foreign_key", table, fk_id, seq]),
                       dict(parent=parent, child_column=child_col, parent_column=parent_col,
                            on_update=on_update, on_delete=on_delete, match=match), used)
        for _, name, unique, origin, partial in info(conn, "index_list", table):
            add_record(records, record_key(["index", table, name]),
                       dict(unique=unique, origin=origin, partial=partial), used)
            for seq, cid, column, desc, collation, is_key in info(conn, "index_xinfo", name):
                add_record(records, record_key(["index_column", table, name, seq]),
                           dict(cid=cid, column=column, descending=desc, collation=collation, key=is_key), used)
    return records


def foreign_keys(conn):
    # Do not disclose row contents. A count and declared relationship identify the failure.
    violations = []
    for table, _rowid, parent, fk_id in conn.execute("PRAGMA foreign_key_check"):
        if len(violations) == 1000:
            raise CheckError("More than 1000 foreign-key violations")
        violations.append(dict(table=table, parent=parent, foreign_key_id=fk_id))
    return violations


def write_snapshot(path, records):
    data = json.dumps(records, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(data) > MAX_SNAPSHOT:
        raise CheckError("Snapshot exceeds 8 MiB limit")
    path.write_bytes(data)


def compare(exe, temp, before, after, expected=None, minimum=None):
    a, b = temp / "before.json", temp / "after.json"
    write_snapshot(a, before)
    write_snapshot(b, after)
    command = [str(exe), str(a), str(b)]
    if expected is not None:
        policy = temp / "policy.json"
        policy.write_text(expected, encoding="utf-8")
        command += ["--expect-values", str(policy)]
    if minimum is not None:
        command += ["--min-records", str(minimum)]
    completed = subprocess.run(command, capture_output=True, timeout=30, check=False)
    try:
        report = json.loads(completed.stdout.decode("utf-8"))
    except (UnicodeError, ValueError):
        raise CheckError("MoonBit comparator did not return JSON") from None
    if completed.returncode not in (0, 1) or not isinstance(report, dict):
        raise CheckError("MoonBit comparator rejected generated inputs")
    if report.get("status") != ("pass" if completed.returncode == 0 else "fail"):
        raise CheckError("MoonBit comparator status and exit code disagree")
    return report


def step_sql(conn, stage, sql, results):
    try:
        execute_sql(conn, sql)
        violations = foreign_keys(conn)
    except sqlite3.Error as e:
        # Error text can contain data, SQL fragments or filesystem paths.
        results.append(dict(stage=stage, kind="sql", status="fail",
                            error=getattr(e, "sqlite_errorname", "SQLITE_ERROR")))
        return False
    except CheckError as e:
        results.append(dict(stage=stage, kind="sql", status="fail", error=str(e)))
        return False
    results.append(dict(stage=stage, kind="sql", status="pass" if not violations else "fail",
                        foreign_key_count=len(violations), foreign_key_violations=violations))
    return not violations


def step_capture(conn, stage, specs, results):
    try:
        data, schema = data_snapshot(conn, specs), schema_snapshot(conn)
    except (sqlite3.Error, CheckError, UnicodeError) as e:
        msg = str(e) if isinstance(e, CheckError) else "SQLite snapshot capture failed"
        results.append(dict(stage=stage, kind="capture", status="fail", error=msg))
        return None
    results.append(dict(stage=stage, kind="capture", status="pass",
                        records=len(data), schema_entries=len(schema)))
    return data, schema


def step_compare(exe, temp, stage, before, after, results, *, expected=None, minimum=None, informational=False):
    try:
        verification = compare(exe, temp, before, after, expected, minimum)
        status = "info" if informational else verification["status"]
        results.append(dict(stage=stage, kind="comparison", status=status, report=verification))
    except (CheckError, subprocess.SubprocessError, OSError) as e:
        msg = str(e) if isinstance(e, CheckError) else "MoonBit comparator execution failed"
        results.append(dict(stage=stage, kind="comparison", status="fail", error=msg))


def run_path(exe, temp, spec, target_data, target_schema, target_specs):
    results = []
    with database() as conn:
        if step_sql(conn, "setup", spec["setup"], results):
            baseline = step_capture(conn, "capture_before", spec["datasets"], results)
            if baseline is not None:
                for name, sql in spec["upgrade"]:
                    if not step_sql(conn, "upgrade:" + name, sql, results):
                        break
                else:
                    actual = step_capture(conn, "capture_after", target_specs, results)
                    if actual is not None:
                        before_data, before_schema = baseline
                        after_data, after_schema = actual
                        step_compare(exe, temp, "upgrade_data", before_data, after_data, results,
                                     expected=spec["expected_values"], minimum=spec["min_records"])
                        step_compare(exe, temp, "schema_changes", before_schema, after_schema, results,
                                     informational=True)
                        step_compare(exe, temp, "target_schema", target_schema, after_schema, results)
                        step_compare(exe, temp, "target_data", target_data, after_data, results,
                                     minimum=spec["min_records"])
                    # Start rollback only after all upgrade SQL steps succeeded.
                    for name, sql in spec["rollback"]:
                        if not step_sql(conn, "rollback:" + name, sql, results):
                            break
                    else:
                        restored = step_capture(conn, "capture_rollback", spec["datasets"], results)
                        if restored is not None:
                            step_compare(exe, temp, "rollback_schema", baseline[1], restored[1], results)
                            step_compare(exe, temp, "rollback_data", baseline[0], restored[0], results,
                                         minimum=spec["min_records"])
    return dict(name=spec["name"], status="fail" if any(r["status"] == "fail" for r in results) else "pass",
                stages=results)


def run(exe, plan):
    target, paths = load_plan(plan)
    reference_results = []
    with database() as conn:
        if not step_sql(conn, "target_setup", target["setup"], reference_results):
            raise PlanError("Canonical target setup failed; check its SQL and foreign keys")
        captured = step_capture(conn, "target_capture", target["datasets"], reference_results)
        if captured is None:
            raise PlanError("Canonical target capture failed; check mappings and supported types")
        target_data, target_schema = captured
    with tempfile.TemporaryDirectory(prefix="moonmigrate-") as tmp:
        results = [run_path(exe, Path(tmp), path, target_data, target_schema, target["datasets"]) for path in paths]
    return dict(format_version=1, status="pass" if all(path["status"] == "pass" for path in results) else "fail",
                sqlite_version=sqlite3.sqlite_version, paths=results, target=reference_results)


def render_html(report):
    esc = lambda value: html.escape(str(value), quote=True)
    body = []
    for path in report.get("paths", []):
        body.append(f'<section><h2>{esc(path["name"])} <span class="{esc(path["status"])}">{esc(path["status"])}</span></h2>')
        for stage in path["stages"]:
            state = stage["status"]
            body.append(f'<details {"open" if state == "fail" else ""}><summary><span class="{esc(state)}">{esc(state)}</span> {esc(stage["stage"])}</summary>')
            if "error" in stage:
                body.append(f'<p>{esc(stage["error"])}</p>')
            if "foreign_key_count" in stage:
                body.append(f'<p>Foreign-key violations: {esc(stage["foreign_key_count"])}</p>')
                for fk in stage.get("foreign_key_violations", []):
                    body.append(f'<p>{esc(fk["table"])} &rarr; {esc(fk["parent"])} (FK {esc(fk["foreign_key_id"])})</p>')
            if "records" in stage:
                body.append(f'<p>Business records: {esc(stage["records"])}; schema entries: {esc(stage["schema_entries"])}</p>')
            if "report" in stage:
                r = stage["report"]
                body.append(f'<p>Differences: {esc(r.get("difference_count", 0))}; allowed: {esc(r.get("allowed_change_count", 0))}; expectation failures: {esc(r.get("expectation_failure_count", 0))}</p>')
                if r.get("before_below_minimum") or r.get("after_below_minimum"):
                    body.append('<p>Minimum record count was not met.</p>')
                rows = []
                for key, group in (("differences", "difference"), ("allowed_changes", "allowed"),
                                   ("expectation_failures", "expectation"), ("unused_rules", "unused")):
                    for item in r.get(key, []):
                        rows.append("<tr>" + "".join(f"<td>{esc(value)}</td>" for value in (
                            group, item.get("kind", item.get("reason", "")), item.get("key", ""), item.get("field", "")
                        )) + "</tr>")
                if rows:
                    body.append("<table><thead><tr><th>Group</th><th>Kind</th><th>Record</th><th>Field</th></tr></thead><tbody>" + "".join(rows) + "</tbody></table>")
            body.append("</details>")
        body.append("</section>")
    status = esc(report["status"])
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>MoonMigrateLab migration report</title><style>body{font:16px system-ui;margin:2rem auto;max-width:1000px;padding:0 1rem;color:#193044;background:#f5f7fa}'
            'section{background:#fff;border:1px solid #d8e1e7;border-radius:12px;padding:1rem;margin:1rem 0}details{padding:.6rem 0;border-bottom:1px solid #e4ebef}'
            '.pass{color:#087343}.fail{color:#a62020}.info{color:#365f91}span{font-weight:700}summary{cursor:pointer}table{border-collapse:collapse;width:100%;overflow-wrap:anywhere}td,th{border:1px solid #dae3e9;padding:.4rem;text-align:left}th{background:#edf3f6}</style></head>'
            f'<body><h1>MoonMigrateLab</h1><p>SQLite migration/rollback verification · <span class="{status}">{status}</span></p>'
            '<p>Schema changes are informational; upgrade, target and rollback checks determine acceptance. Reports omit business cell values but may contain sensitive identifiers.</p>'
            + "".join(body) + "</body></html>")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--moon", required=True, type=Path, help="compiled MoonMigrateLab executable")
    parser.add_argument("--plan", required=True, type=Path, help="migration plan JSON")
    parser.add_argument("--out", required=True, type=Path, help="new output directory (must not exist)")
    args = parser.parse_args()
    try:
        require(sys.version_info >= (3, 11) and sqlite3.sqlite_version_info >= (3, 37),
                "SQLite harness requires Python 3.11+ and SQLite 3.37+")
        exe = args.moon.resolve(strict=True)
        require(exe.is_file(), "MoonBit executable is missing")
        require(not args.out.exists(), "Output directory already exists; choose a new directory")
        report = run(exe, args.plan)
        args.out.mkdir(parents=True, exist_ok=False)
        (args.out / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        (args.out / "report.html").write_text(render_html(report), encoding="utf-8")
        print(json.dumps({"status": report["status"], "paths": len(report["paths"])}, ensure_ascii=True))
        return 0 if report["status"] == "pass" else 1
    except (PlanError, ValueError, OSError, sqlite3.Error, subprocess.SubprocessError) as e:
        # Avoid printing arbitrary source or SQL text in errors.
        message = str(e) if isinstance(e, PlanError) else "Invalid plan, inaccessible file or runtime error"
        print(json.dumps({"status": "error", "message": message}, ensure_ascii=True))
        return 2


if __name__ == "__main__":
    sys.exit(main())
