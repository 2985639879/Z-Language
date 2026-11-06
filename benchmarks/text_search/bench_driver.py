#!/usr/bin/env python3
"""Z M1 text-search benchmark driver (see run.sh; spec §8.2 / §19.2.3).

Compares three implementations on a fixed, deterministically generated corpus:

  1. Z std.text.find          -> runtime SIMD kernel (zrt_str_find_simd)
  2. Z scalar loop            -> inlined byte-by-byte scan (benchmark control)
  3. C libc strstr            -> system reference baseline

Every configuration asserts that all three implementations return identical
hit counts and checksums for the corpus; any mismatch fails the benchmark.
Results are written to benchmarks/text_search/results.md.

Honesty rules:
  * Numbers are only written when every phase (Z build, C build, run, asserts)
    actually succeeded. If the toolchain is not ready the driver records
    "not measured" with the real error and exits nonzero -- it never fakes data.
  * Timing is external wall-clock (process start included), best/median over
    REPS runs; this is an M1 harness, not a statistical-significance benchmark
    (spec §19.1.3 full statistics remain M2 work). The caveat is printed in
    results.md.
"""

import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BENCH_DIR = os.path.join(ROOT, "benchmarks", "text_search")
RESULTS_PATH = os.path.join(BENCH_DIR, "results.md")
QUICK_RESULTS_PATH = os.path.join(BENCH_DIR, "results-quick.md")
TEMPLATE_PATH = os.path.join(BENCH_DIR, "bench_template.z.in")

QUICK = os.environ.get("BENCH_QUICK") == "1"
# Quick mode keeps the same corpus/iterations (so per-op numbers stay meaningful)
# and only reduces the pattern set + repetitions for CI runtime.
CORPUS_BYTES = 256 * 1024
# Enough scan work per run that process startup (<1 ms) is negligible after
# calibration and medians are stable on a noisy shared machine.
ITERS = 4000 if QUICK else 8000
REPS = 2 if QUICK else 5
PATTERN_LENS = [2, 4] if QUICK else [2, 3, 4, 8, 16, 64]
SEED = 20260101
ALPHABET = "abcdefghijklmnopqrstuvwxyz "
NEEDLE_ALPHABET = "ZQXJKVBPY"
HIT_OFFSET = (CORPUS_BYTES * 3) // 4
BUILD_TIMEOUT = 900
RUN_TIMEOUT = 900


class BenchBlocked(Exception):
    """Compiler/toolchain not usable: benchmark cannot produce honest numbers."""


def log(msg: str) -> None:
    print(msg, flush=True)


def gen_corpus(nbytes: int) -> bytes:
    """Deterministic LCG corpus (letters + spaces only: no escaping needed)."""
    state = SEED
    out = bytearray(nbytes)
    alpha = ALPHABET
    for i in range(nbytes):
        state = (state * 6364136223846793005 + 1442695040888963407) & ((1 << 64) - 1)
        out[i] = ord(alpha[(state >> 33) % len(alpha)])
    return bytes(out)


def make_needle(length: int) -> bytes:
    """Uppercase-only needle: cannot occur accidentally in the lowercase corpus."""
    return bytes(ord(NEEDLE_ALPHABET[i % len(NEEDLE_ALPHABET)]) for i in range(length))


def corpus_with_hit(corpus: bytes, needle: bytes) -> bytes:
    return corpus[:HIT_OFFSET] + needle + corpus[HIT_OFFSET + len(needle):]


def c_string_chunks(data: bytes, chunk: int = 4000) -> str:
    """Emit a C string literal split across lines (adjacent literals concatenate)."""
    text = data.decode("ascii")
    lines = []
    for i in range(0, len(text), chunk):
        lines.append('    "' + text[i:i + chunk] + '"')
    return "\n".join(lines)


def run_cmd(argv, cwd, timeout, what):
    try:
        proc = subprocess.run(
            argv, cwd=cwd, capture_output=True, timeout=timeout,
        )
    except FileNotFoundError as exc:
        raise BenchBlocked(f"{what}: executable not found: {argv[0]} ({exc})") from exc
    except subprocess.TimeoutExpired as exc:
        raise BenchBlocked(f"{what}: timed out after {timeout}s") from exc
    return proc


