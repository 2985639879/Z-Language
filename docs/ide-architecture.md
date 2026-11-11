# Z IDE (`zide`) — 架构与契约

> 状态：**M3-70 已实现并交付**（Win32 原生 IDE + 离屏验证后端）。本文件是 IDE 的权威架构说明与
> 模块契约；用户手册见 [`ide.md`](ide.md)，Windows 手工冒烟清单见 [`ide-windows-checklist.md`](ide-windows-checklist.md)。
> 语言/运行时/工具链其余部分仍以 [`spec-compliance.md`](spec-compliance.md) 为准。

## 0. 目标

`zide` = Z 语言**官方 IDE**，Windows 优先：

* **独立程序**：`zide`（Windows 上 `zide.exe`）是 `zig build` 的第二个产物，**不是** `z` 的子命令，
  也不和 `z` 共享进程；单个可执行文件、零外部依赖、零安装（Win32 + GDI，无 Qt/Electron/WebView）；
* 与工具链同源：高亮/诊断/补全/跳转/格式化**直接复用** `lexer/parser/checker/fmt/lint`
  （经 `compiler/src/langsrv/` 共享语言服务，`z lsp` 用的是同一份），不另写解析器，
  因此 IDE 与 `z check` 永不打架；
* 可验证：同一套 UI 代码在 Linux 上通过**离屏渲染 → PNG 截图 → 脚本化 UI 测试**验证。

非目标（本里程碑不做，见 §9 状态矩阵）：调试器（DAP）、LSP 服务端、跨平台原生后端
（Linux/macOS 窗口）、真 PTY 终端、JIT。

## 1. 分层

两个**独立**产物（`zig build` 一次构建）：

```text
compiler/src/main.zig   →  zig-out/bin/z      （CLI：check/build/run/test/fmt/lint/doc/pkg/lsp/…）
ide/src/main.zig        →  zig-out/bin/zide   （IDE：Win32 窗口 + GDI；Linux 无窗口，可离屏）

zide 内部：

ide/src/main.zig            程序入口：参数解析、平台分派、--screenshot/--selftest/--version
        │
        ├── ide/src/win32.zig      Win32 窗口 + GDI Canvas + 剪贴板/文件对话框/输入循环
        └── ide/src/offscreen.zig  离屏 Surface + 脚本化事件 + PNG 截图（CI/Linux）
                    │
            ide/src/app.zig        应用外壳：布局、焦点、命令、键位、面板、任务
                    │
   ┌────────────────┼──────────────────┬────────────────────┐
 ide/src/widgets.zig  ide/src/editor.zig   @import("langsrv")   ide/src/project.zig
   （控件库）          （文本+编辑视图）     .lang（语言服务）    （工程/搜索/任务）
                    │                          │
              ide/src/buffer.zig          compiler/src/langsrv/lang.zig
                    │                          │
        ide/src/metrics.zig（度量） +
        ide/src/gfx.zig + font.zig +       复用 compiler/{lexer,parser,
        theme.zig + platform.zig（冻结）     checker,fmt,lint}.zig
                                              ↑ 同一份也被 `z check` / `z lsp` 使用
```

`build.zig` 用模块把它接起来（IDE 不能 `@import("../compiler/src/…")`，否则越出模块根）：

```zig
const langsrv = b.createModule(.{ .root_source_file = b.path("compiler/src/langsrv.zig"), … });
const zide = b.addExecutable(.{ .name = "zide", .root_source_file = b.path("ide/src/main.zig"), … });
zide.root_module.addImport("langsrv", langsrv);
b.installArtifact(zide);
```

即：**IDE 只借一个东西——语言服务**；UI、编辑内核、工程/任务全部属于 `ide/src/`，
`z` 的代码里没有任何 IDE 依赖（`z ide` 子命令已移除，输入会得到 `unknown command 'ide'`）。

## 2. 冻结契约（Lead 所有）

