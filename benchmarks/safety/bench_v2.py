#!/usr/bin/env python3
"""§8.4 measurement methodology v2: safe Z vs handwritten C baseline (task-66).

For each of the 6 kernels:
  1. `./z build --emit-c --keep-c` -> generated C (with always-on checks);
  2. compile three variants with IDENTICAL zig cc flags
     (`-std=c11 -O2 -pthread -static -falign-functions=32 -falign-loops=32` + same
     runtime object built WITHOUT `-DZRT_ABLATE_CHECKS`):
       safe       = generated C (checks ON, product mode)
       ablated    = generated C + -DZRT_ABLATE_CHECKS (research-only)
       handwritten= kernels/c/<name>.c (functionally equivalent, no checks)
  3. calibrate ITERS to ~600ms/run, then interleave 11 rounds (median ns/op);
  4. hard-check that all three variants print the same checksum;
  5. record --stats emitted/eliminated + actual check calls in generated C;
  6. record layout evidence (z_main/main symbol addresses & 32-byte alignment).

Writes a "方法学 v2" section into benchmarks/safety/results.md and §8 into
docs/safety-checks.md (previous v2 sections are replaced; older M2-14 sections are
kept untouched). Exit 0 on success; nonzero if builds/checksum checks fail.

Usage: bash benchmarks/safety/run.sh            # full (writes results/docs)
       BENCH_QUICK=1 bash benchmarks/safety/run.sh  # smoke, no file writes
"""

import os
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
C_DIR = os.path.join(KERNELS_DIR, "c")
RESULTS_PATH = os.path.join(SAFETY_DIR, "results.md")
DOCS_PATH = os.path.join(ROOT, "docs", "safety-checks.md")

QUICK = os.environ.get("BENCH_QUICK") == "1" or "--quick" in sys.argv[1:]
TARGET_NS = 100_000_000 if QUICK else 600_000_000
REPS = 3 if QUICK else 11
CAL_ITERS = 1000
MIN_ITERS = 100
MAX_ITERS = 50_000_000
TIMEOUT = 900
CC = "zig"
CFLAGS = ["-std=c11", "-O2", "-pthread", "-falign-functions=32", "-falign-loops=32"]

KERNELS = [
    ("k_array_sum", "[]i32 数组遍历求和", False),
    ("k_matrix", "[16][16]i32 嵌套循环", False),
    ("k_string_scan", "str 字节扫描计数（热点）", True),
    ("k_sort", "[64]i32 插入排序（逆序最坏）", False),
    ("k_struct_loop", "struct 数组字段读改写", False),
    ("k_sieve", "[512]bool 埃氏筛", False),
]

CHECK_RE = re.compile(r"checks:\s*emitted=(\d+)\s+eliminated=(\d+)\s+\(iter=(\d+),const=(\d+),merge=(\d+),dup=(\d+)\)")
CLINES_RE = re.compile(r"C lines:\s*(\d+)")
CHECK_CALL_RE = re.compile(r"\bzrt_check_[a-z_]+\b")


def log(msg):
    print(msg, flush=True)


def sh(argv, timeout=TIMEOUT, what=""):
    try:
        return subprocess.run(argv, cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"{what}: timeout after {timeout}s") from exc


def must(argv, what, timeout=TIMEOUT):
    p = sh(argv, timeout, what)
    if p.returncode != 0:
        raise RuntimeError(f"{what} failed (rc={p.returncode}):\n{p.stdout[-3000:]}\n{p.stderr[-3000:]}")
    return p


def zig_cc(args, what):
    return must([CC, "cc"] + args, what)


def render_kernel(name, iters):
    src = os.path.join(KERNELS_DIR, name + ".z.in")
    with open(src, encoding="utf-8") as f:
        text = f.read().replace("@ITERS@", str(iters))
    out = os.path.join(TMP, name + ".z")
    with open(out, "w", encoding="utf-8") as f:
        f.write(text)
    return out


def run_binary(binary, timeout=TIMEOUT):
    t0 = time.perf_counter()
    p = sh([binary], timeout, "run")
    dt = time.perf_counter() - t0
    if p.returncode != 0:
        raise RuntimeError(f"binary {binary} failed rc={p.returncode}: {p.stderr[-1000:]}")
    return dt, p.stdout


