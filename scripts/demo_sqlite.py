"""Run both shipped SQLite validation fixtures and prepare an offline demo index."""
import argparse
import datetime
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


INDEX = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>MoonMigrateLab · 验收演示</title><style>
*{box-sizing:border-box}body{background:#f3f7f8;color:#17313e;margin:0;font:16px/1.6 system-ui,"Segoe UI","Microsoft YaHei",sans-serif}
header{background:#102e3c;color:#fff;padding:52px 24px 48px;border-bottom:5px solid #299b8b}
.wrap{max-width:980px;margin:auto;padding:0 10px}h1{font-size:clamp(32px,6vw,52px);line-height:1.1;letter-spacing:-.045em;margin:9px 0}
.eyebrow{text-transform:uppercase;font-size:12px;letter-spacing:.13em;color:#a0ddd6;font-weight:700}.sub{color:#c8e1e7;margin:14px 0 0}
main{padding:26px 24px 44px}.intro{font-size:17px;margin:0 0 20px}.cards{display:grid;grid-template-columns:1fr 1fr;gap:18px}
.card{min-width:0;display:flex;flex-direction:column;overflow-wrap:anywhere;background:white;border-radius:15px;border:1px solid #dbe6e8;padding:23px;box-shadow:0 2px 8px #173c4210}
.card.pass{border-top:5px solid #167553}.card.fail{border-top:5px solid #b0393c}.badge{align-self:flex-start;display:inline-block;padding:4px 10px;font-weight:750;font-size:12px;border-radius:99px}
.pass .badge{color:#136544;background:#e5f4eb}.fail .badge{color:#a22e36;background:#fbe9e7}h2{margin:9px 0 7px;font-size:24px}p{margin:10px 0}
ul{padding-left:21px;margin:13px 0}li{margin:5px 0}.button{align-self:flex-start;display:inline-block;padding:10px 16px;background:#13576a;color:#fff;text-decoration:none;border-radius:8px;font-weight:650;margin:auto 0 8px}
.button:hover{background:#0c4050}.button:focus-visible,a:focus-visible{outline:3px solid #64b7ce;outline-offset:4px}.secondary{display:block;color:#315c75;font-size:13px}
.note{margin-top:22px;background:#e7f1f0;padding:15px 18px;border-radius:12px;color:#365761;font-size:14px}
footer{margin-top:22px;font-size:12px;color:#546773}@media(max-width:640px){header{padding:28px 16px}main{padding:18px 14px}.cards{grid-template-columns:1fr}.card{padding:18px}}
</style></head><body><header><div class="wrap"><p class="eyebrow">DEMO / SQLITE + MOONBIT</p><h1>MoonMigrateLab</h1><p class="sub">离线数据库迁移验证 · 两个历史版本、两组真实运行结果</p></div></header>
<main><div class="wrap"><p class="intro">演示已执行并自动核验。两份报告来自独立的临时 SQLite 数据库，核心数据和结构差异由 MoonBit 比较器验证。</p>
<div class="cards"><article class="card pass"><span class="badge">预期通过 · PASS</span><h2>正确升级与回退</h2>
<p>v1 和 v2 分别升级至相同 v3，两个订单金额按预期变更；结构、数据和实际回退都通过校验。</p><ul><li>2/2 历史版本路径通过</li><li>每条路径含 2 个精确允许变更</li><li>回退后恢复各自原始结构和数据</li></ul>
<a class="button" href="success/report.html">查看通过报告 →</a><a class="secondary" href="success/report.json">JSON 机器报告</a></article>
<article class="card fail"><span class="badge">预期拦截 · FAIL</span><h2>金额正确，但客户错配</h2>
<p>第一条路径中的两笔金额正常，O-102 的 customer 字段却发生意外改变。工具定位错配，同时检出回退未恢复的数据。</p><ul><li>v1 → v3 被拦截，v2 → v3 仍通过</li><li>定位订单标识和错误字段</li><li>不是数据库执行失败，而是验收发现错误</li></ul>
<a class="button" href="failure/report.html">查看失败报告 →</a><a class="secondary" href="failure/report.json">JSON 机器报告</a></article></div>
<p class="note"><b>判定规则：</b>演示运行成功要求通过案例返回 0，而且故障案例返回 1 并定位到指定记录/字段。没有外部网络、生产数据库或业务真实数据。</p>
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
        (out / "index.html").write_text(INDEX, encoding="utf-8")
        if args.open:
            webbrowser.open((out / "index.html").as_uri())
        print(json.dumps({"status":"pass","index":str(out / "index.html"),
                          "success_paths":2,"failure_paths":1,"isolated_pass_paths":1}, ensure_ascii=True))
        return 0
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
        print(json.dumps({"status":"error","message":str(e)}, ensure_ascii=True))
        return 2


if __name__ == "__main__":
    sys.exit(main())
