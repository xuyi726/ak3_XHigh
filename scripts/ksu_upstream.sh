#!/usr/bin/env bash
# 原版和 Next 都按上游的 drivers/kernelsu 布局集成，工作目录为含 common/ 的内核根目录。
set -euo pipefail

variant=${1:?需要 KernelSU 变体}
pin=${2:-}
case "$variant" in
  KernelSU)      repo=tiann/KernelSU; branch=main ;;
  KernelSU-Next) repo=KernelSU-Next/KernelSU-Next; branch=dev ;;
  *) echo "::error::未知 KernelSU 变体" >&2; exit 1 ;;
esac

drivers=common/drivers
[[ -f "$drivers/Kconfig" && -f "$drivers/Makefile" ]] || {
  echo "::error::未找到 common/drivers 内核目录" >&2
  exit 1
}
# 内核与管理器均按完整 Git 历史计数，不能浅克隆。
git clone --no-checkout --branch "$branch" "https://github.com/$repo.git" KernelSU
if [[ -n "$pin" ]]; then
  [[ $pin =~ ^[0-9a-f]{40}$ ]] || { echo "::error::无效的管理器提交"; exit 1; }
  git -C KernelSU cat-file -e "$pin^{commit}" 2>/dev/null || git -C KernelSU fetch origin "$pin"
  git -C KernelSU checkout -q --detach "$pin"
  [[ $(git -C KernelSU rev-parse HEAD) == "$pin" ]]
else
  echo "::warning::未取得管理器提交，$variant 按 $branch 分支 HEAD 构建"
  git -C KernelSU checkout -q "$branch"
fi
version=$((30000 + $(git -C KernelSU rev-list --count HEAD)))
if [[ "${ENABLE_SUSFS:-false}" != true ]]; then
  bash "$GITHUB_WORKSPACE/scripts/ksu_post_setup.sh" KernelSU upstream
fi

ln -sfn "$(realpath --relative-to="$drivers" KernelSU/kernel)" "$drivers/kernelsu"
test -f "$drivers/kernelsu/Kconfig"
grep -qF 'obj-$(CONFIG_KSU) += kernelsu/' "$drivers/Makefile" ||
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$drivers/Makefile"
if ! grep -qF 'source "drivers/kernelsu/Kconfig"' "$drivers/Kconfig"; then
  sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "$drivers/Kconfig"
fi
grep -qF 'source "drivers/kernelsu/Kconfig"' "$drivers/Kconfig" || {
  echo "::error::无法注册 KernelSU Kconfig" >&2
  exit 1
}
echo "KSUVER=$version" >> "$GITHUB_ENV"
echo "$variant $version ($(git -C KernelSU rev-parse --short HEAD))，使用上游内置配置，跳过 KPM"
