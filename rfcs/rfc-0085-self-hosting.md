# RFC-0085: 编译器自举（用 Z 重写编译器）路线与阶段门禁

- 状态：**已接受（路线）**，阶段 A 进行中（2026-11-11）；本轮交付判据工具 `z lex`
- 关联规范：整体工程目标（工具链自举）；§17.1 工具清单
- 详见 [`docs/self-hosting.md`](../docs/self-hosting.md)

## 1. 问题

用户要求「编译器用 Z 重写」。当前事实（行数为实测）：

- 编译器全部是 **Zig**：lexer 1109 + parser 5853 + checker 14148 + codegen_c 12295 +
  pipeline ~1900 + 其它工具 ~20k（合计约 56k 行）；
- `z build` 最后一步调用 **`zig cc`** 把生成的 C 与 `runtime/zrt.c` 编成静态 ELF。

所以「二进制还在调用 zig」有两个来源：**编译器宿主语言是 Zig** 与 **后端借 `zig cc` 兜底**。
两者都要替换，缺一不算自举。

## 2. 阶段与门禁（每阶段都以「与参考实现逐项一致」为完成标准）

| 阶段 | 内容 | 规模估计 | 门禁 |
|---|---|---|---|
| A | Z 写的词法器 | ~1.2k 行 Z | 全量 `.z` 语料上 token 计数与参考实现**逐文件一致** |
| B | Z 写的 parser → 同构 AST | ~6k 行 Z | AST 与 Zig 版逐节点对比一致 |
| C | Z 写的 checker | ~20k 行 Z | `tests/negative` 71 例诊断码/行列全一致 + `tests/cases` 全绿 |
| D1 | Z 写的 C 子集编译器 + ELF 写出（去掉 `zig cc`） | ~8–12k 行 Z | `--cc=self` 下 run.sh/tls13/benchmarks 全绿 |
| D2 | 跳过 C，IR → x86-64 + ELF | ~15k+ 行 Z | 同上，且 code_size/性能不退化 |

## 3. 本轮实际交付

1. **`z lex <file...>`**：用参考（Zig）词法器输出 `toks=<n> errors=<n>`，作为阶段 A 的
   **对齐判据**，已可用并有真实输出：
   ```
   $ ./zig-out/bin/z lex examples/hello.z tests/cases/chars.z
   examples/hello.z toks=24 errors=0
   tests/cases/chars.z toks=148 errors=0
   ```
   （口径：不计 newline 与三类注释，与 `compiler/src/token.zig` 的 Tag 表一致。）
2. **`docs/self-hosting.md`**：完整盘点、分阶段计划、Z 语言自身阻塞点清单。
3. 反例记录：`selfhost/lexer.z` 在阶段 A 起步时撞到两处 Z 自身摩擦（`*Struct` 参数同时读写
   多字段触发借用冲突；`mut` 参数标注），**本轮未完成即删除，未提交半成品**——按本文档
   「不把半成品接进主链路」的原则处理。

## 4. 阻塞点（需要先补强 Z 语言）

`*Struct` 字段读写的借用粒度、`mut` 参数语义、缺少类型别名/匿名结构体字面量/`u128`、
以及自举规模下的泛型单态化时间与内存。这些在阶段 A/B 里会持续暴露，需逐项修编译器自身。