def emit_c(src, stem):
    binp = os.path.join(TMP, stem)
    p = must(["./z", "build", src, "-o", binp, "--emit-c", "--keep-c"], f"emit-c {stem}")
    m = re.search(r"^C:\s*(\S+)$", p.stdout, re.M)
    if not m:
        raise RuntimeError(f"emit-c {stem}: no 'C:' path in output:\n{p.stdout[-1000:]}")
    cpath = os.path.join(ROOT, m.group(1))
    if not os.path.isfile(cpath):
        raise RuntimeError(f"emit-c {stem}: generated C missing: {cpath}")
    kept = os.path.join(TMP, stem + ".c")
    shutil.copyfile(cpath, kept)
    return kept


def stats_build(src, stem):
    binp = os.path.join(TMP, stem + ".statsbin")
    p = must(["./z", "build", src, "-o", binp, "--stats"], f"stats {stem}")
    m = CHECK_RE.search(p.stdout + p.stderr)
    c = CLINES_RE.search(p.stdout + p.stderr)
    if not m:
        raise RuntimeError(f"stats {stem}: no checks line")
    return {
        "emitted": int(m.group(1)),
        "eliminated": int(m.group(2)),
        "iter": int(m.group(3)),
        "const": int(m.group(4)),
        "merge": int(m.group(5)),
        "dup": int(m.group(6)),
        "c_lines": int(c.group(1)) if c else None,
    }


def compile_variant(src_c, out, runtime_obj, extra=None):
    args = CFLAGS + ["-I", "runtime"] + (extra or []) + [c_flags_src(src_c), runtime_obj, "-static", "-o", out]
    # zig cc needs -c inputs/objects and one output; put source before objects.
    zig_cc(args, f"cc {os.path.basename(out)}")


def c_flags_src(path):
    return os.path.abspath(path)


def nm_addr(binary, symbol):
    p = sh(["nm", binary], 120, "nm")
    if p.returncode != 0:
        return None
    for line in p.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[2] == symbol:
            return int(parts[0], 16)
    return None


def measure_triple(variants, iters, startup_ns):
    outs = {}
    samples = {k: [] for k in variants}
    order = list(variants.keys())
    for rep in range(REPS):
        rot = rep % len(order)
        seq = order[rot:] + order[:rot]
        for key in seq:
            dt, out = run_binary(variants[key])
            samples[key].append(dt)
            outs[key] = out
    if len({v.strip() for v in outs.values()}) != 1:
        raise RuntimeError("checksum mismatch across variants: " + repr({k: v[:80] for k, v in outs.items()}))
    ns = {}
    for key, vals in samples.items():
        adjusted = [v - startup_ns for v in vals]
        ns[key] = statistics.median(adjusted) / iters * 1e9
    return ns, list(outs.values())[0], samples


def strip_section(text, marker):
    idx = text.find(marker)
    if idx < 0:
        return text
    return text[:idx].rstrip() + "\n"


def pct(new, base):
    return (new - base) / base * 100.0


def fmt_pct(v):
    return f"{v:+.2f}%"