| 文件 | 内容 |
|---|---|
| `ide/src/metrics.zig` | 统一度量：4px 栅格、`bar_h`/`row_h`、内边距、`textTop()` 基线（widgets 与 app 共用） |
| `ide/src/gfx.zig` | `Color` / `Rect` / `TextOpt` / `Canvas`（`fill/text/textWidth/textHeight/pushClip/popClip`）/ `Surface`（离屏 RGBA + PNG 写出）/ `NullCanvas` |
| `ide/src/font.zig` | 内嵌 5x7 位图字体（ASCII 32..126，其它码位画方框） |
| `ide/src/theme.zig` | `Theme`（语义色槽）+ `dark()` / `light()` / `byName()` / `synColor()` |
| `ide/src/platform.zig` | `Event`（key/text/mouse/wheel/resize/focus/close/drop/tick）、`Services`（剪贴板/文件对话框/messageBox/invalidate/title） |
| `ide/src/app.zig` | `App` 公开 API（见 §3） |

**规则**：任何人不得修改上述文件；需要新字段/新方法 → 给 Lead 发消息说明用途。
新增模块内部自由设计，但**跨模块调用只能走本文件列出的签名**。

## 3. 应用核心 API（`ide/src/app.zig`，Lead）

```zig
pub const Options = struct {
    root: []const u8 = "",                 // 打开的工程目录（"" = 无工程）
    files: []const []const u8 = &.{},      // 启动即打开的文件
    theme: []const u8 = "dark",
    size: platform.Size = .{},
    services: platform.Services = .{},
    /// 无窗口模式：不启动后台分析线程、不写会话文件（供截图/自测用）
    headless: bool = false,
};

pub const App = struct {
    pub fn create(alloc: std.mem.Allocator, opts: Options) !*App;
    pub fn destroy(self: *App) void;
    /// 处理一个输入事件；可分配内存。
    pub fn handleEvent(self: *App, ev: platform.Event) !void;
    /// 绘制整窗；`c` 的坐标系原点为窗口左上角。
    pub fn draw(self: *App, c: gfx.Canvas) void;
    pub fn size(self: *const App) platform.Size;
    pub fn needsFrame(self: *const App) bool;   // 是否需要重绘（脏标记）
    pub fn quitRequested(self: *const App) bool;
    pub fn title(self: *const App) []const u8;
};
```

后端只做三件事：喂事件、给 `Canvas`、按 `needsFrame()` 重绘。

## 4. 编辑器（`ide/src/buffer.zig` + `ide/src/editor.zig`，owner: editor）

### buffer.zig

```zig
pub const Pos = struct { line: u32 = 0, col: u32 = 0 };  // 0-based；col 为 UTF-8 字节列
pub const Cursor = struct { head: Pos, anchor: ?Pos };

pub const Buffer = struct {
    path: []const u8,            // "" = untitled
    eol: enum { lf, crlf },
    dirty: bool,
    version: u64,                // 每次内容变更 +1（语言服务据此做缓存失效）
    pub fn fromText(alloc, path, text) !Buffer
    pub fn init(alloc) !Buffer
    pub fn deinit(*Buffer) void
    pub fn lineCount(*const Buffer) u32
    pub fn line(*const Buffer, n: u32) []const u8        // 不含行尾
    pub fn textAlloc(*const Buffer, alloc) ![]u8         // 行以 '\n' 连接
    pub fn setText(*Buffer, text) !void                  // 保留 path/dirty 由调用者决定
    pub fn insertAt(*Buffer, pos: Pos, s: []const u8) !Pos
    pub fn deleteRange(*Buffer, from: Pos, to: Pos) !void
    pub fn clamp(*const Buffer, pos: Pos) Pos
    pub fn offsetOf(*const Buffer, pos: Pos) usize
    pub fn posFromOffset(*const Buffer, off: usize) Pos
    pub fn wordAt(*const Buffer, pos: Pos) struct { start: Pos, end: Pos, text: []const u8 }
    pub fn indentUnit(*const Buffer) u8                  // 4（规范）
    pub fn undo(*Buffer) bool
    pub fn redo(*Buffer) bool
    pub fn canUndo(*const Buffer) bool
    pub fn canRedo(*const Buffer) bool
    pub fn loadFile(alloc, path) !Buffer                 // std.fs 读取；检测 CRLF/BOM
    pub fn saveFile(*Buffer) !void                       // 原子写回（临时文件 + rename）
};
```

