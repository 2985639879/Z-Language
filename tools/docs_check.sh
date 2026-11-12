#!/bin/sh
# 文档一致性门禁（M2-27）：必需文件、相对链接、关键数字、RFC 状态、章节覆盖、诊断码覆盖。
# 只校验"当前状态"文字与结构；历史附录（附 1–28）里的当轮数字允许保留。
set -u
cd "$(dirname "$0")/.." || exit 2
fail=0

ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

# 1) 必需文件
for f in README.md ROADMAP.md AGENTS.md docs/INDEX.md docs/m1-language.md docs/architecture.md \
         docs/compliance-report.md docs/spec-compliance.md docs/m1-report.md docs/diagnostics.md \
         docs/language-abi.md docs/packages.md docs/safety-checks.md rfcs/README.md \
         language-spec/Z-Language-Spec-v8.0.md runtime/README.md; do
    [ -f "$f" ] && ok "exists $f" || bad "missing $f"
done

python3 - <<'PY' || exit 1
import re, glob, os, sys
fail = []
def bad(msg):
    print("FAIL", msg)
    fail.append(msg)

# 2) 相对 markdown 链接解析（README/docs/rfcs/adr/AGENTS）
link_re = re.compile(r'\[[^\]]*\]\(([^)]+)\)')
files = ['README.md','ROADMAP.md','AGENTS.md'] + glob.glob('docs/*.md') + glob.glob('rfcs/*.md') + glob.glob('adr/*.md')
for f in files:
    base = os.path.dirname(f) or '.'
    for m in link_re.finditer(open(f, encoding='utf-8').read()):
        target = m.group(1).strip()
        if target.startswith(('http://','https://','mailto:','#')):
            continue
        path = target.split('#')[0]
        if not path:
            continue
        resolved = os.path.normpath(os.path.join(base, path))
        if not os.path.exists(resolved):
            bad(f"broken link {f} -> {target}")

def read(f):
    return open(f, encoding='utf-8').read()

# 3) 当前数字一致（live 文本，排除历史附录取段）
UNIT = '1704'
LIVE = {p: read(p) for p in ['README.md','docs/m1-report.md','docs/compliance-report.md','docs/spec-compliance.md']}
for p, text in LIVE.items():
    # 去掉 spec-compliance 的附录（## 附）段落再查主数字
    live_text = re.split(r'\n## 附', text)[0] if p == 'docs/spec-compliance.md' else text
    if p == 'docs/m1-report.md':
        live_text = re.split(r'\n## 附录', live_text)[0]
    for token, label in [(UNIT, 'unit count'), ('51/51', 'positive e2e'), ('79/79', 'negative e2e'), ('262 文件', 'fmt count')]:
        if token not in live_text:
            bad(f"{p}: missing {label} ({token})")
    for stale in ['1234 项','1266 项','1284 项','1279 项','1240 项']:
        if stale in live_text:
            bad(f"{p}: stale number {stale}")
# 历史 1178 只允许与"当轮/历史/附"同段出现
for p in ['docs/m1-report.md','docs/spec-compliance.md','docs/compliance-report.md']:
    for i, line in enumerate(read(p).splitlines(), 1):
        if '1178' in line and not any(k in line for k in ('当轮','历史','附','M2-14')):
            bad(f"{p}:{i}: historical 1178 without marker")

# 4) README/docs 头部里程碑
for p in ['README.md','docs/architecture.md','docs/language-abi.md','docs/diagnostics.md',
          'docs/spec-compliance.md','docs/compliance-report.md','docs/INDEX.md']:
    if 'M3-163' not in read(p):
        bad(f"{p}: header/milestone not M3-163")
if 'M3-163' not in read('docs/m1-report.md'):
    bad("docs/m1-report.md: title not M3-163")

# 5) RFC 状态（0003 提案除外）
for f in sorted(glob.glob('rfcs/rfc-*.md')):
    text = read(f)
    if '0003' in os.path.basename(f):
        continue
    if ('已实现' not in text) and ('已接受' not in text):
        bad(f"{f}: status not 已实现/已接受")
idx = read('rfcs/README.md')
for f in sorted(glob.glob('rfcs/rfc-*.md')):
    if os.path.basename(f) not in idx:
        bad(f"rfcs/README.md: index missing {os.path.basename(f)}")

# 6) spec-compliance 章节覆盖 + 附录连续
sc = read('docs/spec-compliance.md')
for n in range(0, 25):
    if not re.search(r'\| §%d([.\-–]| )' % n, sc):
        bad(f"docs/spec-compliance.md: missing spec section row §{n}")
nums = [int(m.group(1)) for m in re.finditer(r'^## 附 (\d+)：', sc, re.M)]
if nums != list(range(1, len(nums) + 1)) or len(nums) < 28:
    bad(f"docs/spec-compliance.md: appendix numbering not contiguous 1..N (N>=28): {nums}")

# 7) m1-language 结构/过时陈述
ml = read('docs/m1-language.md')
if ml.find('### 4.5.3') > ml.find('### 4.5.4'):
    bad("docs/m1-language.md: 4.5.3 must precede 4.5.4")
for stale in ['泛型 interface/impl = M3', '仍不支持（M2-7）：泛型 interface', '无 TLS/HTTP2/WebSocket/FastCGI']:
    if stale in ml:
        bad(f"docs/m1-language.md: stale claim {stale!r}")
for need in ['4.5.5 泛型 interface', '10.10 网络客户端', '10.11 OTLP', '10.12 快照测试', '## 14. 当前明确不支持']:
    if need not in ml:
        bad(f"docs/m1-language.md: missing section {need!r}")

# 8) 诊断码：源码中出现的 E 码必须在目录中
codes = set()
for f in glob.glob('compiler/src/*.zig'):
    codes |= set(re.findall(r'E[0-9]{4}', read(f)))
diag = read('docs/diagnostics.md')
for c in sorted(codes):
    if c not in diag:
        bad(f"docs/diagnostics.md: missing code {c}")

# 9) README 指向文档索引；INDEX 链接关键文档
if 'docs/INDEX.md' not in read('README.md'):
    bad("README.md: missing docs/INDEX.md link")
idxtext = read('docs/INDEX.md')
for need in ['m1-language.md','architecture.md','spec-compliance.md','compliance-report.md',
             'diagnostics.md','language-abi.md','packages.md','safety-checks.md','ROADMAP.md']:
    if need not in idxtext:
        bad(f"docs/INDEX.md: missing {need}")

if fail:
    print(f"docs_check: {len(fail)} problem(s)")
    sys.exit(1)
print("docs_check: OK (files/links/numbers/RFC/coverage/diagnostics)")
PY
rc=$?
[ "$rc" -eq 0 ] || fail=1
[ "$fail" -eq 0 ] && echo "RESULT: PASS" || { echo "RESULT: FAIL"; exit 1; }
