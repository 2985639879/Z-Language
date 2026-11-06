# RFC-0008: 包管理最小闭环（离线、路径依赖、锁文件、SBOM）

- 状态：**已实现（M2-8，2026-11-06）**
- 关联规范：§13.1（清单/版本/依赖/API 面）、§13.2（Zig 依赖 A/B 级）、
  §13.3（SemVer/命名空间/发布/yank/deprecate/锁定/供应链安全/审计/私有注册表）、
  §13.4（edition）、§7.4（按需引用）、§19.2 门禁 17
- 前置：`z.pkg` 已被 `monomorph_budget` 使用（§5.4）；pipeline 目前只解析 `import std.*`

## 目标（M2-8 最小闭环，严格离线）

让一个 Z 项目可以：

1. 用 `z.pkg` 声明依赖（**路径依赖**为主，版本约束校验）；
2. 用 `z pkg add/remove/update` 维护依赖，生成/更新可提交的 `z.lock`（完整依赖图 + 内容哈希）；
3. 用 `z pkg verify` 在 CI 校验清单、锁文件、依赖内容三方一致；
4. `import <pkg>.<module>;` 从依赖包解析源码并参与编译（pipeline 多包合并）；
5. `z pkg sbom` 生成 CycloneDX 风格 SBOM（组件 + 哈希），`z pkg audit` 做离线审计；
6. `z pkg publish --dry-run` 校验可发布性并输出内容哈希（**不联网**）。

**明确不做（M3，离线工具链无法闭环）**：公共/私有注册表网络协议、真实 publish/yank/deprecate、
签名密钥托管、在线漏洞库扫描。这些命令给出显式 "offline: not supported" 错误与文档指引，
**不假装成功**（§23.1 诚实原则）。

## 清单（`z.pkg`）扩展

```toml
[package]
name = "app"
version = "0.1.0"
edition = "z2026"
description = "demo app"
license = "MIT"

[dependencies]
mylib = { path = "../mylib", version = "^0.1.0" }

[zig-dependencies]
# A 级（编译期静态集成）默认；B 级必须显式 level = "B" 并说明理由（§7.1/§13.2）
somezig = { url = "https://example.invalid/somezig.tar.gz", hash = "sha256-...", level = "A" }

[compiler]
monomorph_budget = 256
```

- 解析器为 **TOML 子集**：表头、字符串、整数、内联表 `{ k = v }`、注释；不支持数组/多行字符串
  （需要时 M3 换完整 TOML）。
- 版本约束支持：精确 `1.2.3`、`^1.2.3`（兼容）、`~1.2.3`（补丁级）；其它形式报错。
- `name` 必须匹配 `[a-z][a-z0-9-]*`（§13.3.2）；`version` 必须 SemVer 2.0；`edition` 必须已知。
- `zig-dependencies` 中 `level` 缺省 A；B 必须带 `reason` 字段（否则报错）。

## 锁文件（`z.lock`，JSON、确定性、可提交）

```json
{
  "lock_version": 1,
  "generator": "z 0.1.0",
  "packages": [
    {
      "name": "mylib",
      "version": "0.1.0",
      "source": "path+../mylib",
      "sha256": "…64 hex…",
      "constraint": "^0.1.0",
      "dependencies": []
    }
  ]
}
```

- `packages` 按 name 排序；**不含时间戳/机器路径**（可复现，§P2-9）。
- `sha256` = 依赖目录的确定性树哈希：相对路径排序后对 `path\0content\0` 逐文件 SHA-256；
  排除 `.git`、`zig-out`、`.zig-cache`、`build`、`z.lock`。
- 传递依赖：路径依赖的 `z.pkg` 中 `[dependencies]` 递归解析（深度上限 64、环检测），
  全部写入锁文件（§13.3.5）。
- 编辑 `z.pkg` 后未更新锁文件 → `z pkg verify` 失败（CI 门禁）。

## 命令