Undo 用**全文快照**（有上限，约 200 步），优先保证正确性；1 MB 以内文件足够快。

### editor.zig

```zig
pub const Options = struct { font_scale: u8 = 1, show_line_numbers: bool = true, tab_width: u8 = 4 };

pub const Action = union(enum) {
    none,
    changed,              // 内容变了 → app 触发重分析 + 脏标记
    save,
    close,
    undo,
    redo,
    /// 光标处请求补全（app 调 lang.complete 后 setCompletions）
    request_completion,
    request_hover,
    request_definition,
    request_format,
    request_find,
    find_next,
    find_prev,
    copy,
    cut,
    paste,
    escape,
};

pub const Editor = struct {
    pub fn init(alloc) !Editor
    pub fn deinit(*Editor) void
    pub fn setBuffer(self: *Editor, buf: *Buffer) void
    pub fn cursor(self: *const Editor) Pos
    pub fn setCursor(self: *Editor, buf: *const Buffer, pos: Pos) void
    pub fn revealPos(self: *Editor, buf: *const Buffer, pos: Pos) void
    pub fn draw(self: *Editor, c: gfx.Canvas, area: Rect, th: theme.Theme, buf: *const Buffer, an: ?*const lang.Analysis) void
    pub fn handleEvent(self: *Editor, ev: platform.Event, buf: *Buffer, an: ?*const lang.Analysis) !Action
    pub fn selectAll(self: *Editor, buf: *const Buffer) void
    pub fn setCompletions(self: *Editor, items: []const lang.Completion, replace_from: Pos) void
    pub fn setHover(self: *Editor, text: []const u8, at: Pos) void
    pub fn selectedText(self: *Editor, buf: *const Buffer, alloc) !?[]u8
    pub fn insertText(self: *Editor, buf: *Buffer, text: []const u8) !void   // 处理多光标/自动缩进
    pub fn findState(self: *Editor) *FindState   // query/case/regex/active 索引；绘制高亮
};
```

必须支持：多光标（Ctrl+Click / Ctrl+D）、选区、列选择可选、撤销重做、自动缩进、
括号自动配对、注释切换（Ctrl+/）、行上下移动（Alt+↑/↓）、复制行（Shift+Alt+↓）、
Tab/Shift+Tab 缩进、Home/End 智能跳转、Ctrl+Home/End、Bookmark 免。
性能：10k 行文件滚动与编辑不得出现明显卡顿（只绘制可见行）。

## 5. 语言服务（`compiler/src/langsrv/lang.zig`，owner: lang — 与 `z lsp` 共享）

**只产出数据，不碰 UI，不写文件。** 所有结果由调用方提供的 arena 释放。

