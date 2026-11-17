# RFC-0085: 编译器自举（用 Z 重写编译器）路线与阶段门禁

- 状态：**已接受（路线）**；**最终状态（M3-254）如下**
  - 阶段 A（词法）✅ 完成：191 个语料文件一致
  - 阶段 B1（token 流）✅ 完成：115 文件 / 708,748 行全等
  - 阶段 B2（声明级 AST）✅ 完成：115 文件全等
  - 阶段 B3（语句级 AST）**54/59**（5 个参考实现怪癖，未复制）
  - 阶段 C（checker）**83/83 负向用例逐行一致**，零错报零误报；剩余 8 例需 comptime 求值器或跨文件签名表
  - 阶段 D1（后端）**已接通 `z build --cc=self` 与 `z run --cc=self`**（用户程序编译路径不调 `zig cc`）：
    ELF + PE/COFF 写出器、函数与 System V 调用约定、多 return、递归、`/` `%`、控制流与任意嵌套、
    `for x in xs`、`break`/`continue`、数组与切片（`[]T`、内联 `a[0..]`）、结构体（字段读写、按值传参与返回）、
    枚举与 `.variant` match、字符串 + `.rodata`、`write_int`；与参考实现 **20 算法一致 + 3 组 stdout 逐字节**
  - **但非完整自举**：前端/词法/语法/检查仍是 Zig；后端工具需 `zig cc` 引导一次（stage-1）；语言子集不完整
  - 阶段 D2（IR → x86-64，跳过 C）未开始
  - Windows：编译期全通（winrt 6/6、wingui 7/7），Z 后端可产出结构合法的 `.exe`；
    **真机从未运行、IOCP 未实现**
- 详见 [`docs/self-hosting.md`](../docs/self-hosting.md)（含"交付结论（M3-254）"与最终门禁快照）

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
| A ✅ | Z 写的词法器 | 约 380 行 Z（`std/selflex.z`） | 180 语料文件 + 5 边界构造逐文件一致（`tests/selfhost` 7/7） |
| B1 ✅ | Z 写的**完整 token 流** | 约 330 行 Z（在 `std/selflex.z` 内） | 109 文件 / 644,625 行 token 流逐 token 一致（含 UTF-8 列宽） |
| B2 | Z 写的 parser → 同构 AST | ~6k 行 Z | AST 与 Zig 版逐节点对比一致 |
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
3. **阶段 A 完成**：`std/selflex.z`（Z 写词法器，约 380 行）+ `selfhost/lex.z`（CLI）+
   `tests/selfhost/run.sh`（**7/7**）：对 180 个语料文件与 5 个边界构造，`toks=`/`errors=`
   与参考实现完全一致。纠正的三处真实语义差异见 `docs/self-hosting.md` 阶段 A。
   注意：Z 版词法器目前**只做统计**（token 数与错误数），尚未产出 token 流/AST——
   那是阶段 B 的工作。

## 4. 阻塞点（需要先补强 Z 语言）

阶段 A 里实际有效的写法（已写入 `docs/self-hosting.md`）：可写参数 `*mut T`、字段写
`(*p).f = v`、同函数内先取局部再写、`not` 代替 `!`。仍存在的摩擦：无类型别名/匿名结构体
字面量/`u128`、自举规模下的泛型单态化时间与内存、以及本地模块导入需 `z.pkg` 依赖声明
（因此 Z 版词法器暂以 `std/selflex.z` 形式发布）。
