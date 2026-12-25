"""Run both shipped SQLite validation fixtures and prepare an offline demo index."""
import argparse
import datetime
import html
import json
from pathlib import Path
import subprocess
import sys
import uuid
import webbrowser


HERE = Path(__file__).resolve().parent
ROOT = HERE if (HERE / "sqlite_examples").is_dir() else HERE.parent
EXAMPLES = ROOT / "sqlite_examples"
RUNNER = HERE / "run_sqlite.py"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def stage(path, name):
    return next((s for s in path["stages"] if s["stage"] == name), {})


def run_case(exe, plan, output, expected):
    completed = subprocess.run([sys.executable, "-I", "-B", str(RUNNER), "--moon", str(exe),
                                "--plan", str(EXAMPLES / plan), "--out", str(output)],
                               capture_output=True, timeout=90)
    require(completed.returncode == expected, f"{plan} returned {completed.returncode}, expected {expected}")
    report = json.loads((output / "report.json").read_text(encoding="utf-8"))
    require((output / "report.html").is_file() and len(report.get("paths", [])) == 2,
            "Missing demo report or historical path")
    return report


def check_results(success, failure):
    require(success["status"] == "pass" and all(p["status"] == "pass" for p in success["paths"]),
            "Success demo did not pass both paths")
    for path in success["paths"]:
        require(all(stage(path, name).get("status") == "pass" for name in
                    ("upgrade_data", "target_schema", "target_data", "rollback_schema", "rollback_data")),
                "Missing expected upgrade/rollback checks")
        require(stage(path, "upgrade_data")["report"]["allowed_change_count"] == 2,
                "Expected two exact target value changes")
    require(failure["status"] == "fail" and [p["status"] for p in failure["paths"]] == ["fail", "pass"],
            "Failure demo must detect the first path and preserve the second")
    changed = stage(failure["paths"][0], "upgrade_data")["report"]
    require(changed["difference_count"] == 1 and changed["allowed_change_count"] == 2
            and changed["differences"] == [{"kind":"changed_field","key":"orders:O-102","field":"customer"}],
            "Failure demo did not identify the exact unintended customer change")
    require(stage(failure["paths"][0], "rollback_data").get("status") == "fail",
            "Failure demo did not identify lossy restoration")


def run_snapshot_case(exe, output, slug, before, after, expected_code, expected_diffs, policy=None, allowed=0):
    command = [str(exe), str(ROOT / "examples" / before), str(ROOT / "examples" / after)]
    if policy:
        command += ["--expect-values", str(ROOT / "examples" / policy)]
    result = subprocess.run(command, capture_output=True, timeout=30)
    require(result.returncode == expected_code, f"{slug}: exit {result.returncode}, expected {expected_code}")
    report = json.loads(result.stdout.decode("utf-8"))
    require(report.get("status") == ("pass" if expected_code == 0 else "fail")
            and report.get("difference_count") == len(expected_diffs)
            and report.get("differences") == expected_diffs
            and report.get("allowed_change_count") == allowed
            and report.get("expectation_failure_count") == 0,
            f"{slug}: wrong comparison result")
    filename = slug + ".json"
    (output / filename).write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    return report, filename


def rows_from(name):
    return json.loads((ROOT / "examples" / name).read_text(encoding="utf-8"))


def total(name, field):
    return sum(int(record["fields"][field]) for record in rows_from(name))


