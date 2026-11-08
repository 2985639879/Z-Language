#!/bin/sh
# M3-4 §8.2 Zig std 文本搜索基线（对照 Z SIMD 内核）。
#
# 使用锁定工具链 Zig 0.14.1 的 std.mem.indexOfPos，在完全相同的语料/模式
# （方式同 benchmarks/text_search/bench_driver.py：256 KiB、LCG seed=20260101、
# 命中点 3/4、needle 2/3/4/8/16/64 大写）与迭代数（8000）下测量，并与 Z
# std.text.find（runtime SIMD 内核，-O ReleaseSafe）对照，写出
# benchmarks/text_search/zig_baseline.md（GB/s、倍数、§8.2.7 判定）。
#
# 用法：
#   bash benchmarks/text_search/run_zig_baseline.sh
#
# 依赖：POSIX sh、python3、zig（锁定 0.14.1）、./z。
# 数字真实：工具链未就绪时写 not-measured stub 并 exit 2；绝不伪造。
# 本脚本不修改 results.md，也不影响现有 run.sh。

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2

export PATH="$ROOT/.toolchain/bin:$PATH"

if ! command -v python3 >/dev/null 2>&1; then
    echo "zig baseline: ERROR: python3 is required" >&2
    exit 2
fi

PYTHONDONTWRITEBYTECODE=1 exec python3 - "$ROOT" <<'ZBASE'
import datetime
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = sys.argv[1]
BENCH = os.path.join(ROOT, "benchmarks", "text_search")
RESULTS = os.path.join(BENCH, "zig_baseline.md")
ZIG_SRC = os.path.join(BENCH, "zig_baseline.zig")
REPS = 5
STARTUP_RUNS = 9
TIMEOUT = 900


def log(msg):
    print(msg, flush=True)


def run(argv, what, timeout=TIMEOUT):
    try:
        proc = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    except FileNotFoundError as exc:
        raise RuntimeError("%s: executable not found: %s (%s)" % (what, argv[0], exc))
    except subprocess.TimeoutExpired:
        raise RuntimeError("%s: timed out after %ss" % (what, timeout))
    if proc.returncode != 0:
        raise RuntimeError("%s failed (rc=%d):\n%s"
                           % (what, proc.returncode, (proc.stderr + proc.stdout)[-3000:]))
    return proc


def calibrate(binary, what):
    samples = []
    for _ in range(STARTUP_RUNS):
        start = time.perf_counter()
        subprocess.run([binary], cwd=ROOT, capture_output=True, timeout=120)
        samples.append(time.perf_counter() - start)
    return statistics.median(samples)


def timed(binary, argv, what, reps=REPS):
    samples = []
    outs = []
    for _ in range(reps):
        start = time.perf_counter()
        proc = subprocess.run([binary] + argv, cwd=ROOT, capture_output=True, text=True, timeout=300)
        elapsed = time.perf_counter() - start
        if proc.returncode != 0:
            raise RuntimeError("%s failed (rc=%d):\n%s"
                               % (what, proc.returncode, proc.stderr[-2000:]))
        outs.append(proc.stdout.strip())
        samples.append(elapsed)
    return samples, outs


def ns_from(samples, startup, iters):
    adj = [s - startup for s in samples]
    med = statistics.median(adj)
    if med <= 0:
        raise RuntimeError("invalid timing: median adjusted wall time <= 0 "
                           "(workload optimised away or startup mis-calibrated)")
    return med / iters * 1e9


def gbs(ns_op):
    return 0.0 if ns_op <= 0 else (256 * 1024) / ns_op


def blocked(msg, started):
    log("zig baseline: BLOCKED " + msg)
    with open(RESULTS, "w", encoding="utf-8") as f:
        f.write("# Z vs Zig std 文本搜索基线\n\n")
        f.write("状态：**未测量（not measured）** —— 工具链/构建未就绪，数字不得虚构。\n\n")
        f.write("- 时间（UTC）：" + started.strftime("%Y-%m-%d %H:%M:%S") + "\n")
        f.write("- 命令：`bash benchmarks/text_search/run_zig_baseline.sh`\n\n```text\n")
        f.write(msg[-4000:] + "\n```\n")
    return 2


