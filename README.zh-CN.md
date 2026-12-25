# MoonMigrateLab 中文使用指南

[English README](README.md) · [版本记录](CHANGELOG.md)

MoonMigrateLab 是一个离线数据库迁移与快照回归验证工具。核心比较、差异分析、目标值校验、CSV 转换及 JSON 报告均由 MoonBit 实现。可选的 SQLite 适配器负责执行测试 SQL、提取快照和呈现报告，不替代核心比较器。

## 1. 快速体验（不需要安装环境）

从 GitHub Actions 的成功运行产物中下载 `*-demo-*.zip`，解压完整目录，双击 `index.html`。页面包含真实执行并核验的合成样例、JSON 报告及响应式 HTML 报告。通过与故意失败两类结果均保留。 `BUILD.txt` 标明打包源代码的确切 Git 修订及 MoonBit 工具链。

需要实际重新执行时，使用 `*-windows-x64-*.zip`。解压后双击 `Run-Demo.cmd`，它会自动查找满足条件的已安装 Python（3.11+，SQLite 3.37+）、运行全部演示并打开结果首页。它不会安装软件、更改 PATH 或改变 PowerShell 执行策略。如果没有符合要求的 Python，仍可直接使用原生 JSON/CSV CLI 和预生成演示包。

## 2. 三类业务场景及验收标准

| 场景 | 测试数据 | 预期验收结果 |
| --- | --- | --- |
| 订单系统 | 两笔订单总额 30 元不变；目标金额 9 元、21 元；客户被误改 | 退出码 1，恰好 1 个意外差异：O-102 / customer；2 个金额变更允许通过 |
| 库存导入 | 前后总量均 47 件 | 退出码 1，SKU-2 缺失，SKU-3 新增；2 个阻断差异 |
| 终端配置恢复 A | 仅记录及字段顺序变化 | 退出码 0，0 差异 |
| 终端配置恢复 B | terminal-b 的 threshold 字段丢失 | 退出码 1，1 个字段缺失 |

上述 4 个案例均用同一个 MoonBit 原生可执行文件实际运行，逐一断言退出码、差异类型和记录/字段标识。演示成功的含义是包括故意失败案例在内的所有实际结果都符合预期，并不是让故障数据通过验收。

实际浏览器截图（合成数据，点击演示首页对应场景可查看机器报告）：

![库存替换及配置恢复的实际验证结果](docs/native-scenarios.png)

此外，SQLite 进阶演示包含两条独立的历史版本升级路径：v1→v2→v3、v2→v3，正确案例全部通过；故意修改客户的案例只拦截受影响路径。同一路径的真实回退脚本在升级后的数据库上运行，再和迁移前基线比较。

## 3. 原生比较命令

在解压后的 Windows 包目录打开 PowerShell：

```powershell
# 仅允许两个指定目标金额；客户变化仍为阻断差异
.\MoonMigrateLab.exe examples/orders_before.json examples/orders_after.json --expect-values examples/orders_amounts_expected.json

# 库存记录替换
.\MoonMigrateLab.exe examples/inventory_before.json examples/inventory_after.json

# 配置顺序变化与阈值缺失
.\MoonMigrateLab.exe examples/config_before.json examples/config_after.json
.\MoonMigrateLab.exe examples/config_before.json examples/config_missing_threshold.json
```

每次运行后可查看 `$LASTEXITCODE`。退出码：0 为所有启用检查通过，1 为有效输入但发现阻断差异或未满足规则，2 为输入/参数错误。

其他常用功能：

```powershell
.\MoonMigrateLab.exe --validate examples/config_before.json --min-records 2
.\MoonMigrateLab.exe examples/config_before.json examples/config_after.json --summary-only --min-records 2
.\MoonMigrateLab.exe --import-csv examples/orders_before.csv id
```

CSV 输出是标准快照 JSON。使用 PowerShell 7 保存文件时，应确保控制台读取 UTF-8，并仅保存成功的命令输出，参见 [English README](README.md)。

## 4. 数据格式和报告

输入为 UTF-8 JSON 数组，每条记录含唯一非空 key，以及 fields 对象：

```json
[{"key":"A-001","fields":{"amount_cents":"1000","note":null}}]
```

- key 与字段名区分大小写、必须非空。字段值只支持字符串或显式 null；不自动转为数字。
- 区分字段缺失、null、空字符串。拒绝重复 key、重复 JSON 对象成员和非法 UTF-8。
- 快照文件最多 8 MiB。CSV 支持严格逗号、双引号及转义、多行字段，拒绝列数不一致、重复/空 key；每个 CSV 单元格均为字符串，空单元格不是 null。
- `--allow-change KEY FIELD` 允许该位置任意值变化；精确规则 `--expect-values POLICY.json` 可验证目标值，推荐真实迁移优先使用后者。增加/删除记录或字段仍是阻断差异。
- `--min-records N` 只防止记录过少或空导出，不证明数据完整。
- JSON 报告提供 `difference_count`、差异分类、允许变更和目标值失败数量。详情不输出实际字段值但包含记录及字段标识；摘要模式隐藏这些标识，统计本身也可能敏感。

