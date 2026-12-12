#!/usr/bin/env bash
# SukiSU-Nova builtin 分支内核 UAPI 动态同步（对齐官方 main 分支管理器）
#
# 背景：
#   builtin 分支（内建+SUSFS 产品线）与官方 main 分支相互独立，
#   官方管理器 APK 始终按 main 分支构建。main 的 uapi/supercall.h
#   抬升 KERNEL_SU_UAPI_VERSION 时（如 3b60791 把 UAPI 升到 6 并新增
#   KSU_IOCTL_LOOKUP_SYMBOLS / KSU_GET_INFO_FLAG_PREINIT），builtin 检出
#   的内核 UAPI 落后于管理器，管理器 requiresNewKernel = true，
#   首页报"需要更新内核"（Natives.kt: managerUAPIVersion > kernelUAPIVersion）。
#
# 本脚本动态移植：读取官方 main 的 uapi/supercall.h，将其相对 builtin
# 检出缺失的「UAPI 常量声明 + KSU_GET_INFO_FLAG_* 位 + 新增 ioctl 常量 +
# struct ksu_lookup_symbols_cmd」按官方原文追加到 builtin 头文件，
# UAPI 号抬到与 main 一致。内核侧配套能力（LOOKUP_SYMBOLS 处理器、
# symbol_resolver）自 2026-11-28 起由上游 builtin 自带，本脚本不再注入。
#
# 移植均为内容检测：已包含则跳过，重复执行幂等；上游 builtin 自行同步
# UAPI 后同样自动跳过。
#
# 用法: sync_uapi.sh [KernelSU 目录]（调用方工作目录需为 $KERNEL_ROOT，
#       需可访问官方仓库 raw.githubusercontent.com）

set -eo pipefail

KSU_DIR="${1:-KernelSU}"

fail() {
  echo "::error::$1"
  exit 1
}

[ -d "$KSU_DIR" ] || fail "未找到 KernelSU 目录: $KSU_DIR"

COMPAT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# builtin 分支: kernel/include/uapi/supercall.h；main 分支: uapi/supercall.h
UAPI_FILE=""
for f in "$KSU_DIR/kernel/include/uapi/supercall.h" "$KSU_DIR/uapi/supercall.h"; do
  if [ -f "$f" ]; then
    UAPI_FILE="$f"
    break
  fi
done
[ -n "$UAPI_FILE" ] || fail "未找到 supercall.h，SukiSU-Nova 源码布局可能已变化"

read_uapi() {
  grep -ohE 'KERNEL_SU_UAPI_VERSION[^0-9]*[0-9]+' "$1" | grep -oE '[0-9]+' | tail -n 1
}

# 取官方 main 的 supercall.h（web 布局，UAPI 定义以 static const 发布）
MAIN_URL="https://codeberg.org/ShirkNeko/SukiSU/raw/branch/main/uapi/supercall.h"
MAIN_FILE=$(mktemp)
MAIN_JSON=""
for ATTEMPT in 1 2 3; do
  if curl -sL --fail --max-time 60 -o "$MAIN_FILE" "$MAIN_URL" && [ -s "$MAIN_FILE" ]; then
    break
  fi
  echo "拉取官方 main supercall.h 失败，重试 ($ATTEMPT/3)..."
  sleep 5
done
[ -s "$MAIN_FILE" ] || fail "无法拉取官方 main uapi/supercall.h，UAPI 同步中止"

MAIN_UAPI=$(read_uapi "$MAIN_FILE")
CUR_UAPI=$(read_uapi "$UAPI_FILE")
echo "官方 main UAPI 版本: ${MAIN_UAPI:-未知}, builtin 检出当前 UAPI 版本: ${CUR_UAPI:-未知}"
[ -n "$MAIN_UAPI" ] || fail "官方 main supercall.h 中未解析到 KERNEL_SU_UAPI_VERSION"

