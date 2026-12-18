#!/usr/bin/env bash
# 克隆/更新 SukiSU-Nova 并检出目标分支，再交给上游 setup.sh 建立内置内核树。
#
# 为什么不再交给部分克隆 + setup.sh 自己检出：
#   setup.sh 固定先 `git checkout main && git pull`，再 `git checkout <目标分支>`；
#   在 --filter=blob:none 的克隆上，目标分支的 blob 要按需向镜像拉取，镜像偶发
#   TLS 断连时 checkout 失败，脚本只打印 "[-] Checkout default branch" 就静默
#   留在 main。SUSFS 2026-12-05 重构之后 main 没有
#   ksu_handle_post_execveat_sucompat、ksu_su_compat_enabled 也还是 bool 而不是
#   static key，补丁阶段必然中断（运行 47528498483 即此）。
#   这里先把目标分支的 blob 用重试预热好，setup.sh 的 checkout 变成离线操作；
#   再复核分支与驱动 symlink，对不上就重试 / 完整抓取兜底，最后才报错，
#   不带着错误分支继续往下构建。
#
# 用法：ksu_clone_setup.sh <KernelSU 目录> <-s 分支 | 分支>
#   兼容 setup.sh 的 "-s builtin" 写法；分支不是 builtin/main/master 时
#   （自定义提交）只做克隆，检出仍交给 setup.sh。
#
# 2026-12-17：上游官方 Forgejo 实例迁到 git.nya.shirkneko.top:20003/shirkneko/SukiSU
# （替代旧 git.zako.shirkneko.top:20004 及 Codeberg 镜像）。默认直连新地址，取不到就报错。
set -uo pipefail