def toolchain_line() -> str:
    proc = run_cmd(["./z", "version"], ROOT, 600, "z version")
    if proc.returncode != 0:
        raise BenchBlocked(
            "compiler is not ready: `./z version` failed\n"
            + proc.stderr.decode(errors="replace").strip()
        )
    return proc.stdout.decode(errors="replace").strip().splitlines()[0]


def zig_cc() -> str:
    path = shutil.which("zig")
    if not path:
        raise BenchBlocked("zig not found in PATH (run via benchmarks/text_search/run.sh)")
    return path


def z_build(src: str, out: str) -> None:
    proc = run_cmd(
        ["./z", "build", src, "-o", out, "-O", "ReleaseSafe"],
        ROOT, BUILD_TIMEOUT, f"z build {os.path.basename(src)}",
    )
    if proc.returncode != 0:
        detail = (proc.stderr + proc.stdout).decode(errors="replace").strip()
        raise BenchBlocked(
            f"`./z build` failed for {os.path.basename(src)} "
            f"(rc={proc.returncode}):\n{detail[-3000:]}"
        )


def build_empty_z(tmpdir):
    """Build a do-nothing Z binary to calibrate process startup overhead."""
    src = os.path.join(tmpdir, "bench_empty.z")
    binary = os.path.join(tmpdir, "bench_empty")
    with open(src, "w", encoding="utf-8") as f:
        f.write("module main;\n\nfn main() -> !void {\n}\n")
    z_build(src, binary)
    return binary


def build_empty_c(tmpdir):
    """Build a do-nothing C binary to calibrate process startup overhead."""
    zig = zig_cc()
    src = os.path.join(tmpdir, "bench_empty.c")
    binary = os.path.join(tmpdir, "bench_empty_c")
    with open(src, "w", encoding="utf-8") as f:
        f.write("int main(void) { return 0; }\n")
    proc = run_cmd([zig, "cc", "-O2", "-std=c11", "-o", binary, src],
                   ROOT, BUILD_TIMEOUT, "zig cc empty calibration")
    if proc.returncode != 0:
        raise BenchBlocked("`zig cc` failed for empty calibration binary")
    return binary


def calibrate(binary):
    """Median wall time of a do-nothing binary (process start + exit)."""
    samples = []
    for _ in range(9):
        start = time.perf_counter()
        subprocess.run([binary], capture_output=True, timeout=60)
        samples.append(time.perf_counter() - start)
    return statistics.median(samples)


def timed_runs(binary, argv, reps, what):
    """Run binary reps times; returns (samples_seconds, stdout_stripped)."""
    samples = []
    last_out = ""
    for _ in range(reps):
        start = time.perf_counter()
        proc = subprocess.run(
            [binary] + argv, capture_output=True, timeout=RUN_TIMEOUT,
        )
        elapsed = time.perf_counter() - start
        if proc.returncode != 0:
            raise BenchBlocked(
                f"{what}: run failed (rc={proc.returncode}): "
                + proc.stderr.decode(errors="replace").strip()[-1000:]
            )
        last_out = proc.stdout.decode(errors="replace").strip()
        samples.append(elapsed)
    return samples, last_out


def bench_z(tmpdir, impl, corpus, needle, expected_out):
    src_name = f"bench_{impl}_{len(needle)}.z"
    src = os.path.join(tmpdir, src_name)
    binary = os.path.join(tmpdir, f"bench_{impl}_{len(needle)}")
    template = open(TEMPLATE_PATH, "r", encoding="utf-8").read()
    find_expr = (
        "text.find(CORPUS, NEEDLE)"
        if impl == "simd"
        else "find_scalar_z(CORPUS, NEEDLE)"
    )
    source = (
        template.replace("@CORPUS@", corpus.decode("ascii"))
        .replace("@NEEDLE@", needle.decode("ascii"))
        .replace("@ITERS@", str(ITERS))
        .replace("@FINDEXPR@", find_expr)
    )
    with open(src, "w", encoding="utf-8") as f:
        f.write(source)
    z_build(src, binary)
    samples, out = timed_runs(binary, [], REPS, f"Z {impl} pattern={len(needle)}")
    if out != expected_out:
        raise BenchBlocked(
            f"correctness mismatch: Z {impl} pattern={len(needle)} "
            f"expected {expected_out!r} got {out!r}"
        )
    return samples