SECTION_TMPL = """
---

## M2-18 方法学 v3：锚点等价修复后（safe Z vs 手写 C，task-70，@DATE@ UTC）

> 由 `bash benchmarks/safety/run.sh` 生成；**不要手工编辑数字**。本小节保留 M2-14/复核/
> v2（task-66）/M2-17 历史小节（上文），不改变其结论。**M2-18 修复**：此前手写 C 基线的
> 反折叠锚点用 `volatile z_sink = z;`（廉价 store，会被 clang 更激进地展开/优化），与 Z
> 生成 C 的锚点 `if (z == x) { (void)(zrt_print((zstr){ "", 0 })); }`（外部函数调用）**不等价**，
> 导致 safe-vs-hand 差异混入循环展开差异。v3 把六个手写基线的锚点改为与 Z 完全同形的
> `zrt_print` 外部调用后重测，使 safe↔ablated 与 ablated↔hand 的差更干净地归因到检查开销。

### 方法

- 每个 kernel 三变体，**完全相同的 zig cc 旗标**：`@CFLAGS@`，同一个 runtime 对象
  （`runtime/zrt.c` 编译为 `zrt.o`，**不带** `-DZRT_ABLATE_CHECKS`），静态链接：
  - `safe`：`z build --emit-c --keep-c` 得到的 Z 生成 C（检查开启，产品模式）；
  - `ablated`：同一份 Z 生成 C + `-DZRT_ABLATE_CHECKS`（研究用基线，§8.4.4 禁止产品使用）；
  - `handwritten`：`kernels/c/<name>.c`（人工独立编写、功能等价、无安全检查；反折叠锚点与 Z
    生成 C **同形**：`(void)(zrt_print((zstr){ "", 0 }))`，M2-18 修复）。
- ITERS 自动校准到单轮 ~@TARGET@ms；三变体**交错执行** @REPS@ 轮取中位数；扣除
  进程启动校准（同旗标空 C 程序，15 次最小值 @STARTUP@ µs）。
- **硬校验**：三变体 checksum 必须完全一致，否则失败且不写结果表。
- 工具链 `@TOOL@`；主机 `@HOST@`；对齐旗标 `-falign-functions=32 -falign-loops=32`
  用于压低 M2-14 发现的布局噪声。

### 锚点等价修复（M2-18）

手写 C 基线由

```c
static volatile int32_t z_sink;
...
if (z == x) z_sink = z;              /* 旧（v2/M2-17）：store，clang 可展开 */
```

改为与 Z 生成 C 同形的外部函数调用（Z 侧原样）：

```c
if (z == x) { (void)(zrt_print((zstr){ (const uint8_t*)"", 0 })); }
```

这消除“手写基线因廉价锚点被更激进展开”的方法学偏差；checksum 仍三模式硬校验一致。

**前（M2-17 v2，volatile 锚点）→ 后（M2-18 v3，等形锚点）对照**（avg/worst/hotspot）：

| 指标 | 目标 | 前（M2-17 v2） | 后（v3 本次） | 结论 |
|---|---|---|---|---|
| 综合平均（safe vs hand） | ≤5% | +5.85% | @AVG@ | @VAVG@ |
| 最差 kernel（safe vs hand） | ≤8% | +20.33%（k_matrix） | @WORST@（@WORSTNAME@） | @VWORST@ |
| 热点 k_string_scan | ≤3% | +8.03% | @HOT@ | @VHOT@ |

（前值取自 `方法学 v2（M2-17）` 小节同机同 harness 的 11 轮数据；后值为下方本次三变体表。）

### 结果（三变体，ns/op）

| kernel | safe | ablated | handwritten C | safe vs hand | ablated vs hand | emitted/elim | C 中实际 check 调用 | checksum |
|---|---|---|---|---|---|---|---|---|
@TABLE@

**汇总（安全开销 = safe 相对手写 C，健康行）**：
- 综合平均：**@AVG@**（目标 ≤5% → **@VAVG@**）
- 最差 kernel：**@WORSTNAME@ @WORST@**（目标 ≤8% → **@VWORST@**）
- 热点 k_string_scan：**@HOT@**（目标 ≤3% → **@VHOT@**）

**归因（重要）**：safe 与 handwritten C 的差距主要来自 `runtime/zrt.h` 的**内联检查宏**：
生成 C 中可见 `zrt_check_index`（本表“实际 check 调用”列）以及热循环里的 checked 算术
helper（如 `zrt_add_u`/`zrt_sub_u`，编译期由宏决定是否退化为普通算术）；ablated 变体把这些
宏退化为无检查后，相对手写 C 平均仅 **@ABL@** —— 手写 C 基线与 Z 生成的“无检查 C”基本一致，
剩余差异是编译布局/实现细节的底噪，而 safe 的 @AVG@ 是真实检查开销（v2 对比的是两套独立
源码/独立函数，不存在 M2-14 中同源布局伪差异；M2-18 又进一步消除了锚点不等价偏差）。

### 布局证据（强制 32B 对齐后）

| kernel | safe z_main | ablated z_main | handwritten main | safe↔ablated 偏移 |
|---|---|---|---|---|
@LAYOUT@

- 括号内为地址 %32（`0` 表示 32 字节对齐）。强制 `-falign-functions=32` 后三变体函数起点
  均满足 32B 对齐；safe/ablated 的 `z_main` 地址偏移仍存在（见“偏移”列），但 v3 的关键对比
  **safe vs handwritten 是两套独立源码/独立函数**，布局证据用于解释残余抖动而非主要偏差来源。

### 复现

```bash
bash benchmarks/safety/run.sh                 # v3 完整测量（写 results.md「M2-18 方法学 v3」/§10）
BENCH_QUICK=1 bash benchmarks/safety/run.sh   # CI 冒烟（只打印，不改文件）
bash benchmarks/safety/run.sh --legacy        # 旧 v1 驱动（safe vs ablated）
```

### 限制（诚实）

- 仍是外部墙钟测量（含进程启动已扣除），不是指令级计数；跨机器/负载会有抖动，
  结论以同机重跑为准。
- 手写 C 按 Z kernel 语义人工编写，共享同一 runtime 对象/反折叠锚点；它代表“无检查的
  等价 C 实现”，但不声称是理论上最优 C。
- emitted/eliminated 是 codegen 消除 pass 的计数器（覆盖全部函数/路径）；`C 中实际 check 调用`
  为生成 C 中 `zrt_check_*` 文本计数（通常 5–6 处，多在热循环外；热循环内主要以内联 checked
  算术宏 `zrt_add_u`/`zrt_sub_u` 等形式出现，因此两列口径不同是预期现象，并列记录）。
- 覆盖仅 6 个 kernel；哈希表/序列化/并发队列仍缺（§8.4.5）。
"""

