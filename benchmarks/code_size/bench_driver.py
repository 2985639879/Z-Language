#!/usr/bin/env python3
"""§5.4 / §8.4.5.5 dual-metric code-size gate (monomorphization + runtime separation).

For each fixed program under benchmarks/code_size/programs/:

  * `./z build -O ReleaseSafe --stats` -> generated C lines, binary size (bytes) and
    monomorphization counters (`monomorph: funcs=N aggregates=M methods=K total=T`);
  * compare against the committed `baseline.json` with **two gate metrics**:
        A. primary   = generated C lines  -> catches monomorphization/codegen growth
                                             (independent of runtime fixed cost);
        B. secondary = binary bytes       -> catches code-size growth; may be
                                             re-baselined by maintainers on runtime
                                             changes (recorded, reviewed);
        C. informational = monomorph counters -> printed when they change, does not
                                             fail on its own (budget enforced by E0510).
    For A and B: growth > 10% -> BLOCK (exit 1), > 5% -> REVIEW (exit 1),
    otherwise OK. A program not present in the baseline is NEW (not failed).
  * `--update-baseline` rewrites baseline.json from a fresh twice-verified
    deterministic build, records the review reason/date, and prints the mandatory
    "需要评审" notice; CI must not call it.

No fake numbers: if `--stats` lacks the `monomorph:` line (backend not ready) or a
build fails (e.g. E0510 budget exceeded), the driver reports BLOCKED and writes no
baseline.

Usage:
  bash benchmarks/code_size/run.sh                  # CI gate (baseline required)
  bash benchmarks/code_size/run.sh --update-baseline \
      [--reason "..." --reviewed-by NAME]           # maintainers only (review!)
"""

import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CODE_DIR = os.path.join(ROOT, "benchmarks", "code_size")
PROGRAMS_DIR = os.path.join(CODE_DIR, "programs")
BASELINE_PATH = os.path.join(CODE_DIR, "baseline.json")
RESULTS_JSON_PATH = os.path.join(CODE_DIR, "results.json")
RESULTS_MD_PATH = os.path.join(CODE_DIR, "results.md")

OPTIMIZE = "ReleaseSafe"
REVIEW_PCT = 5.0
BLOCK_PCT = 10.0
BUILD_TIMEOUT = 900
MONO_FIELDS = ("funcs", "aggregates", "methods", "total")
DEFAULT_REASON = (
    "常规重基线：请填写原因（例如 M2-9a 并发运行时固定开销；C lines 与 monomorph 无变化；已由 Lead 评审）"
)
MONO_RE = re.compile(
    r"monomorph:\s*funcs=(\d+)\s+aggregates=(\d+)\s+methods=(\d+)\s+total=(\d+)"
)
CLINES_RE = re.compile(r"C lines:\s*(\d+)")
CBYTES_RE = re.compile(r"C bytes:\s*(\d+)")


class Blocked(Exception):
    """Toolchain/compiler feature not ready: no honest data possible."""


def log(msg: str) -> None:
    print(msg, flush=True)


def run_cmd(argv, timeout, what):
    try:
        return subprocess.run(argv, cwd=ROOT, capture_output=True, timeout=timeout)
    except FileNotFoundError as exc:
        raise Blocked(f"{what}: executable not found ({exc})") from exc
    except subprocess.TimeoutExpired as exc:
        raise Blocked(f"{what}: timed out after {timeout}s") from exc


def toolchain_line() -> str:
    proc = run_cmd(["./z", "version"], 600, "z version")
    if proc.returncode != 0:
        raise Blocked(
            "compiler is not usable: `./z version` failed\n"
            + (proc.stderr + proc.stdout).decode(errors="replace").strip()[-2000:]
        )
    return proc.stdout.decode(errors="replace").strip().splitlines()[0]


def program_paths():
    if not os.path.isdir(PROGRAMS_DIR):
        raise Blocked(f"programs directory missing: {PROGRAMS_DIR}")
    names = sorted(n for n in os.listdir(PROGRAMS_DIR) if n.endswith(".z"))
    if not names:
        raise Blocked(f"no .z programs under {PROGRAMS_DIR}")
    return [(n[:-2], os.path.join(PROGRAMS_DIR, n)) for n in names]


