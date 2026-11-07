# ADR 索引

| ADR | 决策 | 状态 |
|---|---|---|
| [0001](0001-locked-toolchain.md) | 工具链锁定 Zig 0.14.1（内置 `.toolchain/` + wrapper 缓存隔离） | 已接受 |
| [0002](0002-c99-bootstrap-backend.md) | C99 引导后端（`zig cc` 静态自包含；M3+ 多后端接入同一 Program） | 已接受 |
| [0003](0003-m1-scope.md) | M1 范围与"未实现即报错"原则（历史范围；后续里程碑见 ROADMAP） | 已接受 |
| [0004](0004-semicolon-statements.md) | 语句以 `;` 终止（RFC-0001；block-like 除外） | 已接受 |

新增 ADR：复制任一文件结构，编号递增，更新本索引，并在 `docs/architecture.md` 相关章节引用。