DOC_TMPL = """
## 10. M2-18 方法学 v3：手写 C 锚点等价修复（task-70，@DATE@ UTC）

**发现**：v2/M2-17 的 safe-vs-hand 差异混入了锚点不等价造成的循环展开差异——Z kernel 的
反折叠锚点是外部函数调用 `zrt_print("")`（`if (z == x) { (void)(zrt_print(...)); }`），而手写 C
基线用 `volatile z_sink = z;`（廉价 store）。matrix/string 的 +20.33%/+8.03% 中相当部分来自
clang 对廉价锚点的更激进展开，而非检查开销（safe↔ablated 仅 +2.5pp/+0.6pp 已提示）。

**修复**：六个 `benchmarks/safety/kernels/c/*.c` 的锚点改为与 Z 生成 C 同形：

```c
/* 旧 v2 */    static volatile int32_t z_sink;  ...  if (z == x) z_sink = z;
/* M2-18 v3 */ if (z == x) { (void)(zrt_print((zstr){ (const uint8_t*)"", 0 })); }
```

**修复后实测**（v3；同旗标/同 runtime 对象/交错 @REPS@ 轮/三模式 checksum 硬校验）：

| 指标 | 目标 | 前（M2-17 v2） | 后（M2-18 v3） | 结论 |
|---|---|---|---|---|
| 综合平均 safe vs hand | ≤5% | +5.85% | @AVG@ | **@VAVG@** |
| 最差 kernel safe vs hand | ≤8% | +20.33%（k_matrix） | @WORST@（@WORSTNAME@） | **@VWORST@** |
| 热点 k_string_scan | ≤3% | +8.03% | @HOT@ | **@VHOT@** |

三变体明细与布局证据见 `results.md`「M2-18 方法学 v3」；ablated vs hand 平均 @ABL@
（归因参考）。**历史小节 §8（v2 task-66）、§9（M2-17）及其数字保留不变**，v3 仅修正锚点后重测。

**限制**：外部墙钟测量；手写 C 为等价无检查实现（非理论最优）；锚点修复消除的是“锚点不等价”
这一项偏差，残余抖动仍需同机复跑判断；覆盖仍为 6 kernel（哈希/序列化/并发队列缺，§8.4.5）。
"""