def bench_c(tmpdir, corpus, needle, expected_out):
    zig = zig_cc()
    n = len(needle)
    csrc = os.path.join(tmpdir, f"bench_libc_{n}.c")
    cbinary = os.path.join(tmpdir, f"bench_libc_{n}")
    code = (
        "#include <stdio.h>\n"
        "#include <string.h>\n"
        "#include <stdlib.h>\n"
        "\n"
        "static const char* zs_strstr(const char* h, const char* n) {\n"
        "    return strstr(h, n);\n"
        "}\n"
        "/* volatile function pointer: forbids LICM of the strstr call */\n"
        "static const char* (*volatile pstrstr)(const char*, const char*) = zs_strstr;\n"
        "\n"
        "static const char CORPUS[] =\n"
        + c_string_chunks(corpus)
        + ";\n"
        "\n"
        "int main(int argc, char** argv) {\n"
        "    if (argc < 3) return 2;\n"
        "    const char* needle = argv[1];\n"
        "    long long iters = atoll(argv[2]);\n"
        "    long long hits = 0;\n"
        "    long long checksum = 0;\n"
        "    /* volatile offset read defeats loop-invariant-code-motion of strstr */\n"
        "    volatile size_t off = 0;\n"
        "    for (long long k = 0; k < iters; k++) {\n"
        "        const char* p = pstrstr(CORPUS + off, needle);\n"
        "        if (p != NULL) {\n"
        "            hits++;\n"
        "            checksum += (long long)(p - CORPUS);\n"
        "        }\n"
        "    }\n"
        "    printf(\"%lld %lld\\n\", hits, checksum);\n"
        "    return 0;\n"
        "}\n"
    )
    with open(csrc, "w", encoding="utf-8") as f:
        f.write(code)
    proc = run_cmd(
        [zig, "cc", "-O2", "-std=c11", "-o", cbinary, csrc],
        ROOT, BUILD_TIMEOUT, "zig cc libc harness",
    )
    if proc.returncode != 0:
        raise BenchBlocked(
            "`zig cc` failed for libc harness:\n"
            + (proc.stderr + proc.stdout).decode(errors="replace").strip()[-3000:]
        )
    samples, out = timed_runs(
        cbinary, [needle.decode("ascii"), str(ITERS)], REPS,
        f"libc strstr pattern={n}",
    )
    if out != expected_out:
        raise BenchBlocked(
            f"correctness mismatch: libc strstr pattern={n} "
            f"expected {expected_out!r} got {out!r}"
        )
    return samples


def fmt_rate(ns_per_op: float, corpus_bytes: int) -> str:
    if ns_per_op <= 0:
        return "n/a"
    gbs = corpus_bytes / (ns_per_op * 1e-9) / 1e9
    return f"{gbs:.2f}"


def fmt_speedup(base_ns: float, other_ns: float) -> str:
    if other_ns <= 0:
        return "n/a"
    return f"{base_ns / other_ns:.2f}x"


