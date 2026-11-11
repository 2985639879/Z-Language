# `z lsp` — Language Server Protocol 服务端

> 状态：**已实现（M3-70）**，覆盖 LSP 3.17 的一个实用子集；见 RFC-0084。
> 端点：stdio（`Content-Length` 分帧 JSON-RPC 2.0），无 socket、无线程。

## 1. 用法

```bash
z lsp [--root <dir>]
```

编辑器（VS Code / Neovim / Emacs 等）把 `z lsp` 配成语言服务器即可；`--root` 是项目根，
默认当前工作目录（用于 `import std.*` 解析与跨文件跳转）。

## 2. 支持的能力

| 能力 | LSP 方法 | 说明 |
|---|---|---|
| 生命周期 | `initialize` / `initialized` / `shutdown` / `exit` | 能力协商：`textDocumentSync: 1`（全量同步）、`completionProvider`、`hoverProvider`、`definitionProvider`、`documentFormattingProvider` |
| 文档同步 | `textDocument/didOpen` / `didChange` / `didClose` | 全量同步；每次 open/change 后推送 `textDocument/publishDiagnostics` |
| 诊断 | `textDocument/publishDiagnostics`（服务端推送） | 与 `z check` 同源：错误码（`E0202` 等）+ 0-based 范围 + severity |
| 补全 | `textDocument/completion` | 与 IDE 共用分析器：局部/字段/函数/`@builtin`/`std.` 模块 |
| 悬停 | `textDocument/hover` | markdown（签名 + 中文说明） |
| 跳转定义 | `textDocument/definition` | 返回目标文件与 0-based 位置 |
| 格式化 | `textDocument/formatting` | 走 `z fmt` 同一实现，返回全量替换编辑（已格式化时返回空数组） |

未知方法：有 `id` 时返回 `-32601 method not found`；JSON 解析失败返回 `-32700 parse error`
并继续服务（不会退出）。

## 3. 与 IDE 的关系

`zide`（独立 IDE 程序）与 `z lsp` 共用同一套分析器 `compiler/src/langsrv/lang.zig`
（高亮/诊断/补全/悬停/定义/引用/格式化），因此编辑器内看到的诊断与 `z check` 一致。

## 4. 验证

```bash
sh tests/lsp/run.sh      # 13 项断言：能力协商、诊断推送、补全/悬停/跳转/格式化、修错后诊断清空
```

## 5. 限制（M4）

- 只做全量同步（`textDocumentSync: 1`），无增量同步/`workspace/didChangeWatchedFiles`；
- 无 `workspace/symbol`、`documentSymbol`、`rename`、`codeAction`、`semanticTokens`、`signatureHelp`；
- 无多根工作区、无 `$/progress`、无取消请求（`$/cancelRequest` 收到后仍会计算完）；
- DAP（调试）未实现。
