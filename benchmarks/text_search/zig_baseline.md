# Z SIMD vs Zig std 文本搜索基线（§8.2.7）

> 由 `bash benchmarks/text_search/run_zig_baseline.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-08 05:45:23
> 规范依据：§8.2（文本搜索专项，§8.2.7 验收目标）、§19.2.3（基准）。

## 环境

| 项 | 值 |
|---|---|
| 主机 | `ecsEBPLW` |
| OS | `Linux 6.12.90+deb13-amd64 (x86_64)` |
| Zig（基线） | `0.14.1`（锁定 0.14.1） |
| Z 工具链 | `z 0.1.0 (edition z2026, toolchain Zig 0.14.1)` |
| Zig 基线构建 | `zig build-exe -O ReleaseFast`（另附 ReleaseSafe 对照列） |
| Z SIMD 构建 | `./z build -O ReleaseSafe`（默认检查开启，§8.4.1） |
| 语料 | 262144 B，LCG seed=20260101，命中点 196608（3/4），needle 2/3/4/8/16/64 B |
| 迭代 | 每二进制 8000 次全语料扫描；每配置外部计时 5 轮取中位数（扣除空程序启动校准） |

## 方法

- Zig 侧：`std.mem.indexOfPos(u8, corpus, off, needle)`，每轮从 `off = k & 7` 起扫（变化起点防循环外提），逐轮断言命中偏移 == 196608 并累加 hits/checksum。
- Z 侧：官方模板 `bench_template.z.in` 的 `text.find`（runtime SIMD 内核），同语料/同 needle/同迭代数；外部墙钟中位数扣除空程序启动校准，`(hits, checksum)` 三方一致。
- `ns/op` = 一次全语料扫描的中位时间；`GB/s` = 262144 / ns_per_op（bytes/ns = GB/s）。
- 计时为单机外部墙钟（扣除启动），不是 §19.1.3 的完整统计框架；绝对值请视为量级，倍数为同机相对值。

## 结果（中位数；Z SIMD vs Zig std）

| 模式 | needle | Zig std RF ns/op | GB/s | Zig std RS ns/op | GB/s | Z SIMD ns/op | GB/s | Z/Zig-RF | Z/Zig-RS |
|---|---|---|---|---|---|---|---|---|---|
| 2 | `ZQ` | 136967.7 | 1.91 | 135196.7 | 1.94 | 11629.1 | 22.54 | **11.78x** | 11.63x |
| 3 | `ZQX` | 132049.9 | 1.99 | 134828.2 | 1.94 | 11446.5 | 22.90 | **11.54x** | 11.78x |
| 4 | `ZQXJ` | 142667.5 | 1.84 | 141594.1 | 1.85 | 11791.0 | 22.23 | **12.10x** | 12.01x |
| 8 | `ZQXJKVBP` | 108621.3 | 2.41 | 115502.4 | 2.27 | 11659.5 | 22.48 | **9.32x** | 9.91x |
| 16 | `ZQXJKVBPYZQXJKVB` | 55488.7 | 4.72 | 58434.5 | 4.49 | 11940.9 | 21.95 | **4.65x** | 4.89x |
| 64 | `ZQXJKVBPYZQXJKVBPYZQXJKVBPYZQXJKVBPYZQXJKVBPYZQXJKVBPYZQXJKVBPYZ` | 18550.3 | 14.13 | 19446.3 | 13.48 | 12070.4 | 21.72 | **1.54x** | 1.61x |

## 判定（§8.2.7：短模式 2–4B ≥5×，优化目标 10–20×）

- 短模式（2/3/4 B）Z SIMD / Zig std（ReleaseFast）：**11.54–12.10×**；Zig std ReleaseSafe 对照：11.63–12.01×。
- **达标（含优化目标）**：短模式 2–4B 相对 Zig std（ReleaseFast）全部 ≥10×，落在 §8.2.7 10–20× 优化区间。
- 长模式（8/16/64 B）仅作参考，不计入 §8.2.7：Z SIMD 相对 Zig std 为 8B 9.32x, 16B 4.65x, 64B 1.54x（RF）。

## 诚实局限

1. **构建模式不完全对等**：Z 用 `-O ReleaseSafe`（§8.4.1 要求检查开启），Zig 主列用任务指定的 `-O ReleaseFast`；为便于判断，表里另给 Zig `ReleaseSafe` 对照列。两种比较都显示 Z SIMD 在短模式上的相对倍数。
2. **语料与 needle 偏向首字节扫描**：needle 首字节为 `'Z'`，在小写语料中极罕见 ——这是 SIMD 首字节扫描（以及 Zig 朴素循环的首字节比较）最有利的场景；首字节高频的退化输入未测，不能据此宣称所有输入上都有同样倍数。
3. Zig std 的短模式（len>1）走 `indexOfPos` 的线性比较路径，本机实测约 1.8–2.0 GB/s（RF），与 §8.2.2 所述「约 2.2 GB/s」同量级。
4. 单机、loopback 无关；外部墙钟减启动校准，绝对值受进程/调度噪声影响；本脚本**不设 CI 门禁**（门禁在 benchmarks/alloc），结论按上表数据可复现。
5. 复现：`bash benchmarks/text_search/run_zig_baseline.sh`；不改动 `results.md` / `run.sh`（原 Z 基准独立运行）。