def main():
    started = datetime.datetime.now(datetime.timezone.utc)
    try:
        sys.path.insert(0, BENCH)
        import bench_driver as bd  # deterministic corpus/needle/template helpers

        zig_version_proc = run(["zig", "version"], "zig version", timeout=120)
        zig_version = zig_version_proc.stdout.strip()
        z_version = run(["./z", "version"], "z version", timeout=600).stdout.strip().splitlines()[0]

        tmp = tempfile.mkdtemp(prefix="z-zig-baseline.")
        try:
            empty_zig = os.path.join(tmp, "empty.zig")
            with open(empty_zig, "w", encoding="utf-8") as f:
                f.write("pub fn main() void {}\n")
            zig_fast = os.path.join(tmp, "zig_baseline_fast")
            zig_safe = os.path.join(tmp, "zig_baseline_safe")
            run(["zig", "build-exe", ZIG_SRC, "-O", "ReleaseFast", "-femit-bin=" + zig_fast],
                "zig build-exe ReleaseFast")
            run(["zig", "build-exe", ZIG_SRC, "-O", "ReleaseSafe", "-femit-bin=" + zig_safe],
                "zig build-exe ReleaseSafe")
            empty_fast = os.path.join(tmp, "empty_fast")
            empty_safe = os.path.join(tmp, "empty_safe")
            run(["zig", "build-exe", empty_zig, "-O", "ReleaseFast", "-femit-bin=" + empty_fast],
                "zig empty ReleaseFast")
            run(["zig", "build-exe", empty_zig, "-O", "ReleaseSafe", "-femit-bin=" + empty_safe],
                "zig empty ReleaseSafe")
            zig_fast_startup = calibrate(empty_fast, "zig ReleaseFast startup")
            zig_safe_startup = calibrate(empty_safe, "zig ReleaseSafe startup")

            # Z SIMD binaries from the official template (same corpus/needles/iters).
            template = open(bd.TEMPLATE_PATH, "r", encoding="utf-8").read()
            empty_z_src = os.path.join(tmp, "bench_empty.z")
            with open(empty_z_src, "w", encoding="utf-8") as f:
                f.write("module main;\n\nfn main() -> !void {\n}\n")
            empty_z = os.path.join(tmp, "bench_empty_z")
            run(["./z", "build", empty_z_src, "-o", empty_z, "-O", "ReleaseSafe"],
                "z build empty calibration")
            z_startup = calibrate(empty_z, "Z startup")

            expected_checksum = bd.ITERS * bd.HIT_OFFSET
            expected_zig = {"hits": bd.ITERS, "checksum": expected_checksum}
            expected_z_out = "%d %d" % (bd.ITERS, expected_checksum)

            corpus_raw = bd.gen_corpus(bd.CORPUS_BYTES)
            rows = []
            for n in bd.PATTERN_LENS:
                needle = bd.make_needle(n)
                corpus = bd.corpus_with_hit(corpus_raw, needle)
                if corpus.find(needle) != bd.HIT_OFFSET:
                    raise RuntimeError("corpus generation mismatch for pattern %d" % n)

                def zig_stats(binary, startup, what):
                    samples, outs = timed(binary, [str(n)], what)
                    parsed = []
                    for out in outs:
                        js = json.loads(out)
                        if js["hits"] != expected_zig["hits"] or js["checksum"] != expected_zig["checksum"]:
                            raise RuntimeError("%s: hits/checksum mismatch: %r" % (what, js))
                        parsed.append(float(js["internal_ns_op"]))
                    ext_ns = ns_from(samples, startup, bd.ITERS)
                    return ext_ns, statistics.median(parsed), statistics.pstdev(parsed)

                zig_fast_ns, zig_fast_int, zig_fast_sd = zig_stats(
                    zig_fast, zig_fast_startup, "zig std indexOfPos (ReleaseFast) len=%d" % n)
                zig_safe_ns, _, _ = zig_stats(
                    zig_safe, zig_safe_startup, "zig std indexOfPos (ReleaseSafe) len=%d" % n)

                zsrc = os.path.join(tmp, "bench_z_simd_%d.z" % n)
                zbin = os.path.join(tmp, "bench_z_simd_%d" % n)
                source = (template.replace("@CORPUS@", corpus.decode("ascii"))
                          .replace("@NEEDLE@", needle.decode("ascii"))
                          .replace("@ITERS@", str(bd.ITERS))
                          .replace("@FINDEXPR@", "text.find(CORPUS, NEEDLE)"))
                with open(zsrc, "w", encoding="utf-8") as f:
                    f.write(source)
                run(["./z", "build", zsrc, "-o", zbin, "-O", "ReleaseSafe"],
                    "z build SIMD len=%d" % n)
                z_samples, z_outs = timed(zbin, [], "Z SIMD len=%d" % n)
                if any(o != expected_z_out for o in z_outs):
                    raise RuntimeError("Z SIMD len=%d correctness mismatch: %r" % (n, z_outs))
                z_ns = ns_from(z_samples, z_startup, bd.ITERS)

                rows.append({
                    "len": n,
                    "needle": needle.decode("ascii"),
                    "zig_fast_ns": zig_fast_ns,
                    "zig_fast_sd": zig_fast_sd,
                    "zig_fast_int_ns": zig_fast_int,
                    "zig_safe_ns": zig_safe_ns,
                    "z_ns": z_ns,
                    # speedup of Z SIMD over the Zig std baseline (higher = Z faster)
                    "ratio_fast": zig_fast_ns / z_ns,
                    "ratio_safe": zig_safe_ns / z_ns,
                })
                log("len=%2d zig-fast=%9.2f ns/op (%5.2f GB/s)  zig-safe=%9.2f ns/op (%5.2f GB/s)  "
                    "Z-simd=%9.2f ns/op (%5.2f GB/s)  Z/ZigFast=%5.2fx  Z/ZigSafe=%5.2fx"
                    % (n, zig_fast_ns, gbs(zig_fast_ns), zig_safe_ns, gbs(zig_safe_ns),
                       z_ns, gbs(z_ns), zig_fast_ns / z_ns, zig_safe_ns / z_ns))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    except Exception as exc:  # noqa: BLE001 - honest reporting
        return blocked(str(exc), started)

    short = [r for r in rows if r["len"] in (2, 3, 4)]
    fast_ratios = [r["ratio_fast"] for r in short]
    safe_ratios = [r["ratio_safe"] for r in short]
    fast_min, fast_max = (min(fast_ratios), max(fast_ratios)) if fast_ratios else (0.0, 0.0)
    safe_min, safe_max = (min(safe_ratios), max(safe_ratios)) if safe_ratios else (0.0, 0.0)
    achieved_5 = bool(short) and all(r >= 5.0 for r in fast_ratios)
    achieved_10 = bool(short) and all(r >= 10.0 for r in fast_ratios)
    achieved_20 = bool(short) and all(r >= 20.0 for r in fast_ratios)

    def rng(lo, hi):
        return "%.2f–%.2f×" % (lo, hi)

    if achieved_20:
        verdict = "**达标**：短模式 2–4B 相对 Zig std（ReleaseFast）**全部 ≥20×**，超过 §8.2.7 的 10–20× 优化目标。"
    elif achieved_10:
        verdict = "**达标（含优化目标）**：短模式 2–4B 相对 Zig std（ReleaseFast）全部 ≥10×，落在 §8.2.7 10–20× 优化区间。"
    elif achieved_5:
        verdict = "**门槛达标、优化目标未达**：短模式 2–4B 全部 ≥5×（§8.2.7 硬门槛），但未达到 10–20× 优化目标。"
    else:
        verdict = "**未达 §8.2.7 门槛**：短模式中最慢一项低于 5×（数据见上表，不掩饰）。"

    host = platform.node() or "unknown"
    os_line = "%s %s (%s)" % (platform.system(), platform.release(), platform.machine())
    body = []
    body.append("# Z SIMD vs Zig std 文本搜索基线（§8.2.7）")
    body.append("")
    body.append("> 由 `bash benchmarks/text_search/run_zig_baseline.sh` 自动生成，**不要手工编辑数字**。")
    body.append("> 生成时间（UTC）：" + started.strftime("%Y-%m-%d %H:%M:%S"))
    body.append("> 规范依据：§8.2（文本搜索专项，§8.2.7 验收目标）、§19.2.3（基准）。")
    body.append("")
    body.append("## 环境")
    body.append("")
    body.append("| 项 | 值 |")
    body.append("|---|---|")
    body.append("| 主机 | `%s` |" % host)
    body.append("| OS | `%s` |" % os_line)
    body.append("| Zig（基线） | `%s`（锁定 0.14.1） |" % zig_version)
    body.append("| Z 工具链 | `%s` |" % z_version)
    body.append("| Zig 基线构建 | `zig build-exe -O ReleaseFast`（另附 ReleaseSafe 对照列） |")
    body.append("| Z SIMD 构建 | `./z build -O ReleaseSafe`（默认检查开启，§8.4.1） |")
    body.append("| 语料 | %d B，LCG seed=%d，命中点 %d（3/4），needle 2/3/4/8/16/64 B |"
                % (bd.CORPUS_BYTES, bd.SEED, bd.HIT_OFFSET))
    body.append("| 迭代 | 每二进制 %d 次全语料扫描；每配置外部计时 %d 轮取中位数（扣除空程序启动校准） |"
                % (bd.ITERS, REPS))
    body.append("")
    body.append("## 方法")
    body.append("")
    body.append("- Zig 侧：`std.mem.indexOfPos(u8, corpus, off, needle)`，每轮从 `off = k & 7` 起扫"
                "（变化起点防循环外提），逐轮断言命中偏移 == %d 并累加 hits/checksum。"
                % bd.HIT_OFFSET)
    body.append("- Z 侧：官方模板 `bench_template.z.in` 的 `text.find`（runtime SIMD 内核），"
                "同语料/同 needle/同迭代数；外部墙钟中位数扣除空程序启动校准，`(hits, checksum)` 三方一致。")
    body.append("- `ns/op` = 一次全语料扫描的中位时间；`GB/s` = 262144 / ns_per_op（bytes/ns = GB/s）。")
    body.append("- 计时为单机外部墙钟（扣除启动），不是 §19.1.3 的完整统计框架；绝对值请视为量级，倍数为同机相对值。")
    body.append("")
    body.append("## 结果（中位数；Z SIMD vs Zig std）")
    body.append("")
    body.append("| 模式 | needle | Zig std RF ns/op | GB/s | Zig std RS ns/op | GB/s | Z SIMD ns/op | GB/s | Z/Zig-RF | Z/Zig-RS |")
    body.append("|---|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        body.append("| %d | `%s` | %.1f | %.2f | %.1f | %.2f | %.1f | %.2f | **%.2fx** | %.2fx |"
                    % (r["len"], r["needle"], r["zig_fast_ns"], gbs(r["zig_fast_ns"]),
                       r["zig_safe_ns"], gbs(r["zig_safe_ns"]), r["z_ns"], gbs(r["z_ns"]),
                       r["ratio_fast"], r["ratio_safe"]))
    body.append("")
    body.append("## 判定（§8.2.7：短模式 2–4B ≥5×，优化目标 10–20×）")
    body.append("")
    body.append("- 短模式（2/3/4 B）Z SIMD / Zig std（ReleaseFast）：**%s**；"
                "Zig std ReleaseSafe 对照：%s。" % (rng(fast_min, fast_max), rng(safe_min, safe_max)))
    body.append("- " + verdict)
    body.append("- 长模式（8/16/64 B）仅作参考，不计入 §8.2.7：Z SIMD 相对 Zig std 为 %s（RF）。"
                % ", ".join("%dB %.2fx" % (r["len"], r["ratio_fast"])
                           for r in rows if r["len"] > 4))
    body.append("")
    body.append("## 诚实局限")
    body.append("")
    body.append("1. **构建模式不完全对等**：Z 用 `-O ReleaseSafe`（§8.4.1 要求检查开启），"
                "Zig 主列用任务指定的 `-O ReleaseFast`；为便于判断，表里另给 Zig `ReleaseSafe` 对照列。"
                "两种比较都显示 Z SIMD 在短模式上的相对倍数。")
    body.append("2. **语料与 needle 偏向首字节扫描**：needle 首字节为 `'Z'`，在小写语料中极罕见 ——"
                "这是 SIMD 首字节扫描（以及 Zig 朴素循环的首字节比较）最有利的场景；首字节高频的"
                "退化输入未测，不能据此宣称所有输入上都有同样倍数。")
    body.append("3. Zig std 的短模式（len>1）走 `indexOfPos` 的线性比较路径，本机实测约 "
                "%.1f–%.1f GB/s（RF），与 §8.2.2 所述「约 2.2 GB/s」同量级。"
                % (min(gbs(r["zig_fast_ns"]) for r in rows if r["len"] <= 4),
                   max(gbs(r["zig_fast_ns"]) for r in rows if r["len"] <= 4)))
    body.append("4. 单机、loopback 无关；外部墙钟减启动校准，绝对值受进程/调度噪声影响；"
                "本脚本**不设 CI 门禁**（门禁在 benchmarks/alloc），结论按上表数据可复现。")
    body.append("5. 复现：`bash benchmarks/text_search/run_zig_baseline.sh`；"
                "不改动 `results.md` / `run.sh`（原 Z 基准独立运行）。")
    body.append("")
    with open(RESULTS, "w", encoding="utf-8") as f:
        f.write("\n".join(body))
    log("")
    log("wrote " + os.path.relpath(RESULTS, ROOT))
    log("short-mode Z/Zig(RF): %s ; Z/Zig(RS): %s" % (rng(fast_min, fast_max), rng(safe_min, safe_max)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
ZBASE