```zig
pub const TokenKind = enum(u8) {
    plain = 0, keyword, type, fn, var_, field, str, num, comment, doc, punct, builtin, attr, err, warn,
};

pub const HlSpan = struct { line: u32, col: u32, len: u32, kind: TokenKind };   // 0-based line/col
pub const Diag = struct { severity: diag.Severity, code: []const u8, line: u32, col: u32, len: u32, message: []const u8 };
pub const SymKind = enum { module, import_, fn_, struct_, class_, enum_, interface_, impl_, const_, error_set, field, method, local, param, keyword };
pub const Symbol = struct { name: []const u8, kind: SymKind, line: u32, col: u32, detail: []const u8 = "" };
pub const FoldRange = struct { start_line: u32, end_line: u32 };
pub const Completion = struct { label: []const u8, kind: SymKind, detail: []const u8 = "", insert: []const u8 = "" };
pub const HoverInfo = struct { markdown: []const u8, line: u32, col: u32, len: u32 };
pub const Location = struct { path: []const u8, line: u32, col: u32 };   // 0-based line/col

pub const Analysis = struct {
    diags: []Diag,
    hl: []HlSpan,
    symbols: []Symbol,
    folds: []FoldRange,
};

pub const Analyzer = struct {
    pub fn init(alloc: std.mem.Allocator, project_root: []const u8) Analyzer
    pub fn deinit(*Analyzer) void
    /// 单文件完整分析：词法高亮 + 语法/语义诊断 + 大纲符号 + 折叠区。
    pub fn analyze(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8) !Analysis
    pub fn complete(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) ![]Completion
    pub fn hover(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) !?HoverInfo
    pub fn definition(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) !?Location
    pub fn references(self: *Analyzer, arena: std.mem.Allocator, word: []const u8) ![]Location
    pub fn format(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8) ![]u8   // 失败返回 null 等价? 见下
};
```

细节要求：

* 高亮：`lexer.tokenize` 为骨架（关键字/字符串/数字/注释/punct），再做一遍轻量上下文判定
  （`fn`/`struct` 后的标识符 → `fn`/`type`；`x.y` 的 `y` → `field`；`@builtin` → `builtin`；
  `#attr` → `attr`；未闭合字符串/非法字符 → `err`）。`.zui`/`.ztheme`/`z.pkg` 也要有基本高亮。
* 诊断：`z check` 同源 —— `pipeline` 里已有的解析 + 检查流程（**只走前端**，不调 `zig cc`）。
  诊断行号/列号从 1-based 转 0-based。`#[test]` 等 lint（`lint_rules`）作为 warning 合并。
* 折叠：`{}` 块、连续 `///` 注释块、`module/import` 头部。
* 补全：关键字 + 当前文件顶层符号 + 局部变量（简单括号作用域扫描）+ `std.` 模块名 +
  `@builtin` 名 + 文档 `docs/m1-language.md` 的内置函数清单；按前缀过滤、按种类排序。
* 悬停：关键字/内置函数说明、符号声明签名、模块导入路径。
* 跳转定义：顶层声明 + 局部变量最近的 `let/var`/参数；跨文件同目录同名模块一跳。
* 引用：工程内文本索引（用 `project` 提供的文件列表，若为空则只搜当前文件）。
* 格式化：`fmt.formatSource`；`.zui` 走 `fmt.formatUiSource`。返回 `error.FmtFailed` 时 app 显示提示。

## 6. 工程与任务（`ide/src/project.zig` + `ide/src/tasks.zig`，owner: lang）

```zig
pub const FileEntry = struct { path: []const u8, name: []const u8, is_dir: bool, depth: u16 };
pub const Project = struct {
    pub fn open(alloc, root: []const u8) !Project     // 扫描（跳过 .git/.zig-cache/zig-out/build/.cache/.tmp）
    pub fn deinit(*Project) void
    pub fn files(self: *const Project) []const FileEntry
    pub fn refresh(self: *Project) !void              // 重新扫描，保留展开状态由 app 管
    pub fn search(self: *Project, arena, needle: []const u8, opts: SearchOpts) ![]Hit  // 文本搜索
    pub fn gitStatus(self: *Project, arena) ![]GitEntry  // `git status --porcelain`；无 git 返回空
};
```

任务执行（构建/运行/测试）放 `ide/tasks.zig`（owner: lang）：用 `std.process.Child`
调 `z check/build/run/test/lint`，异步读取 stdout/stderr 到环形缓冲，解析
`path:line:col: error[E0301]: msg` 成可点击诊断。必须能取消。

