# §5.4 单态化 / 代码体积双指标基准 + 门禁

> 由 `bash benchmarks/code_size/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-10 08:32:35
> 规范依据：§5.4.2（单态化膨胀 >5% 评审、>10% 阻断）、§8.4.5.5（消除优化代码体积门禁）、
> §8.3(10)（实例化去重）。本仓库采用更严口径（5%/10% 两者均 fail，区分 REVIEW/BLOCK）。

## 构建与环境

| 项 | 值 |
|---|---|
| Z 工具链 | `z 0.1.0 (edition z2026, toolchain Zig 0.14.1)` |
| 构建模式 | `-O ReleaseSafe`（默认安全模式；检查开启） |
| 目标 | 静态自包含二进制（`zig cc -static` musl） |
| Baseline 文件 | `benchmarks/code_size/baseline.json`（生成于 2026-11-09T15:08:49Z） |
| Baseline 原因 | M3-46/47: parser statement-boundary fix + deref lvalue fix; C lines unchanged for every fixture (A +0.00%), binary sizes drift ~5.3% uniformly due to host libc/toolchain drift since M3-40 (codegen output identical line counts, no monomorph inflation); reviewed by Lead |
| 评审者 | n/a |

## 测量与门禁（双指标）

| 指标 | 含义 | ≤+5% | +5%..+10% | >+10% |
|---|---|---|---|---|
| **A. 生成 C 行数**（主指标） | 代码生成/单态化膨胀，**与运行时固定体积解耦** | OK | REVIEW（exit 1） | BLOCK（exit 1） |
| **B. 二进制字节数** | 最终体积（含运行时/静态链接固定成本） | OK | REVIEW（exit 1） | BLOCK（exit 1） |
| **C. monomorph 计数** | 实例数（funcs/aggregates/methods/total），信息性 | — | 仅打印（⚠） | 仅打印（预算由 E0510 管） |

- 任一程序 A 或 B 出现 BLOCK/REVIEW → 整体 exit 1。
- 运行时变更（如 M2-9a 并发运行时 + pthread 静态链接）会抬高所有程序的**固定**二进制体积，
  但 **C lines 不变**；此时维护者确认 A/C 无变化后，用
  `bash benchmarks/code_size/run.sh --update-baseline --reason "..."` 重基线并记录评审。
- 新程序不在 baseline → NEW（不 fail；纳入基线需 `--update-baseline`）。
- 构建失败 / E0510 预算超限 / `--stats` 统计缺失 → BLOCKED（不写假数，exit 1）。

## 结果（当前构建 vs baseline）

| 程序 | 字节 baseline | 字节 当前 | Δbytes (B) | C lines baseline | C lines 当前 | ΔC (A) | mono funcs/agg/methods/total | 结论 |
|---|---|---|---|---|---|---|---|---|
| g_aggregates | 1799072 | 1799072 | +0.00% | 209 | 209 | +0.00% | 0/4/2/6 | OK |
| g_baseline | 1797848 | 1797848 | +0.00% | 152 | 152 | +0.00% | 0/0/0/0 | OK |
| g_dyn | 1797864 | 1797864 | +0.00% | 199 | 199 | +0.00% | 0/0/0/0 | OK |
| g_errors | 1798944 | 1798944 | +0.00% | 299 | 299 | +0.00% | 0/0/0/0 | OK |
| g_funcs | 1800488 | 1800488 | +0.00% | 260 | 260 | +0.00% | 7/0/0/7 | OK |
| g_stdlib | 1885240 | 1885240 | +0.00% | 3977 | 3977 | +0.00% | 3/0/0/3 | OK |

**结论：PASS —— 所有程序 A（C lines）与 B（二进制）增长均 ≤ +5%。**

## 复现命令

```bash
bash benchmarks/code_size/run.sh                     # CI 门禁（不更新基线）
bash benchmarks/code_size/run.sh --update-baseline --reason "<评审原因>"     [--reviewed-by <name>]                           # 维护者更新基线（需评审，CI 不调用）
```

## 已知限制

- **A 指标（C lines）**是代码生成/单态化膨胀的归因指标，与运行时固定体积解耦；
  B 指标（二进制字节数）还包含运行时/静态链接（musl `-static`、pthread 等）固定成本，
  因此运行时变更后需要评审重基线（`--update-baseline`），A/C 用于确认“没有混入泛型膨胀”。
- monomorph 计数为信息性：增加会打印 ⚠，但预算约束由 E0510 独立执行，不作为体积门禁退出码。
- baseline 与工具链版本/平台/构建模式绑定；跨工具链升级按评审流程重写。
- 本套件只覆盖 M2 已实现的特性（泛型函数/聚合/方法、dyn、具体错误集、stdlib）；
  哈希表/序列化/并发容器等实现落地后再纳入程序集（§8.4.5）。
- 未做跨构建模式（ReleaseFast）体积对比；§5.4.2 以 ReleaseSafe 默认模式为准。
