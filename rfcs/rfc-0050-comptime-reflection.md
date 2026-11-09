# RFC-0050: comptime 反射原语（@sizeOf/@alignOf/@fieldCount/@typeKind + 类型布局）

- 状态：**已实现（M3-33，2026-11-08；comptime 块内；完整 @typeInfo/字段遍历 M4）**
- 关联规范：§5.3（comptime 反射类型结构）、§7（类型布局）
- 前置：RFC-0004/0007（comptime 块/@sizeOf）、RFC-0039（comptime 数组）

## 1. 类型参数（parser）

- 白名单 `builtinTakesTypeArg`：`@sizeOf`（RFC-0007）+ `@alignOf`/`@fieldCount`/`@typeKind`；
  括号内优先按 TypeRef 试解析（成功且紧跟 `)` → `Expr.builtin.type_arg`，args 空；失败静默回退表达式
  参数，与 @sizeOf 完全一致）；未知 builtin 仍走表达式参数（checker 报错）。

## 2. 布局与求值（checker，comptime 块内）

- `typeLayout`（64-bit 保守 C 布局，递归 depth 32）：标量 bool/char 1/1、i8/u8 1/1、i16/u16 2/2、
  i32/u32 4/4、i64/u64/usize/isize 8/8、i128/u128 16/16、f32 4/4、f64 8/8；str/slice 16/8；
  ptr/raw/many/fn 8/8；数组 `[N]T` size=N*size(T)、align=align(T)；struct/class 声明顺序自然对齐 +
  尾部 padding；union max size/align；enum C int 4/4；dyn 16/8。
- comptime 块内 builtin：`@sizeOf`/`@alignOf` → usize 常量（期望注解优先/默认 i64）；
  `@fieldCount` → struct/union/class 字段数（enum 等 E0512）；`@typeKind` → i32 码
  （0=int,1=float,2=bool,3=char,4=str,5=struct/union/class,6=enum,7=array,8=ptr(含slice/fn),
  9=interface/dyn,10=other）；type_arg 缺失/非类型 → E0512；不支持布局 → E0512「layout is not
  supported」（void/unknown/comptime 标量/optional/error union/interface/未知 named）。
- 结果写入 `Program.comptime_values`（整数常量），codegen 走既有 comptime 字面量路径。

## 3. 证据

- parser **148**（+3：三 builtin type_arg/复合类型/表达式回退）；checker **402**（+10：Point 8/4/2/5、
  `[4]i32` 16/4/7、enum 4/4/6、嵌套 struct、标量表、`@sizeOf(void)` E0512、`@fieldCount(1)` E0512）。
- e2e `tests/cases/comptime_reflection.z`（SZ=16/AL=8/FC=2/TK=5）+ 负向
  E0512_reflection_unsupported（@sizeOf(void)）/ E0512_reflection_fieldcount_nontype（@fieldCount(1)）；
  run.sh **38/38 + 65/65**。
- 限制（M4）：仅 comptime 块内（块外 @alignOf/@fieldCount/@typeKind 未接入运行时；@sizeOf 保持原
  行为）；无 packed/显式 align 属性；enum 固定 4/4；interface/dyn/optional/error-union 有 typeKind
  码但无 size/align 布局；`@fieldCount` 不含 enum 变体数；无 @typeName/字段遍历（完整 @typeInfo）。

## 4. 门禁

- `zig build test` rc=0；run.sh **38/38 + 65/65**；专项 e2e 全绿；fmt **225 文件**；docs_check PASS；
  coverage gate PASS；code_size PASS；lint gate 47 文件 0 error/23 warning。
