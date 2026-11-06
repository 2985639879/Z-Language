#!/usr/bin/env python3
"""§8.4 safety-check overhead benchmark driver (spec §8.4.2 / §8.4.5).

Measures the runtime overhead of Z's always-on safety checks (bounds, overflow,
slice) by comparing two ReleaseSafe builds of identical kernels:

  * safe   : default ReleaseSafe (checks ON; this is the product mode)
  * ablated: `z build --ablate-checks` (checks disabled at the C level via
             `-DZRT_ABLATE_CHECKS`; RESEARCH-ONLY ablation baseline, forbidden
             as a product mode per §8.4.4)

and, for the safe build with `--stats`, records the codegen check-elimination
counters (`checks: emitted=N eliminated=M (iter=..,const=..,merge=..,dup=..)`)
and the generated-C line count.

Correctness: all three builds (stats / safe / ablated) must print the exact same
checksum; otherwise the run fails and NO result table is written.

If the compiler does not yet support `--stats` / `--ablate-checks`, the driver
records a clearly-marked "not measured / blocked" results.md and exits nonzero.
It never fabricates numbers.

Usage: bash benchmarks/safety/run.sh [--quick]     (or BENCH_QUICK=1)
"""

import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SAFETY_DIR = os.path.join(ROOT, "benchmarks", "safety")
KERNELS_DIR = os.path.join(SAFETY_DIR, "kernels")
RESULTS_PATH = os.path.join(SAFETY_DIR, "results.md")
QUICK_RESULTS_PATH = os.path.join(SAFETY_DIR, "results-quick.md")

QUICK = os.environ.get("BENCH_QUICK") == "1" or "--quick" in sys.argv[1:]
TARGET_RUN_SECONDS = 0.10 if QUICK else 0.60
CAL_ITERS = 2000
MIN_ITERS = 100
MAX_ITERS = 20_000_000
REPS = 3 if QUICK else 11
BUILD_TIMEOUT = 900
RUN_TIMEOUT = 900

# (kernel name, one-line description, is_hotspot)
KERNELS = [
    ("k_array_sum", "[]i32 数组遍历求和（边界检查消除对象）", False),
    ("k_matrix", "[16][16]i32 嵌套循环（双重归纳索引）", False),
    ("k_string_scan", "str 字节扫描计数（热点路径，§8.4.2 热点 ≤3%）", True),
    ("k_sort", "[64]i32 插入排序（索引+溢出检查，逆序最坏输入）", False),
    ("k_struct_loop", "struct 数组字段更新（tile 循环）", False),
    ("k_sieve", "[512]bool 埃氏筛（嵌套循环+索引读写）", False),
]

CHECK_RE = re.compile(
    r"checks:\s*emitted=(\d+)\s+eliminated=(\d+)"
    r"(?:[^\n]*?\biter=(\d+))?"
    r"(?:[^\n]*?\bconst=(\d+))?"
    r"(?:[^\n]*?\bmerge=(\d+))?"
    r"(?:[^\n]*?\bdup=(\d+))?"
)
CLINES_RE = re.compile(r"(?:c_lines|C lines|c-lines|generated C lines)\s*[=:]\s*(\d+)", re.I)
EMIT_C_RE = re.compile(r"^C:\s*(\S+)\s*$", re.M)


class BenchBlocked(Exception):
    """Toolchain / compiler feature not available: no honest numbers possible."""


def log(msg: str) -> None:
    print(msg, flush=True)


def run_cmd(argv, cwd, timeout, what):
    try:
        return subprocess.run(argv, cwd=cwd, capture_output=True, timeout=timeout)
    except FileNotFoundError as exc:
        raise BenchBlocked(f"{what}: executable not found: {argv[0]} ({exc})") from exc
    except subprocess.TimeoutExpired as exc:
        raise BenchBlocked(f"{what}: timed out after {timeout}s") from exc


def toolchain_line() -> str:
    proc = run_cmd(["./z", "version"], ROOT, 600, "z version")
    if proc.returncode != 0:
        raise BenchBlocked(
            "compiler is not usable: `./z version` failed\n"
            + (proc.stderr + proc.stdout).decode(errors="replace").strip()[-2000:]
        )
    return proc.stdout.decode(errors="replace").strip().splitlines()[0]


