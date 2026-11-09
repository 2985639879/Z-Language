# RFC-0054: std.mock — 显式注册的 mock 框架（§19.1）

- 状态：**已实现（M3-37，2026-11-08）**
- 关联规范：§19.1（测试框架/mock 支持）
- 前置：RFC-0013（测试断言/属性测试）

## 1. 模型（显式注册，无运行时反射）

Z 无运行时反射/自动 mock 生成，因此采用**显式注册**模型：

```z
let mid = mock_register("lookup");
mock_expect(mid, 7, 42);      // 第 1 次调用 arg=7 → 42
mock_expect(mid, 8, 43);      // 第 2 次调用 arg=8 → 43
let v = mock_call(mid, 7);    // → 42（FIFO 消费）
if (!mock_verify(mid)) { ... }  // 期望全消费且次数匹配
mock_reset();
```

- `mock_register(name) -> i32`：按名字幂等注册，返回 id（0..7）；满/失败 → -1。
- `mock_expect(id, arg, ret) -> bool`：FIFO 期望，每 mock 容量 **16**。
- `mock_call(id, arg) -> i64`：按 FIFO 消费；参数不匹配/无期望/越界 → 置 `failed` 并返回
  `MOCK_FAIL_SENTINEL`（-1234567890123456789）。
- `mock_call_count(id) -> usize`、`mock_verify(id) -> bool`（无失败 且 call_count == expect_count）、
  `mock_reset()`。
- 状态存于运行时静态槽 **6**（`zrt_static_slot_get/set`）指向堆上 `MockState`（最多 8 个 mock）。
- 替代真实函数：业务代码用显式分支 `if (mock_id >= 0) { mock_call(...) } else { real(...) }`
  （文档示例，e2e 已示范）。

## 2. std.test 集成

- `test_expect_mock_verified(id, msg)`：断言 mock 全部期望已消费且次数匹配。
- `test_expect_mock_calls(id, n, msg)`：断言调用次数。
- 与 `z test --filter mock` 组合可用；`std.mock` 不 import `std.test`（避免 import 循环）。

## 3. 证据

- `./z test std/mock.z` → **8 passed**（注册幂等/FIFO 顺序/参数不匹配/无期望调用/未消费期望/
  reset/多 mock 隔离/容量 16）。
- `tests/testing/mock_basic.z`：mock 替代 `real_lookup`（mock 返回 42/43，真实实现返回 9000），
  `test_expect_mock_calls(2)` + `test_expect_mock_verified` → 输出 `mock_basic ok`。
- `tests/testing/mock_mismatch.z`：错误参数 → sentinel + `test_expect_mock_verified` 失败 →
  exit 1（stderr `expected to fail: mock had a mismatch`）。
- `tests/testing/run.sh` → **17/17**（新增 p/q 两项）。

## 4. 限制（M4）

无运行时反射/自动 mock 生成（须显式注册与手写分支）；仅 `i64` 参数/返回值（无多参数/字符串/
结构体期望）；无调用顺序跨 mock 约束、无参数历史记录；非线程安全（测试单线程）；每 mock 16 条
期望、最多 8 个 mock。

## 5. 门禁

- `zig build test` rc=0；run.sh **40/40 + 69/69**；tests/testing **17/17**；fmt **234 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 47 文件 0 error/23 warning。
