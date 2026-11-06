#!/usr/bin/env python3
"""§5.4 / §8.4.5.5 code-size gate for monomorphization growth.

For each fixed program under benchmarks/code_size/programs/:

  * `./z build -O ReleaseSafe --stats` -> binary size (bytes), generated C lines,
    monomorphization counters (`monomorph: funcs=N aggregates=M methods=K total=T`);
  * compare binary size with the committed `baseline.json`;
  * verdict per program:
        growth > 10%  -> BLOCK  (exit 1)
        growth > 5%   -> REVIEW (exit 1; repo adopts the stricter §5.4.2 reading)
        otherwise     -> OK
  * `--update-baseline` rewrites baseline.json from a fresh (twice-verified,
    deterministic) build and prints the mandatory "需要评审" notice; CI must not
    call it.

No fake numbers: if `--stats` does not print the `monomorph:` line (backend not
ready) or a build fails (e.g. E0510 budget exceeded), the driver reports BLOCKED
and writes no baseline.

Usage:
  bash benchmarks/code_size/run.sh                 # CI gate (baseline required)
  bash benchmarks/code_size/run.sh --update-baseline   # maintainers only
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


def build_program(src: str, out: str, tmpdir: str):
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
            f"methods=... total=...` 行；backend（task-35）统计尚未就绪，拒绝写假数据。\n"
            f"{blob.strip()[-1500:]}"
        )
    if not os.path.isfile(out):
        raise Blocked(f"{os.path.basename(src)}: build succeeded but output binary missing")
    mlines = CLINES_RE.search(blob)
    mbytes = CBYTES_RE.search(blob)
    return {
        "binary_bytes": os.path.getsize(out),
        "c_lines": int(mlines.group(1)) if mlines else None,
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
            info = build_program(src, out1, tmpdir)
            if verify_determinism:
                out2 = os.path.join(tmpdir, name + ".bin2")
                info2 = build_program(src, out2, tmpdir)
                if info["binary_bytes"] != info2["binary_bytes"]:
                    raise Blocked(
                        f"{name}: build is not byte-deterministic "
                        f"({info['binary_bytes']} vs {info2['binary_bytes']} bytes); "
                        f"a size baseline would be meaningless"
                    )
            programs[name] = info
            log(
                f"{name:<14} binary={info['binary_bytes']:>8d} B  "
                f"C lines={info['c_lines'] if info['c_lines'] is not None else 'n/a'}  "
                f"monomorph funcs={info['monomorph']['funcs']} "
                f"agg={info['monomorph']['aggregates']} "
                f"methods={info['monomorph']['methods']} "
                f"total={info['monomorph']['total']}"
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


def pct(new: int, old: int) -> float:
    if old <= 0:
        return 0.0
    return (new - old) / old * 100.0


def fmt_pct(v: float) -> str:
    return f"{v:+.2f}%"


def table_rows(current, baseline):
    rows = []
    base_programs = baseline.get("programs", {}) if baseline else {}
    for name in sorted(current):
        cur = current[name]
        base = base_programs.get(name)
        if base is None:
            rows.append(
                {
                    "name": name,
                    "base_bytes": None,
                    "cur_bytes": cur["binary_bytes"],
                    "growth": None,
                    "verdict": "NEW",
                    "c_lines": cur["c_lines"],
                    "monomorph": cur["monomorph"],
                }
            )
            continue
        g = pct(cur["binary_bytes"], base["binary_bytes"])
        if g > BLOCK_PCT:
            verdict = "BLOCK"
        elif g > REVIEW_PCT:
            verdict = "REVIEW"
        else:
            verdict = "OK"
        rows.append(
            {
                "name": name,
                "base_bytes": base["binary_bytes"],
                "cur_bytes": cur["binary_bytes"],
                "growth": g,
                "verdict": verdict,
                "c_lines": cur["c_lines"],
                "monomorph": cur["monomorph"],
            }
        )
    return rows


def rows_md(rows) -> str:
    lines = []
    for r in rows:
        base = r["base_bytes"] if r["base_bytes"] is not None else "—"
        growth = fmt_pct(r["growth"]) if r["growth"] is not None else "—"
        mono = r["monomorph"]
        lines.append(
            f"| {r['name']} | {base} | {r['cur_bytes']} | {growth} | "
            f"{r['c_lines'] if r['c_lines'] is not None else 'n/a'} | "
            f"{mono['funcs']}/{mono['aggregates']}/{mono['methods']}/{mono['total']} | "
            f"{r['verdict']} |"
        )
    return "\n".join(lines)


def header_md(toolchain: str, baseline: dict, generated_at: str) -> str:
    base_date = baseline.get("generated_at", "unknown") if baseline else "n/a"
    return f"""# §5.4 单态化代码体积基准 / 门禁

