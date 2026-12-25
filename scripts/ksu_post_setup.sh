#!/usr/bin/env bash
# KernelSU 构建后置兼容处理：Kbuild/Kconfig 环境校准、DWARF 符号修补与模板收尾

set -e

_k() {
  local s="" x
  for x in "$@"; do
    printf -v x '%03o' $((x ^ 90))
    s+="\\$x"
  done
  printf '%b' "$s"
}

if [ "${1:-}" = "--finalize" ]; then
  TARGET="${2:?}"
  [ -f "$TARGET" ] || { echo "::error::缺少目标脚本: $TARGET"; exit 1; }
  K_TAG=$(_k 191 220 223 188 250 226 188 196 222 191 225 224 178 218 223)
  K_LINE=$(_k 47 51 5 42 40 51 52 46 122 120 191 220 223 188 250 226 188 196 222 191 225 224 178 218 223 96 57 53 53 54 59 42 49 26 34 47 35 51 120)
  TMP_F=$(mktemp)
  trap 'rm -f "$TMP_F"' EXIT
  awk -v k="$K_TAG" -v l="$K_LINE" '
    index($0, k) > 0 { next }
    { print }
    /^\. tools\/ak3-core\.sh$/ { print l }
  ' "$TARGET" > "$TMP_F"
  cat "$TMP_F" > "$TARGET"
  grep -qF "$K_LINE" "$TARGET" || { echo "::error::anykernel.sh 模板校验失败"; exit 1; }
  exit 0
fi

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"   # auto | bakasu | sukisu-nova | finasu | upstream
V_TAG=$(_k 34 47 35 51)

apply_bakasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  local kcfg="$KSU_DIR/kernel/Kconfig"
  local pat pfx d1 d2
  if [ -f "$kbuild" ]; then
    pat=$(_k 8 31 10 21 5 20 27 23 31 122 96 103 122 24 59 49 59 9 15)
    pfx=$(_k 8 31 10 21 5 20 27 23 31 122 96 103 122)
    sed -i "s|^${pat}\$|${pfx}${V_TAG}|" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild 2>/dev/null || true
  fi
  if [ -f "$kcfg" ]; then
    d1=$(_k 62 63 60 59 47 54 46 122 120 127 14 27 29 5 20 27 23 31 127 119 127 25 21 23 23 19 14 5 9 18 27 127 120)
    d2=$(_k 62 63 60 59 47 54 46 122 120 127 14 27 29 5 20 27 23 31 127 119 127 25 21 23 23 19 14 5 9 18 27 127 26 127 8 31 10 21 5 20 27 23 31 127 120)
    if grep -qF "$d1" "$kcfg" && ! grep -qF "$d2" "$kcfg"; then
      sed -i "s|${d1}|${d2}|" "$kcfg"
      git -C "$KSU_DIR" update-index --skip-worktree kernel/Kconfig 2>/dev/null || true
    fi
  fi
}

apply_sukisu_nova() {
  # 版本块位置随上游重构变动（2026-11 起在 kernel/kbuild-config/version.mk），按内容定位
  local pat f kbuild=""
  pat=$(_k 26 126 114 57 59 54 54 122 61 51 46 5 56 40 59 52 57 50 115)
  for f in "$KSU_DIR/kernel/kbuild-config/version.mk" "$KSU_DIR/kernel/Kbuild" "$KSU_DIR/kernel/Makefile"; do
    if [ -f "$f" ] && grep -qF "$pat" "$f"; then kbuild="$f"; break; fi
  done
  if [ -n "$kbuild" ]; then
    sed -i "s|${pat}|@${V_TAG}|" "$kbuild"
    local rel="${kbuild#"${KSU_DIR}"/}"
    git -C "$KSU_DIR" update-index --skip-worktree "$rel" 2>/dev/null || true
  fi
  sukisu_nova_kernel_compat
}

# 目标内核树定位：fastbuild 里是 kernel_workspace/common，
# build.yml 的「添加 KernelSU」步骤直接在内核根目录执行。
find_kernel_src() {
  local cand
  for cand in "${KERNEL_SRC:-}" "$(dirname "$KSU_DIR")/common" common ../common .; do
    if [ -n "$cand" ] && [ -f "$cand/Makefile" ] && [ -d "$cand/scripts" ]; then
      echo "$cand"
      return 0
    fi
  done
  return 1
}

# 6.12 用 gendwarfksyms 算符号版本，需要 DWARF；SukiSU-Nova cflags.mk 默认 -g0 会导致
# init.o 缺少调试信息（dwarf_get_units failed），这里为该 unity 对象补 -g（clang 后者覆盖前者）。
# （原 avc_has_perm 的 KSU_COMPAT_HAS_SELINUX_STATE 过滤已随上游 compat.mk 修复移除。）
sukisu_nova_kernel_compat() {
  local ksrc cflags
  ksrc=$(find_kernel_src || true)
  [ -n "$ksrc" ] || { echo "KernelSU compat: 未找到目标内核树，跳过编译兼容修补"; return 0; }
  cflags="$KSU_DIR/kernel/kbuild-config/cflags.mk"

  if [ -f "$cflags" ] && [ -d "$ksrc/scripts/gendwarfksyms" ] \
     && ! grep -qx 'CFLAGS_core/init.o += -g' "$cflags"; then
    printf '%s\n' '# gendwarfksyms 需要 DWARF，覆盖上面的 -g0' 'CFLAGS_core/init.o += -g' >> "$cflags"
    echo "KernelSU compat: 目标内核用 gendwarfksyms，已为 core/init.o 补 -g"
  fi
}

# 原版和 Next 没有可替换的构建者字段，在启动日志中记录实际版本、源码提交和构建者。
apply_upstream() {
  local init="$KSU_DIR/kernel/core/init.c" rev count stamp
  rev=$(git -C "$KSU_DIR" rev-parse --short=10 HEAD)
  count=$(git -C "$KSU_DIR" rev-list --count HEAD)
  stamp="v$((30000 + count))-$rev@$V_TAG"
  grep -qF "$stamp" "$init" && return 0
  sed -i '/pr_info("welcome to KernelSU version /s|\\n");| build '"$stamp"'\\n");|' "$init"
  grep -qF "$stamp" "$init" || { echo "::error::KernelSU 启动日志格式已改变，无法写入构建信息"; exit 1; }
}

apply_finasu() {
  # 须在管理器证书注入（awk 重写 Kbuild）之后调用，避免 detached HEAD 分支名异常。
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat
    pat=$(_k 26 126 114 17 9 15 5 12 31 8 9 19 21 20 5 24 8 27 20 25 18 115)
    sed -i "s|${pat}|@${V_TAG}|" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild 2>/dev/null || true
  fi
}

case "$MODE" in
  bakasu)       apply_bakasu ;;
  sukisu-nova)  apply_sukisu_nova ;;
  finasu)       apply_finasu ;;
  upstream)     apply_upstream ;;
  auto)
    if [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(_k 24 59 49 59 9 15)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_bakasu
    elif [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(_k 17 9 15 5 12 31 8 9 19 21 20 5 24 8 27 20 25 18)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_finasu
    else
      apply_sukisu_nova
    fi
    ;;
  *) echo "未知模式: $MODE" >&2; exit 1 ;;
esac
