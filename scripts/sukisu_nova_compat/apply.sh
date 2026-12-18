#!/usr/bin/env bash
# SukiSU-Nova 内核兼容补丁：为 builtin 分支启用 seccomp 过滤模式
#
# 背景：
#   builtin 在 app 启动路径（kernel/hook/setuid_hook.c）对管理器与授权应用直接
#   disable_seccomp()，管理器首页 "Seccomp 状态" 显示"未启用"（kernel/INTERNAL.md
#   写明 builtin 不做 cache）。main/BakaSU 保留过滤器，仅通过 seccomp action cache
#   （GKI 5.10+ backport）放行 reboot。
#
# 处理：
#   把 setuid_hook.c 的 5 处 disable_seccomp() 改写为 ">=5.10 保留过滤器并放行 reboot /
#   <5.10 维持 disable_seccomp()"，分发 infra/seccomp_cache.c/h 并在 kernel/core/unity.h
#   聚合编译。上游结构变化时返回 3 仅告警跳过，不中断构建；重复执行幂等。
#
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

echo "SukiSU-Nova API 兼容补丁处理完成"
