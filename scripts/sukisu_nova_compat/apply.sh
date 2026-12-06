#!/usr/bin/env bash
# SukiSU-Nova 内核源码 API 兼容补丁（SukiSU-Nova builtin / main 分支均适用）
#
# 背景：
#   1) （已作废，2026-11-28 上游移除了 security_add_hooks 注册）旧版 builtin 的
#      kernel/hook/lsm_hook.c 以 security_add_hooks(hooks, count, "ksu") 注册，
#      6.8+ 要求 const struct lsm_id *；上游改为 hook/lsm/* 纯函数指针劫持后
#      不再需要该补丁，补丁文件已删除。
#   3) builtin 在 app 启动路径对管理器/授权应用 disable_seccomp()，
#      管理器首页 "Seccomp 状态" 显示"未启用"；改为对齐 main 分支/BakaSU
#      的过滤模式（保留 seccomp 过滤器 + action cache 放行 reboot）。
#
# 已由上游修复、本仓库随之移除的适配（核对 builtin 5ef32ad / main 31255c4）：
#   - arch.h 缺失：builtin 已自带 kernel/arch.h（与本仓库旧副本逐字节一致）
#   - EVENT_SERVICES 缺失 / rules.c 重复声明：builtin 已随 UAPI 6 同步修复
#   - pkg_observer 的 track_throne(TRACK_THRONE_FORCE_SYNCHRONOUS)：已改回 false
#   - supercall.h 的 KSU_IOCTL_KPM 笔误 / KSU_IOCTL_MANAGER 缺声明：
#     上游已把 KPM / MANAGER 等并入统一的 KSU_IOCTL_EXTENSION，旧常量不复存在
#   - throne_tracker 的 crown_manager 裸 return / pkg 作用域：上游已修正
#
# 修复均以内容检测守卫，上游自行修复后自动跳过，重复执行幂等。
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

LSM_FILE="$KSU_DIR/kernel/hook/lsm_hook.c"
# 2026-11-28 起上游把 LSM 注册重构成 kernel/hook/lsm/{list,static,manual,ultralegacy}.c
# 的纯函数指针劫持，不再调用 security_add_hooks()，6.8+ 的 lsm_id 兼容补丁随之作废
# （补丁文件已删除）。仅当仍命中旧版 lsm_hook.c（老上游）时提示，不再打补丁。
# 只有文件里真的还在调用 security_add_hooks()（老上游）且内核 >= 6.8 时才提醒：
# 6.8 起该接口需要 const struct lsm_id，旧写法编不过；6.6/6.7 不需要。
# 2026-11-28 之后上游改成纯函数指针劫持，文件里已没有 security_add_hooks，
# 不该再对 6.6 构建报出 "请确认 6.8+ 注册方式" 这种误报（运行 47626091986）。
if [ -f "$LSM_FILE" ] && grep -q 'security_add_hooks' "$LSM_FILE"; then
  case "${KERNEL_VERSION:-}" in
    4.*|5.*|6.[0-7]) echo "lsm_hook.c 仍用 security_add_hooks()，${KERNEL_VERSION} 上不需要 lsm_id，跳过" ;;
    "") ;;
    *) echo "::warning title=SukiSU-Nova 兼容::lsm_hook.c 仍用 security_add_hooks()，内核 ${KERNEL_VERSION} 需要 const struct lsm_id；上游 lsm_id 补丁已移除，请人工确认 6.8+ 注册方式" ;;
  esac
fi

# ---- Seccomp 过滤模式（builtin 分支）----
# 背景：builtin 在 app 启动路径（zygote setresuid 钩子）对管理器与授权应用
# 直接 disable_seccomp()，管理器进程的 seccomp 过滤器被清除，首页显示"未启用"
# （kernel/INTERNAL.md 也写明 builtin 不做 cache）。main/BakaSU 是保留过滤器、
# 只通过 seccomp action cache（GKI 5.10+ backport）放行 reboot。
# 处理：
#   - 2026-11-28 之后上游在 kernel/hook/setuid_hook.c（zygote 两个函数 + 非 SUSFS
#     的 kill_seccomp 出口，共 5 处）；旧布局在 kernel/hook/lsm_hook.c（6 处）。
#   - 改写为 ">=5.10 保留过滤器并放行 reboot / <5.10 维持 disable_seccomp()"，
#     并把 infra/seccomp_cache.c/h 分发进内核、在 unity.h（新）或 ksu.c（旧）聚合编译。
#   - 上游文件结构再变时脚本返回 3，这里只告警跳过，不中断构建。
SECCOMP_FILE=""
for cand in kernel/hook/setuid_hook.c kernel/hook/lsm_hook.c; do
  if [ -f "$KSU_DIR/$cand" ]; then SECCOMP_FILE="$KSU_DIR/$cand"; break; fi
done
if [ -n "$SECCOMP_FILE" ]; then
  if grep -q 'ksu_seccomp_allow_cache' "$SECCOMP_FILE"; then
    echo "$(basename "$SECCOMP_FILE") 已包含 seccomp 过滤模式逻辑，跳过"
  else
    echo "应用 seccomp 过滤模式补丁 ($(basename "$SECCOMP_FILE"))..."
    [ -d "$KSU_DIR/kernel/infra" ] || fail "未找到 $KSU_DIR/kernel/infra 目录，SukiSU-Nova builtin 结构可能已变化"
    cp "$COMPAT_DIR/seccomp_cache.h" "$KSU_DIR/kernel/infra/seccomp_cache.h"       || fail "seccomp_cache.h 分发失败"
    cp "$COMPAT_DIR/seccomp_cache.c" "$KSU_DIR/kernel/infra/seccomp_cache.c"       || fail "seccomp_cache.c 分发失败"
    SECCOMP_RC=0
    python3 "$COMPAT_DIR/seccomp_filter_mode.py" "$KSU_DIR" || SECCOMP_RC=$?
    if [ "$SECCOMP_RC" = 3 ]; then
      echo "::warning title=SukiSU-Nova 兼容::seccomp 过滤模式补丁未适配当前上游结构，本次保持上游默认"
    elif [ "$SECCOMP_RC" != 0 ]; then
      fail "seccomp 过滤模式补丁应用失败（退出码 $SECCOMP_RC）"
    else
      grep -q 'ksu_seccomp_allow_cache' "$SECCOMP_FILE"         || fail "seccomp 过滤模式补丁应用后校验失败 ($(basename "$SECCOMP_FILE"))"
      SECCOMP_AGG=""
      for cand in kernel/core/unity.h kernel/ksu.c kernel/ksu_main.c; do
        if [ -f "$KSU_DIR/$cand" ]; then SECCOMP_AGG="$KSU_DIR/$cand"; break; fi
      done
      [ -n "$SECCOMP_AGG" ] && grep -q '#include "infra/seccomp_cache.c"' "$SECCOMP_AGG" \
        || fail "seccomp 过滤模式补丁应用后校验失败（聚合编译入口）"
      grep -q '#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)' "$KSU_DIR/kernel/infra/seccomp_cache.c" \
        || fail "seccomp_cache.c 版本守卫校验失败"
      echo "seccomp 过滤模式已启用：管理器首页 Seccomp 状态将显示\"过滤模式\""
    fi
  fi
else
  echo "无 setuid 钩子文件（main 分支已内置过滤模式），跳过 seccomp 过滤模式补丁"
fi

echo "SukiSU-Nova API 兼容补丁处理完成"
