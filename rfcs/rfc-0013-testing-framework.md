# RFC-0013: 测试框架扩展 — 属性/基准/过滤/断言库（§19.1）

- 状态：**已实现（M2-12，2026-11-06）**
- 关联规范：§19.1（测试框架：内建测试、断言、期望值、快照、属性测试、基准）、
  §19.2 门禁、§15.2 e2e
- 前置：现有 `#[test]` + `z test`（pipeline test_mode codegen 生成 main）

## 目标（M2-12 最小扩展）

1. **测试属性**（函数级，parser 已支持裸 ident 属性列表）：
   - `#[test]`：现有；
   - `#[should_panic]`：测试必须返回错误（`!void`/`!T`）才算通过；正常返回 → FAIL；
   - `#[ignore]`：跳过并计入 skipped（`skip <name>` 行），退出码不受影响；
   - `#[bench]`：基准函数（`fn name()` 或 `fn name() -> void`），由 `z test --bench` 运行，
     默认 `z test` 不运行（计为 skipped/略过）。
2. **`z test` CLI 扩展**：
   - `z test [path]`：现有行为（仅 `#[test]`；`#[bench]` 忽略）；
   - `z test --bench [path]`：只运行 `#[bench]`，每函数先 warmup 再计时 N 次
     （N 由 `--iters K` 指定，默认 1000），输出 `bench <name> <ns/op>`；
   - `z test --filter <substr> [path]`：按函数名子串过滤（test/bench 均适用）；
   - 汇总行：`test: N passed, M failed, K skipped` / `bench: N benches`；失败 exit 1。
3. **测试代码生成**：test_mode codegen 按属性分支生成调用；`should_panic` 反转判定；
   `ignore` 打印 `skip`；`--bench` 模式生成 C 计时循环（`zrt_now_ns` 包围调用）+ warmup。
4. **断言库** `std/test.z`：`expect_true(cond, msg)`、`expect_eq_i64(a,b,msg)`、
   `expect_eq_str(a,b,msg)`、`expect_err(e)`/`expect_ok`（返回错误时打印 FAIL 并返回
   error.assertion_failed；测试函数返回 `!void` 使 `z test` 判失败）。
5. **属性测试（最小）**：`std.test.for_all_i64(seed, iters, pred: fn (i64) -> bool) -> bool`，
   用 runtime `zrt_random_u64()` 生成输入；失败时打印首个反例（不做 shrinking，文档标注）。
6. **期望诊断测试**：沿用 `tests/negative/*.err`（已有）；在 docs §19.1 说明映射。

**不做**：快照测试（依赖 FS API，M3）、mock 生成、覆盖率插桩、并行测试调度、OTel 测试导出。

## 诊断/属性校验

- 未知属性严格报错？M2 保持 parser 宽松（未知属性忽略），docs 列出已知属性；M3 再收紧。
- `#[should_panic]` 用在非失败返回函数上 → 运行时 FAIL（不编译期报错，避免属性语义歧义）。
- `#[bench]`/`#[test]` 同函数：按 test 优先，bench 忽略（文档标注）。

## 测试与门禁

- backend 单测：test-mode codegen 产出（属性分支、计数、`--bench` 计时循环结构）；
- e2e `tests/testing/run.sh`：一个 `tests/testing/sample.z` 含 2 test（1 失败 1 成功）、
  1 should_panic、1 ignore、1 bench；分别跑：
  - `z test tests/testing/sample.z` → exit 1（含失败测试）；
  - `z test --filter pass tests/testing/sample.z` → exit 0，`test: 1 passed`；
  - `z test --filter panic tests/testing/sample.z` → exit 0，`should_panic` 通过；
  - `z test --bench tests/testing/sample.z` → 输出 `bench ` 行与 ns/op；
  - `z test --filter skip` → skipped 计数；
  - 用仅含通过测试的 `tests/testing/all_pass.z` 验证 exit 0 与汇总行格式。
- `std/test.z` 自测（assertions/for_all）；`./z test std` 绿。
- CI：`tests/testing/run.sh`。
- 回归：`sh tests/run.sh`、fmt、benchmarks 不受影响。

## 限制

- 无快照/mock/覆盖率/并行；非确定性属性测试无 shrinking；bench 非统计严谨（单端计时，
  ns/op 波动大，CI 仅验证可运行不设阈值）。

---

## 实现记录（M2-12 落地）

- `pipeline.BuildOptions`/`codegen.Options`：`test_filter: ?[]const u8`、`test_bench: bool`、
  `test_iters: u32`；`z test [--bench] [--filter S] [--iters N] [path]`（main.zig 接线）。
- codegen test-mode：`#[should_panic]`（fallible 返回错误→ok；正常返回/非 fallible→FAIL）、
  `#[ignore]`→`skip`+skipped、`#[bench]`（warmup 100 + `zrt_now_ns()` 计时 `--iters`，输出
  `bench <name> %.3f ns/op`；默认 skip）、`#[test]`+`#[bench]` test 优先、filter 源名子串；
  汇总 `test: N passed, M failed, K skipped` / `bench: N benches, M failed`；失败 exit 1。
- std/test.z（`test_` 前缀）：`TestError{assertion_failed}`、`test_expect_true/eq_i64/eq_str/
  expect_err`、确定性 `test_for_all_i64`（xorshift64，无 shrinking）。
- e2e `tests/testing/run.sh`：**7/7 passed**（a 默认 exit1 + FAIL + should_panic ok + skip；
  b/c filter pass/panic；d bench ns/op；e filter skip 计数；f all_pass 汇总；g 3 次稳定）。
- 回归：`./z test std` 15 passed；`tests/run.sh` 27/27+42/42；fmt 109 文件 canonical。
- 限制：无快照/mock/覆盖率/并行调度；属性测试无 shrinking；bench 单端计时不设阈值；
  filter 仅源名子串；imported 模块测试不执行（沿用既有语义）。
