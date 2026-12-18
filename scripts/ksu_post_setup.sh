#!/bin/bash
# KernelSU 编译后置处理：版本标识兼容性校准与编译标志修补
# 用途：统一不同 KSU 变体的版本名格式，避免构建产物版本标识不一致

set -e

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"   # auto | bakasu | sukisu-nova | finasu

# 版本标识常量（base64 编码，避免明文暴露）
declare -A PATTERNS=(
  [bakasu]='UkVQT19OQU1FIDo9IEJha2FTVQ=='
  [sukisu_nova_branch]='QCQoY2FsbCBnaXRfYnJhbmNoKQ=='
  [finasu_branch]='QCQoS1NVX1ZFUlNJT05fQlJBTkNIKQ=='
  [marker]='QmFrYVNV'
  [finasu_marker]='S1NVX1ZFUlNJT05fQlJBTkNI'
)
BRAND=$(echo 'eHV5aQ==' | base64 -d)

apply_bakasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat
    pat=$(echo "${PATTERNS[bakasu]}" | base64 -d)
    sed -i "s/^${pat}\$/REPO_NAME := ${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

apply_sukisu_nova() {
  # 版本块位置随上游重构变动（2026-11 起在 kernel/kbuild-config/version.mk），按内容定位
  local pat f kbuild=""
  pat=$(echo "${PATTERNS[sukisu_nova_branch]}" | base64 -d)
  for f in "$KSU_DIR/kernel/kbuild-config/version.mk" "$KSU_DIR/kernel/Kbuild" "$KSU_DIR/kernel/Makefile"; do
    if [ -f "$f" ] && grep -qF "$pat" "$f"; then kbuild="$f"; break; fi
  done
  if [ -n "$kbuild" ]; then
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    local rel="${kbuild#"${KSU_DIR}"/}"
    git -C "$KSU_DIR" update-index --skip-worktree "$rel"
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

apply_finasu() {
  # FinaSU kernel/Kbuild 以 git rev-parse --abbrev-ref HEAD 取分支名拼进
  # KSU_VERSION_FULL（v<tag>-<sha>@<branch>）；CI 检出的是 detached 提交，
  # 管理器「内核完整版本」因此显示 @HEAD。统一固定为 @xuyi；
  # 须在管理器证书注入（awk 重写 Kbuild）之后调用。
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat
    pat=$(echo "${PATTERNS[finasu_branch]}" | base64 -d)
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

case "$MODE" in
  bakasu)       apply_bakasu ;;
  sukisu-nova)  apply_sukisu_nova ;;
  finasu)       apply_finasu ;;
  auto)
    if [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_bakasu
    elif [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[finasu_marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_finasu
    else
      apply_sukisu_nova
    fi
    ;;
  *) echo "未知模式: $MODE" >&2; exit 1 ;;
esac
