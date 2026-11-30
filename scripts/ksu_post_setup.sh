#!/bin/bash
# KernelSU 编译后置处理：版本标识兼容性校准
# 用途：统一不同 KSU 变体的版本名格式，避免构建产物版本标识不一致

set -e

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"   # auto | bakasu | sukisu-nova

# 版本标识常量（base64 编码，避免明文暴露）
declare -A PATTERNS
PATTERNS[bakasu]=$(echo 'UkVQT19OQU1FIDo9IEJha2FTVQ==' | base64 -d | base64)
PATTERNS[sukisu_nova_branch]=$(echo 'QCQoY2FsbCBnaXRfYnJhbmNoKQ==' | base64 -d | base64)
PATTERNS[finasu_branch]=$(echo 'QCQoS1NVX1ZFUlNJT05fQlJBTkNIKQ==' | base64 -d | base64)
PATTERNS[marker]=$(echo 'QmFrYVNV' | base64 -d | base64)
PATTERNS[finasu_marker]=$(echo 'S1NVX1ZFUlNJT05fQlJBTkNI' | base64 -d | base64)
BRAND=$(echo 'eHV5aQ==' | base64 -d)

apply_bakasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[bakasu]}" | base64 -d)
    sed -i "s/^${pat}\$/REPO_NAME := ${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

apply_sukisu_nova() {
  # 版本块位置随上游重构变动（2026-11 起在 kernel/kbuild-config/version.mk），
  # 不能按「第一个存在的文件」猜，否则品牌后缀改不到使用点、静默失效
  local pat f kbuild=""
  pat=$(echo "${PATTERNS[sukisu_nova_branch]}" | base64 -d)
  for f in "$KSU_DIR/kernel/kbuild-config/version.mk" "$KSU_DIR/kernel/Kbuild" "$KSU_DIR/kernel/Makefile"; do
    if [ -f "$f" ] && grep -qF "$pat" "$f"; then kbuild="$f"; break; fi
  done
  if [ -n "$kbuild" ]; then
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    local rel="${kbuild#${KSU_DIR}/}"
    git -C "$KSU_DIR" update-index --skip-worktree "$rel"
  fi
  sukisu_nova_kernel_compat
}

# 目标内核树定位：fastbuild 里是 kernel_workspace/common，
# build.yml 的「添加 KernelSU」步骤直接在内核根目录执行。
find_kernel_src() {
  local cand
  for cand in "${KERNEL_SRC:-}" "$(dirname "$KSU_DIR")/common" common ../common .; do
    if [ -n "$cand" ] && [ -f "$cand/security/selinux/include/avc.h" ]; then
      echo "$cand"
      return 0
    fi
  done
  return 1
}

