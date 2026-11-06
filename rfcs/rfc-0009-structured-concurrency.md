# RFC-0009: 结构化并发 v1（`scope` / `spawn` / `detach` / 取消 / 原子与锁运行时）

- 状态：**已实现（M2-9a，2026-11-06）**
- 关联规范：§10.1.1（结构化并发默认、`scope`、`detach`）、§10.1.2（协作式取消、
  取消点、清理保证）、§10.3（共享状态/原子内存序）、§10.2（禁止每连接一线程作为
  默认模型——本 RFC 的线程载体仅 v1 过渡，见 §限制）
- 前置：M2-8 包管理；标准库 `std.sync`/`std.concurrency` 尚不存在

## 目标

在 OS 线程载体上实现**可验证的结构化并发最小闭环**：

1. `scope { ... }`：块作用域内的 `spawn` 任务有父子关系；scope 结束前必须全部 join 或取消；
2. `spawn f(args);`：在 scope 内启动子任务；
3. `detach f(args);`：显式游离任务（唯一允许"发射后不管"的写法，§10.1.1.2）；
4. **协作式取消**：child 错误或 scope 提前退出 → 取消标志置位；子任务在取消点
   （`check_cancelled()`）观察到 `.cancelled` 并退出；scope 保证 join（清理保证）；
5. 运行时提供 `Atomic*`/`Mutex`/`Condvar` 原语（供 std.sync / 后续 Channel 使用）。

**v1 明确限制（M3 交付）**：`spawn` 每次创建 OS 线程（非线程池/异步 I/O 运行时）；
无 `async fn`/`await`；无 Channel/select/背压（下一轮 M2-9b）；无跨线程 `Send/Sync`
静态检查（编译器暂不追踪，文档标注）。

## 语法

```z
scope {
    spawn worker(&counter, 100);       // 子任务，scope 结束前 join
    spawn worker(&counter, 100);
}
// scope 后：所有子任务已完成（或已取消并退出）

detach background_job(&config);         // 显式游离；fn 必须非失败且返回 void

scope {
    spawn long_job(&flag);
    if (fail) {
        return error.boom;              // scope 取消其余任务并 join 后向外返回
    }
}
```

- `scope { ... }` 是 block-like 表达式（`}` 后不需要 `;`）；M2-9a 其值类型为 `void`
  （作为值使用 → E0202）。
- `spawn`/`detach` 的 callee 必须是**命名函数调用**（顶层函数、静态分发方法、泛型实例）；
  不支持闭包/函数值（M3）。参数在父任务中求值并**移动/复制**进子任务（非 Copy 值
  移动后父侧不可再用，沿用 §4.2）。
- `spawn` 只能出现在 `scope` 内（否则 E0710）。

## 语义

1. **父子关系**：scope 拥有其内部所有 `spawn` 任务；scope 结束时无条件等待全部任务退出。
2. **错误传播**：scope 内子任务若返回错误，第一个错误被记录并触发取消；scope 正常
   结束时若存在子错误 → 若外层函数可失败则向外传播该错误，否则 E0711（编译期拒绝
   "不可失败函数里 spawn 失败任务"）。
3. **提前退出**：scope body 内 `return`/`break`/`continue`（跳出 scope）或错误传播时，
   生成代码先 `cancel`（置取消标志）再 join 所有子任务，然后才执行退出；**清理
   （`defer`）在取消后仍执行**（§10.1.2.4）。
4. **取消**：协作式。取消点 = `std.concurrency.check_cancelled()`（M2-9a 唯一取消点；
   阻塞通道/IO 在 M2-9b 加入）。取消错误为 `error.cancelled`，可被 `catch`。
5. **detach**：不加入 scope；fn 必须 `-> void` 且非 `!T`（E0712），错误处理与生命周期
   由调用方文档保证（§10.1.1.2）。detach 参数的所有权转移给游离任务。
6. **线程载体**：每个 spawn = 一个新 OS 线程（detach 同）；线程数上限默认 256（超限
   返回错误/panic 由运行时定义并在文档说明）。**这是 v1 过渡实现；§10.2 的异步 I/O +
   有界工作线程池在 M3 落地**，届时 `spawn` 语义不变、执行载体替换。

## 运行时 API（`runtime/zrt.h`，C ABI）

```c
typedef struct zrt_scope zrt_scope;

zrt_scope* zrt_scope_enter(void);           /* TLS current scope push */
int        zrt_scope_leave(zrt_scope*);      /* join all; returns first error code (0=ok) */
void       zrt_scope_cancel(zrt_scope*);     /* set cancel flag */
int        zrt_check_cancelled(void);        /* 0 if not cancelled; nonzero error code otherwise */
int        zrt_spawn(zrt_scope*, void* (*fn)(void*), void* args, size_t args_size);
int        zrt_detach_spawn(void* (*fn)(void*), void* args, size_t args_size);

/* 原子（默认 SeqCst；带显式内存序的变体见头文件注释） */
zrt_atomic_i32 zrt_atomic_i32_new(int32_t);
int32_t zrt_atomic_i32_add(zrt_atomic_i32*, int32_t);   /* returns old value */
int32_t zrt_atomic_i32_load(const zrt_atomic_i32*);
void    zrt_atomic_i32_store(zrt_atomic_i32*, int32_t);
/* i64/bool 类似；Mutex/Condvar 不透明句柄供 std.sync 使用 */

/* 线程 */
uint64_t zrt_thread_id(void);
```

