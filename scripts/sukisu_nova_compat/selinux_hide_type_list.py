#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""builtin 分支 selinux_hide 现有系统域误隐藏修复脚本。

背景:
  SukiSU-Nova builtin 分支自带 kernel/feature/selinux_hide.h（默认开启
  ksu_selinux_hide_enabled = true），其 ksu_add_shit_to_list() 把
  KSU_SEPOLICY_CMD_TYPE_STATE（permissive / enforce）与
  KSU_SEPOLICY_CMD_TYPE_ATTR（typeattribute）也一并归入 ksu_hide_type_list。
  一旦模块通过 ksud sepolicy apply 对现有系统域（如 platform_app、priv_app）
  下发 permissive/typeattribute，这些系统域就会被塞进隐藏黑名单，导致
  setprocattr 钩子原地污染上下文并返回 -EINVAL，引发壁纸/系统进程反复崩溃
  及 system_server Watchdog 循环重启。

处理:
  在 kernel/feature/selinux_hide.h 的 ksu_add_shit_to_list() 入口处对
  KSU_SEPOLICY_CMD_TYPE_STATE 与 KSU_SEPOLICY_CMD_TYPE_ATTR 直接 return
  （避免污染 ksu_hide_type_list，同时避免 argc == 2 的 TYPE_ATTR 掉入
  else if (argc >= 2) 规则表），并将类型追踪分支收窄为仅追踪新建类型/属性
  （KSU_SEPOLICY_CMD_TYPE / KSU_SEPOLICY_CMD_ATTR）。

退出码:
  0: 已应用修复（或已包含本修复，幂等跳过）
  2: 上游代码已不再将 TYPE_STATE/TYPE_ATTR 加入隐藏类型表，无需修补
  3: 上游结构变化导致无法安全匹配（调用方据此告警跳过，不中断构建）

