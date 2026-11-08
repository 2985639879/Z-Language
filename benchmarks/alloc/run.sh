#!/bin/sh
# M3-4 §9.4 分配计数门禁（benchmarks/alloc）。
#
# 构建并运行 prog.z（ReleaseSafe），解析每 phase 的 @alloc count/bytes，
# 与 baseline.json 比较：任一 phase 的 count 或 bytes 超过基线 * 1.10
# （整数下限）即判回归，exit 1；否则 exit 0 并更新 results.md。
#
# 用法：
#   bash benchmarks/alloc/run.sh            # 检查（CI 门禁；真实数据写 results.md）
#   bash benchmarks/alloc/run.sh --update   # 重新生成 baseline.json（数据变化需说明）
#   ALLOC_BASELINE=/tmp/b.json ALLOC_RESULTS=/tmp/r.md bash benchmarks/alloc/run.sh  # 覆盖路径（测试门禁用）
#
# 依赖：POSIX sh、python3、zig cc（通过 ./z build 使用锁定工具链）。
# 数字必须真实：构建/运行失败时脚本 exit 2 并写 not-measured 结果，不伪造数据。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "alloc bench: ERROR: python3 is required" >&2
    exit 2
fi

MODE="check"
if [ "${1:-}" = "--update" ]; then
    MODE="update"
elif [ "${1:-}" != "" ]; then
    echo "usage: run.sh [--update]" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 - "$ROOT" "$MODE" <<'PYEOF'
import datetime
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = sys.argv[1]
MODE = sys.argv[2]
BENCH = os.path.join(ROOT, "benchmarks", "alloc")
PROG = os.path.join(BENCH, "prog.z")
BASELINE = os.environ.get("ALLOC_BASELINE") or os.path.join(BENCH, "baseline.json")
RESULTS = os.environ.get("ALLOC_RESULTS") or os.path.join(BENCH, "results.md")
THRESHOLD_PCT = 10
PHASES = ["vec_growth", "json_parse", "json_render", "string_builder", "http_buf"]
REF_KEYS = ["json_len", "http_headers", "body_bytes"]


def log(msg):
    print(msg, flush=True)