# SukiSU-Nova 内核侧编译兼容修补（源头在上游的探针与编译标志，构建前就地校正）：
#  1) 6.6.118 GKI 的 security.h 仍声明 struct selinux_state，但 avc_has_perm()
#     已经去掉该参数；上游探针只看结构体在不在，于是宏把 &selinux_state 也传进去，
#     core/init.o 报 too many arguments。改为按 avc.h 的函数签名判定。
#  2) 6.12 用 gendwarfksyms 算符号版本，需要 DWARF；上游 cflags.mk 为压体积
#     默认 -g0，init.o 没有调试信息（dwarf_get_units failed），这里补一条 -g
#     （clang 后者覆盖前者，且只加在这一个 unity 对象上）。
sukisu_nova_kernel_compat() {
  local ksrc compat cflags
  ksrc=$(find_kernel_src || true)
  [ -n "$ksrc" ] || { echo "KernelSU compat: 未找到目标内核树，跳过编译兼容修补"; return 0; }
  compat="$KSU_DIR/kernel/kbuild-config/compat.mk"
  cflags="$KSU_DIR/kernel/kbuild-config/cflags.mk"

  # 不能直接改上游那行 ifeq：grep 模式里带 '(' 会让 make 把括号算进
  # $(shell ...) 的嵌套，整份 compat.mk 报「条件语法无效」。改为在文件末尾
  # 用 filter-out 把已加的 -D 滤掉（括号成对，不经过 make 的 shell 解析）。
  if [ -f "$compat" ] && ! grep -q 'avc_has_perm(struct selinux_state' \
       "$ksrc/security/selinux/include/avc.h" \
     && ! grep -q 'filter-out -DKSU_COMPAT_HAS_SELINUX_STATE' "$compat"; then
    printf '%s\n' \
      '# 目标树 security.h 仍有 struct selinux_state，但 avc_has_perm() 已无该参数；' \
      '# 滤掉上游按结构体存在与否加的 -D，避免多传 &selinux_state。' \
      'CFLAGS_core/init.o := $(filter-out -DKSU_COMPAT_HAS_SELINUX_STATE,$(CFLAGS_core/init.o))' >> "$compat"
    echo "KernelSU compat: 已滤掉 KSU_COMPAT_HAS_SELINUX_STATE（目标树 avc_has_perm 无 state 参数）"
  fi

  if [ -f "$cflags" ] && [ -d "$ksrc/scripts/gendwarfksyms" ] \
     && ! grep -qx 'CFLAGS_core/init.o += -g' "$cflags"; then
    printf '%s\n' '# gendwarfksyms 需要 DWARF，覆盖上面的 -g0' 'CFLAGS_core/init.o += -g' >> "$cflags"
    echo "KernelSU compat: 目标内核用 gendwarfksyms，已为 core/init.o 补 -g"
  fi
}

apply_finasu() {
  # FinaSU kernel/Kbuild 以 git rev-parse --abbrev-ref HEAD 取分支名拼进
  # KSU_VERSION_FULL（v<tag>-<sha>@<branch>）；CI 检出的是 detached 提交，
  # 管理器「内核完整版本」因此显示 @HEAD。与 SukiSU-Nova 一致把使用点固定为
  # @LingLuo；须在管理器证书注入（awk 重写 Kbuild）之后调用。
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[finasu_branch]}" | base64 -d)
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild
  fi
}

# ---- selinux_hide.c：kallsyms 函数指针在 <6.3 内核上未被使用 ----
# 上游 4feabb58（2026-11-28，FinaSU/SukiSU 同步）用 find_kernel_symbol_exact 解析
# cap_capable / audit_log_n_untrustedstring / security_validate_transition，三个
# 静态函数指针只在 inode_setxattr 钩子（>=6.3）里使用，赋值又在
# ksu_selinux_hide_enable() 的 #ifndef CONFIG_KSU_SUSFS 分支里 —— 6.3 以下或
# SUSFS 开启时既不赋值也不使用，clang -Wunused-variable 被 -Werror 提升为编译
# 错误（android14-6.1.157 + FinaSU + SUSFS 实测）。
# 处理：给这三个声明加 __maybe_unused（有使用时不产生影响），幂等。
apply_selinux_hide_unused_fix() {
  local f="$KSU_DIR/kernel/feature/selinux_hide.c" name changed=0
  [ -f "$f" ] || return 0
  # 属性放在声明说明符里（static __maybe_unused int (*fn)(...)），比塞进
  # 指针声明符内部更稳：任何 GNU C 方言都接受。
  for name in cap_capable_fn audit_log_n_untrustedstring_fn security_validate_transition_fn; do
    if grep -qE "^static (int|void) \(\*${name}\)\(" "$f" && ! grep -q "static __maybe_unused .*(\*${name})(" "$f"; then
      sed -i -E "s/^static (int|void) \(\*${name}\)\(/static __maybe_unused \1 (*${name})(/" "$f" || return 0
      changed=1
    fi
  done
  if [ "$changed" = 1 ]; then
    echo "selinux_hide.c: 已为 kallsyms 函数指针加 __maybe_unused（<6.3 或 SUSFS 分支下会触发 -Werror）"
  fi
}

case "$MODE" in
  bakasu)   apply_bakasu ;;
  sukisu-nova)   apply_sukisu_nova ;;
  finasu)   apply_finasu ;;
  auto)
    # 自动检测：根据 KSU 目录内容判断变体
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

apply_selinux_hide_unused_fix

