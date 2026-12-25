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


REPORT_CSS = """
:root{color-scheme:light;--ink:#142c39;--muted:#546773;--line:#dce6e9;--panel:#fff;--green:#116b4e;--red:#ab3036;--blue:#315c9c}
*{box-sizing:border-box}html{scroll-behavior:smooth}body{margin:0;background:#f3f7f8;color:var(--ink);font:15px/1.65 system-ui,-apple-system,"Segoe UI","Microsoft YaHei",sans-serif}
a{color:#105a74;text-decoration:none}a:hover{text-decoration:underline}a:focus-visible,summary:focus-visible{outline:3px solid #6cb3ce;outline-offset:4px}
.wrap{width:100%;max-width:1180px;margin:auto;padding-inline:28px}.hero{background:#102e3c;color:#fff;padding:32px 0 35px;border-bottom:5px solid #299b8b}.hero .wrap{display:flex;align-items:center;justify-content:space-between;gap:28px;flex-wrap:wrap}.hero .wrap>div{min-width:0;max-width:100%;overflow-wrap:anywhere}
.eyebrow{margin:0 0 8px;text-transform:uppercase;letter-spacing:.12em;font-weight:700;color:#9fddd5;font-size:12px}.brand{margin:0;line-height:1.15;font-size:clamp(30px,4vw,48px);letter-spacing:-.04em}.sub{margin:10px 0 0;color:#c3dce4;font-size:15px}
.hero-status{padding:13px 19px;border-radius:12px;background:#fff;color:var(--ink);min-width:160px}.hero-status small{display:block;color:var(--muted);font-size:12px;letter-spacing:.05em}.hero-status .badge{margin-top:7px;font-size:15px}
main{padding:26px 0 38px}.metrics{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px}.metric,.panel{background:var(--panel);border:1px solid var(--line);border-radius:14px;box-shadow:0 2px 7px #173c4210}.metric{padding:17px 20px;min-width:0;overflow-wrap:anywhere}.metric p{margin:0;color:var(--muted);font-size:13px}.metric strong{display:block;font-size:29px;line-height:1.3;letter-spacing:-.03em;margin:5px 0}.metric small{color:var(--muted);font-size:12px}
.panel{padding:21px;margin:18px 0}.heading{margin:0 0 5px;font-size:20px;letter-spacing:-.015em}.subtitle{margin:0 0 16px;color:var(--muted);font-size:13px}.paths{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.path-card{display:block;padding:17px;border:1px solid var(--line);border-radius:11px;color:var(--ink);border-left:4px solid var(--blue);background:#fcfefe;overflow-wrap:anywhere}.path-card:hover{background:#f0f7f8;text-decoration:none}.path-card.pass-card{border-left-color:var(--green)}.path-card.fail-card{border-left-color:var(--red)}.path-card h3{margin:5px 0 8px;font-size:19px}.path-card p{margin:7px 0 0;color:var(--muted);font-size:13px}
.badge{display:inline-flex;align-items:center;gap:6px;white-space:nowrap;border:1px solid currentColor;border-radius:999px;padding:3px 9px;line-height:1.35;font-size:12px;font-weight:750;background:#edf4f8;color:var(--blue)}.badge.pass{background:#e8f6ef;color:var(--green)}.badge.fail{background:#fceceb;color:var(--red)}.badge.info{background:#edf2ff;color:var(--blue)}
.failure-list{margin:12px 0 0;padding-left:21px}.failure-list li{margin:5px 0}.note{padding:12px 14px;border-radius:9px;background:#ecf5f5;color:#365761;margin:13px 0}.warning-note{background:#fff1ed;color:#8e332d}
.path-header{display:flex;align-items:center;justify-content:space-between;gap:14px;flex-wrap:wrap;margin-bottom:8px}.path-header h2{font-size:24px;margin:0;overflow-wrap:anywhere}
details.stage{border-top:1px solid var(--line);margin:0;scroll-margin-top:20px}details.stage:last-child{border-bottom:0}summary{padding:13px 4px;cursor:pointer;list-style-position:outside;overflow-wrap:anywhere}.summary-text{display:inline-flex;align-items:center;gap:10px;vertical-align:middle;flex-wrap:wrap}.stage-id{font-family:ui-monospace,Consolas,monospace;font-size:11px;color:var(--muted);overflow-wrap:anywhere}.stage-count{color:var(--muted);font-size:12px;border-radius:6px;padding:3px 8px;background:#f0f5f6}.detail{padding:0 5px 16px}.detail p{margin:8px 0}.detail .small{color:var(--muted);font-size:13px}
.table-box{max-width:100%;overflow:auto;border:1px solid var(--line);border-radius:9px;margin-top:12px}table{border-collapse:collapse;width:100%;table-layout:fixed;min-width:520px}td,th{padding:9px 12px;text-align:left;border-bottom:1px solid var(--line);overflow-wrap:anywhere;word-break:break-word;vertical-align:top}th{font-size:12px;color:#3f5663;background:#edf3f5}td{font-family:ui-monospace,Consolas,monospace;font-size:13px}thead th:nth-child(1){width:18%}thead th:nth-child(2){width:23%}thead th:nth-child(3){width:34%}thead th:nth-child(4){width:25%}tr:last-child td{border-bottom:0}tr.row-difference td:first-child,tr.row-expectation td:first-child{color:var(--red);font-weight:700}tr.row-allowed td:first-child{color:var(--green);font-weight:700}
footer{border-top:1px solid var(--line);padding:17px 0;color:var(--muted);font-size:12px}.small-link{font-weight:600;font-size:13px}
@media(max-width:760px){.wrap{padding-inline:15px}.metrics{grid-template-columns:repeat(2,minmax(0,1fr))}.paths{grid-template-columns:1fr}.panel{padding:15px;min-width:0}.metric{padding:13px 12px}.hero{padding:24px 0}.hero-status{width:100%}}@media(max-width:560px){summary{list-style-position:inside}.table-box{overflow:visible}table{display:block;min-width:0;table-layout:auto}thead{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}tbody{display:block}tbody tr{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:5px 8px;padding:10px;border-bottom:1px solid var(--line)}tbody tr:last-child{border-bottom:0}td{display:block;border:0;padding:3px;min-width:0}td::before{display:block;font:11px/1.4 system-ui,"Microsoft YaHei",sans-serif;color:var(--muted);margin-bottom:3px;content:""}td:nth-child(1)::before{content:"分类 / Group"}td:nth-child(2)::before{content:"类型 / Kind"}td:nth-child(3)::before{content:"记录 / Record"}td:nth-child(4)::before{content:"字段 / Field"}}@media(max-width:380px){.metrics{grid-template-columns:1fr}}
@media print{body{background:#fff}.hero{background:#fff;color:var(--ink);border-bottom:2px solid var(--line)}.eyebrow,.sub{color:var(--muted)}.hero-status,.metric,.panel{box-shadow:none}.panel{break-inside:avoid}.wrap{max-width:none;padding:0}.table-box{overflow:visible}table{min-width:0}}
"""