def build_program(src: str, out: str):
    argv = ["./z", "build", src, "-o", out, "-O", OPTIMIZE, "--stats"]
    proc = run_cmd(argv, BUILD_TIMEOUT, f"build {os.path.basename(src)}")
    stdout = proc.stdout.decode(errors="replace")
    stderr = proc.stderr.decode(errors="replace")
    blob = stdout + "\n" + stderr
    if proc.returncode != 0:
        if "E0510" in blob:
            raise Blocked(
                f"{os.path.basename(src)}: monomorphization budget exceeded (E0510) -- "
                f"程序实例数超过默认预算 256，基准集需要收敛；详见：\n{blob.strip()[-2000:]}"
            )
        raise Blocked(
            f"{os.path.basename(src)}: `./z build` failed (rc={proc.returncode}):\n"
            f"{blob.strip()[-3000:]}"
        )
    m = MONO_RE.search(blob)
    if not m:
        raise Blocked(
            f"{os.path.basename(src)}: `--stats` 未输出 `monomorph: funcs=... aggregates=... "
            f"methods=... total=...` 行；backend 统计尚未就绪，拒绝写假数据。\n"
            f"{blob.strip()[-1500:]}"
        )
    if not os.path.isfile(out):
        raise Blocked(f"{os.path.basename(src)}: build succeeded but output binary missing")
    mlines = CLINES_RE.search(blob)
    if not mlines:
        raise Blocked(
            f"{os.path.basename(src)}: `--stats` 未输出 `C lines: N`；"
            f"双指标门禁的主指标 A（C lines）无法测量，拒绝写假数据。\n"
            f"{blob.strip()[-1500:]}"
        )
    mbytes = CBYTES_RE.search(blob)
    return {
        "binary_bytes": os.path.getsize(out),
        "c_lines": int(mlines.group(1)),
        "c_bytes": int(mbytes.group(1)) if mbytes else None,
        "monomorph": {
            "funcs": int(m.group(1)),
            "aggregates": int(m.group(2)),
            "methods": int(m.group(3)),
            "total": int(m.group(4)),
        },
    }


def collect(verify_determinism: bool):
    programs = {}
    tmpdir = tempfile.mkdtemp(prefix="z-code-size.")
    try:
        for name, src in program_paths():
            out1 = os.path.join(tmpdir, name + ".bin")
            info = build_program(src, out1)
            if verify_determinism:
                out2 = os.path.join(tmpdir, name + ".bin2")
                info2 = build_program(src, out2)
                if info["binary_bytes"] != info2["binary_bytes"]:
                    raise Blocked(
                        f"{name}: build is not byte-deterministic "
                        f"({info['binary_bytes']} vs {info2['binary_bytes']} bytes); "
                        f"a size baseline would be meaningless"
                    )
                if info["c_lines"] != info2["c_lines"]:
                    raise Blocked(f"{name}: `C lines` not deterministic across builds")
            programs[name] = info
            mono = info["monomorph"]
            log(
                f"{name:<14} C lines={info['c_lines']:>5d}  binary={info['binary_bytes']:>8d} B  "
                f"monomorph funcs={mono['funcs']} agg={mono['aggregates']} "
                f"methods={mono['methods']} total={mono['total']}"
            )
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)
    return programs


def load_baseline():
    if not os.path.isfile(BASELINE_PATH):
        return None
    with open(BASELINE_PATH, "r", encoding="utf-8") as f:
        return json.load(f)


def write_json(path: str, data) -> None:
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.write("\n")


def pct(new: int, old: int):
    if old <= 0:
        return None
    return (new - old) / old * 100.0


def fmt_pct(v) -> str:
    return "—" if v is None else f"{v:+.2f}%"


def metric_verdict(growth):
    if growth is None:
        return "n/a"
    if growth > BLOCK_PCT:
        return "BLOCK"
    if growth > REVIEW_PCT:
        return "REVIEW"
    return "OK"