## 5. 可选 SQLite 迁移验收

Python 适配器只接受用户明确提供的本地 SQL 文件和 JSON 计划，不连接生产数据库。每条路径独立创建内存数据库，运行历史建库 SQL→捕获原始快照→执行升级步骤→捕获并和独立目标版本比对→执行回退步骤→和该路径原始结构、数据比对。参考完整计划 `sqlite_examples/plan.json`。

```powershell
python -I -B .\run_sqlite.py --moon .\MoonMigrateLab.exe --plan .\sqlite_examples\plan.json --out .\sqlite-demo
python -I -B .\run_sqlite.py --moon .\MoonMigrateLab.exe --plan .\sqlite_examples\plan_failure.json --out .\sqlite-demo-fail
```

输出目录必须是新目录。第一条命令预期 0，第二条预期 1，并产生 `report.json` 和 `report.html`。

- 字段映射将改名后的实体字段对齐到逻辑名称；检查实际表名、列名、唯一记录标识，不允许缺列时自动生成替代值。
- 采集表及列结构元数据、声明外键、索引元数据，验证目标结构及回退结构；启用 SQLite 外键约束并检查每一步的声明关联。
- 整数和文本按约定转换为精确字符串，保留 null；BLOB 与 REAL 拒绝自动归一化。
- 未声明的业务关系、CHECK/生成列表达式、触发器/视图定义、表达式索引及部分索引谓词的完全等价性不在已实现的结构校验范围内。
- 受限本地脚本执行不等于恶意 SQL 的完整沙箱。使用可信合成迁移脚本、本地相对路径、明确包含的业务字段；不操作真实生产库。

## 6. 模块与处理流程

```text
JSON / CSV / SQLite 测试快照
        │
        ▼
MoonBit 严格输入校验、按键与字段匹配
        │
        ▼
差异检测 ─ 精确目标值规则 ─ 最低记录数
        │
        ▼
JSON 明细 / 摘要报告 + 0/1/2 退出码
        │
        ▼
可选 Python SQLite 适配器、跨版本 / 回退编排、离线 HTML
```

| 源文件 | 职责 |
| --- | --- |
| `snapshot.mbt` | 数据模型、严格 JSON 解析及确定性差异检测 |
| `snapshot_report.mbt` | 允许变更与精确目标值规则、统计、记录数预检、隐私摘要 |
| `csv_snapshot.mbt` | 严格 UTF-8 CSV 归一化，限制记录、列和输出大小 |
| `cmd/main/main.mbt` | 命令行参数、文件读取、退出码与格式化报告 |
| `scripts/run_sqlite.py` | SQLite 测试库、SQL 执行、结构/数据快照、实际回退与路径报告，调用 MoonBit 比较器 |
| `scripts/demo_sqlite.py` | 三类原生案例、SQLite 正反案例自动运行及演示首页 |
| `scripts/verify.ps1` / `scripts/test_sqlite.py` | 真实原生/Wasm、CLI 和 SQLite 回归 |
| `scripts/package-windows.ps1` | 与 Git 修订绑定的 Windows、源码和预生成演示 ZIP |

核心库只依赖 MoonBit 标准库，可用 Native/Wasm 测试；SQLite 运行时及 HTML 编排由额外的 Python 标准库适配器负责。CLI 可接入任意以退出码阻断发布的流程。

## 7. 从源代码复现（Windows）

先安装 MoonBit 工具链和 Windows Native C 环境；可选 SQLite 功能需要 Python 3.11+（SQLite 3.37+）。

```powershell
git clone https://github.com/cx-i/MoonMigrateLab.git
cd MoonMigrateLab
moon build --target native cmd/main
moon test --target native
moon test --target wasm
pwsh -File .\scripts\verify.ps1
python -I -B .\scripts\demo_sqlite.py
```

如果 Python 或 moon 未在 PATH 中，使用其真实安装路径（验证脚本可传 `-Moon` 和 `-Python`）。本地打包要求工作区中与当前 HEAD 对应的跟踪内容一致。

```powershell
pwsh -File .\scripts\package-windows.ps1 -Python python
```

成功后在 `_build/dist` 得到原生 Windows 包、源码包和已运行的演示报告包，均含修订标识。GitHub Actions 同样执行格式检查、原生/Wasm、CLI/SQLite 集成测试以及解包冒烟测试。

## 8. 验收与限制

示例数据完全合成，可离线重复运行。任何比较结果都仅针对指定字段与采用的归一化约定；不能证明完整业务正确性、生产库迁移安全或所有 SQL 约束等价。报告包含的标识可能敏感。Windows 包经过构建机及 GitHub Actions 的解包检查，不代表所有全新 Windows 环境已独立验证。项目许可证为 Apache-2.0。