def fail_measured(msg):
    log("alloc bench: FAIL " + msg)
    with open(RESULTS, "w", encoding="utf-8") as f:
        f.write("# M3-4 allocation benchmark results\n\n")
        f.write("状态：**not measured** —— 构建/运行失败，数字不得虚构。\n\n")
        f.write("- 时间（UTC）：" + datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S") + "\n")
        f.write("- 命令：`bash benchmarks/alloc/run.sh`\n\n```text\n" + msg[-4000:] + "\n```\n")
    return 2


def parse_output(out):
    phases = {}
    total = None
    refs = {}
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("alloc: total "):
            body = line[len("alloc: total "):]
            kv = dict(part.split("=", 1) for part in body.split() if "=" in part)
            total = {"count": int(kv["count"]), "bytes": int(kv["bytes"])}
        elif line.startswith("alloc: "):
            rest = line[len("alloc: "):]
            name = rest.split(" ", 1)[0]
            kv = dict(part.split("=", 1) for part in rest.split(" ")[1:] if "=" in part)
            if name in PHASES and "count" in kv and "bytes" in kv:
                phases[name] = {"count": int(kv["count"]), "bytes": int(kv["bytes"])}
        if line.startswith("alloc: json_len="):
            refs["json_len"] = int(line.split("=", 1)[1])
        elif line.startswith("alloc: http_headers="):
            rest = line[len("alloc: http_headers="):]
            parts = rest.split(" body_bytes=")
            refs["http_headers"] = int(parts[0])
            refs["body_bytes"] = int(parts[1])
    missing = [p for p in PHASES if p not in phases]
    if total is None or missing:
        raise RuntimeError("missing phases in output: %r (total=%r)" % (missing, total))
    return phases, total, refs


def build_and_run(tmp):
    binary = os.path.join(tmp, "alloc_prog")
    proc = subprocess.run(["./z", "build", PROG, "-o", binary, "-O", "ReleaseSafe"],
                          cwd=ROOT, capture_output=True, text=True, timeout=600)
    if proc.returncode != 0:
        raise RuntimeError("z build failed:\n" + (proc.stderr + proc.stdout)[-3000:])
    outputs = []
    for i in range(2):
        run = subprocess.run([binary], capture_output=True, text=True, timeout=120)
        if run.returncode != 0:
            raise RuntimeError("alloc bench run %d failed (rc=%d):\n%s"
                               % (i, run.returncode, run.stderr[-2000:]))
        outputs.append(run.stdout)
    if outputs[0] != outputs[1]:
        raise RuntimeError("non-deterministic output between two runs")
    return outputs[0]


def toolchain_line():
    proc = subprocess.run(["./z", "version"], cwd=ROOT, capture_output=True, text=True, timeout=600)
    if proc.returncode != 0:
        raise RuntimeError("`./z version` failed")
    return proc.stdout.strip().splitlines()[0]


def main():
    started = datetime.datetime.now(datetime.timezone.utc)
    tmp = tempfile.mkdtemp(prefix="z-alloc-bench.")
    try:
        tc = toolchain_line()
        out = build_and_run(tmp)
        phases, total, refs = parse_output(out)
    except Exception as exc:  # noqa: BLE001 - report honestly
        return fail_measured(str(exc))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    def max_allowed(v):
        return (v * (100 + THRESHOLD_PCT)) // 100

    if MODE == "update":
        baseline = {
            "schema": 1,
            "mode": "ReleaseSafe",
            "threshold_pct": THRESHOLD_PCT,
            "note": "zrt_alloc_count/bytes are cumulative allocation volume (16-byte rounded; free not subtracted). "
                    "Regeneration only when an intentional allocation change lands.",
            "phases": {p: {"count": phases[p]["count"], "bytes": phases[p]["bytes"]} for p in PHASES},
            "total": {"count": total["count"], "bytes": total["bytes"]},
            "reference": refs,
            "updated_utc": started.strftime("%Y-%m-%d %H:%M:%S"),
        }
        with open(BASELINE, "w", encoding="utf-8") as f:
            json.dump(baseline, f, indent=2)
            f.write("\n")
        log("wrote " + os.path.relpath(BASELINE, ROOT))

    if not os.path.exists(BASELINE):
        log("alloc bench: baseline.json missing; run with --update")
        return 2
    with open(BASELINE, "r", encoding="utf-8") as f:
        baseline = json.load(f)

    rows = []
    regressions = []
    for name in PHASES + ["total"]:
        cur = total if name == "total" else phases[name]
        base = baseline["total"] if name == "total" else baseline["phases"][name]
        lim = {"count": max_allowed(base["count"]), "bytes": max_allowed(base["bytes"])}
        bad = cur["count"] > lim["count"] or cur["bytes"] > lim["bytes"]
        if bad:
            regressions.append(name)
        rows.append((name, base, cur, lim, bad))
    ref_ok = all(refs.get(k) == baseline["reference"].get(k) for k in REF_KEYS)
    if not ref_ok:
        regressions.append("reference_mismatch")

    mode_ok = baseline.get("mode") == "ReleaseSafe"
    verdict = "PASS" if not regressions and mode_ok else "FAIL"
    lines = []
    lines.append("# M3-4 allocation benchmark results（§9.4）")
    lines.append("")
    lines.append("> 由 `bash benchmarks/alloc/run.sh` 自动生成，**不要手工编辑数字**。")
    lines.append("> 生成时间（UTC）：" + started.strftime("%Y-%m-%d %H:%M:%S"))
    lines.append("> 基线文件：`baseline.json`（`--update` 生成）；阈值：任一 phase 的 count/bytes "
                 "超过基线 ×1.10（整数下限）即回归。")
    lines.append("")
    lines.append("## 环境")
    lines.append("")
    lines.append("| 项 | 值 |")
    lines.append("|---|---|")
    lines.append("| 主机 | `%s` |" % (platform.node() or "unknown"))
    lines.append("| OS | `%s %s (%s)` |" % (platform.system(), platform.release(), platform.machine()))
    lines.append("| Python | `%s` |" % platform.python_version())
    lines.append("| Z 工具链 | `%s` |" % tc)
    lines.append("| 构建模式 | `./z build -O ReleaseSafe` |")
    lines.append("| 计数 API | `zrt_alloc_count()` / `zrt_alloc_bytes()`（16 字节对齐，free 不扣减） |")
    lines.append("| 确定性检查 | 同一二进制连续运行 2 次，输出逐字节一致（通过） |")
    lines.append("")
    lines.append("## 数据（@alloc 分配次数/字节）")
    lines.append("")
    lines.append("| phase | baseline count | current count | baseline bytes | current bytes | 允许上限 count/bytes | 判定 |")
    lines.append("|---|---|---|---|---|---|---|")
    for name, base, cur, lim, bad in rows:
        lines.append("| `%s` | %d | %d | %d | %d | %d / %d | %s |"
                     % (name, base["count"], cur["count"], base["bytes"], cur["bytes"],
                        lim["count"], lim["bytes"], "FAIL" if bad else "ok"))
    lines.append("")
    lines.append("## 判定")
    lines.append("")
    if verdict == "PASS":
        lines.append("- **PASS**：所有 phase 的分配次数/字节都在基线 +10%% 容差内，"
                     "reference 输出（%s）一致。" % ", ".join("%s=%d" % (k, refs[k]) for k in REF_KEYS))
    else:
        lines.append("- **FAIL**：回归项 = %s；mode_ok=%s。门禁要求 exit 1。" % (regressions, mode_ok))
    lines.append("")
    lines.append("## 覆盖路径与局限（诚实说明）")
    lines.append("")
    lines.append("- 覆盖：`Vec<i32>` 倍增增长（4→1024）、`std.json` 解析/渲染（对象 + 200 元素数组）、"
                 "`StringBuilder` 追加（16→~4 KiB，500 次 str/u64/byte）、"
                 "`http_buf` Z 侧 HTTP 请求帧构造 + header 偏移解析（`sb_new` + `Vec<usize>`）。")
    lines.append("- `zrt_alloc_bytes()` 是**分配体积**（累计、16 字节对齐后），不是 live/泄漏字节；"
                 "`zrt_free()` 不扣减。计数只覆盖 Z `@alloc`/`zrt_realloc` 路径：runtime 内部 "
                 "`malloc` 的 HTTP/WS per-connection 缓冲不计入；`http_buf` 是 Z 侧合成帧，不是真实 server 内部缓冲。")
    lines.append("- `std.json` 当前不深释放（M2 已知限制），json 解析分配保留到进程退出；本基准只测分配次数，不做泄漏判定。")
    lines.append("- 单机、ReleaseSafe；确定性输出用于门禁（不含时间/地址）。基线只在**有意的分配行为变化**后 `--update` 重生成。")
    lines.append("- 复现：`bash benchmarks/alloc/run.sh`。")
    lines.append("")
    with open(RESULTS, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    log("wrote " + os.path.relpath(RESULTS, ROOT))
    for name, base, cur, lim, bad in rows:
        log("%-14s count %4d -> %4d (max %4d)  bytes %7d -> %7d (max %7d)  %s"
            % (name, base["count"], cur["count"], lim["count"],
               base["bytes"], cur["bytes"], lim["bytes"], "FAIL" if bad else "ok"))
    if verdict == "PASS":
        log("alloc bench: PASS (all phases within baseline +%d%%)" % THRESHOLD_PCT)
        return 0
    log("alloc bench: FAIL regressions=%r" % regressions)
    return 1


if __name__ == "__main__":
    sys.exit(main())
PYEOF
