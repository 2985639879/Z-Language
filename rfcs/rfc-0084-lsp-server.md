# RFC-0084: `z lsp` — Language Server Protocol 服务端

- 状态：**已实现（M3-70，2026-11-11）**
- 关联规范：§17.1（工具清单：lsp）、§17.2（编辑器集成）
- 前置：M3-70 `z ide` 的分析器 `compiler/src/ide/lang.zig`（诊断/补全/悬停/定义/格式化）

## 1. 实现

新模块 `compiler/src/lsp/main.zig`（owner: Lead），`compiler/src/main.zig` 增加 `z lsp` 子命令：

- **传输**：stdio + `Content-Length` 分帧 JSON-RPC 2.0（无 socket/线程，编辑器可直接拉起子进程）；
- **JSON**：Zig `std.json` 动态值解析；畸形 JSON 返回 `-32700` 并继续服务；未知方法有 `id` 时
  返回 `-32601`；
- **生命周期**：`initialize`（能力协商：`textDocumentSync: 1` 全量同步、completion/hover/
  definition/documentFormatting）、`initialized`、`shutdown`（`result: null`）、`exit`；
- **文档**：`didOpen`/`didChange`（全量）/`didClose`，每次变更后推送
  `textDocument/publishDiagnostics`；
- **特性**：`completion`（局部/字段/函数/`@builtin`/`std.`）、`hover`（markdown）、
  `definition`、`formatting`（与 `z fmt` 同一实现，返回全量替换编辑；已格式化时返回 `[]`）。

**复用而非重写**：全部特性都调用 `ide/lang.zig` 的 `Analyzer`，与 IDE、`z check`、`z fmt`
完全同源，避免「编辑器里和对的东西、命令行报错」这类分叉。

坐标约定：`Diag.line/col` 与 `Location` 本就是 0-based（`col = column -| 1`），因此 LSP 位置
直接使用，不需转换。

## 2. 证据

`tests/lsp/run.sh`（`session.py` 驱动脚本化会话）→ **13/13 通过**：

```
ok   exit code 0
ok   initialize advertises capabilities
ok   publishDiagnostics sent on open
ok   diagnostic for type mismatch (E0202)        # 行号 5、severity 1
ok   completion returns items incl. 'add' and 'x' # 114 项
ok   hover returns markdown                       # ```z\nlet x\n```\n局部变量
ok   definition resolves to the function
ok   formatting returns an edit list
ok   second publishDiagnostics after didChange
ok   diagnostics cleared after fixing the error
ok   shutdown answered with null
```

其中「修好错误后诊断清空」验证了 `didChange` → 重新分析 → 推送空诊断的完整回路。

## 3. 限制（M4）

- 仅全量同步；无增量同步、`workspace/symbol`、`documentSymbol`、`rename`、`codeAction`、
  `semanticTokens`、`signatureHelp`、`$/progress`、`$/cancelRequest`、多根工作区；
- DAP（断点/单步）未实现；
- 诊断范围按 `(line, col, col+len)` 近似，多行诊断会落在首行。
