#!/usr/bin/python3
"""Safely add, update, or remove the zabbix_monitoring exec hook in Oxidized config.

Preserves comments, formatting, and Ruby YAML tags such as `!ruby/regexp`
without re-serializing the entire configuration file.
"""

from __future__ import annotations

import argparse
import os
import re
import stat
import sys
import tempfile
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


def strip_yaml_comment(rest: str) -> str:
    """Strip unquoted trailing `# comment` from a YAML value fragment."""
    in_single = False
    in_double = False
    for idx, ch in enumerate(rest):
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            if idx == 0 or rest[idx - 1].isspace():
                return rest[:idx].strip()
    return rest.strip()


def find_top_level_hooks(lines: list[str]) -> tuple[int | None, str]:
    """Return (line_index, inline_value) for top-level `hooks:` key."""
    pattern = re.compile(r"""^(?:hooks|'hooks'|"hooks")\s*:\s*(.*)$""")
    for idx, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue
        m = pattern.match(line)
        if m:
            return idx, strip_yaml_comment(m.group(1))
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


def find_hook_span(
    lines: list[str], start_idx: int, end_idx: int
) -> tuple[int, int, str] | None:
    """Return (hook_start, hook_end, indent) if zabbix_monitoring exists."""
    hook_pattern = re.compile(rf"""^(\s+)(?:{re.escape(HOOK_NAME)}|'{re.escape(HOOK_NAME)}'|"{re.escape(HOOK_NAME)}")\s*:""")
    hook_start = None
    indent = "  "
    for idx in range(start_idx + 1, end_idx):
        m = hook_pattern.match(lines[idx])
        if m:
            hook_start = idx
            indent = m.group(1)
            break

    if hook_start is None:
        return None

    hook_end = end_idx
    for idx in range(hook_start + 1, end_idx):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        leading = len(line) - len(line.lstrip(" "))
        if leading <= len(indent):
            hook_end = idx
            break

    while hook_end > hook_start + 1 and lines[hook_end - 1].strip() == "":
        hook_end -= 1

    return hook_start, hook_end, indent


def add_hook(content: str, cmd: str = DEFAULT_CMD) -> tuple[str, bool]:
    """Insert or update zabbix_monitoring hook in Oxidized config. Returns (new_text, changed)."""
    lines = content.splitlines()
    hooks_idx, inline_val = find_top_level_hooks(lines)

    if hooks_idx is None:
        if lines and lines[-1].strip() != "":
            lines.append("")
        lines.append("hooks:")
        lines.extend(build_hook_block("  ", cmd))
        return "\n".join(lines) + "\n", True

    end_idx = find_section_end(lines, hooks_idx)
    existing_span = find_hook_span(lines, hooks_idx, end_idx)
    if existing_span is not None:
        h_start, h_end, indent = existing_span
        desired = build_hook_block(indent, cmd)
        if lines[h_start:h_end] == desired:
            return content if content.endswith("\n") else content + "\n", False
        new_lines = lines[:h_start] + desired + lines[h_end:]
        return "\n".join(new_lines) + "\n", True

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
    span = find_hook_span(lines, hooks_idx, end_idx)
    if span is None:
        return content, False

    hook_start, hook_end, _ = span
    new_lines = lines[:hook_start] + lines[hook_end:]
    new_end = find_section_end(new_lines, hooks_idx)
    has_other_hooks = any(
        new_lines[i].strip() and not new_lines[i].lstrip().startswith("#")
        for i in range(hooks_idx + 1, new_end)
    )
    if not has_other_hooks:
        new_lines[hooks_idx] = "hooks: {}"

    return "\n".join(new_lines) + "\n", True


def write_text_atomic(path: Path, text: str) -> None:
    st = path.stat()
    fd, tmp_name = tempfile.mkstemp(
        prefix=".tmp_oxcfg_", suffix=".yml", dir=str(path.parent)
    )
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        os.chmod(tmp_path, stat.S_IMODE(st.st_mode))
        try:
            os.chown(tmp_path, st.st_uid, st.st_gid)
        except (AttributeError, PermissionError):
            pass
        os.replace(tmp_path, path)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description="Patch Oxidized config hooks")
    parser.add_argument("action", choices=["add", "remove"])
    parser.add_argument("config", type=Path)
    parser.add_argument("--cmd", default=DEFAULT_CMD)
    args = parser.parse_args()

    try:
        original = args.config.read_text(encoding="utf-8")
        if args.action == "add":
            updated, changed = add_hook(original, cmd=args.cmd)
        else:
            updated, changed = remove_hook(original)
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        print(f"Error patching {args.config}: {exc}", file=sys.stderr)
        return 1

    if changed:
        write_text_atomic(args.config, updated)
        print(f"Updated {args.config} ({args.action} {HOOK_NAME})")
    else:
        print(f"No changes needed in {args.config}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