## 7. 控件库（`ide/src/widgets.zig`，owner: ui-core）

纯绘制 + 小状态结构，不拥有业务状态：

* `scrollbar(c, track, first, visible, total, th, *ScrollState) bool`（返回是否被拖动/点击）
* `tabStrip(c, r, tabs: []const TabView, active, th, *TabState) ?usize`
* `tree(c, r, entries: []const TreeRow, sel, th, *TreeState) ?usize`（缩进、展开箭头、图标、状态点）
* `list(c, r, rows: []const ListRow, sel, th, *ListState, hover) ?usize`
* `problemsList(...)`（级别色点 + 文件:行 + 消息，可点击）
* `outputView(c, r, lines: []const []const u8, scroll, th, *ScrollState)`
* `textField(c, r, text, caret, th, focused, placeholder)`
* `menuBar(c, r, menus: []const Menu, th, *MenuState) ?Command`（下拉、快捷键提示、子菜单可选）
* `palette(c, area, items, sel, th, query)`、`modal(c, area, title, body, buttons, th)`
* `statusBar(c, r, segs: []const Seg, th)`、`toast(...)`、`tooltip(...)`、`contextMenu(...)`

要求：一眼"IDE"，深色/浅色主题均正确；每个控件带单测（快照式：绘制到 `Surface` 后
断言若干像素/尺寸），并提供一个 `zig build` 可跑的 demo 截图（`zide --widgets-demo out.png`，
由 ui-core 先做成 `zig test` 里的临时 PNG 也可）。

## 8. 构建与测试

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
zig build --prefix ./zig-out                 # 产出 z 与 zide 两个程序
zig build test                               # 全部单测（含 ide/*）
zig test ide/src/<module>.zig       # 单模块
zig build -Dtarget=x86_64-windows-gnu        # 交叉编译 z.exe（IDE 的真实交付物）
./zide --screenshot /tmp/ide.png            # 离屏截图（Linux 可用）
./zide --selftest                           # 脚本化 UI 冒烟测试
```

并发提醒：多人同时构建会抢 `.zig-cache`。**每人用独立缓存**：
`zig build --cache-dir /tmp/cache-<你的名字> --prefix /tmp/out-<你的名字>`。

## 9. 状态矩阵（诚实）

| 能力 | 状态 |
|---|---|
| 原生 Win32 窗口 / 输入 / 剪贴板 / 文件对话框 | ✅ 已实现（`ide/win32.zig`，交叉编译 + 静态验证；GUI 未在本机运行，见 checklist） |
| 多标签编辑、多光标、撤销重做、查找替换 | ✅ 已实现（`buffer.zig` 18 单测 / `editor.zig` 13 单测） |
| `.z` 语法高亮（词法+上下文）、实时诊断（checker 同源） | ✅ 已实现（`lang.zig`），截图为证 |
| 补全 / 悬停 / 跳转定义 / 查找引用 / 大纲 / 折叠 | ✅ 补全/悬停/定义/引用/大纲已实现；折叠目前只有标记（无 collapsed 状态） |
| 格式化文档、快速修复（fmt/补全驱动） | ✅ 格式化已实现（`fmt.formatSource`）；快捷修复未做 |
| 项目树、全局搜索、任务面板（check/build/run/test/lint） | ✅ 已实现（`project.zig`/`tasks.zig`） |
| 命令面板、可配置键位、主题（dark/light） | ✅ 命令面板 + 默认键位 + 深浅主题；键位自定义（settings.json 覆盖）未做 |
| 断点调试（DAP）、LSP 服务端、真 PTY 终端、Linux/macOS 原生窗口 | ⛔ 未实现（M4） |
| 中文/IME 输入法候选框 | 🟡 部分：Win32 走 `WM_CHAR` 收字；内嵌位图字体只覆盖 ASCII（CJK 显示为方框），候选窗未做 |