def main():
    global TMP
    started = datetime.now(timezone.utc)
    log("== §8.4 methodology v2: safe Z vs handwritten C ==")
    log(f"quick={QUICK} target={TARGET_NS/1e6:.0f}ms reps={REPS} flags={' '.join(CFLAGS)}")
    tool = must(["./z", "version"], "z version").stdout.strip().splitlines()[0]
    log("toolchain: " + tool)
    TMP = tempfile.mkdtemp(prefix="z-safety-v2.")
    try:
        # one runtime object, compiled WITHOUT the ablation macro; shared by all variants
        runtime_obj = os.path.join(TMP, "zrt.o")
        zig_cc(CFLAGS + ["-I", "runtime", "-c", "runtime/zrt.c", "-o", runtime_obj], "compile runtime object")
        # startup calibration binary (same flags & runtime object)
        empty_c = os.path.join(TMP, "empty.c")
        with open(empty_c, "w") as f:
            f.write("int main(void){return 0;}\n")
        empty_bin = os.path.join(TMP, "empty")
        zig_cc(CFLAGS + ["-I", "runtime", empty_c, runtime_obj, "-static", "-o", empty_bin], "compile empty")
        startup_samples = []
        for _ in range(15):
            dt, _out = run_binary(empty_bin)
            startup_samples.append(dt)
        startup_ns = min(startup_samples)
        log(f"startup calibration: {startup_ns*1e6:.1f} us (min of 15)")

        rows = []
        for name, desc, hot in KERNELS:
            log(f"--- {name} ---")
            # calibration with a small ITERS using generated C
            src_cal = render_kernel(name, CAL_ITERS)
            c_cal = emit_c(src_cal, name + "_cal")
            stats_cal = stats_build(src_cal, name + "_cal")
            safe_cal = os.path.join(TMP, name + "_safe_cal")
            hand_cal = os.path.join(TMP, name + "_hand_cal")
            compile_variant(c_cal, safe_cal, runtime_obj)
            compile_variant(os.path.join(C_DIR, name + ".c"), hand_cal, runtime_obj, ["-DITERS=" + str(CAL_ITERS)])
            hand_dt, _ = run_binary(hand_cal)
            per_op = max(1.0, (hand_dt - startup_ns) / CAL_ITERS * 1e9)
            iters = int(TARGET_NS / per_op)
            iters = max(MIN_ITERS, min(MAX_ITERS, iters))

            src = render_kernel(name, iters)
            c_safe = emit_c(src, name)
            stats = stats_build(src, name)
            variants = {}
            for key, extra in (("safe", None), ("ablated", ["-DZRT_ABLATE_CHECKS"])):
                out = os.path.join(TMP, name + "_" + key)
                compile_variant(c_safe, out, runtime_obj, extra)
                variants[key] = out
            hand = os.path.join(TMP, name + "_hand")
            compile_variant(os.path.join(C_DIR, name + ".c"), hand, runtime_obj, ["-DITERS=" + str(iters)])
            variants["handwritten"] = hand

            ns, out, _samples = measure_triple(variants, iters, startup_ns)
            actual_checks = len(CHECK_CALL_RE.findall(open(c_safe, encoding="utf-8", errors="replace").read()))
            addrs = {k: nm_addr(v, "z_main" if k != "handwritten" else "main") for k, v in variants.items()}
            row = {
                "name": name,
                "desc": desc,
                "hot": hot,
                "iters": iters,
                "checksum": out.strip(),
                "safe_ns": ns["safe"],
                "abl_ns": ns["ablated"],
                "hand_ns": ns["handwritten"],
                "overhead": pct(ns["safe"], ns["handwritten"]),
                "abl_overhead": pct(ns["ablated"], ns["handwritten"]),
                "emitted": stats["emitted"],
                "eliminated": stats["eliminated"],
                "actual_checks": actual_checks,
                "c_lines": stats["c_lines"],
                "addrs": addrs,
            }
            rows.append(row)
            log(
                f"{name:<14} iters={iters:<9d} safe={row['safe_ns']:9.2f} ablated={row['abl_ns']:9.2f} "
                f"hand={row['hand_ns']:9.2f} ns/op  safe-vs-hand={fmt_pct(row['overhead']):>8}  "
                f"emitted/elim={stats['emitted']}/{stats['eliminated']} actualC={actual_checks} "
                f"addr safe={_hex(addrs['safe'])} ablated={_hex(addrs['ablated'])} hand={_hex(addrs['handwritten'])}"
            )

        healthy = [r for r in rows if r["overhead"] >= -5.0]
        avg = statistics.mean(r["overhead"] for r in healthy)
        worst = max(healthy, key=lambda r: r["overhead"])
        hot = next((r for r in rows if r["hot"]), None)
        hot_oh = hot["overhead"] if hot else None
        abl_avg = statistics.mean(r["abl_overhead"] for r in rows)
        verdict = lambda v, lim: ("达标" if v is not None and v <= lim else "未达标")
        log(
            f"SUMMARY safe-vs-handwritten: avg={fmt_pct(avg)} worst={worst['name']} {fmt_pct(worst['overhead'])} "
            f"hotspot={fmt_pct(hot_oh) if hot_oh is not None else 'n/a'} ablated-vs-hand avg={fmt_pct(abl_avg)}"
        )
        if QUICK:
            log(
                f"QUICK SMOKE ONLY (noisy: {REPS} reps x ~{TARGET_NS/1e6:.0f}ms): "
                f"avg={fmt_pct(avg)} worst={fmt_pct(worst['overhead'])} hotspot={fmt_pct(hot_oh) if hot_oh is not None else 'n/a'}"
                " -- 不作为 §8.4.2 结论；请跑完整模式"
            )
        else:
            log(f"THRESHOLDS: avg<=5% {verdict(avg,5.0)} | worst<=8% {verdict(worst['overhead'],8.0)} | hotspot<=3% {verdict(hot_oh,3.0)}")

        table = "\n".join(
            "| {name} | {safe:.1f} | {abl:.1f} | {hand:.1f} | {oh} | {aoh} | {em}/{el} | {ac} | {sum} |".format(
                name=r["name"], safe=r["safe_ns"], abl=r["abl_ns"], hand=r["hand_ns"],
                oh=fmt_pct(r["overhead"]), aoh=fmt_pct(r["abl_overhead"]),
                em=r["emitted"], el=r["eliminated"], ac=r["actual_checks"], sum=r["checksum"],
            )
            for r in rows
        )
        layout_rows = "\n".join(
            "| {name} | {s} ({sa}) | {a} ({aa}) | {h} ({ha}) | {d} |".format(
                name=r["name"], s=_hex(r["addrs"]["safe"]), sa=_align(r["addrs"]["safe"]),
                a=_hex(r["addrs"]["ablated"]), aa=_align(r["addrs"]["ablated"]),
                h=_hex(r["addrs"]["handwritten"]), ha=_align(r["addrs"]["handwritten"]),
                d=_hex(abs((r["addrs"]["safe"] or 0) - (r["addrs"]["ablated"] or 0))),
            )
            for r in rows
        )
        section = SECTION_TMPL
        for k, v in {
            "@TABLE@": table,
            "@LAYOUT@": layout_rows,
            "@TOOL@": tool,
            "@HOST@": os.uname().nodename,
            "@CFLAGS@": " ".join(CFLAGS),
            "@TARGET@": f"{TARGET_NS/1e6:.0f}",
            "@REPS@": str(REPS),
            "@STARTUP@": f"{startup_ns*1e6:.1f}",
            "@AVG@": fmt_pct(avg),
            "@WORSTNAME@": worst["name"],
            "@WORST@": fmt_pct(worst["overhead"]),
            "@HOT@": fmt_pct(hot_oh) if hot_oh is not None else "n/a",
            "@ABL@": fmt_pct(abl_avg),
            "@VAVG@": verdict(avg, 5.0),
            "@VWORST@": verdict(worst["overhead"], 8.0),
            "@VHOT@": verdict(hot_oh, 3.0),
            "@DATE@": started.strftime('%Y-%m-%d %H:%M:%S'),
        }.items():
            section = section.replace(k, v)
        if QUICK:
            log("quick mode: not writing results.md/docs")
            return 0

        # append/replace v3 section in results.md
        if os.path.isfile(RESULTS_PATH):
            with open(RESULTS_PATH, encoding="utf-8") as f:
                old = f.read()
            old = strip_section(old, "\n## M2-18 方法学 v3")
            if not old.endswith("\n"):
                old += "\n"
            with open(RESULTS_PATH, "w", encoding="utf-8") as f:
                f.write(old + section)
            log("updated " + os.path.relpath(RESULTS_PATH, ROOT))
        # append/replace §10 in docs/safety-checks.md
        doc_section = DOC_TMPL
        for k, v in {
            "@REPS@": str(REPS),
            "@AVG@": fmt_pct(avg),
            "@WORSTNAME@": worst["name"],
            "@WORST@": fmt_pct(worst["overhead"]),
            "@HOT@": fmt_pct(hot_oh) if hot_oh is not None else "n/a",
            "@ABL@": fmt_pct(abl_avg),
            "@VAVG@": verdict(avg, 5.0),
            "@VWORST@": verdict(worst["overhead"], 8.0),
            "@VHOT@": verdict(hot_oh, 3.0),
            "@DATE@": started.strftime('%Y-%m-%d %H:%M:%S'),
        }.items():
            doc_section = doc_section.replace(k, v)
        if os.path.isfile(DOCS_PATH):
            with open(DOCS_PATH, encoding="utf-8") as f:
                dold = f.read()
            dold = strip_section(dold, "\n## 10. M2-18 方法学 v3")
            if not dold.endswith("\n"):
                dold += "\n"
            with open(DOCS_PATH, "w", encoding="utf-8") as f:
                f.write(dold + doc_section)
            log("updated " + os.path.relpath(DOCS_PATH, ROOT))
        log("RESULT: PASS")
        return 0
    except Exception as exc:  # noqa: BLE001
        log(f"RESULT: FAIL/BLOCKED: {exc}")
        return 1
    finally:
        shutil.rmtree(TMP, ignore_errors=True)


def _hex(v):
    return "n/a" if v is None else f"0x{v:x}"


def _align(v):
    return "n/a" if v is None else str(v % 32)


if __name__ == "__main__":
    sys.exit(main())
