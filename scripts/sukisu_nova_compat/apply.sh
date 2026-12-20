#!/usr/bin/env bash
# SukiSU-Nova 内核兼容补丁（面向 builtin 分支）
#
# 1. seccomp 过滤模式（kernel/hook/setuid_hook.c）：
#    builtin 在 app 启动路径对管理器与授权应用直接 disable_seccomp()，管理器首页
#    "Seccomp 状态" 显示"未启用"（kernel/INTERNAL.md 写明 builtin 不做 cache）。
#    此处把 5 处 disable_seccomp() 改写为 ">=5.10 保留过滤器并放行 reboot /
#    <5.10 维持 disable_seccomp()"，分发 infra/seccomp_cache.c/h 并在
#    kernel/core/unity.h 聚合编译。
#
# 2. selinux_hide 现有系统域误隐藏修复（kernel/feature/selinux_hide.h）：
#    builtin 默认开启 selinux_hide，ksu_add_shit_to_list() 错误地把
#    KSU_SEPOLICY_CMD_TYPE_STATE（permissive/enforce）与
#    KSU_SEPOLICY_CMD_TYPE_ATTR（typeattribute）涉及的现有系统域（如 platform_app、
#    priv_app）也加入 ksu_hide_type_list，导致模块下发 permissive 后 setprocattr
#    上下文被污染返回 -EINVAL。此处对两者直接 return，仅保留新建类型/属性追踪。
#
# 上游结构变化时返回 3 仅告警跳过，不中断构建；重复执行幂等。
# 用法: apply.sh [KernelSU 目录]（调用方工作目录需为 $KERNEL_ROOT）

set -eo pipefail

KSU_DIR="${1:-KernelSU}"

fail() {
  echo "::error::$1"
  exit 1
}

[ -d "$KSU_DIR" ] || fail "未找到 KernelSU 目录: $KSU_DIR"

COMPAT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECCOMP_FILE="$KSU_DIR/kernel/hook/setuid_hook.c"

if [ -f "$SECCOMP_FILE" ]; then
  if grep -q 'ksu_seccomp_allow_cache' "$SECCOMP_FILE"; then
    echo "setuid_hook.c 已包含 seccomp 过滤模式逻辑，跳过"
  else
    echo "应用 seccomp 过滤模式补丁 (setuid_hook.c)..."
    [ -d "$KSU_DIR/kernel/infra" ] || fail "未找到 $KSU_DIR/kernel/infra 目录，SukiSU-Nova builtin 结构可能已变化"
    cp "$COMPAT_DIR/seccomp_cache.h" "$KSU_DIR/kernel/infra/seccomp_cache.h" || fail "seccomp_cache.h 分发失败"
    cp "$COMPAT_DIR/seccomp_cache.c" "$KSU_DIR/kernel/infra/seccomp_cache.c" || fail "seccomp_cache.c 分发失败"
    SECCOMP_RC=0
    python3 "$COMPAT_DIR/seccomp_filter_mode.py" "$KSU_DIR" || SECCOMP_RC=$?
    if [ "$SECCOMP_RC" = 3 ]; then
      echo "::warning title=SukiSU-Nova 兼容::seccomp 过滤模式补丁未适配当前上游结构，本次保持上游默认"
    elif [ "$SECCOMP_RC" != 0 ]; then
      fail "seccomp 过滤模式补丁应用失败（退出码 $SECCOMP_RC）"
    else
      grep -q 'ksu_seccomp_allow_cache' "$SECCOMP_FILE" \
        || fail "seccomp 过滤模式补丁应用后校验失败 (setuid_hook.c)"
      grep -q '#include "infra/seccomp_cache.c"' "$KSU_DIR/kernel/core/unity.h" \
        || fail "seccomp 过滤模式补丁应用后校验失败 (kernel/core/unity.h)"
      grep -q '#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)' "$KSU_DIR/kernel/infra/seccomp_cache.c" \
        || fail "seccomp_cache.c 版本守卫校验失败"
      echo "seccomp 过滤模式已启用：管理器首页 Seccomp 状态将显示\"过滤模式\""
    fi
  fi
else
  echo "无 setuid_hook.c（main 分支已内置过滤模式），跳过 seccomp 过滤模式补丁"
fi

SELINUX_HIDE_FILE="$KSU_DIR/kernel/feature/selinux_hide.h"

if [ -f "$SELINUX_HIDE_FILE" ]; then
  echo "检查并修复 selinux_hide 现有系统域误隐藏 (selinux_hide.h)..."
  HIDE_RC=0
  python3 "$COMPAT_DIR/selinux_hide_type_list.py" "$KSU_DIR" || HIDE_RC=$?
  if [ "$HIDE_RC" = 2 ]; then
    echo "selinux_hide.h 上游已不追踪 TYPE_STATE/TYPE_ATTR，无需修补"
  elif [ "$HIDE_RC" = 3 ]; then
    echo "::warning title=SukiSU-Nova 兼容::selinux_hide 现有系统域修复补丁未适配当前上游结构，本次保持上游默认"
  elif [ "$HIDE_RC" != 0 ]; then
    fail "selinux_hide 现有系统域修复补丁应用失败（退出码 $HIDE_RC）"
  else
    grep -q 'if (cmd == KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR)' "$SELINUX_HIDE_FILE" \
      || fail "selinux_hide 补丁应用后校验失败：缺少 TYPE_STATE/TYPE_ATTR 早退守卫"
    if grep -Eq 'KSU_SEPOLICY_CMD_TYPE\b.*KSU_SEPOLICY_CMD_TYPE_(STATE|ATTR)|KSU_SEPOLICY_CMD_TYPE_(STATE|ATTR).*KSU_SEPOLICY_CMD_TYPE\b' "$SELINUX_HIDE_FILE"; then
      fail "selinux_hide 补丁应用后校验失败：类型追踪条件仍包含 TYPE_STATE/TYPE_ATTR"
    fi
    echo "selinux_hide 现有系统域修复已生效：permissive/typeattribute 不再污染隐藏类型表"
  fi
else
  echo "无 kernel/feature/selinux_hide.h（非 builtin 分支），跳过 selinux_hide 兼容补丁"
fi

echo "SukiSU-Nova API 兼容补丁处理完成"
