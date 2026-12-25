#!/usr/bin/env bash
# 应用 SUSFS 补丁及各内核版本所需的上下文修复
#
# 依赖环境变量：
#   ANDROID_VERSION KERNEL_VERSION KSU_VARIANT OS_PATCH_LEVEL SUB_LEVEL
#   KERNEL_ROOT SUSFS4KSU
# 调用前必须将工作目录设为 $KERNEL_ROOT
set -eo pipefail

echo "应用 SUSFS 补丁..."

case "$KSU_VARIANT" in
  KernelSU|KernelSU-Next)
    bash "$GITHUB_WORKSPACE/scripts/susfs_fixes/driver.sh"
    ;;
esac

SUSFS_PATCH="50_add_susfs_in_gki-$ANDROID_VERSION-$KERNEL_VERSION.patch"
cp "$SUSFS4KSU/kernel_patches/$SUSFS_PATCH" ./common/
cp "$SUSFS4KSU"/kernel_patches/fs/* ./common/fs/
cp "$SUSFS4KSU"/kernel_patches/include/linux/* ./common/include/linux/

cd "$KERNEL_ROOT/common"
CURRENT_SUB="$SUB_LEVEL"
if [[ ! "$CURRENT_SUB" =~ ^[0-9]+$ ]]; then
  CURRENT_SUB=99999
fi

# ---- susfs4ksu priority uid filter 开关归一化 ----
# 新版 SukiSU-Nova/BakaSU/FinaSU 已在驱动 Kconfig 原生声明该选项，保留独立开关；
# 仅当旧版驱动/固定提交未声明该选项时，把守卫上提到 CONFIG_KSU_SUSFS，避免
# susfs_switch_to_ksu_domain / susfs_restore_creds 成为 unused static 函数触发 -Werror。
normalize_priority_uid_filter_guard() {
  local f
  if grep -RqsE '^[[:space:]]*config[[:space:]]+KSU_SUSFS_PRIORITY_UID_FILTER([[:space:]]|$)' \
    "$KERNEL_ROOT/KernelSU/kernel/Kconfig"; then
    echo "驱动已原生支持 PRIORITY_UID_FILTER，保留独立配置"
    return 0
  fi
  [[ -f "$SUSFS_PATCH" ]] \
    && sed -i -E '/^[+ ]*#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$SUSFS_PATCH"
  for f in fs/susfs.c include/linux/susfs.h; do
    [[ -f "$f" ]] || continue
    sed -i -E '/^#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$f"
  done
  echo "已把 PRIORITY_UID_FILTER 开关归一化为 CONFIG_KSU_SUSFS"
}
normalize_priority_uid_filter_guard

# 兼容缺少 VMA padding 接口的 5.10.66～209、5.15.74～144 和 6.1.25～68
if grep -qF 'VMA_PAD_START(vma)' "$SUSFS_PATCH" \
  && ! grep -Rqs 'VMA_PAD_START' ./include/linux; then
  echo "目标内核未提供 VMA_PAD_START，使用 vma->vm_end 兼容 SUSFS OPEN_REDIRECT"
  sed -i 's/VMA_PAD_START(vma)/vma->vm_end/g' "$SUSFS_PATCH"
fi

# ---- 补丁的 fs/namespace.c 第一个 hunk 要求一行旧内核没有的 include ----
# 补丁以 `#include <trace/hooks/blk.h>` 为上下文行，而 6.1.57 等旧子版本不存在该头文件；
# 仅当补丁含该行且目标树无该头文件时，去掉该上下文行并同步修正 hunk 行数。
susfs_patch_drop_blk_h_context() {
  if ! grep -qF ' #include <trace/hooks/blk.h>' "$SUSFS_PATCH"; then
    echo "SUSFS 补丁不含 trace/hooks/blk.h 上下文行，跳过"
    return 0
  fi
  if [ -f ./include/trace/hooks/blk.h ]; then
    echo "目标内核已有 include/trace/hooks/blk.h，补丁上下文可用，保留不动"
    return 0
  fi
  echo "目标内核无 include/trace/hooks/blk.h：从 SUSFS 补丁去掉该上下文行并修正 hunk 行数"
  perl -0777 -i -pe '
    my @L = split /(?<=\n)/, $_;
    my ($hdr, @n);
    for my $i (0 .. $#L) {
      if ($L[$i] =~ /^\@\@ /) {
        if ($L[$i] =~ /^\@\@ -(\d+),(\d+) \+(\d+),(\d+) \@\@/) { $hdr = $i; @n = ($1, $2, $3, $4); }
        else { $hdr = undef; }
        next;
      }
      next unless $L[$i] eq " #include <trace/hooks/blk.h>\n";
      die "blk.h 上下文行不在任何 hunk 内\n" unless defined $hdr;
      (my $tail = $L[$hdr]) =~ s/^\@\@ -\d+,\d+ \+\d+,\d+ \@\@//;
      $L[$hdr] = sprintf("\@\@ -%d,%d +%d,%d \@\@%s", $n[0], $n[1] - 1, $n[2], $n[3] - 1, $tail);
      splice @L, $i, 1;
      last;
    }
    $_ = join "", @L;
  ' "$SUSFS_PATCH" || { echo "::error::从 SUSFS 补丁去掉 blk.h 上下文行失败" >&2; exit 1; }
  if grep -qF ' #include <trace/hooks/blk.h>' "$SUSFS_PATCH"; then
    echo "::error::SUSFS 补丁里仍残留 blk.h 上下文行" >&2
    exit 1
  fi
  echo "SUSFS 补丁：blk.h 上下文行已去掉（hunk 行数同步修正）"
}
susfs_patch_drop_blk_h_context

# ---- 补丁的 fs/proc/task_mmu.c 第一个 hunk 要求一行新内核已删除的 include ----
# 2025-12 起 AOSP 5.15.194 删掉了 task_mmu.c 的 trace/hooks/mm.h，该上下文缺失会
# 导致整个 hunk 被拒、丢失 susfs_def.h；仅在 task_mmu.c 段缺少该 include 时去掉。
susfs_patch_drop_task_mmu_mm_h_context() {
  if ! perl -0777 -ne '
    my ($cur, $ok);
    for my $l (split /\n/) {
      $cur = $1 if $l =~ m{^diff --git a/(\S+) b/};
      if (defined $cur && $cur eq "fs/proc/task_mmu.c" && $l eq " #include <trace/hooks/mm.h>") { $ok = 1; last; }
    }
    exit($ok ? 0 : 1);
  ' "$SUSFS_PATCH"; then
    echo "SUSFS 补丁的 task_mmu.c hunk 不以 trace/hooks/mm.h 为上下文，跳过"
    return 0
  fi
  if grep -qF '#include <trace/hooks/mm.h>' fs/proc/task_mmu.c; then
    echo "目标内核 task_mmu.c 仍有 trace/hooks/mm.h，补丁上下文可用，保留不动"
    return 0
  fi
  echo "目标内核 task_mmu.c 无 trace/hooks/mm.h：从补丁去掉该上下文行并修正 hunk 行数"
  TARGET_FILE='fs/proc/task_mmu.c' perl -0777 -i -pe '
    my $target = $ENV{TARGET_FILE};
    my @L = split /(?<=\n)/, $_;
    my ($hdr, @n, $cur, $hit);
    for my $i (0 .. $#L) {
      if ($L[$i] =~ m{^diff --git a/(\S+) b/}) { $cur = $1; $hdr = undef; next; }
      if ($L[$i] =~ /^\@\@ /) {
        if ($L[$i] =~ /^\@\@ -(\d+),(\d+) \+(\d+),(\d+) \@\@/) { $hdr = $i; @n = ($1, $2, $3, $4); }
        else { $hdr = undef; }
        next;
      }
      next unless defined $cur && $cur eq $target;
      next unless $L[$i] eq " #include <trace/hooks/mm.h>\n";
      die "mm.h 上下文行不在任何 hunk 内\n" unless defined $hdr;
      (my $tail = $L[$hdr]) =~ s/^\@\@ -\d+,\d+ \+\d+,\d+ \@\@//;
      $L[$hdr] = sprintf("\@\@ -%d,%d +%d,%d \@\@%s", $n[0], $n[1] - 1, $n[2], $n[3] - 1, $tail);
      splice @L, $i, 1;
      $hit = 1;
      last;
    }
    die "补丁里找不到 task_mmu.c 的 mm.h 上下文行\n" unless $hit;
    $_ = join "", @L;
  ' "$SUSFS_PATCH" || { echo "::error::从 SUSFS 补丁去掉 task_mmu.c 的 mm.h 上下文行失败" >&2; exit 1; }
  echo "SUSFS 补丁：task_mmu.c 的 mm.h 上下文行已去掉（hunk 行数同步修正）"
}
susfs_patch_drop_task_mmu_mm_h_context

adjust_legacy_fdinfo_context() {
  sed -i '/^[[:space:]]*\/\*$/,/^[[:space:]]*u32 mask = mark->mask & IN_ALL_EVENTS;$/d' fs/notify/fdinfo.c
  perl -i -pe 's/\bmask,\s*mark->ignored_mask/inotify_mark_user_mask(mark)/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:%x/ignored_mask:0/g' fs/notify/fdinfo.c
}

restore_legacy_fdinfo_context() {
  perl -i -pe 's/^(\s+if \(inode\) \{)/$1\n\t\t\/\*\n\t\t * IN_ALL_EVENTS represents all of the mask bits\n\t\t * that we expose to userspace.  There is at\n\t\t * least one bit (FS_EVENT_ON_CHILD) which is\n\t\t * used only internally to the kernel.\n\t\t *\/\n\t\tu32 mask = mark->mask & IN_ALL_EVENTS;/m' fs/notify/fdinfo.c
  perl -i -pe 's/\binotify_mark_user_mask\(mark\)/mask, mark->ignored_mask/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:0/ignored_mask:%x/g' fs/notify/fdinfo.c
}

# 临时调整旧内核源码上下文，使 SUSFS 主补丁可以匹配
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "临时调整 Android 12 5.10 fdinfo.c 上下文"
    adjust_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "临时调整 Android 13 5.15 namespace.c/open.c/fdinfo.c 上下文"
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/namespace.c; then
      sed -i '/^#include <linux\/shmem_fs.h>$/a #include <linux/mnt_idmapping.h>' fs/namespace.c
    fi
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/open.c; then
      sed -i '/^#include <linux\/compat.h>$/a #include <linux/mnt_idmapping.h>' fs/open.c
    fi
    adjust_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]] && ! grep -qF '#include <trace/hooks/sched.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 sched.h 上下文"
    sed -i '/^#include <trace\/events\/oom.h>$/a #include <trace/hooks/sched.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 dma-buf.h 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 15 6.6 base.c 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]] && ! grep -qF '#include <linux/zswap.h>' mm/memory.c; then
    echo "临时调整 Android 15 6.6 memory.c 上下文"
    sed -i '/^#include <linux\/sched\/sysctl.h>$/a #include <linux/zswap.h>' mm/memory.c
  fi
fi

patch -p1 < "$SUSFS_PATCH" || true

# ==================== SUSFS：SELinux 钩子不再拦截 sandbox uid ====================
# susfs4ksu 主补丁的 SELinux 钩子条件为 current_uid().val >= 10000，会把 Android 的
# isolated / webview sandbox（90000~99999）一并拦截，导致 WebView 渲染进程 setcontext
# 返回 EINVAL 崩溃、模块 WebUI 白屏。收窄到普通应用 uid（10000~89999），并断言所有
# 含 ksu_selinux_hide_running 门控的文件均已完成收窄。
for f in security/selinux/hooks.c security/selinux/selinuxfs.c; do
  [ -f "$f" ] || continue
  if grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "$f: SELinux 钩子已排除 sandbox uid，跳过"
  else
    n=$(grep -c 'current_uid()\.val >= 10000' "$f" 2>/dev/null || true)
    if [ "${n:-0}" -gt 0 ]; then
      sed -i 's/current_uid()\.val >= 10000/current_uid().val >= 10000 \&\& current_uid().val < 90000/g' "$f"
      echo "$f: SELinux 钩子已排除 sandbox uid（$n 处）"
    fi
  fi
  if grep -q 'ksu_selinux_hide_running' "$f" \
    && ! grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "::error::$f 存在 SELinux 隐藏门（ksu_selinux_hide_running）但未收窄 sandbox uid（< 90000），上游写法已变化，请人工核对"
    exit 1
  fi
done

# ---- 预期冲突处理：上游已包含同款修改的 .rej 剔除，真实缺失的手工补齐 ----

# 1) fs/unicode：ASB 内核已包含上游 "unicode: don't special case ignorable code points"
if [[ -f fs/unicode/mkutf8data.c.rej ]] && ! grep -q 'ignore_init' fs/unicode/mkutf8data.c; then
  echo "fs/unicode .rej 为上游已包含同款修改，剔除预期冲突文件"
  rm -f fs/unicode/*.rej
fi

# 2) mm/rmap.c：6.6.127+ 已包含 huge_pmd_unshare 的 tlb 化改造
if [[ -f mm/rmap.c.rej ]] && grep -q 'tlb_gather_mmu_vma' mm/rmap.c; then
  echo "mm/rmap.c .rej 为上游已包含同款修改，剔除预期冲突文件"
  rm -f mm/rmap.c.rej
fi

# 3) fs/proc/task_mmu.c：2026-03 起的 AOSP 6.12 把 show_smaps_rollup 改成了
#    VMA_ITERATOR + do/for_each_vma 结构，susfs4ksu 主补丁按旧结构写的两个 hunk
#    必然失配；按同树结构补齐并清理 .rej。
task_mmu_sus_map_rollup_compat() {
  [[ -f fs/proc/task_mmu.c && -f fs/proc/task_mmu.c.rej ]] || return 0
  if perl -0777 -i -pe '
    my $nl = /\r\n/ ? "\r\n" : "\n";
    my $n1 = ($_ =~ s{
      (\tvma_start\s*=\s*vma->vm_start;\r?\n\tdo\s*\{\r?\n)
      (\t\tsmap_gather_stats\(vma,\s*&mss,\s*0\);\r?\n)
    }{
      $1
      . "#ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl\t\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))$nl\t\t\tgoto bypass_orig_flow;$nl#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl"
      . $2
      . "#ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl"
      . "bypass_orig_flow:$nl"
      . "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl"
    }msex);
    my $n2 = ($_ =~ s{
      (\t\t\t\/\*[ ]Case[ ]4[ ]above[ ]\*\/\r?\n\t\t\tif[ ]\(vma->vm_end[ ]>[ ]last_vma_end\)[ ]\{\r?\n)
      (\t\t\t\tsmap_gather_stats\(vma,\s*&mss,\s*last_vma_end\);\r?\n\t\t\t\tlast_vma_end\s*=\s*vma->vm_end;\r?\n)
    }{
      $1
      . "#ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl"
      . "\t\t\t\tif (!vma->vm_file || !(SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))) {$nl"
      . "\t\t\t\t\tsmap_gather_stats(vma, &mss, last_vma_end);$nl"
      . "\t\t\t\t\tlast_vma_end = vma->vm_end;$nl"
      . "\t\t\t\t}$nl"
      . "#else$nl"
      . $2
      . "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP$nl"
    }msex);
    die "task_mmu.c show_smaps_rollup 结构不匹配（n1=$n1 n2=$n2）\n" unless $n1 == 1 && $n2 == 1;
  ' fs/proc/task_mmu.c 2>/dev/null; then
    rm -f fs/proc/task_mmu.c.rej
    echo "SUSFS task_mmu.c 兼容：已按 VMA_ITERATOR 结构补齐 show_smaps_rollup 的 SUS_MAP 处理"
  else
    echo "::warning title=SUSFS 兼容::task_mmu.c 的 show_smaps_rollup 结构不匹配，保留 .rej"
  fi
}
task_mmu_sus_map_rollup_compat

# 主补丁 task_mmu.c 第一个 hunk 仅在 include 块末尾加 susfs_def.h；
# 若该 hunk 因上下文差异被拒导致已用到 SUSFS_IS_INODE_* 却缺头，就地补上并清理单 hunk .rej。
task_mmu_ensure_susfs_def_include() {
  local f=fs/proc/task_mmu.c
  [[ -f "$f" ]] || return 0
  grep -qE 'SUSFS_IS_INODE_(SUS_MAP|OPEN_REDIRECT)' "$f" || return 0
  grep -qF '#include <linux/susfs_def.h>' "$f" && return 0
  echo "task_mmu.c 用到 SUSFS_IS_INODE_* 却缺少 susfs_def.h include，补上"
  perl -0777 -i -pe '
    my $nl = /\r\n/ ? "\r\n" : "\n";
    my $blk = "#if defined(CONFIG_KSU_SUSFS_SUS_KSTAT) || defined(CONFIG_KSU_SUSFS_SUS_MAP) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)$nl"
            . "#include <linux/susfs_def.h>$nl"
            . "#endif // #if defined(CONFIG_KSU_SUSFS_SUS_KSTAT) || defined(CONFIG_KSU_SUSFS_SUS_MAP) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)$nl";
    my $done = 0;
    for my $a ("#include <trace/hooks/mm.h>", "#include <linux/pkeys.h>", "#include <linux/uaccess.h>") {
      if (s/^(\Q$a\E\r?\n)/$1$blk/m) { $done = 1; last; }
    }
    die "task_mmu.c 找不到 include 插入位置\n" unless $done;
  ' "$f" || { echo "::error::task_mmu.c 补 susfs_def.h include 失败" >&2; exit 1; }
  if [[ -f fs/proc/task_mmu.c.rej ]] && perl -0777 -ne '
    for my $l (split /\n/) {
      next unless $l =~ /^\+/ && $l !~ /^\+\+\+ /;
      next if $l =~ /^\+\s*$/;
      next if $l =~ /^\+#\s*(if|ifdef|ifndef|endif)\b/;
      next if $l =~ /^\+#\s*include\s+<linux\/susfs_def\.h>/;
      exit 1;
    }
    exit 0;
  ' fs/proc/task_mmu.c.rej; then
    rm -f fs/proc/task_mmu.c.rej
    echo "task_mmu.c 的 .rej 只差 susfs_def.h include，已补齐并删除该 .rej"
  fi
}
task_mmu_ensure_susfs_def_include

# ---- KSU 侧缺少新 exec hook 接口时，按 #ifdef CONFIG_KSU_SUSFS 块整段摘除 ----
# 兼容未提供 ksu_handle_post_execveat_sucompat 的旧版 KSU 发布/固定提交；
# 已有该接口时跳过，保留 susfs_def.h include，摘完复判全部标记符号归零。
ksu_exec_hook_compat() {
  local exec_f=fs/exec.c
  if [[ ! -f "$exec_f" ]]; then
    echo "KSU exec hook 兼容：未找到 fs/exec.c，跳过"
    return 0
  fi
  if grep -RqsE --include='*.c' '^[[:space:]]*int[[:space:]]+ksu_handle_post_execveat_sucompat[[:space:]]*\(' "$KERNEL_ROOT/KernelSU/kernel"; then
    echo "KSU exec hook 兼容：KernelSU 已提供 ksu_handle_post_execveat_sucompat，跳过"
    return 0
  fi
  if ! grep -qE 'ksu_handle_post_execveat_sucompat|is_su_session|ksu_install_su_fd' "$exec_f"; then
    echo "KSU exec hook 兼容：fs/exec.c 里没有新版钩子，跳过"
    return 0
  fi
  echo "$KSU_VARIANT 尚未提供 ksu_handle_post_execveat_sucompat，摘除 fs/exec.c 的新版 exec hook"
  if ! perl -0777 -i -pe '
    my $nl = /\r\n/ ? "\r\n" : "\n";
    my @L = split /\r?\n/, $_, -1;
    my @mark = ("ksu_install_su_fd", "ksu_handle_post_execveat_sucompat", "ksu_handle_execveat(",
                "is_su_session", "is_ksu_preinit_session", "preinit_fd",
                "ksu_preinit_handle_post_execveat", "ksu_setup_preinit_file",
                "ksu_su_compat_enabled", "susfs_is_sdcard_android_data_not_decrypted", "orig_flow");
    my @out; my $i = 0; my $dropped = 0;
    while ($i < @L) {
      if ($L[$i] =~ /^[ \t]*#\s*ifdef[ \t]+CONFIG_KSU_SUSFS\b/
          || $L[$i] =~ /^[ \t]*#\s*if[ \t]+defined\(?[ \t]*CONFIG_KSU_SUSFS\b/) {
        my $depth = 0; my $j = $i;
        while ($j < @L) {
          $depth++ if $L[$j] =~ /^[ \t]*#\s*if(?:def|ndef)?\b/;
          $depth-- if $L[$j] =~ /^[ \t]*#\s*endif\b/;
          last if $depth == 0 && $j > $i;
          $j++;
        }
        die "unterminated #ifdef at line " . ($i+1) . "\n" if $j >= @L;
        my $blk = join("\n", @L[$i..$j]);
        my $hit = 0;
        for my $m (@mark) { if (index($blk, $m) >= 0) { $hit = 1; last; } }
        if ($hit) { $dropped++; $i = $j + 1; next; }
      }
      push @out, $L[$i]; $i++;
    }
    my $res = join($nl, @out);
    for my $m (@mark) { if (index($res, $m) >= 0) { die "residual marker: $m\n"; } }
    die "no block dropped\n" if $dropped == 0;
    $_ = $res;
  ' "$exec_f"; then
    echo "::error::$KSU_VARIANT exec hook 结构已变化，无法完成兼容修复" >&2
    exit 1
  fi
  echo "KSU exec hook 兼容：已按 #ifdef 块摘除（susfs_def.h 的 include 保留）"
}
ksu_exec_hook_compat

# 在编译前报告 SUSFS 主补丁产生的冲突文件
SUSFS_REJ_COUNT=$(find . -name '*.rej' | wc -l)
if [ "$SUSFS_REJ_COUNT" -gt 0 ]; then
  echo "::warning title=SUSFS 补丁冲突::SUSFS 主补丁产生了 ${SUSFS_REJ_COUNT} 个 .rej 冲突文件，可能导致后续编译失败（详见 Rejects 产物）"
  find . -name '*.rej' -print
fi

# 还原仅用于补丁匹配的临时源码调整
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "还原 Android 12 5.10 fdinfo.c 临时调整"
    restore_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "还原 Android 13 5.15 临时调整"
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/namespace.c
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/open.c
    restore_legacy_fdinfo_context
    sed -i 's|i_uid_into_mnt(i_user_ns(&fi->inode), &fi->inode).val|i_uid_into_mnt(\&init_user_ns, \&fi->inode).val|g' fs/susfs.c
    sed -i 's|i_uid_into_mnt(i_user_ns(inode), inode).val|i_uid_into_mnt(\&init_user_ns, inode).val|g' fs/susfs.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]]; then
    sed -i '/^#include <trace\/hooks\/sched.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]]; then
    echo "还原 Android 14 6.1 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]]; then
    echo "还原 Android 15 6.6 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]]; then
    echo "还原 Android 15 6.6 memory.c 临时调整"
    sed -i '/^#include <linux\/zswap.h>$/d' mm/memory.c
  fi
fi

# 修复 5.10/5.15 2024-11 分支: mmap.c 调用了 vm_flags_clear()，但同分支 mm.h 未提供 helper
if [[ ("$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10") \
   || ("$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15") ]] \
  && [[ "$OS_PATCH_LEVEL" == "2024-11" ]] \
  && grep -qF 'vm_flags_clear(new_vma, VM_PAD_MASK);' ./mm/mmap.c; then
  sed -i 's/vm_flags_clear(new_vma, VM_PAD_MASK);/new_vma->vm_flags \&= ~VM_PAD_MASK;/' ./mm/mmap.c
fi

# ---- 兜底诊断：KernelSU 树的条件编译平衡（只报 warning，不阻断构建）----
# 上游 unity 编译单元里任一文件少 #endif 时，clang 报错会级联落在后续被 include 的文件上，
# 这里提前扫一遍直接点名真凶。
ksu_cond_balance_scan() {
  local kroot="" cand
  for cand in "$KERNEL_ROOT/KernelSU/kernel" "$KERNEL_ROOT/common/drivers/kernelsu"; do
    if [ -d "$cand" ]; then kroot="$cand"; break; fi
  done
  if [ -z "$kroot" ]; then
    echo "KSU 条件编译平衡扫描：未找到 KernelSU 源码目录，跳过"
    return 0
  fi

  # perl 程序内不使用字面量 "{}"（find -exec ... + 会误判），替换定界符用 "!"
  local hits=""
  hits=$(find "$kroot" -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' \) -exec perl -e '
    for my $f (@ARGV) {
      open(my $fh, "<", $f) or next;
      local $/; my $t = <$fh>; close $fh;
      $t =~ s!/\*.*?\*/!!gs;
      $t =~ s!//[^\n]*!!g;
      my $d = 0;
      for my $l (split /\n/, $t) {
        (my $s = $l) =~ s/^\s+//;
        if    ($s =~ /^#\s*endif/) { $d-- }
        elsif ($s =~ /^#\s*if/)    { $d++ }
      }
      printf "%s  (%s %d 个 #endif)\n", $f, ($d > 0 ? "少" : "多"), abs($d) if $d != 0;
    }' {} +) || hits=""

  if [ -n "$hits" ]; then
    echo "::warning title=KSU 条件编译不平衡（报错会落在别的文件上，真因在这里）::$hits"
  else
    echo "KSU 条件编译平衡扫描：$(find "$kroot" -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' \) | wc -l) 个文件全部平衡"
  fi
}
ksu_cond_balance_scan