用法: python3 selinux_hide_type_list.py <KernelSU 目录>
"""

import re
import sys
from pathlib import Path

SKIP_CMDS = ("KSU_SEPOLICY_CMD_TYPE_STATE", "KSU_SEPOLICY_CMD_TYPE_ATTR")
SKIP_SET = set(SKIP_CMDS)
EARLY_RETURN_LINE = (
    "if (cmd == KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR)"
)
EARLY_RETURN_BLOCK = (
    "\t/* KSU_SEPOLICY_CMD_TYPE_STATE (permissive/enforce) and\n"
    "\t * KSU_SEPOLICY_CMD_TYPE_ATTR (typeattribute) target existing system\n"
    "\t * domains (e.g. platform_app / priv_app); do not add them to\n"
    "\t * ksu_hide_type_list or let TYPE_ATTR fall through into\n"
    "\t * ksu_hide_rule_list.\n"
    "\t */\n"
    f"\t{EARLY_RETURN_LINE}\n"
    "\t\treturn;\n"
)

FUNC_SIG_RE = re.compile(
    r"\bvoid\s+ksu_add_shit_to_list\s*\(\s*u32\s+cmd\s*,\s*const\s+char\s*\*\s*args\s*\[\s*\]\s*\)"
)
ARGS_GUARD_RE = re.compile(
    r"(if\s*\(\s*!args\s*\|\|\s*!args\[0\]\s*\)\s*\n[ \t]*return\s*;[ \t]*\n)"
)
IF_TYPE_RE = re.compile(
    r"if\s*\(([^()]*\bKSU_SEPOLICY_CMD_TYPE\b[^()]*)\)\s*\{"
)
CMD_CLAUSE_RE = re.compile(r"^\s*cmd\s*==\s*(KSU_SEPOLICY_CMD_[A-Z0-9_]+)\s*$")


def find_function_body(text: str) -> tuple[int, int] | None:
    """定位 ksu_add_shit_to_list() 函数体 [open_brace, close_brace_exclusive]。"""
    m = FUNC_SIG_RE.search(text)
    if not m:
        return None

    n = len(text)
    i = m.end()
    while i < n and text[i] in " \t\r\n":
        i += 1
    if i >= n or text[i] != "{":
        return None

    start = i
    depth = 0
    in_line_comment = False
    in_block_comment = False
    in_str = None

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
            i += 1
            continue
        if in_block_comment:
            if ch == "*" and nxt == "/":
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue

        if ch == "/" and nxt == "/":
            in_line_comment = True
            i += 2
            continue
        if ch == "/" and nxt == "*":
            in_block_comment = True
            i += 2
            continue
        if ch in ('"', "'"):
            in_str = ch
            i += 1
            continue

        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return (start, i + 1)
        i += 1

    return None


def patch_selinux_hide(path: Path) -> int:
    text = path.read_text(encoding="utf-8")
    span = find_function_body(text)
    if span is None:
        print(
            "::warning title=SukiSU-Nova 兼容::selinux_hide.h 中未找到预期的 "
            "ksu_add_shit_to_list() 定义，上游代码可能已变化，跳过修补"
        )
        return 3

    body_start, body_end = span
    body = text[body_start:body_end]

    matches = list(IF_TYPE_RE.finditer(body))
    if len(matches) != 1:
        print(
            f"::warning title=SukiSU-Nova 兼容::ksu_add_shit_to_list() 内类型追踪分支命中 "
            f"{len(matches)} 处 (预期 1)，上游代码可能已变化，跳过修补"
        )
        return 3

    if_match = matches[0]
    raw_cond = if_match.group(1)
    clauses = raw_cond.split("||")
    cmds: list[str] = []
    for clause in clauses:
        cm = CMD_CLAUSE_RE.match(clause)
        if not cm:
            print(
                "::warning title=SukiSU-Nova 兼容::ksu_add_shit_to_list() 类型追踪条件含非预期表达式"
                f" ({clause.strip()})，上游代码可能已变化，跳过修补"
            )
            return 3
        cmds.append(cm.group(1))

    bad_present = [c for c in cmds if c in SKIP_SET]
    if not bad_present:
        if EARLY_RETURN_LINE in body:
            print(
                f"{path.name}: 已包含 TYPE_STATE/TYPE_ATTR 跳过逻辑，跳过"
            )
            return 0
        print(
            f"{path.name}: 上游已不再将 TYPE_STATE/TYPE_ATTR 加入隐藏类型表，无需修补"
        )
        return 2

    kept_cmds = [c for c in cmds if c not in SKIP_SET]
    if "KSU_SEPOLICY_CMD_TYPE" not in kept_cmds:
        print(
            "::warning title=SukiSU-Nova 兼容::收窄后缺少 KSU_SEPOLICY_CMD_TYPE，跳过修补"
        )
        return 3

    new_cond = " || ".join(f"cmd == {c}" for c in kept_cmds)
    new_body = (
        body[: if_match.start()]
        + f"if ({new_cond}) {{"
        + body[if_match.end() :]
    )

    if EARLY_RETURN_LINE not in new_body:
        guard_matches = list(ARGS_GUARD_RE.finditer(new_body))
        if len(guard_matches) != 1:
            print(
                f"::warning title=SukiSU-Nova 兼容::ksu_add_shit_to_list() 参数守卫锚点命中 "
                f"{len(guard_matches)} 处 (预期 1)，上游代码可能已变化，跳过修补"
            )
            return 3
        gm = guard_matches[0]
        new_body = (
            new_body[: gm.end()]
            + "\n"
            + EARLY_RETURN_BLOCK
            + new_body[gm.end() :]
        )

    new_text = text[:body_start] + new_body + text[body_end:]
    if find_function_body(new_text) is None:
        print(
            "::warning title=SukiSU-Nova 兼容::修补后函数体花括号校验失败，放弃写入"
        )
        return 3

    path.write_text(new_text, encoding="utf-8", newline="\n")
    print(
        f"{path.name}: 已排除 {'/'.join(bad_present)} 进入隐藏类型表，"
        f"仅保留 {'/'.join(kept_cmds)}"
    )
    return 0


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"用法: {sys.argv[0]} <KernelSU 目录>")
    kdir = Path(sys.argv[1])
    target = kdir / "kernel" / "feature" / "selinux_hide.h"
    if not target.is_file():
        print(
            "::warning title=SukiSU-Nova 兼容::未找到 kernel/feature/selinux_hide.h，跳过修补"
        )
        sys.exit(3)
    sys.exit(patch_selinux_hide(target))


if __name__ == "__main__":
    main()
