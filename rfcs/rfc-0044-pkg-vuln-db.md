# RFC-0044: `z pkg audit` 离线漏洞库（本地 TSV + JSON）

- 状态：**已实现（M3-27，2026-11-08）**
- 关联规范：§13.3（供应链安全/漏洞库）、§19.2.8（审计门禁）、RFC-0008（包管理）
- 前置：RFC-0022（包管理）、RFC-0026（注册表签名/yank）

## 1. 实现

- `z pkg audit [--vuln-db FILE] [--json]`：在既有 verify + 供应链报告之上增加**本地漏洞库匹配**：
  - 库格式 TSV：`id\tdependency\tversion_req\tseverity\tdescription`（`#` 注释/空行跳过；行数 ≤1000；
    文件 ≤1MiB；description 截断 256B）；
  - `version_req`：`*`、精确版本、`>=X`、`<X`（点分数字版本比较，非数字回退字典序）；
  - 默认库路径 `$Z_VULN_DB`；未提供/未设置时保持原 offline 提示（exit 0，不失败）；
  - 命中：输出 `vuln: <id> <name>@<version> severity=<sev> <desc>`；**exit 1**（审计失败）；
    无命中且库有效：exit 0；库不可读/超限：exit 2 + 明确错误；
  - `--json`：`{"vulnerable":[{"id","dependency","version","severity","description"}],"count":N}`。
- 安全：只读本地文件、不联网、不解析可执行内容；行/大小/描述长度上限。
- 使用文档：`z pkg audit --vuln-db advisories.tsv` 或 `Z_VULN_DB=... z pkg audit`。

## 2. 证据

- pkg 单测 **29**（+1：versionReqMatches/versionCompare 边界）；`tests/pkg_run.sh` **17/17**（+3：
  `--vuln-db` 命中 exit1 + vuln 行、无命中 exit0、`--json` count=1/id/severity，3 次稳定）；
  `sh tests/run.sh` 36/61 不回归；fmt canonical。
- 真实输出：`vuln: CVE-9999-1 mylib@0.1.0 severity=high demo vulnerability`（exit 1）；
  JSON `{"vulnerable":[{"id":"CVE-9999-1","dependency":"mylib","version":"0.1.0","severity":"high",
  "description":"demo vulnerability"}],"count":1}`。

## 3. 限制（M4）

无在线漏洞源/自动更新（需本地库）；无 CVSS 评分/影响范围/修复建议；版本比较为简单点分数字，
不支持 caret/tilde/预发布；仅匹配直接 lock 包（不做传递依赖图分析）；无 TLS/镜像签名验证。
