# RFC-0030: 模块级按需引用裁剪 + std.config 配置加载

- 状态：**已实现（M3-9，2026-11-08）**
- 关联规范：§7.4.2（按需引用与按需性审计）、§16.4（配置加载优先级）
- 前置：RFC-0029（平台检查矩阵/按需审计 gap）

## 1. 模块级按需引用裁剪（§7.4.2.4）

- codegen `genAll` 开头做**模块级可达性 BFS**：root = main/test/bench/fuzz 所在模块；扫描可达模块
  声明中的标识符/类型引用/import alias（`std.io`→`io`），解析到声明所在模块继续，固定点后只 emit
  reachable 模块的 functions/types/consts/protos/bodies。
- 未使用导入模块仍由 pipeline **parse+check**（§7.4.2 “未使用≠免检”），只是不进生成 C。
- 保守规则：函数指针/未知 callee 间接调用 → 全部模块保留（`stats conservative=yes`）；无法解析归属的
  泛型实例 base → 保留；`Program.instantiations` 仍按 checker 结果保守 emit。
- `--stats` 新增：`reachability: modules kept=K pruned=P conservative=yes/no`。
- **实测（M3-8 gap → M3-9 修复）**：

  | 目标 | kept/pruned | C lines | C bytes | nm json | 二进制 |
  |---|---|---|---|---|---|
  | hello | 2/0 | 119 | 2,763 | 0 | 1,705,544 B |
  | unused_import（import std.json 未用） | **1/4** | **102** | 3,184 | **0** | **1,704,320 B** |
  | used_import（调用 json_parse） | 5/0 | 8,012 | 235,845 | 37 | 1,939,104 B |

  未使用导入不再增加二进制（M3-8 时 +232,168 B / +13.6%，nm 36 json 符号）；
  `tools/check_platform_matrix.sh --strict-size` → **105/105 PASS，size_audit EXCLUDED**。
- 单测：pipeline 418（+1：unused 无 `z_json_parse` 且 C lines ≤1.1×hello；used 保留并可运行；
  函数指针指向 module 内时保守保留 json）。
- 限制：模块级（非逐声明 DCE，模块内未调用函数仍 emit）；函数指针/未知 callee 保守保留全部模块；
  monomorph 统计仍来自 checker 全量实例（已裁剪模块实例不 emit）；复杂 alias/重导出可能保留过多。

## 2. 配置加载（§16.4，std.config）

- `config_load(text)`：TOML 子集（`key = value`、`[section]`/嵌套 `[a.b]` 展平、字符串/整数/bool/float、
  `#` 注释、重复键后者覆盖）；错误记录 `error_kind/error_line`（1-based，不 panic）；
  `config_load_strict -> ConfigError!Config`。
- `config_get` / `config_get_i64`（严格、溢出 null）/ `config_get_bool`；
  分层 `config_from_layers/base+overlay`、`config_merge`；`config_resolve(cfg, cli, env, key)`：
  **CLI > env > 配置文件**（§16.4.1 最小实现）。
- 容量 ≤64 键值对、文本 ≤1MiB；查找 O(n≤64)；键值堆拷贝（M3 无 free）。
- 证据：自测 6；stdlib_extra **65/65**（section 查找/加载/resolve 优先级/layers 覆盖，3 次稳定）。
- 限制：无多行字符串/数组/表数组/转义/日期/include/热加载（M4）。

## 3. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；专项 e2e 全绿（stdlib_extra 65、router 8、
  testing 15、coverage 13、otlp_logs 10 等）；fmt **189 文件**；docs_check PASS；code_size PASS；
  lint gate 0 error/21 warning；平台矩阵 105/105 + strict-size PASS；算法注册表 24/24。

## 4. 限制

- 按需裁剪模块级、保守回退可能保留过多；config 为 TOML 子集。