def worst_verdict(a: str, b: str) -> str:
    order = {"OK": 0, "n/a": 0, "NEW": 0, "REVIEW": 1, "BLOCK": 2}
    return a if order.get(a, 0) >= order.get(b, 0) else b


def mono_delta(cur: dict, base: dict):
    changes = []
    for field in MONO_FIELDS:
        before = base.get(field, 0) if base else 0
        after = cur.get(field, 0)
        if before != after:
            changes.append(f"{field} {before}→{after}")
    return changes


def table_rows(current, baseline):
    rows = []
    base_programs = baseline.get("programs", {}) if baseline else {}
    for name in sorted(current):
        cur = current[name]
        base = base_programs.get(name)
        row = {
            "name": name,
            "cur_bytes": cur["binary_bytes"],
            "cur_c_lines": cur["c_lines"],
            "cur_monomorph": cur["monomorph"],
        }
        if base is None:
            row.update(
                {
                    "base_bytes": None,
                    "base_c_lines": None,
                    "binary_growth": None,
                    "c_lines_growth": None,
                    "binary_verdict": "NEW",
                    "c_lines_verdict": "NEW",
                    "verdict": "NEW",
                    "mono_changes": [],
                }
            )
            rows.append(row)
            continue
        row["base_bytes"] = base.get("binary_bytes")
        row["base_c_lines"] = base.get("c_lines")
        row["binary_growth"] = pct(cur["binary_bytes"], base["binary_bytes"])
        row["c_lines_growth"] = (
            pct(cur["c_lines"], base["c_lines"]) if base.get("c_lines") else None
        )
        row["binary_verdict"] = metric_verdict(row["binary_growth"])
        row["c_lines_verdict"] = metric_verdict(row["c_lines_growth"])
        row["verdict"] = worst_verdict(row["binary_verdict"], row["c_lines_verdict"])
        row["mono_changes"] = mono_delta(cur["monomorph"], base.get("monomorph", {}))
        rows.append(row)
    return rows


def mono_cell(row) -> str:
    mono = row["cur_monomorph"]
    cell = f"{mono['funcs']}/{mono['aggregates']}/{mono['methods']}/{mono['total']}"
    if row.get("mono_changes"):
        cell += " ⚠ " + ", ".join(row["mono_changes"])
    return cell


def rows_md(rows) -> str:
    lines = []
    for r in rows:
        lines.append(
            "| {name} | {b0} | {b1} | {bd} | {c0} | {c1} | {cd} | {mono} | {verdict} |".format(
                name=r["name"],
                b0="—" if r["base_bytes"] is None else r["base_bytes"],
                b1=r["cur_bytes"],
                bd=fmt_pct(r["binary_growth"]),
                c0="—" if r["base_c_lines"] is None else r["base_c_lines"],
                c1=r["cur_c_lines"],
                cd=fmt_pct(r["c_lines_growth"]),
                mono=mono_cell(r),
                verdict=r["verdict"],
            )
        )
    return "\n".join(lines)