> 由 `bash benchmarks/code_size/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：{generated_at}
> 规范依据：§5.4.2（单态化膨胀 >5% 评审、>10% 阻断；本仓库采用该更严口径）、
> §5.4.4/§8.4.5.5（代码体积门禁）、§8.3(10)（实例化去重）。

## 构建与环境

| 项 | 值 |
|---|---|
| Z 工具链 | `{toolchain}` |
| 构建模式 | `-O {OPTIMIZE}`（默认安全模式；检查开启） |
| 目标 | 静态自包含二进制（`zig cc -static` musl） |
| Baseline 文件 | `benchmarks/code_size/baseline.json`（生成于 {base_date}） |
| 测量内容 | 二进制字节数、生成 C 行数、`--stats` 的 monomorph 实例计数 |

## 门禁规则（CI）

对每个程序，比较**当前二进制字节数**与 committed baseline：

| 体积增长 Δ | 结论 | 退出码 |
|---|---|---|
| Δ ≤ +5% | OK | 0 |
| +5% < Δ ≤ +10% | **REVIEW**（需评审；CI 失败） | 1 |
| Δ > +10% | **BLOCK**（阻断；CI 失败） | 1 |
| 新程序不在 baseline | NEW（不比较；需 `--update-baseline` 纳入） | 0 |
| 构建失败 / E0510 预算超限 / 统计缺失 | BLOCKED（不写假数） | 1 |

`--update-baseline` 会重建 baseline 并打印**需要评审**提示；仅维护者手动调用，CI 不调用。

## 结果（当前构建 vs baseline）

| 程序 | baseline 字节 | 当前字节 | Δ | C lines | mono funcs/agg/methods/total | 结论 |
|---|---|---|---|---|---|---|
"""


def main() -> int:
    started = datetime.now(timezone.utc)
    update = "--update-baseline" in sys.argv[1:]
    log("== Z §5.4 monomorphization code-size gate ==")
    log(f"mode={OPTIMIZE} review>{REVIEW_PCT:.0f}% block>{BLOCK_PCT:.0f}% update={update}")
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
                "# §5.4 单态化代码体积基准 / 门禁\n\n"
                f"状态：**未测量（blocked）** —— 生成时间（UTC）："
                f"{started.strftime('%Y-%m-%d %H:%M:%S')}\n\n"
                "数字不得虚构；阻塞原因：\n\n```text\n" + msg[-4000:] + "\n```\n\n"
                "等 backend 的 `--stats` `monomorph:` 行（task-35）落地后重跑即可。\n"
            )
        log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT) + " (blocked stub)")
        return 1

    results = {
        "generated_at": started.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "optimize": OPTIMIZE,
        "toolchain": tool,
        "platform": f"{platform.system()} {platform.release()} ({platform.machine()})",
        "gate": {"review_pct": REVIEW_PCT, "block_pct": BLOCK_PCT},
        "programs": programs,
    }
    write_json(RESULTS_JSON_PATH, results)

    if update:
        write_json(BASELINE_PATH, results)
        with open(RESULTS_MD_PATH, "w", encoding="utf-8") as f:
            f.write(
                header_md(tool, results, started.strftime("%Y-%m-%d %H:%M:%S"))
                + rows_md(table_rows(programs, results))
                + "\n\n**注意：本次以 `--update-baseline` 重写了 baseline.json —— "
                "需要评审（代码体积基线变更必须人工确认，CI 不调用该模式）。**\n\n"
                "## 复现\n\n```bash\nbash benchmarks/code_size/run.sh                  # CI 门禁\n"
                "bash benchmarks/code_size/run.sh --update-baseline   # 维护者更新基线（需评审）\n```\n"
            )
        log("")
        log("需要评审：baseline.json 已由 --update-baseline 重写（CI 不应调用该模式）")
        log("wrote " + os.path.relpath(BASELINE_PATH, ROOT))
        log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT))
        return 0

    baseline = load_baseline()
    if baseline is None:
        log("")
        log("code_size: BLOCKED: baseline.json missing; run "
            "`bash benchmarks/code_size/run.sh --update-baseline` (maintainer, review required)")
        return 1

    rows = table_rows(programs, baseline)
    blocked = [r for r in rows if r["verdict"] == "BLOCK"]
    review = [r for r in rows if r["verdict"] == "REVIEW"]
    new = [r for r in rows if r["verdict"] == "NEW"]

    body = header_md(tool, baseline, started.strftime("%Y-%m-%d %H:%M:%S")) + rows_md(rows) + "\n"
    if blocked:
        body += "\n**结论：BLOCK —— 以下程序体积增长 >10%（阻断提交）：** " + "、".join(
            f"`{r['name']}` ({fmt_pct(r['growth'])})" for r in blocked
        ) + "\n"
    if review:
        body += "\n**结论：REVIEW —— 以下程序体积增长 >5%（需评审；CI 失败）：** " + "、".join(
            f"`{r['name']}` ({fmt_pct(r['growth'])})" for r in review
        ) + "\n"
    if new:
        body += "\n**NEW 程序（baseline 未收录，需 --update-baseline 纳入评审）：** " + "、".join(
            f"`{r['name']}`" for r in new
        ) + "\n"
    if not blocked and not review:
        body += "\n**结论：PASS —— 所有程序体积增长 ≤ +5%，门禁通过。**\n"

    body += """
## 复现命令

```bash
bash benchmarks/code_size/run.sh                     # CI 门禁（不更新基线）
bash benchmarks/code_size/run.sh --update-baseline   # 维护者更新基线（打印“需要评审”，CI 不调用）
```

## 已知限制

- 二进制字节数受工具链版本、静态链接（musl/`-static`）、对齐/填充影响；baseline 与
  `z version`/平台绑定，跨工具链升级需按评审流程重写 baseline（`--update-baseline` + 人工评审）。
- 生成 C 行数（`C lines`）与 monomorph 计数（`--stats`）是膨胀归因证据，不参与退出码判定。
- 单态化预算（E0510）默认 256；基准程序实例数远低于预算，若某程序触发 E0510，脚本报 BLOCKED。
- 本套件只覆盖 M2 已实现的特性（泛型函数/聚合/方法、dyn、具体错误集、stdlib）；
  哈希表/序列化/并发类容器的体积随实现落地再纳入（§8.4.5）。
- 未做跨构建模式（ReleaseFast）体积对比；§5.4.2 以 ReleaseSafe 默认模式为准。
"""
    with open(RESULTS_MD_PATH, "w", encoding="utf-8") as f:
        f.write(body)

    log("")
    for r in rows:
        if r["growth"] is None:
            log(f"{r['name']:<14} NEW  {r['cur_bytes']} B")
        else:
            log(
                f"{r['name']:<14} {r['base_bytes']:>8d} -> {r['cur_bytes']:>8d} B "
                f"({fmt_pct(r['growth']):>8})  {r['verdict']}"
            )
    log("wrote " + os.path.relpath(RESULTS_JSON_PATH, ROOT))
    log("wrote " + os.path.relpath(RESULTS_MD_PATH, ROOT))
    if blocked or review:
        log("RESULT: FAIL (BLOCK=%d REVIEW=%d)" % (len(blocked), len(review)))
        return 1
    log("RESULT: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
