# RFC-0052: 语言级 `shared` + Send/Sync 检查深化

- 状态：**已实现（M3-35，2026-11-08）**
- 关联规范：§4.1（值/引用语义、shared 生命周期）、§4.3.4（跨线程 Send/Sync）
- 前置：RFC-0001（结构化并发）、RFC-0035

## 1. AST（Lead 冻结扩展）

- `TypeRef.Named.shared: bool = false`（`shared Foo` 命名类型/class 名标记；不新增 union variant，
  避免全仓穷尽 switch 连锁改动）。
- `StructDecl.is_shared: bool = false`（`shared class C {...}` / `shared struct S` 声明修饰）。

## 2. 语法（parser）

- **类型位置**：`shared T`（T 为命名类型起始：ident/self/dyn）→ `named{shared=true}`；后续不是命名
  类型起始时按普通类型名 `named{"shared"}`（向后兼容）。
- **声明位置**：`shared class C {...}` / `shared struct S {...}` → `is_shared=true`；仅当后续是
  `class`/`struct` 时消费 `shared`。
- instantiate 深拷贝保留新字段。

## 3. 语义（checker）

- `shared_agg_names`（predeclare 时 decl.is_shared，含泛型实例前缀匹配）+ `shared_type_ids`
  （resolveType 遇 named.shared 登记）。
- `isSendValue`/`isSendNamed`：shared class/struct 走 `shared=true` 字段递归（isSendShared）：
  `*mut`/raw/mutable 指针字段 → false（E0702）；str OK；嵌套递归。
- 非 shared 自定义 class 值 → E0702（现有近似保留，Channel 例外）；`shared C` 类型注解标记
  非 shared class 后 spawn OK。
- 证据：checker **409**（+7：shared class 全标量 OK、含 *mut E0702、非 shared class E0702、
  shared struct OK、嵌套含指针 E0702、str 字段 OK、shared 注解 spawn OK）；parser **151**（+3）。
- e2e `tests/cases/shared_class.z`（shared class 标量+str 字段、spawn 值 OK）+ 负向
  E0702_shared_pointer_field / E0702_nonshared_class_spawn；run.sh **39/39 + 67/67**。

## 4. 门禁

- `zig build test` rc=0；run.sh **39/39 + 67/67**；专项 e2e 全绿；fmt **228 文件**；docs_check PASS；
  coverage gate PASS；code_size PASS；lint gate 47 文件 0 error/23 warning。
- 限制（M4）：Send/Sync 为字段递归近似（无完整 trait 系统/自动推导）；`shared` 不引入运行时引用计数
  （std.refcount Arc 已有，语言级 shared 仅静态检查）；非命名类型前缀 shared（如 `shared [4]i32`）
  不支持（回退为类型名 "shared"）；无 borrow-of-shared 并发读写分析。
