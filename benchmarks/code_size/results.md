# §5.4 单态化代码体积基准 / 门禁

> 由 `bash benchmarks/code_size/run.sh` 自动生成，**不要手工编辑数字**。
> 生成时间（UTC）：2026-11-06 17:15:41
> 规范依据：§5.4.2（单态化膨胀 >5% 评审、>10% 阻断；本仓库采用该更严口径）、
> §5.4.4/§8.4.5.5（代码体积门禁）、§8.3(10)（实例化去重）。

## 构建与环境

| 项 | 值 |
|---|---|
| Z 工具链 | `z 0.1.0 (edition z2026, toolchain Zig 0.14.1)` |
| 构建模式 | `-O ReleaseSafe`（默认安全模式；检查开启） |
| 目标 | 静态自包含二进制（`zig cc -static` musl） |
| Baseline 文件 | `benchmarks/code_size/baseline.json`（生成于 2026-11-06T16:54:02Z） |
| 测量内容 | 二进制字节数、生成 C 行数、`--stats` 的 monomorph 实例计数 |

## 门禁规则（CI）

对每个程序，比较**当前二进制字节数**与 committed baseline：

| 体积增长 Δ | 结论 | 退出码 |
|---|---|---|
| Δ ≤ +5% | OK | 0 |
| +5% < Δ ≤ +10% | **REVIEW**（需评审；CI 失败） | 1 |
| Δ > +10% | **BLOCK**（阻断；CI 失败） | 1 |
| 新程序不在 baseline | NEW（不比较；需 `--update-baseline` 纳入） | 0 |
| 构建失败 / E0510 预算超限 / 统计缺失 | BLOCKED（不写假数） | 1 |

`--update-baseline` 会重建 baseline 并打印**需要评审**提示；仅维护者手动调用，CI 不调用。

## 结果（当前构建 vs baseline）

| 程序 | baseline 字节 | 当前字节 | Δ | C lines | mono funcs/agg/methods/total | 结论 |
|---|---|---|---|---|---|---|
| g_aggregates | 1030160 | 1030160 | +0.00% | 190 | 0/4/2/6 | OK |
| g_baseline | 1028888 | 1028888 | +0.00% | 133 | 0/0/0/0 | OK |
| g_dyn | 1028952 | 1028952 | +0.00% | 180 | 0/0/0/0 | OK |
| g_errors | 1031024 | 1031024 | +0.00% | 272 | 0/0/0/0 | OK |
| g_funcs | 1031584 | 1031584 | +0.00% | 241 | 7/0/0/7 | OK |
| g_stdlib | 1072696 | 1072696 | +0.00% | 1968 | 3/0/0/3 | OK |

**结论：PASS —— 所有程序体积增长 ≤ +5%，门禁通过。**

## 复现命令

```bash
bash benchmarks/code_size/run.sh                     # CI 门禁（不更新基线）
bash benchmarks/code_size/run.sh --update-baseline   # 维护者更新基线（打印“需要评审”，CI 不调用）
```

## 已知限制

- 二进制字节数受工具链版本、静态链接（musl/`-static`）、对齐/填充影响；baseline 与
  `z version`/平台绑定，跨工具链升级需按评审流程重写 baseline（`--update-baseline` + 人工评审）。
- 生成 C 行数（`C lines`）与 monomorph 计数（`--stats`）是膨胀归因证据，不参与退出码判定。
- 单态化预算（E0510）默认 256；基准程序实例数远低于预算，若某程序触发 E0510，脚本报 BLOCKED。
- 本套件只覆盖 M2 已实现的特性（泛型函数/聚合/方法、dyn、具体错误集、stdlib）；
  哈希表/序列化/并发类容器的体积随实现落地再纳入（§8.4.5）。
- 未做跨构建模式（ReleaseFast）体积对比；§5.4.2 以 ReleaseSafe 默认模式为准。
