# RFC-0031: 哈希表（StrMap/I64Map）+ `z self` 工具链自管理

- 状态：**已实现（M3-10，2026-11-08）**
- 关联规范：§2.2/§2.4（集合必须算法化：哈希表）、§14.1（std.collections）、§17.1（`z self`）
- 前置：RFC-0014（标准库）、RFC-0022（M3-1 工具链）、RFC-0029（平台矩阵）

## 1. 哈希表（§2.2/§14.1）

- `StrMap<V>` / `I64Map<V>` 内部从线性查找替换为**开放寻址哈希表**：
  - 哈希：FNV-1a 32（str 按字节、i64 按 8 字节小端）；线性探测；
  - 初始容量 8，负载 >0.7 时 ×2 重哈希；删除用 tombstone（查找穿过、插入复用）；
  - API 兼容（`put/get/contains/remove/size/free`，`MapError` 不变），新增 `capacity()/clear()`；
  - StrMap 插入复制键（M3 无 per-key free，删除/释放不回收键副本——已文档化）。
- 复杂度：平均 O(1)、最坏 O(n)（哈希冲突/聚类）；单线程、无 shrink、无迭代器稳定性保证。
- 证据：`./z test std/collections.z` **15 passed**（+8：插入/更新、删除重插、扩容 1000 键、
  空/缺失、StrMap 键复制、StrMap 500 键扩容、tombstone/cluster、clear 复用）；
  `benchmarks/collections/`（10k 键，第 3 次运行）：i64 insert **154 ns/op** / lookup **29 ns/op**，
  str insert **325 ns/op** / lookup **117 ns/op**，容量 16384（负载 0.61 ≤0.7）。
- 限制：单线程/无并发安全；无迭代器 API/shrink；StrMap 键副本不回收；tombstone 靠扩容清理。

## 2. `z self`（§17.1）

- `compiler/src/self.zig`（main.zig 接线）：
  - `z self version`：root、z 版本/edition、toolchain（zig 0.14.1 路径）、bin、target、build mode、commit；
  - `z self info`：version 内容 + os/arch/CPU 核数 + 全部关键路径（root/toolchain/zig/zig cc/bin/std/
    runtime/compiler）+ 安装完整性（toolchain 可执行、zrt.c、std/*.z、compiler/src、zig-out/bin/z）；
  - `z self where [--toolchain|--bin|--std|--runtime]`：绝对路径（无 flag 打 root）；未知选项/子命令 exit 2；
    无 z.pkg/git 明确错误 exit 1；
  - `z self check`：root/toolchain/zig 0.14.1/runtime/std/compiler/bin 逐项 ok/FAIL/warn，失败 exit 1
    列原因；成功 `z self check: ok (6 checks)`。
- 证据：`zig test compiler/src/self.zig` **13**（self 6 + edition 7）；真实输出见 m1-report 4.39。
- 限制：无网络更新/多版本切换（M4）；版本常量需与 main.zig 手工同步；`where` 仅仓库布局推导；
  git 只读 `.git/HEAD`；check 的 bin 缺失为 warning。

## 3. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；stdlib_extra 65/65×3；专项 e2e 全绿；
  fmt **190 文件**；docs_check PASS；code_size PASS；lint 0 error/21 warning；平台矩阵 105/105
  （quick 18/18）+ strict-size EXCLUDED；算法注册表 24/24；collections benchmark 运行。

## 4. 限制

- 哈希表单线程/无迭代器/无 shrink/键副本不回收；`z self` 无网络更新/多版本切换。