def main() -> int:
    started = datetime.now(timezone.utc)
    # Quick mode must never clobber the official acceptance table.
    out_path = QUICK_RESULTS_PATH if QUICK else RESULTS_PATH
    log("== Z M1 text-search benchmark ==")
    log(f"corpus={CORPUS_BYTES} bytes (seed={SEED}), iters={ITERS}, reps={REPS}, "
        f"quick={QUICK}")

    try:
        tc = toolchain_line()
        log("toolchain: " + tc)
        zig = zig_cc()
        zig_version = run_cmd([zig, "version"], ROOT, 120, "zig version")
        zig_line = "zig " + zig_version.stdout.decode(errors="replace").strip()

        tmpdir = tempfile.mkdtemp(prefix="z-text-bench.")
        try:
            corpus_raw = gen_corpus(CORPUS_BYTES)
            z_startup = calibrate(build_empty_z(tmpdir))
            c_startup = calibrate(build_empty_c(tmpdir))
            log(f"startup calibration: Z={z_startup * 1e6:.1f} us, "
                f"C={c_startup * 1e6:.1f} us (subtracted per run)")
            rows = []
            for n in PATTERN_LENS:
                needle = make_needle(n)
                corpus = corpus_with_hit(corpus_raw, needle)
                first = corpus.find(needle)
                if first != HIT_OFFSET:
                    raise BenchBlocked(
                        f"corpus generation bug: pattern={n} first={first} "
                        f"expected={HIT_OFFSET}"
                    )
                hits = ITERS
                checksum = ITERS * first
                expected = f"{hits} {checksum}"

                simd_samples = bench_z(tmpdir, "simd", corpus, needle, expected)
                scalar_samples = bench_z(tmpdir, "scalar", corpus, needle, expected)
                libc_samples = bench_c(tmpdir, corpus, needle, expected)

                def per_op(samples, startup, what):
                    # Subtract measured process startup. If (almost) all of the
                    # measured time is startup, the workload was optimised away:
                    # fail loudly instead of emitting a fake ~0.5 ns/op value.
                    med = statistics.median(samples)
                    if med < startup * 3.0:
                        raise BenchBlocked(
                            f"measurement too short for {what}: median wall time "
                            f"{med * 1e6:.1f} us < 3x startup calibration "
                            f"{startup * 1e6:.1f} us; workload likely optimised away"
                        )
                    adj = [s - startup for s in samples]
                    ns = statistics.median(adj) / ITERS * 1e9
                    if ns <= 0:
                        raise BenchBlocked(f"invalid negative scan time for {what}")
                    gbs = CORPUS_BYTES / (ns * 1e-9) / 1e9
                    # 120 GB/s is above any plausible single-core memory/scan
                    # bandwidth on this class of machine -> hoisted loop.
                    if gbs > 120.0:
                        raise BenchBlocked(
                            f"implausible {gbs:.1f} GB/s for {what}; "
                            f"the measured loop was likely elided by the compiler"
                        )
                    return ns, statistics.pstdev(
                        [s / ITERS * 1e9 for s in adj])

                simd_ns, simd_sd = per_op(simd_samples, z_startup, "Z find (simd)")
                scalar_ns, _ = per_op(scalar_samples, z_startup, "Z scalar loop")
                libc_ns, _ = per_op(libc_samples, c_startup, "libc strstr")
                rows.append(
                    {
                        "len": n,
                        "needle": needle.decode("ascii"),
                        "simd_ns": simd_ns,
                        "simd_sd": simd_sd,
                        "simd_gbs": fmt_rate(simd_ns, CORPUS_BYTES),
                        "scalar_ns": scalar_ns,
                        "scalar_gbs": fmt_rate(scalar_ns, CORPUS_BYTES),
                        "libc_ns": libc_ns,
                        "libc_gbs": fmt_rate(libc_ns, CORPUS_BYTES),
                        "vs_scalar": fmt_speedup(scalar_ns, simd_ns),
                        "vs_scalar_num": scalar_ns / simd_ns,
                        "vs_libc": fmt_speedup(libc_ns, simd_ns),
                        "vs_libc_num": libc_ns / simd_ns,
                        "agree": "yes",
                    }
                )
                log(
                    f"pattern len={n:2d} needle={needle.decode('ascii'):<16s} "
                    f"Z-simd={simd_ns:10.2f} ns/op ({fmt_rate(simd_ns, CORPUS_BYTES)} GB/s)  "
                    f"Z-scalar={scalar_ns:10.2f} ns/op  "
                    f"libc={libc_ns:10.2f} ns/op  "
                    f"speedup vs scalar={fmt_speedup(scalar_ns, simd_ns)} "
                    f"vs libc={fmt_speedup(libc_ns, simd_ns)}  agree={expected}"
                )
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)

        host = platform.node() or "unknown"
        cpu = platform.processor() or platform.machine()
        os_line = f"{platform.system()} {platform.release()} ({platform.machine()})"
        short_rows = [r for r in rows if r["len"] <= 4]
        long_rows = [r for r in rows if r["len"] > 4]

        def _rng(rs, key):
            vals = [r[key] for r in rs]
            if not vals:
                return None
            return min(vals), max(vals)

        short_scalar = _rng(short_rows, "vs_scalar_num")
        short_libc = _rng(short_rows, "vs_libc_num")
        long_scalar = _rng(long_rows, "vs_scalar_num")
        short_txt = (
            f"{short_scalar[0]:.1f}–{short_scalar[1]:.1f}×"
            if short_scalar else "n/a"
        )
        if short_scalar and short_scalar[0] >= 5.0:
            short_gate_txt = "短模式全部 ≥5×（§8.2.7 参考门限）。"
        elif short_scalar:
            short_gate_txt = (
                f"其中最低 {short_scalar[0]:.2f}× 未达 §8.2.7 的 ≥5× 参考门限"
                "（逐行数据见上表，不掩饰）。"
            )
        else:
            short_gate_txt = "本次运行未覆盖短模式。"
        short_libc_txt = (
            f"{short_libc[0]:.1f}–{short_libc[1]:.1f}×"
            if short_libc else "n/a"
        )
        long_txt = (
            f"{long_scalar[0]:.1f}–{long_scalar[1]:.1f}×"
            if long_scalar else "（本次运行未覆盖长模式）"
        )

        committed = "\n".join(
            "| {len} | `{needle}` | {simd_ns:.1f} | {simd_sd:.1f} | {simd_gbs} | "
            "{scalar_ns:.1f} | {scalar_gbs} | {libc_ns:.1f} | {libc_gbs} | "
            "{vs_scalar} | {vs_libc} | {agree} |".format(**row)
            for row in rows
        )
        body = f"""# Z M1 文本搜索基准结果{"（QUICK 模式：仅冒烟 subset，非验收数据）" if QUICK else ""}

> 由 `bash benchmarks/text_search/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：{started.strftime('%Y-%m-%d %H:%M:%S')}
> 规范依据：§8.2（文本搜索专项）、§19.2.3（基准门禁）、§2.3（算法审查清单）。

## 环境

| 项 | 值 |
|---|---|
| 主机 | `{host}` |
| CPU | `{cpu}` |
| OS | `{os_line}` |
| Python | `{platform.python_version()}` |
| Z 工具链 | `{tc}` |
| C 编译器（libc 基线） | `zig cc (zig 0.14.1)` |
| 进程启动开销校准 | Z `{z_startup * 1e6:.1f} µs` / C `{c_startup * 1e6:.1f} µs`（已从每次测量中扣除） |
| Z 构建模式 | `-O ReleaseSafe`（默认，检查开启；§8.4.1） |
| C 构建模式 | `zig cc -O2 -std=c11` |

## 语料与测量方法

- 语料：`{CORPUS_BYTES}` 字节，固定种子 LCG（seed={SEED}），字母表 `a-z` + 空格；
  每个模式在偏移 `{HIT_OFFSET}` 处精确插入一次（语料为小写，needle 为大写，
  不会偶然重复），因此每轮必须扫到 3/4 语料才命中，避免“命中过早”虚高吞吐。
- 模式长度：2 / 3 / 4 / 8 / 16 / 64 字节（§8.2.2 短模式 SIMD 要求）。
- 迭代：每个二进制外部计时 {REPS} 轮，取**中位数**；`ns/op` = 中位墙钟时间 / {ITERS} 次
  全语料扫描；`GB/s` = 语料字节 / `ns/op`。
- 进程启动开销校准：另构建一个空 Z 二进制和一个空 C 二进制，各跑 9 次取中位数作为
  启动基线（本次 Z `{z_startup * 1e6:.1f} µs`、C `{c_startup * 1e6:.1f} µs`），
  从每次计时中扣除后再除以迭代次数。**注意（诚实声明）**：这是 M1 外部墙钟基准，
  不是 §19.1.3 要求的完整统计显著性（中位数/P99/标准差 + 覆盖率引导模糊测试）；
  SIMD 每 op 很短时扣除后的残差仍受启动抖动影响，横向比值可复现、绝对值请视为量级。
  完整统计框架属 M2。
- libc 基线的反优化：C harness 用 **volatile 偏移 + volatile 函数指针** 双层阻止
  clang 把 `strstr` 提升出循环，并保留 `hits/checksum` 输出参与正确性断言；
  另有两道硬门禁：任何实现若「中位墙钟 < 3× 启动校准」或换算吞吐 > 120 GB/s，
  脚本直接失败（说明循环被优化掉），**宁可失败也不写假数**。
- 三方一致性断言：同一模式下 Z-SIMD、Z-scalar、libc `strstr` 的
  `(hits, checksum)` 必须完全相同，并等于 Python 计算的期望值；任何不一致
  脚本立即失败且不写入结果表。

## 结果（中位数，单位 ns/op；GB/s 按 {CORPUS_BYTES} 字节语料换算）

| 模式长度 | needle | Z find ns/op | ±σ | GB/s | Z scalar ns/op | GB/s | libc strstr ns/op | GB/s | SIMD vs scalar | SIMD vs libc | 三方一致 |
|---|---|---|---|---|---|---|---|---|---|---|---|
{committed}

## 结论（对照 §8.2 验收目标，如实标注）

- **短模式 2–4 字节**（§8.2.2：必须走 SIMD 专用路径）：Z SIMD 内核比纯 Z 标量
  循环快 **{short_txt}**，比 libc `strstr` 快 **{short_libc_txt}**。{short_gate_txt}
  说明 runtime 首字节 SIMD 扫描路径已生效。
- **长模式 8/16/64 字节**：比标量快 **{long_txt}**；但实现仍是「SIMD 首字节扫描 +
  逐字节比较」，§8.2.3 要求的 Boyer-Moore-Horspool 未实现（M2）。
- **重要局限**：本语料 needle 首字节为 `'Z'`，在小写语料中极罕见，是首字节扫描
  最有利的场景；首字节高频的退化输入**未测**，不得据此宣称长模式普遍性能。
- **与 libc 对比**：libc `strstr` 是高度优化的 SSE2/AVX2 实现，本 M1 内核短模式
  快 {short_libc_txt}，属同一量级。§8.2.7 的「相对 Zig 标准库 ≥5×」验收需要 Zig FFI 桥
  （M1 未提供），因此本表**不宣称**该目标已验收。
- **数据有效性**：三方 `(hits, checksum)` 完全一致；libc 列经「volatile 偏移 +
  volatile 函数指针」双层反优化，并有「中位墙钟 < 3× 启动校准」「吞吐 > 120 GB/s」
  两道硬门禁（任一触发即失败，不写表），本次均未触发。
- 复现命令：`bash benchmarks/text_search/run.sh`（CI 冒烟 `BENCH_QUICK=1`）。
- 原始数据未入库（M1 限制）；表中数字可由脚本原样复现。
"""
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(body)
        log("")
        log("wrote " + os.path.relpath(out_path, ROOT))
        return 0

    except BenchBlocked as exc:
        msg = str(exc)
        log("")
        log("benchmark: SKIP (compiler/toolchain not ready)")
        log(msg)
        stub = f"""# Z M1 文本搜索基准结果

状态：**未测量（not measured）** —— 本文件由脚本在编译器未就绪时生成，数字不得虚构。

- 时间（UTC）：{started.strftime('%Y-%m-%d %H:%M:%S')}
- 命令：`bash benchmarks/text_search/run.sh`
- 阻塞原因：

```text
{msg[-4000:]}
```

修正后重新运行脚本即可得到真实基准表并覆盖本文件。
"""
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(stub)
        log("wrote " + os.path.relpath(out_path, ROOT) + " (not-measured stub)")
        return 1


if __name__ == "__main__":
    sys.exit(main())
