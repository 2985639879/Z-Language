# RFC-0040: 构建阶段计时（`z build --timing` / `z profile`）

- 状态：**已实现（M3-23，2026-11-08）**
- 关联规范：§17.1（工具链 `z profile`/可观测构建）、§19.2（CI 性能可见性）
- 前置：RFC-0022（M3-1 工具链）、RFC-0030（按需引用统计）

## 1. 实现

- `pipeline.BuildOptions.timing: bool = false`、`timing_json: bool = false`。
- 新增 `pub fn buildTimed(alloc, opts) !BuildResult`；`BuildResult { path, timings: ?[]PhaseTiming }`；
  `PhaseTiming { phase: Phase, ns: u64 }`；`Phase = frontend_parse | check | instantiate | codegen |
  runtime_cc | program_cc`。`build()` 仍返回 path（向后兼容），内部走 buildTimed。
- `--timing`：stderr 打印 `timing: phase ms` 头 + 每阶段 ms（3 位小数）+ total；`--json`：单行
  `{"phases":[{"name":"...","ms":...}],"total_ms":...}`（固定枚举名，无需转义）。
- CLI（Lead 接线）：`z build --timing [--json]`；`z profile <file> [-o path] [-O mode] [--json]`
  （自动 timing，打印 `profile: <path>`，失败 exit1/exit2）。
- 阶段说明：instantiate 当前与 check 同段（checker 内部，未单独计时为 0）；runtime_cc/program_cc 为
  zig cc 实测。

## 2. 证据

- 真实输出（hello，Debug）：`frontend_parse 0.441ms / check 0.284 / instantiate 0.000 /
  codegen 0.510 / runtime_cc 24.142 / program_cc 129.601 / total 154.978`；
  `z profile examples/hello.z` → `profile: /tmp/tp`。
- `tests/profile/run.sh` **4/4**（6 phase 行 + total、3 次结构/顺序稳定、--json 可解析、host 二进制仍运行）。
- pipeline 单测 +4（默认无 timings、--timing 后阶段非空且 total=sum、JSON 形状、阶段顺序稳定）。
- 回归 pipeline、build test、run.sh 36/61、code_size、fmt。

## 3. 限制

单次采样（受系统噪声影响）；instantiate 暂与 check 合并（0）；不含 zig cc 内部细分；JSON name 固定
枚举（无动态字符串）；`z profile` 不产生火焰图/采样剖析（M4）。
