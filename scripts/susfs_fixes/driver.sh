#!/usr/bin/env bash
# 只在请求 SUSFS 且原版或 Next 驱动未内置支持时运行。保留管理器对应的 Git HEAD。
set -euo pipefail
cd "$KERNEL_ROOT/KernelSU"
driver="$SUSFS4KSU/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
if grep -q '^config KSU_SUSFS$' kernel/Kconfig; then
  echo "$KSU_VARIANT 已内置 SUSFS"
elif [[ "$KSU_VARIANT" == KernelSU ]]; then
  git apply --whitespace=nowarn "$driver"
else
  # WildKernels 的 Next 适配补丁基于部分应用原版补丁后的源码。
  # 在临时目录合并，逐一核对冲突文件，全部适配成功后才写回驱动。
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  case "$(git hash-object "$driver")" in
    b7a5278e38096c77cacb7bbdd988ae2987ab0dec)
      version=v2.3.0
      fixes=44b23a7601b98a3c548e2584e9f294d7b8b2d19b ;;
    8543d990668ef51fd868e849e4505b71a0d15cc5)
      version=v2.4.0
      fixes=c25b0bc52b1dd533db5152c194eba4b6ce262ce0 ;;
    *) echo "::error::Next 尚未验证此版本的 SUSFS 驱动补丁，停止构建"; exit 1 ;;
  esac
  echo "KernelSU-Next / SUSFS $version / WildKernels/kernel_patches@$fixes"
  git init -q "$tmp/patches"
  git -C "$tmp/patches" fetch -q --depth=1 https://github.com/WildKernels/kernel_patches.git "$fixes"
  git -C "$tmp/patches" archive "$fixes:next/susfs_fix_patches/$version" 'fix_*.patch' | tar -x -C "$tmp"
  cp -a kernel "$tmp/"
  # Next 33768 改名的三处调用都在补丁删除行中，仅使用适配包对应的文件基线。
  base=""
  hook=kernel/hook/setuid_hook.c
  if [[ "$version" == v2.4.0 && $(git hash-object "$hook") == 7a6605237d7c670de037369e707824c0a170475a ]]; then
    base=8d5f83e6ec4edc1315d84340afe5c34d801cf0f6
    git cat-file -e "$base^{commit}" 2>/dev/null || git fetch origin "$base"
    git show "$base:$hook" > "$tmp/$hook"
  fi
  (
    cd "$tmp"
    patch -p1 --forward --batch --no-backup-if-mismatch < "$driver" > patch.log || {
      [[ $? == 1 ]] || { cat patch.log; exit 1; }
    }
    while IFS= read -r -d '' reject; do
      fix="fix_$(basename "${reject%.rej}").patch"
      if [[ ! -f "$fix" ]] || ! grep -qF "diff --git a/${reject%.rej} " "$fix"; then
        cat patch.log
        echo "::error::Next 未匹配的 SUSFS 补丁冲突 $reject"
        exit 1
      fi
      rm "$reject"
    done < <(find kernel -name '*.rej' -print0)
    # 只应用驱动修正，不引入内核树或工具箱补丁。
    git apply --whitespace=nowarn fix_[a-zK]*.patch
    if [[ -n "${base:-}" ]]; then
      [[ $(git hash-object "$hook") == 24976378cac5cea48c2f6799fc156b0a6a44683a ]] || exit 1
    fi
  )
  cp -a "$tmp/kernel/." kernel/
fi
grep -q '^config KSU_SUSFS$' kernel/Kconfig || { echo "::error::驱动缺少 KSU_SUSFS 配置"; exit 1; }
# 上游补丁也修改 init.c，最后再写入本项目的版本标识。
bash "$GITHUB_WORKSPACE/scripts/ksu_post_setup.sh" . upstream