def header_md(toolchain: str, baseline: dict, generated_at: str) -> str:
    base_date = baseline.get("generated_at", "unknown") if baseline else "n/a"
    reason = baseline.get("baseline_reason", "n/a") if baseline else "n/a"
    reviewed = baseline.get("reviewed_by", "n/a") if baseline else "n/a"
    return f"""# §5.4 单态化 / 代码体积双指标基准 + 门禁

> 由 `bash benchmarks/code_size/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：{generated_at}
> 规范依据：§5.4.2（单态化膨胀 >5% 评审、>10% 阻断）、§8.4.5.5（消除优化代码体积门禁）、
> §8.3(10)（实例化去重）。本仓库采用更严口径（5%/10% 两者均 fail，区分 REVIEW/BLOCK）。

## 构建与环境

| 项 | 值 |
|---|---|
| Z 工具链 | `{toolchain}` |
| 构建模式 | `-O {OPTIMIZE}`（默认安全模式；检查开启） |
| 目标 | 静态自包含二进制（`zig cc -static` musl） |
| Baseline 文件 | `benchmarks/code_size/baseline.json`（生成于 {base_date}） |
| Baseline 原因 | {reason} |
| 评审者 | {reviewed} |

## 测量与门禁（双指标）

| 指标 | 含义 | ≤+5% | +5%..+10% | >+10% |
|---|---|---|---|---|
| **A. 生成 C 行数**（主指标） | 代码生成/单态化膨胀，**与运行时固定体积解耦** | OK | REVIEW（exit 1） | BLOCK（exit 1） |
| **B. 二进制字节数** | 最终体积（含运行时/静态链接固定成本） | OK | REVIEW（exit 1） | BLOCK（exit 1） |
| **C. monomorph 计数** | 实例数（funcs/aggregates/methods/total），信息性 | — | 仅打印（⚠） | 仅打印（预算由 E0510 管） |

- 任一程序 A 或 B 出现 BLOCK/REVIEW → 整体 exit 1。
- 运行时变更（如 M2-9a 并发运行时 + pthread 静态链接）会抬高所有程序的**固定**二进制体积，
  但 **C lines 不变**；此时维护者确认 A/C 无变化后，用
  `bash benchmarks/code_size/run.sh --update-baseline --reason "..."` 重基线并记录评审。
- 新程序不在 baseline → NEW（不 fail；纳入基线需 `--update-baseline`）。
- 构建失败 / E0510 预算超限 / `--stats` 统计缺失 → BLOCKED（不写假数，exit 1）。

## 结果（当前构建 vs baseline）

| 程序 | 字节 baseline | 字节 当前 | Δbytes (B) | C lines baseline | C lines 当前 | ΔC (A) | mono funcs/agg/methods/total | 结论 |
|---|---|---|---|---|---|---|---|---|
"""


def parse_args(argv):
    update = "--update-baseline" in argv
    reason = DEFAULT_REASON
    reviewed_by = ""
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--reason" and i + 1 < len(argv):
            reason = argv[i + 1]
            i += 2
            continue
        if arg == "--reviewed-by" and i + 1 < len(argv):
            reviewed_by = argv[i + 1]
            i += 2
            continue
        i += 1
    if update and reason == DEFAULT_REASON:
        reason = DEFAULT_REASON
    return update, reason, reviewed_by


