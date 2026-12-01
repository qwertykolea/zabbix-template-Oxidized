#!/usr/bin/python3
"""Safely add or remove the zabbix_monitoring exec hook in Oxidized config.

Preserves comments, formatting, and Ruby YAML tags such as `!ruby/regexp`
without re-serializing the entire configuration file.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

HOOK_NAME = "zabbix_monitoring"
DEFAULT_CMD = "/usr/local/bin/oxidized-zabbix-hook"


def build_hook_block(indent: str, cmd: str) -> list[str]:
    child = indent + "  "
    return [
        f"{indent}{HOOK_NAME}:",
        f"{child}type: exec",
        f"{child}events: [node_success, node_fail, post_store, nodes_done]",
        f"{child}cmd: {cmd}",
        f"{child}async: false",
        f"{child}timeout: 15",
    ]


def find_top_level_hooks(lines: list[str]) -> tuple[int | None, str]:
    """Return (line_index, inline_value) for top-level `hooks:` key."""
    pattern = re.compile(r"^hooks\s*:\s*(.*?)(?:\s+#.*)?$")
    for idx, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue
        m = pattern.match(line)
        if m:
            return idx, m.group(1).strip()
    return None, ""


def find_section_end(lines: list[str], start_idx: int) -> int:
    """Return index of first non-empty, non-comment top-level key after start_idx."""
    for idx in range(start_idx + 1, len(lines)):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped == "---":
            continue
        if not line[0].isspace():
            return idx
    return len(lines)


def detect_child_indent(lines: list[str], start_idx: int, end_idx: int) -> str:
    for idx in range(start_idx + 1, end_idx):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        leading = len(line) - len(line.lstrip(" "))
        if leading > 0:
            return " " * leading
    return "  "


def hook_exists(lines: list[str], start_idx: int, end_idx: int) -> bool:
    pattern = re.compile(rf"^\s+{re.escape(HOOK_NAME)}\s*:")
    return any(pattern.match(lines[i]) for i in range(start_idx + 1, end_idx))


def add_hook(content: str, cmd: str = DEFAULT_CMD) -> tuple[str, bool]:
    """Insert zabbix_monitoring hook into Oxidized config. Returns (new_text, changed)."""
    lines = content.splitlines()
    hooks_idx, inline_val = find_top_level_hooks(lines)

    if hooks_idx is None:
        if lines and lines[-1].strip() != "":
            lines.append("")
        lines.append("hooks:")
        lines.extend(build_hook_block("  ", cmd))
        return "\n".join(lines) + "\n", True

    end_idx = find_section_end(lines, hooks_idx)
    if hook_exists(lines, hooks_idx, end_idx):
        return content if content.endswith("\n") else content + "\n", False

    if inline_val in ("{}", "null", "~"):
        lines[hooks_idx] = "hooks:"
        block = build_hook_block("  ", cmd)
        new_lines = lines[: hooks_idx + 1] + block + lines[hooks_idx + 1 :]
        return "\n".join(new_lines) + "\n", True

    if inline_val:
        raise ValueError(
            f"Unsupported inline value for 'hooks: {inline_val}' in Oxidized config"
        )

    indent = detect_child_indent(lines, hooks_idx, end_idx)
    block = build_hook_block(indent, cmd)
    insert_at = end_idx
    while insert_at > hooks_idx + 1 and lines[insert_at - 1].strip() == "":
        insert_at -= 1
    new_lines = lines[:insert_at] + block + lines[insert_at:]
    return "\n".join(new_lines) + "\n", True


def remove_hook(content: str) -> tuple[str, bool]:
    """Remove zabbix_monitoring hook from Oxidized config. Returns (new_text, changed)."""
    lines = content.splitlines()
    hooks_idx, _ = find_top_level_hooks(lines)
    if hooks_idx is None:
        return content, False

    end_idx = find_section_end(lines, hooks_idx)
    hook_pattern = re.compile(rf"^(\s+){re.escape(HOOK_NAME)}\s*:")

    hook_start = None
    hook_indent_len = 0
    for idx in range(hooks_idx + 1, end_idx):
        m = hook_pattern.match(lines[idx])
        if m:
            hook_start = idx
            hook_indent_len = len(m.group(1))
            break

    if hook_start is None:
        return content, False

    hook_end = end_idx
    for idx in range(hook_start + 1, end_idx):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        leading = len(line) - len(line.lstrip(" "))
        if leading <= hook_indent_len:
            hook_end = idx
            break

    new_lines = lines[:hook_start] + lines[hook_end:]
    # If `hooks:` is now empty, leave `hooks: {}` so YAML remains valid.
    new_end = find_section_end(new_lines, hooks_idx)
    has_other_hooks = any(
        new_lines[i].strip() and not new_lines[i].lstrip().startswith("#")
        for i in range(hooks_idx + 1, new_end)
    )
    if not has_other_hooks:
        new_lines[hooks_idx] = "hooks: {}"

    return "\n".join(new_lines) + "\n", True


def main() -> int:
    parser = argparse.ArgumentParser(description="Patch Oxidized config hooks")
    parser.add_argument("action", choices=["add", "remove"])
    parser.add_argument("config", type=Path)
    parser.add_argument("--cmd", default=DEFAULT_CMD)
    args = parser.parse_args()

    original = args.config.read_text(encoding="utf-8")
    if args.action == "add":
        updated, changed = add_hook(original, cmd=args.cmd)
    else:
        updated, changed = remove_hook(original)

    if changed:
        args.config.write_text(updated, encoding="utf-8")
        print(f"Updated {args.config} ({args.action} {HOOK_NAME})")
    else:
        print(f"No changes needed in {args.config}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
