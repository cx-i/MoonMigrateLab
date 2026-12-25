"""End-to-end tests of the SQLite adapter against the compiled MoonBit CLI."""
import argparse
from html.parser import HTMLParser
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts" / "run_sqlite.py"
FIXTURES = ROOT / "sqlite_examples"


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def find_stage(path, name):
    return next(stage for stage in path["stages"] if stage["stage"] == name)


class AuditPage(HTMLParser):
    def __init__(self, source):
        super().__init__()
        self.ids = set()
        self.links = []
        self.open_details = set()
        self.scripts = 0
        self.feed(source)

    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        if attrs.get("id"):
            check(attrs["id"] not in self.ids, "duplicate report element ID")
            self.ids.add(attrs["id"])
        if tag == "a" and "href" in attrs:
            self.links.append(attrs["href"])
        if tag == "details" and "open" in attrs:
            self.open_details.add(attrs.get("id"))
        if tag == "script":
            self.scripts += 1

    def check_navigation(self):
        check(self.scripts == 0, "report must not rely on executable scripts")
        check(all(link[1:] in self.ids for link in self.links if link.startswith("#")),
              "failure or path anchor has no target")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--moon", required=True, type=Path)
    exe = ap.parse_args().moon.resolve(strict=True)
    total = 0
    with tempfile.TemporaryDirectory(prefix="moonmigrate-sqlite-tests-") as temp:
        root = Path(temp)

        def scenario(name, modify=None, expected=0, verify=None, raw_plan=None, existing_output=False):
            nonlocal total
            case = root / name
            shutil.copytree(FIXTURES, case)
            original = json.loads((case / "plan.json").read_text(encoding="utf-8"))
            if modify:
                modify(case, original)
            plan_path = case / "plan.json"
            plan_path.write_text(raw_plan if raw_plan is not None else json.dumps(original), encoding="utf-8")
            output = case / "report"
            if existing_output:
                output.mkdir()
                (output / "sentinel.txt").write_text("do not change", encoding="utf-8")
            result = subprocess.run([sys.executable, "-I", "-B", str(RUNNER), "--moon", str(exe),
                                     "--plan", str(plan_path), "--out", str(output)],
                                    capture_output=True, timeout=60)
            check(result.returncode == expected,
                  f"{name}: expected {expected}, got {result.returncode}: {result.stdout!r} {result.stderr!r}")
            summary = json.loads(result.stdout.decode("utf-8"))
            check(summary["status"] == ("pass" if expected == 0 else "fail" if expected == 1 else "error"),
                  f"{name}: summary/exit mismatch")
            if expected in (0, 1):
                report = json.loads((output / "report.json").read_text(encoding="utf-8"))
                html = (output / "report.html").read_text(encoding="utf-8")
                check(report["status"] == summary["status"] and "<!doctype html>" in html, "missing report")
                page = AuditPage(html)
                page.check_navigation()
                for index, path in enumerate(report["paths"], 1):
                    for number, stage in enumerate(path["stages"], 1):
                        if stage["status"] == "fail":
                            check(f"path-{index}-stage-{number}" in page.open_details, "failed stage is not expanded")
                if verify:
                    verify(case, report, html)
            elif existing_output:
                check((output / "sentinel.txt").read_text(encoding="utf-8") == "do not change", "overwrote output")
            else:
                check(not output.exists(), "created report for invalid plan")
            total += 1
            print(f"PASS SQLite {name}")

        def happy_verify(case, report, html):
            del case
            check(len(report["paths"]) == 2, "missing path")
            for path in report["paths"]:
                check(path["status"] == "pass", "path failed")
                for stage in ("upgrade_data", "target_schema", "target_data", "rollback_schema", "rollback_data"):
                    check(find_stage(path, stage)["status"] == "pass", f"{stage} failed")
                check(find_stage(path, "upgrade_data")["report"]["allowed_change_count"] == 2, "expected changes omitted")
                check(find_stage(path, "schema_changes")["report"]["difference_count"] > 0, "schema changes omitted")
            check("v1-to-v3" in html and "rollback_data" in html, "HTML misses paths or stages")

        scenario("both_versions_upgrade_and_rollback", verify=happy_verify)

        def mutate_sql(case, plan, original, suffix, *, path_index=0, phase="upgrade", step_index=-1):
            source = case / original
            dest = case / "modified.sql"
            dest.write_text(source.read_text(encoding="utf-8") + "\n" + suffix, encoding="utf-8")
            plan["paths"][path_index][phase][step_index]["sql"] = dest.name

        def bad_customer(case, plan):
            mutate_sql(case, plan, "v2_to_v3.sql", "UPDATE orders SET customer_id='C-1' WHERE id='O-102';")

        def verify_customer(case, report, html):
            del case
            changed = find_stage(report["paths"][0], "upgrade_data")["report"]
            check(changed["difference_count"] == 1 and changed["allowed_change_count"] == 2, "expected exact single customer difference")
            check(changed["differences"] == [{"kind": "changed_field", "key": "orders:O-102", "field": "customer"}], "wrong changed field")
            check(find_stage(report["paths"][0], "target_data")["status"] == "fail", "target data accepted")
            check(report["paths"][1]["status"] == "pass", "independent version affected")
            check("orders:O-102" in html and "customer" in html, "HTML omits difference")

        scenario("valid_amounts_wrong_customer", bad_customer, 1, verify_customer)

        def shipped_failure(case, plan):
            shipped = json.loads((case / "plan_failure.json").read_text(encoding="utf-8"))
            plan.clear()
            plan.update(shipped)

        scenario("shipped_failure_demo", shipped_failure, 1, verify_customer)

        def bad_schema(case, plan):
            mutate_sql(case, plan, "v2_to_v3.sql", "ALTER TABLE orders ADD COLUMN accidental TEXT;")

        scenario("unapproved_schema_change", bad_schema, 1,
                 lambda case, report, html: check(find_stage(report["paths"][0], "target_schema")["status"] == "fail", "schema drift missed"))

        def bad_fk(case, plan):
            mutate_sql(case, plan, "v2_to_v3.sql", "UPDATE orders SET customer_id='MISSING' WHERE id='O-102';")

        def verify_fk(case, report, html):
            del case
            stage = find_stage(report["paths"][0], "upgrade:pricing and index")
            check(stage["status"] == "fail" and stage["error"] == "SQLITE_CONSTRAINT_FOREIGNKEY", "FK enforcement missed")
            check(report["paths"][1]["status"] == "pass", "other path stopped")
            check("SQLITE_CONSTRAINT_FOREIGNKEY" in html and "upgrade:pricing and index" in html, "HTML omits failed SQL step")
            check(not any(r["stage"].startswith("rollback:") for r in report["paths"][0]["stages"]), "rolled back incomplete upgrade")

        scenario("dangling_foreign_key", bad_fk, 1, verify_fk)

        def failed_rollback(case, plan):
            mutate_sql(case, plan, "v3_to_v2.sql", "UPDATE orders SET amount_cents=999 WHERE id='O-101';",
                       path_index=1, phase="rollback")

        scenario("rollback_data_mismatch", failed_rollback, 1,
                 lambda case, report, html: check(find_stage(report["paths"][1], "rollback_data")["status"] == "fail", "rollback error missed"))

        def rollback_schema(case, plan):
            mutate_sql(case, plan, "v3_to_v2.sql", "CREATE INDEX unwanted ON orders(amount_cents);",
                       path_index=1, phase="rollback")

        scenario("rollback_schema_mismatch", rollback_schema, 1,
                 lambda case, report, html: check(find_stage(report["paths"][1], "rollback_schema")["status"] == "fail", "rollback schema missed"))

        def bad_policy(case, plan):
            policy = [{"key": "orders:O-101", "fields": {"amount_cents": "98765432123456789"}}]
            (case / "wrong.json").write_text(json.dumps(policy), encoding="utf-8")
            plan["paths"][0]["expected_values"] = "wrong.json"

        def verify_policy(case, report, html):
            del case
            stage = find_stage(report["paths"][0], "upgrade_data")
            check(stage["status"] == "fail" and stage["report"]["expectation_failure_count"] == 1, "target mismatch missed")
            check("98765432123456789" not in html and "98765432123456789" not in json.dumps(report), "report leaked expected data")

        scenario("wrong_expected_target", bad_policy, 1, verify_policy)

        def wrong_mapping(case, plan):
            del case
            plan["paths"][0]["datasets"][0]["fields"]["customer"] = "column_not_present"

        scenario("missing_mapped_column", wrong_mapping, 1,
                 lambda case, report, html: check(find_stage(report["paths"][0], "capture_before")["status"] == "fail", "SQLite quoted missing-column fallback leaked through"))

        def duplicate_keys(case, plan):
            # Ensure normalized numeric/text key collisions cannot pass.
            (case / "dup.sql").write_text("CREATE TABLE orders(id, customer, amount, note); INSERT INTO orders VALUES(1,'x',10,NULL),('1','y',20,'');", encoding="utf-8")
            plan["paths"][0]["setup"] = "dup.sql"

        scenario("duplicate_normalized_key", duplicate_keys, 1,
                 lambda case, report, html: check(find_stage(report["paths"][0], "capture_before")["status"] == "fail", "duplicate accepted"))

        def attach_file(case, plan):
            destination = str(case / "must-not-exist.db").replace("'", "''")
            mutate_sql(case, plan, "v2_to_v3.sql", f"ATTACH DATABASE '{destination}' AS forbidden;")

        scenario("external_attach_rejected", attach_file, 1,
                 lambda case, report, html: check(not (case / "must-not-exist.db").exists(), "external file created"))

        def disable_fk(case, plan):
            mutate_sql(case, plan, "v2_to_v3.sql", "PRAGMA foreign_keys=OFF;")

        scenario("cannot_disable_fk_enforcement", disable_fk, 1,
                 lambda case, report, html: check(find_stage(report["paths"][0], "upgrade:pricing and index")["status"] == "fail", "unsafe PRAGMA accepted"))

        def path_escape(case, plan):
            del case
            plan["paths"][0]["setup"] = "../outside.sql"

        scenario("path_escape_rejected", path_escape, 2)
        scenario("duplicate_plan_key_rejected", expected=2, raw_plan='{"version":1,"version":2}')
        scenario("existing_output_refused", expected=2, existing_output=True)

        def report_escape(case, plan):
            del case
            plan["paths"][0]["name"] = "<script>alert(1)</script>"

        scenario("html_escapes_path_names", report_escape, 0,
                 lambda case, report, html: check("<script>" not in html and "&lt;script&gt;" in html, "unsafe HTML injection"))

        demo_out = root / "verified_demo"
        demo = ROOT / "scripts" / "demo_sqlite.py"
        launch = [sys.executable, "-I", "-B", str(demo), "--moon", str(exe), "--out", str(demo_out)]
        result = subprocess.run(launch, capture_output=True, timeout=180)
        check(result.returncode == 0, "one-command demo failed")
        demo_summary = json.loads(result.stdout)
        check(demo_summary["status"] == "pass" and demo_summary["success_paths"] == 2
              and demo_summary["failure_paths"] == 1 and demo_summary["snapshot_cases"] == 4
              and demo_summary["scenario_count"] == 3, "demo summary incorrect")
        index_file = demo_out / "index.html"
        index = AuditPage(index_file.read_text(encoding="utf-8"))
        expected = {"success/report.html", "success/report.json", "failure/report.html", "failure/report.json",
                    "snapshot-cases/index.html#orders", "snapshot-cases/index.html#inventory", "snapshot-cases/index.html#config-reorder"}
        check(set(index.links) == expected and index.scripts == 0, "demo links incorrect")
        check(all((demo_out / link.split("#",1)[0]).is_file() for link in index.links), "demo report link missing")
        native = demo_out / "snapshot-cases"
        case_index = AuditPage((native / "index.html").read_text(encoding="utf-8"))
        case_index.check_navigation()
        check(all((native / link.split("#",1)[0]).is_file() for link in case_index.links if not link.startswith("#")), "native case link missing")
        check({"orders","inventory","config-reorder","config-missing"} <= case_index.ids, "scenario anchors missing")
        case_summary=json.loads((native / "cases.json").read_text(encoding="utf-8"))
        check(case_summary["status"] == "pass" and case_summary["scenario_count"] == 3 and case_summary["case_count"] == 4, "native scenario summary incorrect")
        statuses={entry["id"]:(entry["actual_status"],entry["actual_differences"]) for entry in case_summary["cases"]}
        check(statuses=={"orders":("fail",1),"inventory":("fail",2),"config-reorder":("pass",0),"config-missing":("fail",1)}, "native cases statuses incorrect")
        check(case_summary["inventory_totals"]=={"before":47,"after":47}, "inventory totals incorrect")
        check(case_summary["order_totals_cents"]=={"before":3000,"after":3000}, "order totals incorrect")
        old_index = index_file.read_bytes()
        total += 1
        print("PASS SQLite verified demo index with offline links")
        second = subprocess.run(launch, capture_output=True, timeout=20)
        check(second.returncode == 2 and index_file.read_bytes() == old_index, "demo overwrote prior output")
        total += 1
        print("PASS SQLite demo refuses existing output")
    print(f"All {total} SQLite integration cases passed.")


if __name__ == "__main__":
    main()