- 线程/同步用 POSIX pthread（`zig cc -pthread`，musl 静态可用）；取消点为协作式检查，
  不使用 `pthread_cancel`。
- 运行时保证：`leave` 幂等、join 可重入安全、任务错误码只记录第一个；
  `scope_enter/leave` 维护 TLS 栈（嵌套 scope 支持）。
- 所有分配（任务结构、参数拷贝块）由运行时 malloc/free；**spawn 不承诺零分配**
  （错误路径仍零分配）。

## std 库

```z
// std/concurrency.z
pub fn check_cancelled() -> !void;          // extern zrt_check_cancelled
pub fn thread_id() -> u64;

// std/sync.z
pub class AtomicI32 { ... }                 // new/add/load/store/cas
pub class AtomicI64 { ... }
pub class Mutex { ... }                     // lock/unlock（Drop 不自动解锁，显式 defer）
pub class Condvar { ... }
```

## 诊断

| 码 | 含义 |
|---|---|
| E0710 | `spawn` 不在 `scope` 内 |
| E0711 | 非失败函数内的 `scope` 含失败 `spawn`（错误无法传播） |
| E0712 | `detach` 目标可失败或返回非 void |
| E0713 | `spawn`/`detach` 目标不是可静态解析的命名函数（闭包/函数值 M3） |
| E0714 | scope 作为值使用（M2-9a 仅支持语句/void） |

## 测试

- runtime C 自测：join 正确性（1000 次 spawn/join 计数）、取消传播、嵌套 scope、
  detach 完成、原子操作正确性（多线程累加 = 期望值）、线程上限行为。
- codegen e2e：scope + 两个 worker 原子累加（确定性 200/400）；取消场景（body 返回错误 →
  子任务观察 `.cancelled` 并设置标志 → scope 传播错误 → 外部 catch 后打印确定值）；
  detach 任务通过原子标志通知完成（有界自旋等待）。
- checker 负向：E0710/E0711/E0712/E0713/E0714。
- 并发压力：`tests/cases/concurrency_stress.z` 或基准（100 任务 × 1000 原子加，校验总数），
  CI 快速模式。

## 门禁

- `zig build test` 全绿；`tests/run.sh` 正/负向新增且稳定（多次运行结果一致）；
- 生成 C 0 warning；`-pthread` 静态链接；runtime C 自测全绿；
- 旧用例零回归；文档明确标注"每 spawn 一线程，非 §10.2 目标模型（M3 替换）"。

## 风险

1. 线程即任务的载体在高压场景不满足 §10.2/§10.6（高并发门禁），本轮**不声称**达标；
   M3 的异步运行时是硬性后续。
2. 取消是协作式，无法强制终止；不响应取消点的任务会阻塞 scope 退出（与规范一致）。
3. 无 `Send/Sync` 静态检查：跨线程共享由用户用 Atomic/Mutex 保证，文档标注 M3 补。
4. 数据竞争调试困难：测试用确定性计数与 join 保证可复现。

---

## 实现记录（M2-9a 落地）

- 运行时（runtime/zrt.{c,h}）：TLS scope 栈、`enter/leave/cancel`、`zrt_spawn`/`zrt_detach_spawn`
  （args 堆拷贝、thunk 返回错误码）、`zrt_check_cancelled`、SeqCst 原子 `zrt_atomic_i32/i64/bool`、
  Mutex/Condvar（uint64 句柄）、线程上限 256（超限返回 `ZRT_ERR_THREAD_LIMIT` 不 panic）；
  C 自测 **123 checks / 0 failures**（1000 spawn/join、64 并发累加、嵌套 scope、取消传播、
  子错误取消兄弟、detach、leave 幂等、上限行为）。
- parser：`scope {}`（`Expr.scope_block`）、`spawn f(args);`/`detach f(args);`（`Stmt.spawn_stmt`，
  callee=完整 call 表达式，非 call → checker E0713）；`instantiate` 克隆新节点。
- checker：scope 栈、E0710–E0714、spawn 参数移动、泛型 spawn `call_mangled`；
  另加 `&expr as *mut T`（ref→raw）**仅 unsafe** 转换（E0701 门禁）以支撑 `std.sync`。
- codegen：scope 作为 cleanup 统一 unwind（正常 leave / 提前 cancel→defers→join）、
  spawn/detach 站点 args+thunk、`-pthread` 静态链接；e2e 输出
  `counter=200 nested=400 caught=boom cancelled=true detached=true thread_ok=true`（3 次 sha256 一致）。
- std：`std/concurrency.z`（`check_cancelled`、`thread_id`）、`std/sync.z`（`#![unsafe]`；
  AtomicI32/I64、Mutex、Condvar）。
- code_size 门禁升级为 **双指标**（A=C lines 主指标 / B=二进制 / C=monomorph 信息性）；
  M2-9a 运行时固定体积 +13.9%（C lines 不变）已由 Lead 评审重基线（reason/reviewed_by 入库）。
- 限制（已入文档）：每 spawn 一 OS 线程（非 §10.2 目标模型，M3 替换）、无 Send/Sync 静态检查、
  无 Channel/select/背压（M2-9b）、无 async fn；`let` 原子变量写不回写（用 `var`/引用）；
  无一元 `!`。