def main() -> int:
    started = datetime.now(timezone.utc)
    update, reason, reviewed_by = parse_args(sys.argv[1:])
    log("== Z §5.4 dual-metric code-size gate (C lines + binary) ==")
    log(
        f"mode={OPTIMIZE} review>{REVIEW_PCT:.0f}% block>{BLOCK_PCT:.0f}% "
        f"update={update}"
    )
    try:
        tool = toolchain_line()
        log("toolchain: " + tool)
        programs = collect(verify_determinism=update)
    except Blocked as exc:
        msg = str(exc)
        log("")
        log("code_size: BLOCKED (no honest numbers written)")
        log(msg)
        with open(RESULTS_MD_PATH, "w", encoding="utf-8") as f:
            f.write(
                "# §5.4 单态化 / 代码体积双指标基准 + 门禁\n\n"
                f"状态：**未测量（blocked）** —— 生成时间（UTC）："
                f"{started.strftime('%Y-%m-%d %H:%M:%S')}\n\n"
                "数字不得虚构；阻塞原因：\n\n```text\n" + msg[-4000:] + "\n```\n\n"
                "等 `--stats` 的 `C lines`/`monomorph:` 行与构建可用后重跑即可。\n"
            )
        log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT) + " (blocked stub)")
        return 1

    results = {
        "generated_at": started.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "optimize": OPTIMIZE,
        "toolchain": tool,
        "platform": f"{platform.system()} {platform.release()} ({platform.machine()})",
        "gate": {
            "review_pct": REVIEW_PCT,
            "block_pct": BLOCK_PCT,
            "primary_metric": "c_lines",
            "secondary_metric": "binary_bytes",
            "informational_metric": "monomorph",
        },
        "programs": programs,
    }

    if update:
        previous = load_baseline()
        results["baseline_reason"] = reason
        if reviewed_by:
            results["reviewed_by"] = reviewed_by
        if previous:
            results["previous_generated_at"] = previous.get("generated_at")
            prev_rows = table_rows(programs, previous)
            c_changed = [
                r
                for r in prev_rows
                if r["c_lines_growth"] is not None and abs(r["c_lines_growth"]) > 0.0
            ]
            mono_changed = [r for r in prev_rows if r["mono_changes"]]
            binary_changed = [
                r
                for r in prev_rows
                if r["binary_growth"] is not None and abs(r["binary_growth"]) > 0.0
            ]
            log("")
            log("baseline update compared to previous baseline:")
            for r in prev_rows:
                log(
                    f"  {r['name']:<14} ΔC={fmt_pct(r['c_lines_growth']):>8} "
                    f"Δbytes={fmt_pct(r['binary_growth']):>8}"
                    + ("  mono: " + "; ".join(r["mono_changes"]) if r["mono_changes"] else "")
                )
            if c_changed:
                log(
                    "WARNING: generated C lines changed vs previous baseline for: "
                    + ", ".join(r["name"] for r in c_changed)
                )
                log("         -> 这是代码生成/单态化变化；除非有评审依据，不要直接接受新基线。")
            if mono_changed:
                log(
                    "WARNING: monomorph counts changed for: "
                    + ", ".join(r["name"] for r in mono_changed)
                )
            if not c_changed and not mono_changed:
                log("OK: C lines 与 monomorph 相对旧基线无变化（符合“运行时固定开销”重基线前提）。")
            results["previous_baseline_comparison"] = {
                "c_lines_changed": [r["name"] for r in c_changed],
                "monomorph_changed": [r["name"] for r in mono_changed],
                "binary_changed": [r["name"] for r in binary_changed],
            }
        write_json(RESULTS_JSON_PATH, results)
        write_json(BASELINE_PATH, results)
        rows = table_rows(programs, results)
        with open(RESULTS_MD_PATH, "w", encoding="utf-8") as f:
            f.write(
                header_md(tool, results, started.strftime("%Y-%m-%d %H:%M:%S"))
                + rows_md(rows)
                + "\n\n**本次以 `--update-baseline` 重写了 baseline.json —— "
                "需要评审（代码体积基线变更必须人工确认，CI 不调用该模式）。**"
                + f"\n\n- 重基线原因：{reason}\n- 评审者：{reviewed_by or '（未填写）'}\n"
                + f"- 旧基线日期：{results.get('previous_generated_at', '（首次建立）')}\n"
                + "\n## 复现\n\n```bash\nbash benchmarks/code_size/run.sh                  # CI 门禁\n"
                + "bash benchmarks/code_size/run.sh --update-baseline --reason '<评审原因>'   "
                + "# 维护者更新基线（需评审，CI 不调用）\n```\n"
            )
        log("")
        log("需要评审：baseline.json 已由 --update-baseline 重写（CI 不应调用该模式）")
        log("wrote " + os.path.relpath(BASELINE_PATH, ROOT))
        log("wrote " + os.path.relpath(RESULTS_JSON_PATH, ROOT))
        log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT))
        return 0

    baseline = load_baseline()
    if baseline is None:
        log("")
        log(
            "code_size: BLOCKED: baseline.json missing; run "
            "`bash benchmarks/code_size/run.sh --update-baseline --reason '...'` "
            "(maintainer, review required)"
        )
        return 1
    write_json(RESULTS_JSON_PATH, results)

    rows = table_rows(programs, baseline)
    blocked = [r for r in rows if r["verdict"] == "BLOCK"]
    review = [r for r in rows if r["verdict"] == "REVIEW"]
    new = [r for r in rows if r["verdict"] == "NEW"]

    body = header_md(tool, baseline, started.strftime("%Y-%m-%d %H:%M:%S")) + rows_md(rows) + "\n"
    c_block = [r for r in rows if r["c_lines_verdict"] == "BLOCK"]
    c_review = [r for r in rows if r["c_lines_verdict"] == "REVIEW"]
    b_block = [r for r in rows if r["binary_verdict"] == "BLOCK"]
    b_review = [r for r in rows if r["binary_verdict"] == "REVIEW"]
    mono_up = [r for r in rows if r["mono_changes"]]

    def name_list(items, growth_key):
        return "、".join(f"`{r['name']}` ({fmt_pct(r[growth_key])})" for r in items)

    if c_block:
        body += "\n**A 指标 BLOCK —— 生成 C 行数增长 >10%：** " + name_list(c_block, "c_lines_growth") + "\n"
    if c_review:
        body += "\n**A 指标 REVIEW —— 生成 C 行数增长 >5%（需评审；CI 失败）：** " + name_list(c_review, "c_lines_growth") + "\n"
    if b_block:
        body += "\n**B 指标 BLOCK —— 二进制体积增长 >10%：** " + name_list(b_block, "binary_growth") + "\n"
    if b_review:
        body += "\n**B 指标 REVIEW —— 二进制体积增长 >5%：** " + name_list(b_review, "binary_growth") + "\n"
    if mono_up:
        body += (
            "\n**C 指标（信息性）monomorph 计数有变化：** "
            + "、".join(
                f"`{r['name']}` ({'; '.join(r['mono_changes'])})" for r in mono_up
            )
            + "（不单独 fail；预算由 E0510 管）\n"
        )
    if new:
        body += "\n**NEW 程序（baseline 未收录，需 --update-baseline 纳入评审）：** " + "、".join(
            f"`{r['name']}`" for r in new
        ) + "\n"
    if not blocked and not review:
        body += "\n**结论：PASS —— 所有程序 A（C lines）与 B（二进制）增长均 ≤ +5%。**\n"
        if [r for r in rows if r["binary_growth"] is not None and r["binary_growth"] > 0.0]:
            body += (
                "\n注：B 指标有小幅正增长但 ≤5%（可能来自运行时/工具链增量），A 指标为 0 或 ≤5%。\n"
            )

    body += """
## 复现命令

```bash
bash benchmarks/code_size/run.sh                     # CI 门禁（不更新基线）
bash benchmarks/code_size/run.sh --update-baseline --reason "<评审原因>" \
    [--reviewed-by <name>]                           # 维护者更新基线（需评审，CI 不调用）
```

## 已知限制

- **A 指标（C lines）**是代码生成/单态化膨胀的归因指标，与运行时固定体积解耦；
  B 指标（二进制字节数）还包含运行时/静态链接（musl `-static`、pthread 等）固定成本，
  因此运行时变更后需要评审重基线（`--update-baseline`），A/C 用于确认“没有混入泛型膨胀”。
- monomorph 计数为信息性：增加会打印 ⚠，但预算约束由 E0510 独立执行，不作为体积门禁退出码。
- baseline 与工具链版本/平台/构建模式绑定；跨工具链升级按评审流程重写。
- 本套件只覆盖 M2 已实现的特性（泛型函数/聚合/方法、dyn、具体错误集、stdlib）；
  哈希表/序列化/并发容器等实现落地后再纳入程序集（§8.4.5）。
- 未做跨构建模式（ReleaseFast）体积对比；§5.4.2 以 ReleaseSafe 默认模式为准。
"""
    with open(RESULTS_MD_PATH, "w", encoding="utf-8") as f:
        f.write(body)

    log("")
    for r in rows:
        if r["verdict"] == "NEW":
            log(f"{r['name']:<14} NEW  C lines={r['cur_c_lines']} bytes={r['cur_bytes']}")
        else:
            log(
                f"{r['name']:<14} A(C lines) {r['base_c_lines']}→{r['cur_c_lines']} "
                f"({fmt_pct(r['c_lines_growth']):>8}) | B(bytes) {r['base_bytes']}→{r['cur_bytes']} "
                f"({fmt_pct(r['binary_growth']):>8}) | {r['verdict']}"
            )
    log("wrote " + os.path.relpath(RESULTS_JSON_PATH, ROOT))
    log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT))
    if blocked or review:
        log(
            "RESULT: FAIL (A: BLOCK=%d REVIEW=%d | B: BLOCK=%d REVIEW=%d)"
            % (len(c_block), len(c_review), len(b_block), len(b_review))
        )
        return 1
    log("RESULT: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
