# Z 算法注册表（`std/algorithms`）

> 规范依据：`language-spec/Z-Language-Spec-v8.0.md` §2.5（新算法必须注册；替换算法必须
> 更新本表并跑全量基准）与 §2.3（算法审查清单）。
> 负责人（owner）：stdlib。基准目录：`benchmarks/`。
> **状态列如实标注**，不得把未跑通的能力写成已验证：
> `implemented` = 已落地且有测试/基准；`implemented-unverified` = 代码已写但
> M1 工具链限制导致无法被 Z 代码调用或未跑基准；`not-measured` = 尚未测得数字。

## M1 已实现算法

| 名称 | 入口 | 时间复杂度 | 最坏情况 | 空间 | 分配 | 基准链接 | 替代方案 | 状态 | owner |
|---|---|---|---|---|---|---|---|---|---|
| SIMD 子串搜索（短模式） | `std.text.find` | 典型 O(n+m) | O(n·m)（退化输入） | O(1) | 无 | `benchmarks/text_search/results.md` | Boyer-Moore-Horspool（长模式） | implemented（实测 5.1–18.8× vs 标量，见基准表） | stdlib |
| 运行时朴素子串搜索（差分参考） | `std.text.find_naive` | O(n·m) | O(n·m) | O(1) | 无 | 同上（三方一致性断言） | 同上 | implemented | stdlib |
| 纯 Z 标量参考搜索 | `std.text.find_scalar` | O(n·m) | O(n·m) | O(1) | 无 | 同上 | SIMD 内核 | implemented（#[test] 差分） | stdlib |
| 带起点子串搜索 | `std.text.find_from` | O(n·m) | O(n·m) | O(1) | 无 | — | runtime `zrt_str_find_from`（M2 接线） | implemented（#[test]） | stdlib |
| 前缀/后缀判定 | `std.text.starts_with` / `ends_with` | O(m) | O(m) | O(1) | 无 | — | memcmp/SSE 比较（M2） | implemented（#[test] + e2e） | stdlib |
| 字节串相等 | `std.text.eql` | O(n) | O(n) | O(1) | 无 | — | memcmp（M2） | implemented（#[test]） | stdlib |
| 字节计数 | `std.text.count_byte` | O(n) | O(n) | O(1) | 无 | — | SIMD popcount 扫描（M2） | implemented（#[test] + e2e） | stdlib |
| ASCII 字节折叠 | `std.text.ascii_lower_byte` / `ascii_upper_byte` | O(1) | O(1) | O(1) | 无 | — | Unicode 折叠（M2，显式 API） | implemented（#[test] + e2e） | stdlib |
| 插入排序（小数组） | `std.sort.insertion_sort` | O(n²)，n≤32 | O(n²)（n≤32 有界） | O(1) | 无 | — | 排序网络（M3） | implemented（e2e：`tests/cases/stdlib_api.z` 用 `xs[0..]` 调用验证） | stdlib |
| 二叉堆排序 | `std.sort.heap_sort` | O(n log n) | O(n log n) | O(1) | 无 | — | pdqsort / 归并排序（M2） | implemented（e2e：`tests/cases/stdlib_api.z` 用 `xs[0..]` 调用验证） | stdlib |
| 排序入口（自适应选择） | `std.sort.sort_i32` | n≤32 O(n²)，否则 O(n log n) | O(n log n) | O(1) | 无 | — | 同上 | implemented（e2e：`tests/cases/stdlib_api.z` 用 `xs[0..]` 调用验证） | stdlib |
| 有序性判定 | `std.sort.is_sorted` | O(n) | O(n) | O(1) | 无 | — | — | implemented（e2e：`tests/cases/stdlib_api.z` 用 `xs[0..]` 调用验证） | stdlib |
| Arena bump 分配 | `std.mem.Arena.alloc` | O(1) 摊销 | 空间不足返回 `error.arena_out_of_memory` | O(1) | 一次 `@alloc` | — | 空闲链表 / 对象池（M2） | implemented（`z test std` 覆盖）；`arena_init` 使用具体错误集 `AllocError!Arena`（RFC-0002 示范） | stdlib |
| 16 字节对齐上取整 | `std.mem.align_up` | O(1) | O(1) | O(1) | 无 | — | — | implemented（#[test] + e2e） | stdlib |
| 堆分配包装 | `std.mem.heap_alloc` / `heap_free` | O(1) | 分配失败返回错误 | O(1) | 一次 | — | Arena / 对象池 | implemented（e2e + unsafe 指针校验） | stdlib |
| 整数区间限制 | `std.core.clamp_i32` / `clamp_i64` / `clamp_f64` | O(1) | O(1) | O(1) | 无 | — | — | implemented（e2e） | stdlib |
| 整数 min/max/abs | `std.core.min_*` / `max_*` / `abs_*` | O(1) | 溢出检查开启（`abs` 需避开最小值） | O(1) | 无 | — | — | implemented（e2e） | stdlib |

## M1 已知限制（影响算法验收）

1. ~~数组→切片转换未实现~~ → **已修复**（2026-11-06 集成验证）：`xs[0..]` 切片
   与 `[N]T` → `[]T` 传参可用，`tests/cases/stdlib_api.z` 直接调用
   `std.sort.sort_i32(xs[0..])` 并产出确定性输出。
2. ~~跨模块 class 方法分派未打通~~ → **已修复**（2026-11-06 集成验证）：
   非 std 模块可调用 `mem.Arena` 的 `capacity/alloc/used_bytes/reset/deinit`，
   由 `tests/cases/stdlib_api.z` 端到端覆盖。
3. **长模式（≥16 字节）尚未用 Boyer-Moore-Horspool**（§8.2.3）：当前仍为 SIMD
   首字节扫描 + 逐字节比较，属 WIP，基准表已标注。
4. **与 Zig `std.mem.indexOf` 的对比**（§8.2.7 验收目标）需要 Zig FFI 桥，M1 未提供；
   基准以 libc `strstr` 作为外部基线，并在 `benchmarks/text_search/results.md` 说明。

## 差分测试与模糊测试接入（§8.2.6 / §19.1.3）

- 子串搜索差分：`std.text.find`（SIMD）、`std.text.find_naive`（runtime 朴素）、
  `std.text.find_scalar`（纯 Z）三方必须给出相同命中位置：
  `std/text.z` 的 `#[test] test_find_agrees_with_scalar`（`z test std`）覆盖边界用例；
  `benchmarks/text_search/run.sh` 每次运行都对 6 个模式做三方 `(hits, checksum)` 断言，
  任何不一致立即失败且不写基准表。
- 基准语料由 `benchmarks/text_search/run.sh` 用固定种子（LCG, seed=20260101）
  确定性生成，模式长度覆盖 2/3/4/8/16/64 字节（§8.2.2 / §8.2.7）。
- 模糊测试（`#[fuzz]`）与 `#[diff_test]` 标注属于 M2 测试框架，M1 未接入，
  不得宣称已覆盖。

## 未注册但被 M1 使用的非算法热点说明

- `std.io.*`：纯 I/O 包装，无算法选择（§2.4 例外：非热点管理面代码）。
- `std.core.min/max/abs/clamp`：O(1) 原语（已注册一行，无替代算法）。
- `std.mem.align_up`：O(1) 位运算替代方案（`(n + a - 1) & ~(a-1)`）未采用，
  因为 M1 语义检查要求取模形式更易审查；n 为任意 usize，取模实现无溢出风险。