if [ "${CUR_UAPI:-0}" -ge "$MAIN_UAPI" ]; then
  echo "builtin 检出 UAPI >= 官方 main（$CUR_UAPI >= $MAIN_UAPI），无需同步，跳过"
  rm -f "$MAIN_FILE"
  exit 0
fi

python3 - "$UAPI_FILE" "$MAIN_FILE" <<'PYEOF'
import sys, re

uapi_path, main_path = sys.argv[1], sys.argv[2]
uapi = open(uapi_path, encoding="utf-8", errors="surrogateescape").read()
main = open(main_path, encoding="utf-8", errors="surrogateescape").read()

def read_num(text, name):
    # 只看同一行，避免被注释/结构体里的同名串串到下一个数字
    m = re.search(re.escape(name) + r"[^\n0-9]*(\d+)", text)
    return int(m.group(1)) if m else None

main_ver = read_num(main, "KERNEL_SU_UAPI_VERSION")
cur_ver = read_num(uapi, "KERNEL_SU_UAPI_VERSION")
if not main_ver:
    print("::error::官方 main supercall.h 缺少 KERNEL_SU_UAPI_VERSION")
    sys.exit(1)

changed = []

# 常量声明风格跟着目标文件走（2026-12 起上游 builtin 与 main 都改用 #define，
# 更早的检出用 DECLARE(...) 或 static const；三种都要能写回去，否则移植出来的
# 常量在目标布局里不是编译期常量，或者直接语法不通）
if re.search(r"^#define\s+KERNEL_SU_UAPI_VERSION\b", uapi, re.M):
    style = "define"
elif "#define DECLARE" in uapi:
    style = "declare"
elif re.search(r"^static const __u32 KERNEL_SU_UAPI_VERSION\b", uapi, re.M):
    style = "const"
elif re.search(r"^#define\s+KSU_[A-Z0-9_]+\b", uapi, re.M):
    style = "define"
else:
    style = "const"

def parse_decls(text):
    decls = {}
    for m in re.finditer(r"^#define\s+(\w+)\s+([^\n]+?)\s*$", text, re.M):
        decls.setdefault(m.group(1), (None, m.group(2)))
    for m in re.finditer(r"^static const (\w[\w\s\*]*?)\b(\w+)\s*=\s*([^;\n]+);", text, re.M):
        decls.setdefault(m.group(2), (m.group(1), m.group(3)))
    return decls

main_decls = parse_decls(main)

# 移植 builtin 缺失的 struct（必须先于引用它的 _IOW 常量声明，且落在 include
# guard 内，否则 supercall.h 多次 include 会重复定义）
struct_re = re.compile(r"^struct (\w+) \{(?:[^{}])*?\};", re.M | re.S)
main_structs = []
for m in struct_re.finditer(main):
    main_structs.append((m.group(1), m.group(0)))

missing_structs = [(n, t) for n, t in main_structs if not re.search(r"struct\s+" + re.escape(n) + r"\s*\{", uapi)]
missing_decls = {n: v for n, v in main_decls.items() if not re.search(r"\b" + re.escape(n) + r"\b", uapi)}

# 插入锚点：flag 区块之后（guard 内、struct/常量使用之前）。
# 依次尝试 #define / DECLARE / static const 三种写法，都不中时退回插在
# struct ksu_get_info_cmd 之前，避免上游换风格时整步直接失败。
anchor_pats = [
    r"^#define\s+KSU_GET_INFO_FLAG_PR_BUILD[^\n]*\n",
    r"^DECLARE\(__u32,\s*KSU_GET_INFO_FLAG_PR_BUILD[^\n]*\n",
    r"^static const __u32 KSU_GET_INFO_FLAG_PR_BUILD[^\n]*\n",
    r"^#define\s+KERNEL_SU_UAPI_VERSION[^\n]*\n",
    r"^DECLARE\(__u32,\s*KERNEL_SU_UAPI_VERSION[^\n]*\n",
    r"^static const __u32 KERNEL_SU_UAPI_VERSION[^\n]*\n",
]
anchor = None
for pat in anchor_pats:
    anchor = re.search(pat, uapi, re.M)
    if anchor:
        break
