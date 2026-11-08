# RFC-0025: 覆盖率（函数级）、分配速率门禁、Zig std 基线、std.serialize/i18n、z version 提交

- 状态：**已实现（M3-4，2026-11-08）**
- 关联规范：§19.1/§19.2（覆盖率门禁）、§9.4（分配速率门禁）、§8.2.7（文本搜索验收目标）、
  §14.1（std.serialize/std.i18n）、§16.3.2（`z version` 输出）、§17.1（`z coverage`）
- 前置：RFC-0013（测试框架）、RFC-0021（文本搜索/C10K 探针）

## 1. 函数级覆盖率（pipeline/codegen + coverage.zig）

- `z build --coverage` / `z test --coverage`：生成 C 增加
  `static uint32_t z_cov_counts[N]`（按 C 名稳定排序）、每个 Z 函数入口 `count++`、
  `z_cov_functions[]`（name/file/line）、`z_cov_dump()`（`Z_COVERAGE_FILE`，默认 `z-cov.txt`，
  **追加**写 `c_name<TAB>count<TAB>file<TAB>line`），main 入口 `atexit(z_cov_dump)`。
- 默认构建完全无 `z_cov_*` 符号（code_size 不变）；只插桩 Z 生成函数（不含 runtime C）。
- `z coverage report [--out FILE] [--summary] [PATH...]`：读数据（目录取 `z-cov*.txt`）、
  按 `(c_name,file,line)` count 求和、生成 lcov（`TN/SF/FN/FNDA/FNF/FNH/DA/LF/LH/end_of_record`）
  + 函数覆盖 summary；`z coverage clean` 删除顶层默认数据文件；无数据 exit 2。
- 证据：coverage.zig 7 单测；`tests/coverage/run.sh` **8/8**（程序运行计数、append 合并、
  `z test --coverage` 两文件合并、report/summary、默认构建无插桩）。
- 限制：仅函数级（无行/分支/区域）；`atexit` 在 panic/abort 不写；u32 计数理论回绕；
  append+求和合并（无增量协议）。

## 2. 分配速率门禁（§9.4）

- runtime 新增 `zrt_alloc_count()` / `zrt_alloc_bytes()` / `zrt_alloc_reset()`（成功分配计数；
  free 不扣减；16 字节对齐路径）；自测 `runtime/test_zrt_alloc.c`（host+musl）。
- `benchmarks/alloc/`：`prog.z` 覆盖 Vec 增长/JSON 解析/StringBuilder/HTTP 缓冲路径，
  `run.sh` 对照 `baseline.json`（count/bytes 超基线 ×1.10 → exit 1），`results.md` 记录真实数据；
  确定性检查（同二进制两次输出逐字节一致）。
- 限制：仅 @alloc 路径；free 不扣减；阈值按 phase 判定。

## 3. Zig std 文本搜索基线（§8.2.7）

- `benchmarks/text_search/zig_baseline.zig`（Zig 0.14.1 `std.mem.indexOfPos`）+
  `run_zig_baseline.sh` + `zig_baseline.md`：同语料（262144B）/同 needle（2–64B）/同迭代，
  ReleaseFast 与 ReleaseSafe 两列，扣除启动校准后中位数。
- **真实结果**：短模式（2/3/4/8B）Z SIMD **9.3×–12.1×** Zig ReleaseFast（GB/s：Z ~22 vs Zig ~2–2.6），
  16B 4.65×，64B 1.54×；`hits/checksum` 三方一致。
- 判定：§8.2.7「2–4 字节 ASCII 吞吐 ≥ Zig std 5×，目标 10–20×」——**短模式达标**（11.5–12.1×，
  ReleaseSafe 对照 11.6–12.0×）；长模式未承诺 SIMD 倍数（§8.2.3 允许按基准选择 BMH 等）。

## 4. 标准库补齐（§14.1）

- `std.serialize`：小端 TLV（`tag:u8|type:u8|len:u32|payload`，u64/i64/str/bytes），
  `tlv_put_*`/`tlv_next`/`tlv_get_*`/`tlv_validate`，`SerializeError{too_large,bad_tag,truncated,
  type_mismatch}`；单值 ≤64KiB、总 ≤1MiB；5 单测。
- `std.i18n`：`i18n_catalog`/`i18n_lookup`（缺失回退 key）、`i18n_plural_en/zh`、
  `i18n_fmt_thousands_i64`（千分位/负数/截断）；5 单测；e2e stdlib_extra **53/53**。
- 限制：无嵌套 list/map/schema/压缩；无完整 ICU/CLDR 复数、日期时区。

## 5. `z version` 提交（§16.3.2）

- `z version` 输出 version/edition/toolchain/target/build/`commit: <40-hex>`（读取 `.git/HEAD`，
  非 git 环境 `unknown`）。

## 6. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；`tests/coverage` 8/8；alloc bench PASS；
  zig baseline 生成结果；fmt canonical；docs_check PASS；code_size 默认不受插桩影响。

## 7. 限制

- 覆盖率无行/分支/HTML、无并发合并协议；分配计数无 free 扣减/无 per-allocator；
- Zig 基线为外部墙钟（非统计框架）；长模式只保证不劣化；
- serialize 无 schema/嵌套；i18n 无完整本地化。