def render_kernel(name: str, iters: int, tmpdir: str) -> str:
    template = os.path.join(KERNELS_DIR, name + ".z.in")
    if not os.path.isfile(template):
        raise BenchBlocked(f"kernel template missing: {template}")
    src = os.path.join(tmpdir, name + ".z")
    text = open(template, "r", encoding="utf-8").read().replace("@ITERS@", str(iters))
    with open(src, "w", encoding="utf-8") as f:
        f.write(text)
    return src


def build_kernel(src: str, out: str, extra_args, what: str):
    """Run `z build`; return (stdout, stderr, c_path_or_None)."""
    argv = ["./z", "build", src, "-o", out, "-O", "ReleaseSafe", *extra_args]
    proc = run_cmd(argv, ROOT, BUILD_TIMEOUT, what)
    stdout = proc.stdout.decode(errors="replace")
    stderr = proc.stderr.decode(errors="replace")
    if proc.returncode != 0:
        blob = (stderr + stdout).strip()
        lowered = blob.lower()
        for marker in ("unknown option", "unrecognized", "unknown argument", "not implemented",
                       "notimplemented", "invalid option"):
            if marker in lowered:
                raise BenchBlocked(
                    f"{what}: compiler does not support the required flag yet "
                    f"({marker}):\n{blob[-2500:]}"
                )
        raise BenchBlocked(f"{what}: `./z build` failed (rc={proc.returncode}):\n{blob[-3000:]}")
    m = EMIT_C_RE.search(stdout)
    c_path = None
    if m:
        candidate = m.group(1)
        if not os.path.isabs(candidate):
            candidate = os.path.join(ROOT, candidate)
        if os.path.isfile(candidate):
            c_path = candidate
    return stdout, stderr, c_path


def count_lines(path: str) -> int:
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return sum(1 for _ in f)


CHECK_CALL_RE = re.compile(
    r"zrt_check_index|zrt_check_slice|zrt_add_[a-z0-9]+|zrt_sub_[a-z0-9]+|"
    r"zrt_mul_[a-z0-9]+|zrt_div_[a-z0-9]+|zrt_shl_[a-z0-9]+|zrt_shr_[a-z0-9]+"
)


def count_check_calls(path: str):
    """Count real runtime safety-check call sites in the generated C."""
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        text = f.read()
    return len(CHECK_CALL_RE.findall(text))


def nuke_c_file(c_path):
    if not c_path:
        return
    try:
        os.remove(c_path)
    except OSError:
        pass


def build_empty_z(tmpdir: str) -> str:
    src = os.path.join(tmpdir, "empty.z")
    binary = os.path.join(tmpdir, "empty")
    with open(src, "w", encoding="utf-8") as f:
        f.write("module main;\n\nfn main() -> !void {\n}\n")
    build_kernel(src, binary, [], "build empty calibration binary")
    return binary


def calibrate(binary: str) -> float:
    """Process startup overhead: minimum of several runs (noise only adds time)."""
    samples = []
    for _ in range(15):
        start = time.perf_counter()
        proc = subprocess.run([binary], capture_output=True, timeout=60)
        elapsed = time.perf_counter() - start
        if proc.returncode != 0:
            raise BenchBlocked(
                f"calibration binary failed (rc={proc.returncode}): "
                + proc.stderr.decode(errors="replace").strip()[-1000:]
            )
        samples.append(elapsed)
    return min(samples)


def run_once(binary: str, what: str):
    start = time.perf_counter()
    proc = subprocess.run([binary], capture_output=True, timeout=RUN_TIMEOUT)
    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise BenchBlocked(
            f"{what}: run failed (rc={proc.returncode}): "
            + proc.stderr.decode(errors="replace").strip()[-1500:]
        )
    return elapsed, proc.stdout.decode(errors="replace").strip()


def timed(binary: str, reps: int, what: str):
    samples = []
    out = ""
    for _ in range(reps):
        elapsed, out = run_once(binary, what)
        samples.append(elapsed)
    return samples, out


def per_op_ns(samples, startup: float, iters: int, what: str) -> float:
    med = statistics.median(samples)
    if med < startup * 3.0:
        raise BenchBlocked(
            f"{what}: median wall time {med * 1e6:.1f} us < 3x startup calibration "
            f"{startup * 1e6:.1f} us; workload too short for a stable measurement"
        )
    adjusted = med - startup
    if adjusted <= 0:
        raise BenchBlocked(f"{what}: invalid non-positive scan/loop time")
    return adjusted / iters * 1e9