pos = None
if anchor:
    pos = anchor.end()
else:
    m = re.search(r"^struct ksu_get_info_cmd \{", uapi, re.M)
    if m:
        pos = m.start()
if pos is None:
    print("::error::builtin supercall.h 缺常量/struct 插入锚点（UAPI/FLAG 区块）")
    sys.exit(1)

def emit(name, ctype, value):
    if style == "define":
        return "#define %s %s\n" % (name, value)
    if style == "declare":
        return "DECLARE(%s, %s, %s);\n" % (ctype or "__u32", name, value)
    return "static const %s %s = %s;\n" % (ctype or "__u32", name, value)

block = "\n// synced from SukiSU-Nova main uapi/supercall.h (dynamic UAPI sync)\n"
for sname, text in missing_structs:
    block += text + "\n"
    changed.append("struct " + sname)
for name, (ctype, value) in missing_decls.items():
    block += emit(name, ctype, value)
    changed.append(name)
if missing_decls:
    block += "\n"

uapi = uapi[:pos] + block + uapi[pos:]

# 抬升 UAPI 号到官方值（三种声明写法都认；目标文件里连声明都没有时补一条）
if cur_ver is None:
    block_ver = {"define": "#define KERNEL_SU_UAPI_VERSION %d\n" % main_ver,
                 "declare": "DECLARE(__u32, KERNEL_SU_UAPI_VERSION, %d);\n" % main_ver,
                 "const": "static const __u32 KERNEL_SU_UAPI_VERSION = %d;\n" % main_ver}[style]
    uapi = uapi[:pos] + block_ver + uapi[pos:]
    changed.append("KERNEL_SU_UAPI_VERSION (缺失) -> %d" % main_ver)
elif cur_ver < main_ver:
    pat = (r"((?:#define\s+KERNEL_SU_UAPI_VERSION|DECLARE\(__u32,\s*KERNEL_SU_UAPI_VERSION"
           r"|static const __u32 KERNEL_SU_UAPI_VERSION)\s*[,=]?\s*)\b%d\b" % cur_ver)
    bumped = re.sub(pat, r"\g<1>%d" % main_ver, uapi, count=1)
    if bumped != uapi:
        uapi = bumped
        changed.append("KERNEL_SU_UAPI_VERSION %d -> %d" % (cur_ver, main_ver))

if not changed:
    print("supercall.h: 无需移植（UAPI 号与常量均已包含），声明风格 %s" % style)
else:
    open(uapi_path, "w", encoding="utf-8", errors="surrogateescape").write(uapi)
    print("supercall.h: 声明风格 %s" % style)
    for c in changed:
        print("supercall.h: 移植 %s" % c)
PYEOF

# ---------------- 内核侧能力：上游已内置，不再注入 ----------------
# 2026-11-28 起 builtin 自带 kernel/infra/kallsyms.h（find_kernel_symbol_exact /
# ksu_lookup_kernel_symbols 宏）与 supercall/dispatch.c 的 LOOKUP_SYMBOLS 处理器，
# main 分支也有 infra/symbol_resolver；本脚本只负责抬升 UAPI 号与补齐常量，
# 不再分发 resolver 源码或接线，避免与上游同名符号冲突（kallsyms.h 把
# find_kernel_symbol_exact 定义为宏，注入的函数会被改名/重复定义）。

FINAL_UAPI=$(read_uapi "$UAPI_FILE")
[ "${FINAL_UAPI:-0}" -eq "$MAIN_UAPI" ] || fail "UAPI 号校验失败（期望 $MAIN_UAPI，实际 ${FINAL_UAPI:-未知}）"
echo "UAPI 同步完成：builtin 检出 UAPI $CUR_UAPI -> $FINAL_UAPI（官方 main $MAIN_UAPI）"
rm -f "$MAIN_FILE"