DIR=${1:?缺少 KernelSU 目录}
SPEC=${2:?缺少分支}
REPO=${KSU_REPO:-https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git}
SETUP_URL=${KSU_SETUP_URL:-https://git.nya.shirkneko.top:20003/shirkneko/SukiSU/raw/branch/main/kernel/setup.sh}
BRANCH=${SPEC#-s}
BRANCH=$(printf '%s' "$BRANCH" | tr -d '[:space:]')

clone_partial() {
  local attempt
  for attempt in 1 2 3 4 5; do
    rm -rf "$DIR"
    if git clone -q --filter=blob:none --no-checkout "$REPO" "$DIR"; then
      return 0
    fi
    echo "::warning::克隆 SukiSU 失败（第 ${attempt}/5 次），$((attempt * 10)) 秒后重试"
    sleep $((attempt * 10))
  done
  return 1
}

clone_full() {
  local attempt
  for attempt in 1 2 3; do
    rm -rf "$DIR"
    if git clone -q "$REPO" "$DIR"; then
      return 0
    fi
    echo "::warning::完整克隆 SukiSU 失败（第 ${attempt}/3 次），$((attempt * 10)) 秒后重试"
    sleep $((attempt * 10))
  done
  return 1
}

prepare_tree() {
  git -C "$DIR" sparse-checkout init --cone >/dev/null 2>&1 || true
  git -C "$DIR" sparse-checkout set kernel uapi >/dev/null 2>&1 || true
}

want=""
case "$BRANCH" in
  builtin|main|master) want=$BRANCH ;;
esac

sync_remote() {
  local attempt
  for attempt in 1 2 3 4 5; do
    # 上游会 force-push（builtin 被重写过），必须 --prune --force 才拿到新 tip
    if git -C "$DIR" fetch -q --prune --force origin         '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'; then
      return 0
    fi
    echo "::warning::拉取 KernelSU 分支失败（第 ${attempt}/5 次），$((attempt * 5)) 秒后重试"
    sleep $((attempt * 5))
  done
  return 1
}

checkout_want() {
  local attempt
  [ -n "$want" ] || return 0
  for attempt in 1 2 3 4 5; do
    # 关键：即使已经在 want 分支上也要把本地分支重置到远端 tip。
    # actions/cache 恢复的仓库可能停在上游 force-push 之前的旧提交（甚至带着
    # 一条本地提交），以前这里见「已在目标分支」就直接 return，于是整轮构建
    # 用的还是旧代码——运行 48980406578 就是这样：builtin 停在 UAPI 6 的旧布局，
    # 后面的 UAPI 同步按新布局找锚点直接失败。
    if sync_remote       && git -C "$DIR" rev-parse -q --verify "refs/remotes/origin/$want" >/dev/null       && git -C "$DIR" reset --hard -q       && git -C "$DIR" clean -fdxq       && git -C "$DIR" checkout -q -B "$want" "origin/$want"; then
      # 顺带把 main/master 也对齐，免得 setup.sh 里的 git pull 因分叉直接 fatal
      local b
      for b in main master; do
        if git -C "$DIR" rev-parse -q --verify "refs/remotes/origin/$b" >/dev/null 2>&1; then
          git -C "$DIR" branch -f "$b" "origin/$b" >/dev/null 2>&1 || true
        fi
      done
      git -C "$DIR" config pull.rebase false >/dev/null 2>&1 || true
      return 0
    fi
    echo "::warning::检出 KernelSU $want 失败（第 ${attempt}/5 次），$((attempt * 5)) 秒后重试"
    sleep $((attempt * 5))
  done
  return 1
}

if [ ! -d "$DIR/.git" ]; then
  clone_partial || { echo "::error::无法克隆 SukiSU：$REPO"; exit 1; }
else
  # 缓存仓库的 origin 可能仍指向旧地址（如 Codeberg 镜像），同步前先切换远端 URL
  git -C "$DIR" remote set-url origin "$REPO" >/dev/null 2>&1 || true
fi
prepare_tree
# 命中 actions/cache 恢复的仓库可能带着上一轮的本地改动（ksu_post_setup、
# uapi 同步、seccomp 补丁新增文件等）；checkout 前先清干净，否则会以
# "would be overwritten" 一直失败，最后白走完整克隆。放在 sparse 配置之后
# 做，避免 reset 先把整个 main 工作区拉下来。
git -C "$DIR" reset --hard -q >/dev/null 2>&1 || true
git -C "$DIR" clean -fdxq >/dev/null 2>&1 || true

# 预热目标分支的 blob，setup.sh 的 checkout 就不再依赖网络
if [ -n "$want" ] && ! checkout_want; then
  echo "::warning::预热 $want 失败，改为完整克隆后重试"
  clone_full || { echo "::error::无法完整克隆 SukiSU：$REPO"; exit 1; }
  prepare_tree
  if ! checkout_want; then
    echo "::error::KernelSU 无法检出到 $want 分支"
    exit 1
  fi
fi

run_setup() {
  local attempt
  for attempt in 1 2 3; do
    if curl -LSs "$SETUP_URL" | bash -s "$BRANCH"; then
      return 0
    fi
    echo "::warning::KernelSU setup.sh 执行失败（$BRANCH，第 ${attempt}/3 次），10 秒后重试"
    sleep 10
  done
  return 1
}
# 交给上游 setup.sh 建立 symlink、改 Makefile/Kconfig（pull 是其中唯一的网络操作，失败重试）
run_setup || { echo "::error::KernelSU setup.sh 执行失败（$BRANCH）"; exit 1; }

# setup.sh 会把 checkout 失败吞掉（打印 "[-] Checkout default branch" 就继续），
# 这里复核分支，必要时重试；最后仍不对就报错，别让错误分支流到补丁阶段
if [ -n "$want" ]; then
  cur=$(git -C "$DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
  cur_sha=$(git -C "$DIR" rev-parse HEAD 2>/dev/null || true)
  tgt_sha=$(git -C "$DIR" rev-parse "refs/remotes/origin/$want" 2>/dev/null || true)
  if [ "$cur" != "$want" ] || { [ -n "$tgt_sha" ] && [ "$cur_sha" != "$tgt_sha" ]; }; then
    echo "::warning::setup.sh 结束时 KernelSU 在 $cur@${cur_sha:0:9}（期望 $want@${tgt_sha:0:9}），重试检出"
    if ! checkout_want; then
      echo "::warning::仍无法检出 $want，改为完整克隆兜底"
      clone_full || { echo "::error::无法完整克隆 SukiSU：$REPO"; exit 1; }
      prepare_tree
      checkout_want || { echo "::error::KernelSU 无法检出到 $want 分支"; exit 1; }
    fi
    run_setup || { echo "::error::KernelSU setup.sh 执行失败（$BRANCH，重新检出后重试）"; exit 1; }
    cur=$(git -C "$DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    cur_sha=$(git -C "$DIR" rev-parse HEAD 2>/dev/null || true)
    tgt_sha=$(git -C "$DIR" rev-parse "refs/remotes/origin/$want" 2>/dev/null || true)
  fi
  if [ "$cur" != "$want" ]; then
    echo "::error::KernelSU 最终分支为 $cur，期望 $want（SUSFS 新版接口依赖该分支）"
    exit 1
  fi
  if [ -n "$tgt_sha" ] && [ "$cur_sha" != "$tgt_sha" ]; then
    echo "::error::KernelSU 停在旧提交 ${cur_sha:0:9}，远端 $want 已是 ${tgt_sha:0:9}（缓存仓库未同步）"
    exit 1
  fi
  echo "KernelSU 分支: $cur@${cur_sha:0:9}"
fi

if [ ! -e common/drivers/kernelsu ] && [ ! -e drivers/kernelsu ]; then
  echo "::error::setup.sh 未建立 common/drivers/kernelsu 链接，内置 KernelSU 集成失败"
  exit 1
fi
