# RFC-0029: 并行测试执行 + 哈希/前缀树路由器 + 平台检查矩阵（按需引用 gap）

- 状态：**已实现（M3-8，2026-11-08）**
- 关联规范：§19.1.1/§19.1.2（测试并行/隔离）、§10.5.3（路由算法）、§7.4.2（平台检查矩阵/按需审计）
- 前置：RFC-0011（HTTP）、RFC-0013（测试框架）、RFC-0028（覆盖率/lint）

## 1. 并行测试执行（§19.1.1/§19.1.2）

- `pipeline.BuildOptions.build_dir: ?[]const u8`：设置后 C/测试二进制/runtime 对象全在该目录
  （同 stem 不同源目录不冲突）；null 保持旧 `build/<stem>.*`（默认行为不变）。
- `z test --parallel [--jobs N] [--fail-fast]`（Lead 在 main.zig 接线）：
  - 每文件独立 `build/test/<sanitized-relpath>/` 隔离构建；线程池 jobs（默认 CPU 核数、上限 8）
    并行构建 + 并行运行子进程；
  - 输出按输入文件顺序缓冲打印；默认 keep-going，`--fail-fast` 停止启动新文件；
  - 汇总保留 `test: N passed, M failed, K skipped` 并加 `parallel: jobs=J files=F`；
  - 支持多目标位置参数（`z test f1.z f2.z ...`）。
- 证据：pipeline **417**（+1 build_dir 隔离单测）；`tests/testing/parallel.sh` 3/3 并入
  `tests/testing/run.sh` → **15/15**（3 pass + 1 fail、顺序确定、jobs=1 vs 4 一致）。
- 限制：文件级并行（无 test 级并行）；每文件一次 zig cc（无跨文件 C 缓存）；隔离目录不自动清理。

## 2. 路由算法（§10.5.3）

- `std.http.Router` 升级为：开放寻址哈希（精确静态路由 O(1)）+ 分段哈希（`:param` 路由，段数 ≤8
  的 O(段数) 探测 + 段级校验）+ 路径哈希（405 判定）；**不线性遍历路由表**；容量 64 路由 +
  4 中间件；API/404/405/中间件短路/`req.param` 语义不变；单路由仅一个 `:param`、无通配/正则（M4）。
- 证据：`./z test std` 35（Router 3 自测）；`tests/router` **8/8**（50 静态路由 + 2 参数路由 +
  中间件 + 404/405，3 次稳定）；`tests/http` 40×3 + coexist 不变；`benchmarks/http/gate.py` PASS
  （p99 9.1ms）。
- 限制：固定 256 槽哈希表（路由上限 64，无动态扩容）；单线程 Router；无通配符/正则/多参数段。

## 3. 平台检查矩阵与按需引用审计（§7.4.2）

- `z check --target <triple>`（Lead 接线）：校验 `x86_64-linux-musl`/`x86_64-linux-gnu`/
  `aarch64-linux-musl`（未知 → exit 2），成功输出含 target；当前无平台专属代码，语义与无 target 相同。
- `tools/check_platform_matrix.sh`：35 文件 × 3 triples = **105/105 checks passed（各 100%）**；
  `tests/platform_matrix.md` 记录逐 target/逐文件矩阵（无时间戳，diff 稳定）；`--quick` 18/18。
- **按需引用审计（诚实 gap）**：`tests/platform/{unused,used}_import.z` 对比：
  hello 1,705,544 B / C 2,763 B；import-unused **1,937,712 B（+232,168 B，+13.6%）/ C 235,073 B /
  nm json 36 符号 / monomorph 18**；import-used 1,939,104 B（仅比 unused 多 1,392 B）。
  → **当前实现下“import 但未使用”的模块仍进入生成 C/二进制，§7.4.2.4 按需裁剪未实现**（gap 已如实写入
  `tests/platform_matrix.md` 与文档）；脚本默认只报告，`--strict-size` 可作未来门禁（需 backend 做可达性
  裁剪后启用）。
- 限制：矩阵仅 `z check`（无交叉 build/run）；target 仅记录/透传；体积为 native 构建（含 debug/C）。

## 4. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；专项 e2e 全绿（新增 router 8/8、
  testing 15/15）；fmt **188 文件**；docs_check PASS；code_size PASS；lint gate 0 error/21 warning；
  平台矩阵 105/105；算法注册表 24/24。

## 5. 限制

- 并行无 test 级并行/无跨文件编译缓存；路由器无通配/正则/多参数；按需引用裁剪未实现（已知 gap）。