STAGE_LABELS = {
    "setup": "初始化历史数据库",
    "capture_before": "采集升级前快照",
    "capture_after": "采集升级后快照",
    "capture_rollback": "采集回退后快照",
    "upgrade_data": "核对升级数据与预期变更",
    "schema_changes": "结构变更记录（仅供参考）",
    "target_schema": "比对目标表结构",
    "target_data": "比对目标业务数据",
    "rollback_schema": "检查回退表结构",
    "rollback_data": "检查回退业务数据",
}


def render_html(report):
    def esc(value):
        return html.escape(str(value), quote=True)

    def badge(state):
        label = {"pass": "通过 PASS", "fail": "失败 FAIL", "info": "信息 INFO"}.get(state, "未知")
        style = state if state in {"pass", "fail", "info"} else "info"
        return f'<span class="badge {style}">{label}</span>'

    def stage_label(stage):
        if stage.startswith("upgrade:"):
            return "升级脚本 · " + stage.split(":", 1)[1]
        if stage.startswith("rollback:"):
            return "回退脚本 · " + stage.split(":", 1)[1]
        return STAGE_LABELS.get(stage, stage)

    def metric(label, number, detail):
        return f'<article class="metric"><p>{esc(label)}</p><strong>{esc(number)}</strong><small>{esc(detail)}</small></article>'

    paths = report.get("paths", [])
    path_count = len(paths)
    pass_count = sum(path["status"] == "pass" for path in paths)
    failed_stages = sum(stage["status"] == "fail" for path in paths for stage in path["stages"])
    rollback_passes = sum(
        all(any(stage["stage"] == key and stage["status"] == "pass" for stage in path["stages"])
            for key in ("rollback_schema", "rollback_data")) for path in paths
    )
    allowed = sum(stage.get("report", {}).get("allowed_change_count", 0)
                  for path in paths for stage in path["stages"] if stage["stage"] == "upgrade_data")
    stats = "".join([
        metric("升级路径 / PATHS", f"{pass_count}/{path_count}", "全部检查通过的历史版本路径"),
        metric("失败阶段 / FAILED", failed_stages, "点击下方失败项定位原因"),
        metric("预期变更 / ALLOWED", allowed, "仅统计升级数据检查中的允许变更"),
        metric("回退验证 / ROLLBACK", f"{rollback_passes}/{path_count}", "原始结构与业务数据均恢复"),
    ])
    overview, failures, sections = [], [], []
    for index, path in enumerate(paths, 1):
        pid = f"path-{index}"
        path_status = path["status"]
        stages = path["stages"]
        n_pass = sum(s["status"] == "pass" for s in stages)
        n_fail = sum(s["status"] == "fail" for s in stages)
        n_info = sum(s["status"] == "info" for s in stages)
        state_class = "pass-card" if path_status == "pass" else "fail-card"
        overview.append(f'<a class="path-card {state_class}" href="#{pid}">{badge(path_status)}'
                        f'<h3>{esc(path["name"])}</h3><p>{n_pass} 通过 · {n_fail} 失败 · {n_info} 信息</p>'
                        '<p>查看迁移、目标和回退阶段 →</p></a>')
        sections.append(f'<section class="panel" id="{pid}"><div class="path-header">'
                        f'<h2>{esc(path["name"])}</h2>{badge(path_status)}</div>'
                        '<p class="subtitle">按执行顺序列出实际运行的阶段；未执行的阶段不会显示为通过。</p>')
        for number, stage in enumerate(stages, 1):
            sid = f"{pid}-stage-{number}"
            state = stage["status"]
            stage_key = stage["stage"]
            label = stage_label(stage_key)
            r = stage.get("report", {})
            if state == "fail":
                failures.append(f'<li><a href="#{sid}">{esc(path["name"])} · {esc(label)}</a> '
                                f'<code class="stage-id">{esc(stage_key)}</code></li>')
            opened = " open" if state == "fail" or (stage_key == "upgrade_data" and r.get("allowed_change_count", 0)) else ""
            counter = ""
            if r:
                counter = (f'<span class="stage-count">差异 {esc(r.get("difference_count", 0))} · '
                           f'允许 {esc(r.get("allowed_change_count", 0))} · 目标失败 {esc(r.get("expectation_failure_count", 0))}</span>')
            elif "foreign_key_count" in stage:
                counter = f'<span class="stage-count">外键违规 {esc(stage["foreign_key_count"])}</span>'
            sections.append(f'<details class="stage" id="{sid}"{opened}>'
                            f'<summary><span class="summary-text">{badge(state)} <b>{esc(label)}</b> '
                            f'<code class="stage-id">{esc(stage_key)}</code>{counter}</span></summary><div class="detail">')
            if "error" in stage:
                sections.append(f'<p class="note warning-note">执行错误 / ERROR: {esc(stage["error"])}</p>')
            if "foreign_key_count" in stage:
                sections.append(f'<p class="small">声明的外键违规 / Foreign-key violations: {esc(stage["foreign_key_count"])}</p>')
                for fk in stage.get("foreign_key_violations", []):
                    sections.append(f'<p>{esc(fk["table"])} → {esc(fk["parent"])} (FK {esc(fk["foreign_key_id"])})</p>')
            if "records" in stage:
                sections.append(f'<p>业务记录 {esc(stage["records"])} 条 · 表结构条目 {esc(stage["schema_entries"])} 项</p>')
            if r:
                if r.get("before_below_minimum") or r.get("after_below_minimum"):
                    sections.append('<p class="note warning-note">Minimum record count was not met. 最低记录数检查未通过。</p>')
                rows = []
                for key, group, name in (("differences", "difference", "差异"),
                                         ("allowed_changes", "allowed", "允许变更"),
                                         ("expectation_failures", "expectation", "目标失败"),
                                         ("unused_rules", "unused", "未使用规则")):
                    for item in r.get(key, []):
                        rows.append(f'<tr class="row-{group}">' + "".join(f"<td>{esc(value)}</td>" for value in (
                            name, item.get("kind", item.get("reason", "")), item.get("key", ""), item.get("field", "")
                        )) + "</tr>")
                if rows:
                    sections.append('<div class="table-box"><table><thead><tr><th>分类 / Group</th><th>类型 / Kind</th>'
                                    '<th>记录标识 / Record</th><th>字段 / Field</th></tr></thead><tbody>'
                                    + "".join(rows) + '</tbody></table></div>')
                else:
                    sections.append('<p class="small">无待列出的变更记录。</p>')
            sections.append("</div></details>")
        sections.append('</section>')
    if failures:
        failures_html = '<p class="note warning-note">检测到失败阶段。先查看以下定位链接，再检查对应 SQL 或数据映射。</p><ul class="failure-list">' + "".join(failures) + '</ul>'
    else:
        failures_html = '<p class="note">所有实际执行的验证阶段均通过。合法结构变更单独列为信息，不计入失败。</p>'
    status = report["status"]
    return (
        '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; base-uri \'none\'; form-action \'none\'">'
        '<title>MoonMigrateLab · 迁移验收报告</title><style>' + REPORT_CSS + '</style></head><body>'
        '<header class="hero"><div class="wrap"><div><p class="eyebrow">OFFLINE MIGRATION VALIDATOR / SQLITE + MOONBIT</p>'
        '<h1 class="brand">MoonMigrateLab</h1><p class="sub">数据库迁移与回退验收 · Migration verification</p></div>'
        '<div class="hero-status"><small>整体结果 / RESULT</small>' + badge(status) + '</div></div></header>'
        '<main class="wrap"><div class="metrics">' + stats + '</div><section class="panel">'
        '<h2 class="heading">路径总览 / Migration paths</h2><p class="subtitle">各历史版本独立运行，并与同一份目标版本比对。</p>'
        '<div class="paths">' + "".join(overview) + '</div></section>'
        '<section class="panel"><h2 class="heading">失败定位 / Actionable findings</h2>' + failures_html + '</section>'
        + "".join(sections) + '</main><footer><div class="wrap">'
        '<p>SQLite ' + esc(report.get("sqlite_version", "")) + ' · MoonBit 核心快照比对 · 自包含离线报告</p>'
        '<p>报告不显示业务单元格值，但记录标识和表/字段名仍可能敏感。仅验证指定数据、声明的关联和已采集的表结构元数据，不能替代完整生产迁移审计。</p>'
        '</div></footer></body></html>'
    )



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