| 命令 | 行为 | 退出码 |
|---|---|---|
| `z pkg add <path> [--name N] [--version V]` | 校验目标包、写入清单、重算锁 | 0/1/2 |
| `z pkg remove <name>` | 从清单移除并重算锁 | 0/1/2 |
| `z pkg update` | 重解析全部依赖、写锁（内容哈希变化可见） | 0/1/2 |
| `z pkg list` | 打印依赖树（名称/版本/来源/哈希前 12 位） | 0 |
| `z pkg verify` | 清单↔锁↔内容哈希一致性（CI） | 0 一致 / 1 不一致 |
| `z pkg audit` | verify + 供应链报告；离线漏洞库 → 明确提示不可用（不阻塞） | 0/1 |
| `z pkg sbom [-o file]` | 输出 CycloneDX-lite JSON（组件名/版本/哈希/来源） | 0 |
| `z pkg publish --dry-run` | 校验 name/version/edition、计算包内容哈希并打印 | 0；真实发布 → 2（offline） |
| `z pkg yank / deprecate` | 需要注册表 → 明确 offline 错误 | 2 |

## 导入解析（pipeline 扩展）

- 项目根发现：从输入文件所在目录向上找 `z.pkg`（最多到根）；找不到则无包依赖。
- `import <pkg>.<module>;` → `<dep root>/src/<module>.z`；`import <pkg>.<a>.<b>;` →
  `<dep root>/src/<a>/<b>.z`；`import std.*` 保持内置解析。
- 模块名即完整导入名（`mylib.util`），与 std 模块同等多包合并；不得与 `std.*` 或同项目模块重名。
- 依赖不存在/哈希不匹配时：**编译报错**（diagnostic 提示 `z pkg update/verify`），不静默降级。
- 按需引用（§7.4）：未被 import 的依赖不进入编译单元。

## 门禁

- `tests/pkg_run.sh`：建 fixture（lib+app）→ `z pkg add` → build/run app（跨包 import）→
  verify/audit/sbom/publish --dry-run → 改依赖文件 → verify 应失败 → 恢复 → 全绿；负向覆盖
  清单语法错误、版本约束不满足、环依赖、缺失依赖目录。
- CI：仓库自身 `z pkg verify`（无依赖时 trivially 通过）+ `tests/pkg_run.sh`。
- `z pkg verify` 要求锁文件与清单一致；`--update-baseline` 语义不适用于此（用 `z pkg update`）。

## 风险与诚实边界

1. 离线无法验证真实依赖获取；路径依赖只覆盖源码同机场景。注册表协议/签名/漏洞库 = M3。
2. 树哈希不含文件 mtime/权限（可复现优先）；符号链接按目标内容处理（M3 细化）。
3. TOCTOU：verify 与 build 之间依赖被改可能不一致；CI 建议顺序 verify → build。
4. `[zig-dependencies]` 在 M2-8 只做**清单/lock/SBOM 记账与 A/B 标注**，不执行网络下载；
   需本地 vendor 的 Zig 依赖放 M3（需 build.zig.zon 集成）。

---

## 实现记录（M2-8 落地）

- `compiler/src/pkg.zig`：TOML 子集、SemVer（精确/^/~）、SHA-256 树哈希（排序路径+内容，排除
  `.git/zig-out/.zig-cache/build/z.lock`）、确定性 `z.lock`（无时间戳；packages/zig_packages 排序；
  传递依赖递归/环检测/深度 64/逐边约束）、`add/remove/update/list/verify/audit/sbom/publish --dry-run`，
  `yank/deprecate` → offline exit 2；`dependencyRoots` 供 pipeline。
- pipeline：项目根发现 + `pkg.dependencyRoots`；`import pkg.module` / `pkg.a.b` / `pkg` 根解析；
  多包合并/环检测/按需加载；`LockMissing`/`LockStale`/`ManifestInvalid` → 明确编译错误 + 提示
  `z pkg update` / `z pkg verify`。
- 测试：`pkg.zig` 22 项、`pipeline.zig` 295 项；`tests/pkg_run.sh` 14/14（正向+负向含篡改/版本约束/
  清单语法/yank offline）；跨包 app 输出 `7/42/5`。
- 诚实边界（M3）：注册表协议、真实 publish/yank/deprecate、签名密钥、在线漏洞库、
  `[zig-dependencies]` 下载、完整 TOML、per-module 预算。
