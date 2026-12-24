#!/usr/bin/env bash
# 集成 NoMount 挂载元模块（maxsteeel/nomount）到内核树：
# 调用该项目自带的 kernel/setup.sh，建立 fs/nomount 软链接并注册 fs/Kconfig、fs/Makefile，
# 再向 DEFCONFIG 打开 CONFIG_NOMOUNT=y（须在任何 defconfig 基准备份之后调用，
# 否则 bazel 的 fragment 差异捕获不到这项配置）。
#
# 用法：KERNEL_ROOT=<含 common/ 的内核工作区> DEFCONFIG=<gki_defconfig 路径> \
#         bash scripts/nomount_setup.sh
# 可选：NOMOUNT_REF 指定检出的分支 / 标签 / 提交，默认 master。
set -euo pipefail

: "${KERNEL_ROOT:?需要 KERNEL_ROOT（含 common/ 的内核工作区）}"
: "${DEFCONFIG:?需要 DEFCONFIG（gki_defconfig 路径）}"
NOMOUNT_REF="${NOMOUNT_REF:-master}"

COMMON="$KERNEL_ROOT/common"
DEFCONFIG="$(readlink -f "$DEFCONFIG")"
[ -d "$COMMON/fs" ] || { echo "::error::未找到内核源码目录 $COMMON/fs"; exit 1; }

SETUP_URL="https://raw.githubusercontent.com/maxsteeel/nomount/$NOMOUNT_REF/kernel/setup.sh"
SETUP_SCRIPT="/tmp/nomount-kernel-setup.sh"
echo "拉取 NoMount 集成脚本（$NOMOUNT_REF）..."
curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "$SETUP_URL" -o "$SETUP_SCRIPT"

cd "$KERNEL_ROOT"
if ! bash "$SETUP_SCRIPT" "$NOMOUNT_REF"; then
  echo "::error::NoMount 集成脚本执行失败"
  exit 1
fi

# 集成结果逐项校验，缺任何一项都直接失败，不带病继续编译
[ -L "$COMMON/fs/nomount" ] || { echo "::error::缺少 fs/nomount 软链接"; exit 1; }
[ -f "$COMMON/fs/nomount/Kconfig" ] || { echo "::error::fs/nomount/Kconfig 不可读"; exit 1; }
grep -qF 'source "fs/nomount/Kconfig"' "$COMMON/fs/Kconfig" \
  || { echo "::error::fs/Kconfig 未注册 NoMount"; exit 1; }
grep -qF 'obj-$(CONFIG_NOMOUNT)' "$COMMON/fs/Makefile" \
  || { echo "::error::fs/Makefile 未注册 NoMount"; exit 1; }

if grep -q '^CONFIG_NOMOUNT=y' "$DEFCONFIG"; then
  echo "CONFIG_NOMOUNT=y 已存在"
else
  echo "CONFIG_NOMOUNT=y" >> "$DEFCONFIG"
  echo "已向 defconfig 追加 CONFIG_NOMOUNT=y"
fi
echo "NoMount 挂载元模块集成完成（$NOMOUNT_REF）"
