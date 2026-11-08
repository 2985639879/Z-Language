# M3-4 allocation benchmark results（§9.4）

> 由 `bash benchmarks/alloc/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-08 05:51:51
> 基线文件：`baseline.json`（`--update` 生成）；阈值：任一 phase 的 count/bytes 超过基线 ×1.10（整数下限）即回归。

## 环境

| 项 | 值 |
|---|---|
| 主机 | `ecsEBPLW` |
| OS | `Linux 6.12.90+deb13-amd64 (x86_64)` |
| Python | `3.13.5` |
| Z 工具链 | `z 0.1.0 (edition z2026, toolchain Zig 0.14.1)` |
| 构建模式 | `./z build -O ReleaseSafe` |
| 计数 API | `zrt_alloc_count()` / `zrt_alloc_bytes()`（16 字节对齐，free 不扣减） |
| 确定性检查 | 同一二进制连续运行 2 次，输出逐字节一致（通过） |

## 数据（@alloc 分配次数/字节）

| phase | baseline count | current count | baseline bytes | current bytes | 允许上限 count/bytes | 判定 |
|---|---|---|---|---|---|---|
| `vec_growth` | 9 | 9 | 8176 | 8176 | 9 / 8993 | ok |
| `json_parse` | 17 | 17 | 60896 | 60896 | 18 / 66985 | ok |
| `json_render` | 5 | 5 | 1984 | 1984 | 5 / 2182 | ok |
| `string_builder` | 10 | 10 | 16368 | 16368 | 11 / 18004 | ok |
| `http_buf` | 2 | 2 | 320 | 320 | 2 / 352 | ok |
| `total` | 43 | 43 | 87744 | 87744 | 47 / 96518 | ok |

## 判定

- **PASS**：所有 phase 的分配次数/字节都在基线 +10% 容差内，reference 输出（json_len=741, http_headers=4, body_bytes=22）一致。

## 覆盖路径与局限（诚实说明）

- 覆盖：`Vec<i32>` 倍增增长（4→1024）、`std.json` 解析/渲染（对象 + 200 元素数组）、`StringBuilder` 追加（16→~4 KiB，500 次 str/u64/byte）、`http_buf` Z 侧 HTTP 请求帧构造 + header 偏移解析（`sb_new` + `Vec<usize>`）。
- `zrt_alloc_bytes()` 是**分配体积**（累计、16 字节对齐后），不是 live/泄漏字节；`zrt_free()` 不扣减。计数只覆盖 Z `@alloc`/`zrt_realloc` 路径：runtime 内部 `malloc` 的 HTTP/WS per-connection 缓冲不计入；`http_buf` 是 Z 侧合成帧，不是真实 server 内部缓冲。
- `std.json` 当前不深释放（M2 已知限制），json 解析分配保留到进程退出；本基准只测分配次数，不做泄漏判定。
- 单机、ReleaseSafe；确定性输出用于门禁（不含时间/地址）。基线只在**有意的分配行为变化**后 `--update` 重生成。
- 复现：`bash benchmarks/alloc/run.sh`。