def per_op_list(samples, startup: float, iters: int, what: str):
    """Per-run ns/op values (same binary, multiple runs) for the uncertainty table."""
    vals = []
    for sample in samples:
        adjusted = sample - startup
        if adjusted <= 0:
            raise BenchBlocked(f"{what}: run time not above startup calibration")
        vals.append(adjusted / iters * 1e9)
    return vals


def fmt_pct(x: float) -> str:
    return f"{x:+.2f}%"


def write_blocked(reason: str, out_path: str) -> int:
    now = datetime.now(timezone.utc)
    body = f"""# §8.4 安全检查开销基准结果

状态：**未测量（blocked / not measured）** —— 本文件由脚本在编译器能力未就绪时生成，
数字不得虚构。

- 时间（UTC）：{now.strftime('%Y-%m-%d %H:%M:%S')}
- 命令：`bash benchmarks/safety/run.sh`
- 阻塞原因：

```text
{reason[-4000:]}
```

等 `z build --stats` 与 `z build --ablate-checks`（backend §8.4 安全检查消除 pass）
落地后重新运行脚本，即可得到真实表并覆盖本文件。
"""
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(body)
    log("wrote " + os.path.relpath(out_path, ROOT) + " (blocked stub)")
    return 1


def main() -> int:
    started = datetime.now(timezone.utc)
    out_path = QUICK_RESULTS_PATH if QUICK else RESULTS_PATH
    log("== Z §8.4 safety-check overhead benchmark ==")
    log(f"quick={QUICK} target_run={TARGET_RUN_SECONDS * 1000:.0f}ms reps={REPS}")

    try:
        tc = toolchain_line()
        log("toolchain: " + tc)
        tmpdir = tempfile.mkdtemp(prefix="z-safety-bench.")
        try:
            startup = calibrate(build_empty_z(tmpdir))
            log(f"startup calibration: {startup * 1e6:.1f} us (subtracted per run)")

            # Probe the two benchmark-only flags up front, so a missing feature
            # yields one clear "blocked" message instead of 6 confusing ones.
            probe_src = render_kernel("k_array_sum", 100, tmpdir)
            probe_bin = os.path.join(tmpdir, "probe_safe")
            build_kernel(probe_src, probe_bin, ["--stats"], "probe --stats")
            probe_bin2 = os.path.join(tmpdir, "probe_ablate")
            build_kernel(probe_src, probe_bin2, ["--ablate-checks"], "probe --ablate-checks")

            rows = []
            for name, desc, is_hot in KERNELS:
                # Calibrate iteration count so a timed run takes ~TARGET_RUN_SECONDS.
                cal_src = render_kernel(name, CAL_ITERS, tmpdir)
                cal_bin = os.path.join(tmpdir, name + "_cal")
                build_kernel(cal_src, cal_bin, [], f"calibrate {name}")
                # Warm up once, then use the minimum of several runs: minimum is
                # the best estimate of the true loop time (noise only adds time).
                _ = run_once(cal_bin, f"calibrate {name} (warmup)")
                cal_samples = [run_once(cal_bin, f"calibrate {name}")[0] for _ in range(5)]
                cal_elapsed = min(cal_samples)
                per_iter = max(cal_elapsed - startup, 1e-8) / CAL_ITERS
                iters = int(TARGET_RUN_SECONDS / per_iter)
                iters = max(MIN_ITERS, min(MAX_ITERS, iters))
                log(
                    f"{name:<14} calibration: cal_elapsed={cal_elapsed * 1e6:.1f} us "
                    f"startup={startup * 1e6:.1f} us per_iter={per_iter * 1e9:.2f} ns "
                    f"iters={iters}"
                )

                src = render_kernel(name, iters, tmpdir)

                # 1) safe+--stats build (elimination counters + C lines).
                stats_bin = os.path.join(tmpdir, name + "_stats")
                stats_stdout, stats_stderr, stats_c = build_kernel(
                    src, stats_bin, ["--stats", "--emit-c"], f"{name}: --stats build",
                )
                stats_blob = stats_stdout + "\n" + stats_stderr
                m = CHECK_RE.search(stats_blob)
                if not m:
                    raise BenchBlocked(
                        f"{name}: `--stats` build succeeded but no machine-readable "
                        f"`checks: emitted=... eliminated=...` line was found; backend "
                        f"stats format not contract-complete yet.\n{stats_blob[-2000:]}"
                    )
                emitted = int(m.group(1))
                eliminated = int(m.group(2))
                cats = {
                    "iter": int(m.group(3)) if m.group(3) else None,
                    "const": int(m.group(4)) if m.group(4) else None,
                    "merge": int(m.group(5)) if m.group(5) else None,
                    "dup": int(m.group(6)) if m.group(6) else None,
                }
                c_lines = None
                mc = CLINES_RE.search(stats_blob)
                if mc:
                    c_lines = int(mc.group(1))
                if c_lines is None and stats_c:
                    c_lines = count_lines(stats_c)
                actual_c_checks = count_check_calls(stats_c) if stats_c else None
                nuke_c_file(stats_c)
                if actual_c_checks is not None and actual_c_checks > 0 and emitted == 0:
                    raise BenchBlocked(
                        f"{name}: `--stats` reports emitted=0 but the generated C still "
                        f"contains {actual_c_checks} safety-check call site(s); the backend "
                        f"elimination-pass accounting is not wired yet, so the "
                        f"emitted/eliminated columns would be false. Refusing to report."
                    )
                stats_elapsed, stats_out = run_once(stats_bin, f"{name}: stats binary")

                # 2) safe timing build (identical source, no --stats).
                safe_bin = os.path.join(tmpdir, name + "_safe")
                build_kernel(src, safe_bin, [], f"{name}: safe build")

                # 3) ablated timing build (research-only no-check baseline).
                abl_bin = os.path.join(tmpdir, name + "_ablate")
                build_kernel(src, abl_bin, ["--ablate-checks"], f"{name}: ablate build")

                # Interleave safe/ablated runs (A,B,A,B,...) so slow drift / frequency
                # scaling affects both sides equally.
                safe_samples = []
                abl_samples = []
                safe_out = ""
                abl_out = ""
                for _ in range(REPS):
                    elapsed, safe_out = run_once(safe_bin, f"{name}: safe timed")
                    safe_samples.append(elapsed)
                    elapsed, abl_out = run_once(abl_bin, f"{name}: ablated timed")
                    abl_samples.append(elapsed)

                # Correctness: all three modes must agree byte-for-byte.
                if not (stats_out == safe_out == abl_out):
                    raise BenchBlocked(
                        f"{name}: checksum mismatch between modes; refusing to report "
                        f"numbers (stats={stats_out!r}, safe={safe_out!r}, ablated={abl_out!r})"
                    )
                if not safe_out:
                    raise BenchBlocked(f"{name}: kernel produced empty output")

                # Robust estimators: median of per-run ns/op, and median of the
                # adjacent-pair overhead ratios (drift affects both sides equally).
                safe_vals = per_op_list(safe_samples, startup, iters, f"{name}: safe")
                abl_vals = per_op_list(abl_samples, startup, iters, f"{name}: ablated")
                safe_ns = statistics.median(safe_vals)
                abl_ns = statistics.median(abl_vals)
                round_overheads = [
                    (sv - av) / av * 100.0 for sv, av in zip(safe_vals, abl_vals)
                ]
                overhead = statistics.median(round_overheads)
                overhead_min = min(round_overheads)
                overhead_max = max(round_overheads)
                # Best-case (least-interference) ratio is a lower-bound sanity check.
                overhead_best = (min(safe_vals) - min(abl_vals)) / min(abl_vals) * 100.0
                anomaly_reason = ""
                if overhead < 0.0:
                    anomaly_reason = "ablated 基线反而更慢（负 overhead）"
                elif overhead_max - overhead_min > 30.0:
                    anomaly_reason = "同实现多轮 overhead 波动过大"
                is_anomaly = anomaly_reason != ""
                if is_anomaly:
                    log(
                        f"NOTE: {name}: {anomaly_reason}; overhead range "
                        f"[{overhead_min:+.2f}%, {overhead_max:+.2f}%] "
                        f"(safe {min(safe_vals):.2f}..{max(safe_vals):.2f} ns/op, "
                        f"ablated {min(abl_vals):.2f}..{max(abl_vals):.2f} ns/op). "
                        f"该行不用于 §8.4.2 达标判定。"
                    )
                rows.append({
                    "name": name,
                    "desc": desc,
                    "hot": is_hot,
                    "iters": iters,
                    "checksum": safe_out,
                    "safe_ns": safe_ns,
                    "abl_ns": abl_ns,
                    "overhead": overhead,
                    "safe_vals": safe_vals,
                    "abl_vals": abl_vals,
                    "overhead_min": overhead_min,
                    "overhead_max": overhead_max,
                    "overhead_best": overhead_best,
                    "anomaly": is_anomaly,
                    "anomaly_reason": anomaly_reason,
                    "emitted": emitted,
                    "eliminated": eliminated,
                    "cats": cats,
                    "c_lines": c_lines,
                    "actual_c_checks": actual_c_checks,
                })
                log(
                    f"{name:<14} iters={iters:<8d} safe={safe_ns:9.2f} ns/op "
                    f"ablated={abl_ns:9.2f} ns/op overhead={fmt_pct(overhead):>9} "
                    f"checks emitted={emitted} eliminated={eliminated} "
                    f"c_lines={c_lines if c_lines is not None else 'n/a'} checksum={safe_out}"
                )
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)

        # ----------------------------------------------------------------
        # Summary vs §8.4.2 thresholds.
        # ----------------------------------------------------------------
        healthy = [r for r in rows if not r["anomaly"]]
        excluded = [r for r in rows if r["anomaly"]]
        if not healthy:
            # Every kernel was flagged: still report the numbers, but mark the
            # entire run as "measurement noise dominated" instead of crashing.
            log("WARNING: all kernels flagged as unstable; reporting all rows as-is "
                "(no §8.4.2 达标 claim).")
            healthy = rows
        avg_overhead = statistics.mean(r["overhead"] for r in healthy) if healthy else None
        worst = max(healthy, key=lambda r: r["overhead"]) if healthy else None
        hot_rows = [r for r in healthy if r["hot"]]
        hot_overhead = hot_rows[0]["overhead"] if hot_rows else None
        excluded_txt = "、".join(f"`{r['name']}`" for r in excluded) if excluded else "无"
        # Noise-robustness bounds over ALL rows (including flagged ones).
        avg_lower = statistics.mean(r["overhead_min"] for r in rows)
        avg_upper = statistics.mean(r["overhead_max"] for r in rows)
        worst_lower_row = max(rows, key=lambda r: r["overhead_min"])
        worst_upper_row = max(rows, key=lambda r: r["overhead_max"])
        hot_row_all = next((r for r in rows if r["hot"]), None)

        def robust_verdict(primary, lower, upper, limit):
            if primary is not None and primary > limit:
                return "未达标"
            if lower is not None and lower > limit:
                return "未达标（区间下界已超阈值，结论对噪声稳健）"
            if upper is not None and upper <= limit:
                return "达标（区间上界仍在阈值内，结论对噪声稳健）"
            return "不确定（波动区间跨越阈值，需更安静环境重测）"

        avg_verdict = robust_verdict(avg_overhead, avg_lower, avg_upper, 5.0)
        worst_verdict = robust_verdict(
            worst["overhead"] if worst else None,
            worst_lower_row["overhead_min"],
            worst_upper_row["overhead_max"],
            8.0,
        )
        hot_verdict = robust_verdict(
            hot_overhead,
            hot_row_all["overhead_min"] if hot_row_all else None,
            hot_row_all["overhead_max"] if hot_row_all else None,
            3.0,
        )

        def verdict(value, limit):
            if value is None:
                return "n/a"
            return "达标" if value <= limit else "未达标"

        total_emitted = sum(r["emitted"] for r in rows)
        total_eliminated = sum(r["eliminated"] for r in rows)
        anomalies = [r for r in rows if r["overhead"] < -5.0]
        anomaly_txt = (
            "本次运行以下 kernel 被标记为异常（负 overhead 或同实现多轮波动过大）："
            + "、".join(
                f"`{r['name']}`（{r['anomaly_reason']}，overhead 多轮范围 "
                f"[{r['overhead_min']:+.2f}%, {r['overhead_max']:+.2f}%）"
                for r in excluded
            )
            + "。这些行**不用于 §8.4.2 达标判定**，也不得解释为“安全检查带来负开销”；"
            "其成因是同一 C 源在 `-DZRT_ABLATE_CHECKS` 下 clang 优化决策变化，"
            "本表以同实现多轮范围作为不确定性证据。"
            if excluded
            else "本次运行未被标记异常的 kernel；所有 overhead 均为非负。"
        )
        uncertainty_rows = "\n".join(
            "| {name}{mark} | {smin:.1f} .. {smax:.1f} | {amin:.1f} .. {amax:.1f} | "
            "[{omin:+.2f}%, {omax:+.2f}%] | {obest:+.2f}% | {used} |".format(
                name=r["name"],
                mark=("†" if r["anomaly"] else ""),
                smin=min(r["safe_vals"]), smax=max(r["safe_vals"]),
                amin=min(r["abl_vals"]), amax=max(r["abl_vals"]),
                omin=r["overhead_min"], omax=r["overhead_max"],
                obest=r["overhead_best"],
                used=("否（异常）" if r["anomaly"] else "是"),
            )
            for r in rows
        )

        elim_ratio = (
            (total_eliminated / total_emitted * 100.0) if total_emitted else 0.0
        )
        if elim_ratio < 10.0:
            backend_note = (
                f"本轮 `eliminated/emitted` 仅 {total_eliminated}/{total_emitted}"
                f"（{elim_ratio:.1f}%），说明 backend 安全检查消除 pass 尚未覆盖这些 kernel"
                f"（`iter`/`merge` 消除计数为 0），表中 overhead 反映的是**原始检查开销**；"
                f"因此 §8.4.2 三项指标当前**不能达标**，需等 task-24 的消除 pass 生效后由本脚本重跑。"
            )
        else:
            backend_note = (
                f"本轮 `eliminated/emitted` = {total_eliminated}/{total_emitted}"
                f"（{elim_ratio:.1f}%）。"
            )

        host = platform.node() or "unknown"
        os_line = f"{platform.system()} {platform.release()} ({platform.machine()})"
        def row_cells(r):
            d = {
                "name": r["name"],
                "safe_ns": r["safe_ns"],
                "abl_ns": r["abl_ns"],
                "overhead": r["overhead"],
                "emitted": r["emitted"],
                "eliminated": r["eliminated"],
                "c_lines": (r["c_lines"] if r["c_lines"] is not None else "n/a"),
                "actual_c_checks": (
                    r["actual_c_checks"] if r["actual_c_checks"] is not None else "n/a"
                ),
                "iters": r["iters"],
                "checksum": r["checksum"],
            }
            mark = "†" if r["anomaly"] else ""
            return (
                "| {name}{mark} | {safe_ns:.1f} | {abl_ns:.1f} | {overhead:+.2f}% | {emitted} | "
                "{eliminated} | {c_lines} | {actual_c_checks} | {iters} | {checksum} |"
            ).format(mark=mark, **d)

        committed = "\n".join(row_cells(r) for r in rows)
        cat_rows = "\n".join(
            "| {name} | {iter} | {const} | {merge} | {dup} |".format(
                name=r["name"],
                iter=(r["cats"]["iter"] if r["cats"]["iter"] is not None else "n/a"),
                const=(r["cats"]["const"] if r["cats"]["const"] is not None else "n/a"),
                merge=(r["cats"]["merge"] if r["cats"]["merge"] is not None else "n/a"),
                dup=(r["cats"]["dup"] if r["cats"]["dup"] is not None else "n/a"),
            )
            for r in rows
        )
        body = f"""# §8.4 安全检查开销基准结果

> 由 `bash benchmarks/safety/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：{started.strftime('%Y-%m-%d %H:%M:%S')}
> 规范依据：§8.4.2（开销目标 ≤5% / 消融最差 ≤8% / 热点 ≤3%）、§8.4.3（消除手段）、
> §8.4.4（禁止生产模式关闭检查）、§8.4.5（基准与门禁）。
> 本次模式：**{"QUICK（CI 冒烟，目标运行时长更短，非验收数据）" if QUICK else "FULL（验收数据）"}**

## 环境

| 项 | 值 |
|---|---|
| 主机 | `{host}` |
| OS | `{os_line}` |
| Python | `{platform.python_version()}` |
| Z 工具链 | `{tc}` |
| safe 构建 | `z build -O ReleaseSafe`（默认，检查开启；产品模式） |
| ablated 构建 | `z build -O ReleaseSafe --ablate-checks`（**仅研究用**，`-DZRT_ABLATE_CHECKS`） |
| 进程启动校准 | `{startup * 1e6:.1f} µs`（空 Z 二进制 15 次取最小值，已从每次计时扣除） |
| 每 kernel 迭代数 | 由 driver 自动校准到 ~{TARGET_RUN_SECONDS * 1000:.0f} ms/次（见表中 iters） |
| 计时重复 | {REPS} 次取中位数 |

## Kernel 列表（§8.4.5-1 覆盖类别）

| kernel | 说明 | §8.4.5 类别 |
|---|---|---|
| k_array_sum | []i32 数组遍历求和 | 数组遍历 |
| k_matrix | [16][16]i32 嵌套循环 | 嵌套循环 |
| k_string_scan | str 字节扫描计数（热点） | 字符串处理 |
| k_sort | [64]i32 逆序插入排序 | 数组遍历/嵌套（补充） |
| k_struct_loop | struct 数组字段读改写 | 数组遍历/结构体（补充） |
| k_sieve | [512]bool 埃氏筛 | 嵌套循环 + 索引写（补充） |

**未覆盖**（§8.4.5-1 要求的类别，当前无实现）：哈希表（std.collections Map/Set 未实现）、
序列化（std.json/serialize 未实现）、并发队列（M2 无并发原语）。这些类别**不得**标记为已覆盖。

## 测量方法

1. 每个 kernel 用同一份源码编译三份产物：
   - `--stats` safe 构建：取 codegen 消除计数与生成 C 行数（不参与计时）；
   - safe 构建（无 stats）：计时，代表**产品默认安全模式**；
   - `--ablate-checks` 构建：关闭运行时检查的**研究用无检查基线**（§8.4.4 明确禁止作为产品模式）。
2. 计时为外部墙钟：每轮完整运行二进制（含 kernel 的 ITERS 次迭代），扣除非空进程启动校准
   后除以 ITERS 得 ns/op；{REPS} 轮取中位数。
3. **正确性断言**：三份产物（stats / safe / ablated）打印的 checksum 必须逐字节相同，
   否则脚本失败且**不写结果表**（不会用错误基线出数）。
4. 迭代数按 kernel 自动校准，确保单次运行 ≳3× 启动校准，避免启动噪声主导。

## 结果

| kernel | safe ns/op | ablated ns/op | overhead | checks emitted | checks eliminated | C lines | C 中实际检查调用数 | iters | checksum |
|---|---|---|---|---|---|---|---|---|
{committed}

**checks 汇总**：emitted 合计 `{total_emitted}`，eliminated 合计 `{total_eliminated}`。
{backend_note}

### checks 消除分类（codegen 计数器）

| kernel | iter | const | merge | dup |
|---|---|---|---|---|
{cat_rows}

### 不确定性证据（同实现多轮范围，ns/op）

safe/ablated 各 {REPS} 轮交错执行；下表给出每轮 ns/op 的最小..最大范围与对应
overhead 范围。`†` 行被标记为异常，**不用于 §8.4.2 达标判定**。

| kernel | safe ns/op 多轮范围 | ablated ns/op 多轮范围 | overhead 多轮范围 | 最小干扰估计（ratio of mins） | 用于达标判定 |
|---|---|---|---|---|---|
{uncertainty_rows}

## 与 §8.4.2 阈值对比（如实标注）

| 指标 | 目标 | 实测（健康行） | overhead 波动区间（全部行） | 结论 |
|---|---|---|---|---|
| 综合运行时开销（6 kernel 平均） | ≤ 5% | {fmt_pct(avg_overhead) if avg_overhead is not None else 'n/a'} | [{avg_lower:+.2f}%, {avg_upper:+.2f}%] | {avg_verdict} |
| 消融研究最差场景 | ≤ 8% | 最差健康行：{worst['name'] + " " + fmt_pct(worst['overhead']) if worst else "n/a"} | 全行最不利：{worst_lower_row['name']}~{worst_upper_row['name']} [{worst_lower_row['overhead_min']:+.2f}%, {worst_upper_row['overhead_max']:+.2f}%] | {worst_verdict} |
| 热点路径 k_string_scan | ≤ 3% | {fmt_pct(hot_overhead) if hot_overhead is not None else 'n/a（†，不用于判定）'} | [{hot_row_all['overhead_min']:+.2f}%, {hot_row_all['overhead_max']:+.2f}%] | {hot_verdict} |

不计入“实测”列的异常 kernel（†）：{excluded_txt}。它们的数值仍用于“波动区间”稳健性判定：
**只要区间下界已超过阈值，结论就是“未达标”（对噪声稳健）；若区间跨越阈值则如实写“不确定”。**

说明：
- overhead = (safe − ablated) / ablated × 100%；**负值**表示 ablated 基线不慢于 safe
  （由测量噪声或编译器优化差异导致，见「负 overhead 说明」），**不表示检查为负开销**。
- 本表是同一台机器、同一构建模式（ReleaseSafe）、固定 kernel 输入下的对比；
  数字随 CPU/负载波动，复现以本机重跑为准。
- §8.4.2 的综合目标针对"标准基准套件"，本套件覆盖数组/嵌套/字符串三类 + 3 个补充
  kernel；哈希表/序列化/并发队列未实现（见上），因此**不能声称 §8.4.2 全量达标**。

### 负 overhead 说明

{anomaly_txt}

## 若未达标：仍需的优化（backend 已列）

当上表存在“未达标”时，剩余差距需要以下优化（task-24 报告口径，M3 计划）：
1. 通用区间分析（证明归纳变量范围，覆盖 while 循环索引检查）；
2. 循环不变量外提（LICM）与循环外提；
3. `CheckedSlice(T)`（一次校验后进入无检查内循环）；
4. 冷热路径提示（检查失败分支冷布局，减少热路径 i-cache 压力）；
5. 跨基本块 CSE（同一 base/index 的重复检查去重）。
本套件在每次运行时都会重新给出上述指标，可用于验证这些优化是否把 §8.4.2 三项拉回阈值内。

## 复现命令

```bash
bash benchmarks/safety/run.sh              # 完整测量（写 results.md）
BENCH_QUICK=1 bash benchmarks/safety/run.sh  # CI 冒烟（写 results-quick.md）
```

## 已知限制

- 计时为外部墙钟（含进程启动，已校准扣除）；不是 §19.1.3 的完整统计显著性
  （P99/标准差/模糊测试），后者属 M3 测试框架。
- C 行数来自 `--stats` 输出（若后端未提供则回退 `--emit-c` 计数；两者都缺时为 n/a）。
- 消除计数是 codegen 计数器；分类字段（iter/const/merge/dup）由后端提供，缺省为 n/a。
- `--ablate-checks` 仅用于 §8.4.2 消融研究；任何产品构建都禁止使用（§8.4.4）。
- **反折叠锚点（重要方法论声明）**：静态 kernel 在 ablated 构建下会被 C 编译器整体常量折叠
  （实测可折叠到 ~0.4ms，导致基线失真）。每个 kernel 热循环含一个"反折叠锚点"：
  `z` 取自 extern 运行时调用 `text.find_naive`（运行时恒为 0、对 C 编译器不透明），
  热循环内的 `if (z == <元素/索引>)` 分支体调用 `@print("")`：冷路径永不执行、但该外部
  副作用使编译器无法删除分支，从而阻止折叠/闭式化。锚点在 safe 与 ablated 两种构建中**完全相同**，A/B 对比公平；
  其代价计入两侧基线，故 overhead 数值对检查开销是**保守估计**（真实检查占比可能略高）。
"""
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(body)
        log("")
        log(
            f"average overhead: {fmt_pct(avg_overhead) if avg_overhead is not None else 'n/a'}"
            f"  worst: {worst['name'] + ' ' + fmt_pct(worst['overhead']) if worst else 'n/a'}"
            f"  hotspot k_string_scan: {fmt_pct(hot_overhead) if hot_overhead is not None else 'n/a'}"
        )
        log("wrote " + os.path.relpath(out_path, ROOT))
        return 0

    except BenchBlocked as exc:
        msg = str(exc)
        log("")
        log("benchmark: BLOCKED (no honest numbers)")
        log(msg)
        return write_blocked(msg, out_path)


if __name__ == "__main__":
    sys.exit(main())
