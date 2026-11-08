# RFC-0036: comptime 引用外层 const + f64/char 错误 payload + std.refcount Arc 原语

- 状态：**已实现（M3-19，2026-11-08）**
- 关联规范：§5.3（comptime 求值）、§6.1.5（错误 payload）、§4.1（引用计数）
- 前置：RFC-0004（comptime 块）、RFC-0003（错误 payload）、RFC-0014（标准库）

## 1. comptime 引用外层标量 const（checker）

- comptime 块内标识符解析顺序：comptime 局部 → 同一函数/模块可见的**标量 `const`**（int/bool，
  由 checker 常量表提供值）→ 其余报 **E0512**。
- 示例：`const N: usize = 3; const M = comptime { N * 2 };` → M=6；引用 `let`/函数参数/非常量 →
  E0512「identifier is not compile-time constant」。
- 限制：仅标量 const；前向引用按“已定义”语义（未定义时 E0512/E0201）；const 值需可编译期折叠。

## 2. 错误 payload 扩展 f64/char（checker；codegen 不变）

- payload ABI 集合 = i32/i64/u32/u64/usize/bool/str/**f64/char**（f64 8B、char 1B 均写入 16B 槽；
  codegen 按 `sizeof(T)` memcpy，无需改动）；聚合/其他类型仍 E0606。
- 证据：e2e `tests/cases/error_payload_ext.z`（`error.ratio(1.5)` → match `.ratio(r)` 比较 → 1；
  `error.letter('x')` → match `.letter(c)` 打印 x → 2）。

## 3. std.refcount 原子引用计数原语（std/refcount.z，新）

- `Arc<T>` 句柄（`count/data/retain/release/clone_handle`）；`arc_new<T>(value, ctx, drop_cb,
  has_drop) -> ArcError!Arc<T>`；模块级 `arc_retain/arc_release/arc_count/arc_data`；跨线程/FFI 句柄
  运输 `arc_raw/arc_from_raw`（unsafe 契约文档化）。
- 原子计数用 `std.sync.AtomicI32`（runtime SeqCst）；归零执行 drop 回调 + `@free`；
  release 对 ≤0 计数做最佳努力 double-release 防护；drop 回调在最后 release 线程执行。
- 文档明确：**std 层原语**，语言级 `shared`/Send/Sync 自动语义未实现（M4）；无 Weak/环回收/自动 drop。
- 证据：自测 **6**（new/count/data、retain/release、clone_handle、无回调、并发 spawn 2×1000
  retain/release 归零、指针稳定）；stdlib_extra **74/74**（+5：count/retain/drop 回调/并发）。

## 4. 门禁

- `zig build test` rc=0（1545）；run.sh **34/34 + 59/59**；专项 e2e 全绿（stdlib_extra 74、
  testing 15、http 40×3、fastcgi 12、otlp 21、observability 18×3 等）；fmt **207 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 43 文件 0 error/18 warning。
