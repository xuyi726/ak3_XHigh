#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""builtin 分支 seccomp 过滤模式改造脚本。

背景:
  上游 builtin 在 app 启动路径（kernel/hook/setuid_hook.c）对管理器与授权应用直接
  调用 disable_seccomp()，管理器首页 "Seccomp 状态" 显示"未启用"。
  main 分支 / BakaSU 保留过滤器（"过滤模式"），仅通过 seccomp action cache
  （GKI 5.10+ backport）放行 reboot。

处理:
  - kernel/hook/setuid_hook.c:
    - handle_zygote_setresuid / handle_zygote_next_setresuid 的管理器分支、授权
      应用分支各 1 处 disable_seccomp()（共 4 处）
    - 非 SUSFS 路径 ksu_handle_setresuid_cred 的 kill_seccomp 统一出口 1 处
  全部改写为 ">=5.10 保留过滤器并放行 reboot / <5.10 维持 disable_seccomp()"，
  在文件头补 infra/seccomp_cache.h 原型声明，并在 kernel/core/unity.h 的
  infra/event_queue.c 之后聚合编译 infra/seccomp_cache.c。

判定失败时返回 3（调用方据此告警跳过，不中断构建）。
用法: python3 seccomp_filter_mode.py <KernelSU 目录>
"""

import re
import sys
from pathlib import Path


def cache_block(indent: str) -> str:
    i = indent
    return (
        "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n"
        f"{i}if (current->seccomp.mode == SECCOMP_MODE_FILTER && current->seccomp.filter) {{\n"
        f"{i}    spin_lock_irq(&current->sighand->siglock);\n"
        f"{i}    ksu_seccomp_allow_cache(current->seccomp.filter, __NR_reboot);\n"
        f"{i}    spin_unlock_irq(&current->sighand->siglock);\n"
        f"{i}}}\n"
        "#else\n"
        f"{i}disable_seccomp();\n"
        "#endif"
    )


RULES = [
    (re.compile(r'(\n\tif \(likely\(ksu_is_manager_appid_valid\(\)\) && unlikely\(is_uid_manager\(ruid\)\)\) \{\n)[ \t]*disable_seccomp\(\);'),
     2, "\t\t", "zygote 管理器分支"),
    (re.compile(r'(\n\tif \(ksu_is_allow_uid_for_current\(ruid\)\) \{\n)[ \t]*disable_seccomp\(\);'),
     2, "\t\t", "zygote 授权应用分支"),
    (re.compile(r'(\nkill_seccomp:\n)[ \t]*disable_seccomp\(\);'),
     1, "\t", "非 SUSFS 统一出口"),
]


def patch_hook(path: Path) -> int:
    text = path.read_text(encoding="utf-8")
    if "ksu_seccomp_allow_cache" in text:
        print(f"{path.name}: 已包含 seccomp 过滤模式逻辑，跳过")
        return 2
    new_text = text
    total = 0
    for pattern, expected, indent, name in RULES:
        new_text, n = pattern.subn(lambda m, ind=indent: m.group(1) + cache_block(ind), new_text)
        if n != expected:
            print(f"::warning title=SukiSU-Nova 兼容::setuid_hook.c {name} 命中 {n} 处 (预期 {expected})，"
                  f"上游代码可能已变化，跳过 seccomp 过滤模式补丁")
            return 3
        total += n
    if '#include "infra/seccomp_cache.h"' not in new_text:
        new_text = '#include "infra/seccomp_cache.h"\n\n' + new_text
    path.write_text(new_text, encoding="utf-8")
    print(f"{path.name}: 已改写 {total} 处 disable_seccomp() 为过滤模式")
    return 0


def patch_aggregate(kdir: Path) -> int:
    unity = kdir / "kernel" / "core" / "unity.h"
    if not unity.is_file():
        print("::warning title=SukiSU-Nova 兼容::未找到 kernel/core/unity.h，跳过 seccomp 聚合编译")
        return 3
    text = unity.read_text(encoding="utf-8")
    if '#include "infra/seccomp_cache.c"' in text:
        print("unity.h: 已聚合 seccomp_cache.c，跳过")
        return 0
    anchor = '#include "infra/event_queue.c"\n'
    if text.count(anchor) != 1:
        print("::warning title=SukiSU-Nova 兼容::unity.h 里找不到唯一的 infra/event_queue.c 聚合锚点，跳过 seccomp 聚合编译")
        return 3
    text = text.replace(anchor, anchor + '#include "infra/seccomp_cache.c"\n', 1)
    unity.write_text(text, encoding="utf-8")
    print("unity.h: 已插入 infra/seccomp_cache.c 聚合编译")
    return 0


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"用法: {sys.argv[0]} <KernelSU 目录>")
    kdir = Path(sys.argv[1])

    hook = kdir / "kernel" / "hook" / "setuid_hook.c"
    if not hook.is_file():
        print("::warning title=SukiSU-Nova 兼容::未找到 kernel/hook/setuid_hook.c，跳过 seccomp 过滤模式补丁")
        sys.exit(3)
    rc = patch_hook(hook)
    if rc == 2:
        sys.exit(0)
    if rc != 0:
        sys.exit(rc)
    sys.exit(patch_aggregate(kdir))


if __name__ == "__main__":
    main()