def run_snapshots(exe, output):
    output.mkdir()
    # These totals describe the shipped synthetic examples, not user data.
    order_before = total("orders_before.json", "amount_cents")
    order_after = total("orders_after.json", "amount_cents")
    inventory_before = total("inventory_before.json", "quantity")
    inventory_after = total("inventory_after.json", "quantity")
    order_amounts = {row["key"]: int(row["fields"]["amount_cents"]) for row in rows_from("orders_after.json")}
    require(order_before == order_after == 3000 and order_amounts == {"O-101":900,"O-102":2100},
            "Order fixture no longer matches its documented scenario")
    require(inventory_before == inventory_after == 47, "Inventory fixture no longer has equal totals")
    definitions = [
        ("orders", "01 · 订单系统升级", "两笔订单总额 30 元不变，目标金额 9 元与 21 元已达到；但客户错配必须拦截。",
         "orders_before.json", "orders_after.json", 1,
         [{"kind":"changed_field","key":"O-102","field":"customer"}], "orders_amounts_expected.json", 2),
        ("inventory", "02 · 库存数据导入", "导入前后库存总量均为 47 件；SKU-2 缺失且 SKU-3 新增，不能只核对总量。",
         "inventory_before.json", "inventory_after.json", 1,
         [{"kind":"missing_record","key":"SKU-2"},{"kind":"added_record","key":"SKU-3"}], None, 0),
        ("config-reorder", "03A · 终端配置恢复：顺序变化", "记录及字段顺序改变，但内容完全一致，应通过。",
         "config_before.json", "config_after.json", 0, [], None, 0),
        ("config-missing", "03B · 终端配置恢复：阈值缺失", "模拟终端 B 告警阈值字段丢失，应定位对应终端和 threshold 字段。",
         "config_before.json", "config_missing_threshold.json", 1,
         [{"kind":"missing_field","key":"terminal-b","field":"threshold"}], None, 0),
    ]
    cases = []
    for slug, title, description, before, after, code, differences, policy, allowed in definitions:
        report, filename = run_snapshot_case(exe, output, slug, before, after, code, differences, policy, allowed)
        cases.append(dict(id=slug, title=title, description=description, before=before, after=after,
                          policy=policy, expected_exit=code, actual_status=report["status"],
                          expected_differences=len(differences), actual_differences=report["difference_count"],
                          allowed_changes=report["allowed_change_count"], filename=filename, report=report))
    summary = {"status":"pass","scenario_count":3,"case_count":len(cases),
               "inventory_totals":{"before":inventory_before,"after":inventory_after},
               "order_totals_cents":{"before":order_before,"after":order_after},
               "cases":[{k:v for k,v in case.items() if k != "report"} for case in cases]}
    (output / "cases.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
    (output / "index.html").write_text(render_snapshot_cases(cases), encoding="utf-8")
    return summary


def render_snapshot_cases(cases):
    def esc(value):
        return html.escape(str(value), quote=True)

    sections = []
    for case in cases:
        r = case["report"]
        passed = r["status"] == "pass"
        badge = "预期通过 · PASS" if passed else "预期拦截 · FAIL"
        style = "pass" if passed else "fail"
        command = f'.\\MoonMigrateLab.exe examples/{case["before"]} examples/{case["after"]}'
        if case["policy"]:
            command += f' --expect-values examples/{case["policy"]}'
        rows = []
        for key, label in (("differences", "阻断差异"), ("allowed_changes", "允许变更")):
            for change in r.get(key, []):
                rows.append(f'<tr class="{key}">' + "".join(
                    f"<td>{esc(value)}</td>" for value in (label, change["kind"], change["key"], change.get("field", "—"))
                ) + "</tr>")
        table = (('<div class="table-box"><table><thead><tr><th>分类</th><th>类型</th><th>记录标识</th><th>字段</th></tr></thead>'
                  f'<tbody>{"".join(rows)}</tbody></table></div>') if rows else '<p class="note">内容完全一致，没有意外差异。</p>')
        sections.append(f'<section id="{esc(case["id"])}"><div class="head"><h2>{esc(case["title"])}</h2>'
                        f'<span class="badge {style}">{badge}</span></div><p>{esc(case["description"])}</p>'
                        f'<div class="metrics"><span>阻断差异 <b>{esc(case["actual_differences"])}</b></span>'
                        f'<span>允许变更 <b>{esc(case["allowed_changes"])}</b></span>'
                        f'<span>退出码 <b>{esc(case["expected_exit"])}</b></span></div>'
                        f'{table}<details><summary>原生 MoonBit CLI 参数</summary><code>{esc(command)}</code></details>'
                        f'<a class="link" href="{esc(case["filename"])}">查看实际 JSON 报告 →</a></section>')
    return """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>MoonMigrateLab · 三类原生验收场景</title><style>
*{box-sizing:border-box}body{margin:0;background:#f3f7f8;color:#17313e;font:15px/1.65 system-ui,"Segoe UI","Microsoft YaHei",sans-serif}
.wrap{max-width:1000px;margin:auto;padding:0 20px}header{background:#102e3c;color:#fff;padding:24px 0 32px;border-bottom:5px solid #299b8b}
.eyebrow{font-size:12px;font-weight:750;letter-spacing:.11em;color:#a0ddd6;margin:0 0 8px}h1{font-size:clamp(25px,5vw,42px);margin:0;line-height:1.2}.sub{margin:9px 0 0;color:#d1e5e9}
nav{display:flex;gap:10px;flex-wrap:wrap;margin:16px 0}nav a{border:1px solid #c8dbe0;background:#fff;padding:6px 12px;border-radius:8px;text-decoration:none;color:#16536b;font-weight:600}
section{padding:20px;margin:16px 0;border-radius:13px;border:1px solid #dce6e9;background:#fff;box-shadow:0 2px 6px #173c4210;scroll-margin-top:15px}
.head{display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}h2{margin:0;font-size:21px}
.badge{padding:4px 10px;border-radius:99px;font-size:12px;font-weight:750;white-space:nowrap}.pass{color:#116b4e;background:#e8f6ef}.fail{color:#ab3036;background:#fceceb}
.metrics{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px;margin:16px 0}.metrics span{padding:10px 12px;background:#edf4f5;border-radius:8px;color:#516875;font-size:12px}.metrics b{display:block;font-size:23px;color:#17313e}
.table-box{border:1px solid #dce6e9;border-radius:9px;overflow:auto}table{width:100%;border-collapse:collapse;table-layout:fixed;min-width:450px}th,td{padding:9px 11px;text-align:left;border-bottom:1px solid #e2eaed;overflow-wrap:anywhere;vertical-align:top}th{background:#edf3f5;font-size:12px;color:#3f5663}td{font:13px/1.6 ui-monospace,Consolas,monospace}tr:last-child td{border-bottom:0}.differences td:first-child{color:#ab3036;font-weight:700}.allowed_changes td:first-child{color:#116b4e;font-weight:700}
.note{padding:12px 15px;border-radius:9px;background:#e7f1f0;color:#365761}.link{display:inline-block;margin-top:12px;color:#16536b;font-weight:650}details{margin-top:13px}summary{cursor:pointer;color:#315c75}code{display:block;background:#f2f6f7;padding:9px;border-radius:7px;overflow-wrap:anywhere;font-size:12px}
footer{margin:20px 0 35px;font-size:12px;color:#546773}a:focus-visible,summary:focus-visible{outline:3px solid #72b6cc;outline-offset:3px}
@media(max-width:560px){.wrap{padding:0 12px}section{padding:13px}.metrics{gap:5px}.metrics span{padding:8px}.table-box{overflow:visible}table,tbody{display:block;min-width:0}thead{position:absolute;width:1px;height:1px;clip-path:inset(50%);overflow:hidden}tbody tr{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);padding:8px;border-bottom:1px solid #dce6e9}td{border:0;padding:4px}td::before{display:block;color:#546773;font:11px system-ui;content:""}td:nth-child(1)::before{content:"分类"}td:nth-child(2)::before{content:"类型"}td:nth-child(3)::before{content:"记录标识"}td:nth-child(4)::before{content:"字段"}}
</style></head><body><header><div class="wrap"><p class="eyebrow">MOONBIT NATIVE CLI / 3 SCENARIOS · 4 CASES</p><h1>三类原生验收场景</h1><p class="sub">直接执行 MoonBit 核心比较器，4/4 个案例结果符合预期。</p></div></header>
<main class="wrap"><nav><a href="../index.html">← 演示首页</a><a href="#orders">订单</a><a href="#inventory">库存</a><a href="#config-reorder">配置顺序</a><a href="#config-missing">配置缺失</a><a href="cases.json">验收摘要 JSON</a></nav>
<p class="note">标注“预期拦截”的测试必须返回退出码 1 且差异与断言完全一致，才算演示成功。所有示例均为合成数据。</p>""" + "".join(sections) + '<footer>MoonBit Native CLI 实际运行结果 · JSON 报告保留机器可读差异 · 不代表生产数据验证</footer></main></body></html>'


INDEX = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>MoonMigrateLab · 验收演示</title><style>
*{box-sizing:border-box}body{background:#f3f7f8;color:#17313e;margin:0;font:16px/1.6 system-ui,"Segoe UI","Microsoft YaHei",sans-serif}
header{background:#102e3c;color:#fff;padding:52px 24px 48px;border-bottom:5px solid #299b8b}
.wrap{max-width:980px;margin:auto;padding:0 10px}h1{font-size:clamp(32px,6vw,52px);line-height:1.1;letter-spacing:-.045em;margin:9px 0}
.eyebrow{text-transform:uppercase;font-size:12px;letter-spacing:.13em;color:#a0ddd6;font-weight:700}.sub{color:#c8e1e7;margin:14px 0 0}
main{padding:26px 24px 44px}.intro{font-size:17px;margin:0 0 20px}.cards{display:grid;grid-template-columns:1fr 1fr;gap:18px}.scenarios{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:13px;margin-bottom:23px}.scenario{display:block;color:#17313e;text-decoration:none;background:white;border:1px solid #dbe6e8;border-top:4px solid #299b8b;border-radius:12px;padding:16px;overflow-wrap:anywhere}.scenario:hover{background:#edf5f5}.scenario b{display:block;font-size:17px;margin:4px 0}.scenario small{display:block;color:#546773;font-size:12px}.scenario span{display:block;margin-top:8px;color:#16536b;font-weight:650;font-size:13px}.section-title{font-size:19px;margin:19px 0 10px}
.card{min-width:0;display:flex;flex-direction:column;overflow-wrap:anywhere;background:white;border-radius:15px;border:1px solid #dbe6e8;padding:23px;box-shadow:0 2px 8px #173c4210}
.card.pass{border-top:5px solid #167553}.card.fail{border-top:5px solid #b0393c}.badge{align-self:flex-start;display:inline-block;padding:4px 10px;font-weight:750;font-size:12px;border-radius:99px}
.pass .badge{color:#136544;background:#e5f4eb}.fail .badge{color:#a22e36;background:#fbe9e7}h2{margin:9px 0 7px;font-size:24px}p{margin:10px 0}
ul{padding-left:21px;margin:13px 0}li{margin:5px 0}.button{align-self:flex-start;display:inline-block;padding:10px 16px;background:#13576a;color:#fff;text-decoration:none;border-radius:8px;font-weight:650;margin:auto 0 8px}
.button:hover{background:#0c4050}.button:focus-visible,a:focus-visible{outline:3px solid #64b7ce;outline-offset:4px}.secondary{display:block;color:#315c75;font-size:13px}
.note{margin-top:22px;background:#e7f1f0;padding:15px 18px;border-radius:12px;color:#365761;font-size:14px}
footer{margin-top:22px;font-size:12px;color:#546773}@media(max-width:640px){header{padding:28px 16px}main{padding:18px 14px}.cards,.scenarios{grid-template-columns:1fr}.card{padding:18px}}
</style></head><body><header><div class="wrap"><p class="eyebrow">DEMO / SQLITE + MOONBIT</p><h1>MoonMigrateLab</h1><p class="sub">离线数据库迁移验证 · 三类业务场景与两条 SQLite 升级路径</p></div></header>
<main><div class="wrap"><p class="intro">所有演示已执行并自动核验。三个业务场景直接使用 MoonBit Native CLI。SQLite 进阶案例使用独立的临时数据库；数据和结构差异仍由 MoonBit 比较器验证。</p>
<h2 class="section-title">01 / 原生快照验收 · 3 场景、4 案例均符合预期</h2>
<div class="scenarios">
<a class="scenario" href="snapshot-cases/index.html#orders"><small>订单 / ORDERS</small><b>金额正确，客户错配</b><small>30 元 → 30 元；定位 O-102 的 customer 字段。</small><span>查看原生报告 →</span></a>
<a class="scenario" href="snapshot-cases/index.html#inventory"><small>库存 / INVENTORY</small><b>总量相同，商品替换</b><small>47 件 → 47 件；SKU-2 缺失，SKU-3 新增。</small><span>查看原生报告 →</span></a>
<a class="scenario" href="snapshot-cases/index.html#config-reorder"><small>配置 / CONFIGURATION</small><b>顺序无关，阈值缺失</b><small>顺序变化通过；丢失告警阈值必须拦截。</small><span>查看原生报告 →</span></a>
</div>
<h2 class="section-title">02 / SQLite 进阶 · 多历史版本、目标结构与真实回退</h2>
<div class="cards"><article class="card pass"><span class="badge">预期通过 · PASS</span><h2>正确升级与回退</h2>
<p>v1 和 v2 分别升级至相同 v3，两个订单金额按预期变更；结构、数据和实际回退都通过校验。</p><ul><li>2/2 历史版本路径通过</li><li>每条路径含 2 个精确允许变更</li><li>回退后恢复各自原始结构和数据</li></ul>
<a class="button" href="success/report.html">查看通过报告 →</a><a class="secondary" href="success/report.json">JSON 机器报告</a></article>
<article class="card fail"><span class="badge">预期拦截 · FAIL</span><h2>金额正确，但客户错配</h2>
<p>第一条路径中的两笔金额正常，O-102 的 customer 字段却发生意外改变。工具定位错配，同时检出回退未恢复的数据。</p><ul><li>v1 → v3 被拦截，v2 → v3 仍通过</li><li>定位订单标识和错误字段</li><li>不是数据库执行失败，而是验收发现错误</li></ul>
<a class="button" href="failure/report.html">查看失败报告 →</a><a class="secondary" href="failure/report.json">JSON 机器报告</a></article></div>
<p class="note"><b>判定规则：</b>演示运行成功要求四个原生案例与两组 SQLite 演示均符合预期；故障案例必须返回 1 并定位具体记录或字段。没有外部网络、生产数据库或业务真实数据。</p>
<footer>技术边界：SQLite 适配器使用 Python 标准库；MoonBit 独立实现核心快照比较。只验证所选数据和已采集的结构、声明的外键。所有报告均为合成示例。</footer></div></main></body></html>"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--moon", type=Path, help="compiled MoonMigrateLab executable")
    parser.add_argument("--out", type=Path, help="new output directory")
    parser.add_argument("--open", action="store_true", help="open the verified demo index in the default browser")
    args = parser.parse_args()
    try:
        packaged = (ROOT / "MoonMigrateLab.exe").is_file()
        exe = (args.moon or (ROOT / "MoonMigrateLab.exe" if packaged
                            else ROOT / "_build/native/debug/build/cmd/main/main.exe")).resolve()
        require(exe.is_file(), "Build the native CLI first, or extract the Windows package")
        default_parent = ROOT if packaged else ROOT / "_build"
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        out = (args.out or default_parent / f"demo-{stamp}-{uuid.uuid4().hex[:8]}").resolve()
        require(not out.exists(), "Output directory already exists; choose a new one")
        out.mkdir(parents=True, exist_ok=False)
        success = run_case(exe, "plan.json", out / "success", 0)
        failure = run_case(exe, "plan_failure.json", out / "failure", 1)
        check_results(success, failure)
        snapshot_summary = run_snapshots(exe, out / "snapshot-cases")
        (out / "index.html").write_text(INDEX, encoding="utf-8")
        if args.open:
            webbrowser.open((out / "index.html").as_uri())
        print(json.dumps({"status":"pass","index":str(out / "index.html"),
                          "success_paths":2,"failure_paths":1,"isolated_pass_paths":1,"snapshot_cases":snapshot_summary["case_count"],"scenario_count":snapshot_summary["scenario_count"]}, ensure_ascii=True))
        return 0
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
        print(json.dumps({"status":"error","message":str(e)}, ensure_ascii=True))
        return 2


if __name__ == "__main__":
    sys.exit(main())
