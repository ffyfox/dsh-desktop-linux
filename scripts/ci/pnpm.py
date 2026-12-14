"""本地静态检查和 CI 共用的 pnpm 版本规则。"""
import json
import re


def checked_version(value):
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}"
                        r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
                        r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?", value):
        raise ValueError(f"pnpm 版本格式非法：{value!r}")
    return value


def upstream_pnpm(manifest):
    data = json.loads(manifest.read_text(encoding="utf8"))
    declared = data.get("packageManager") if isinstance(data, dict) else None
    if not isinstance(declared, str) or not declared.startswith("pnpm@"):
        raise ValueError(f"packageManager 未指定 pnpm：{declared!r}")
    return checked_version(declared.removeprefix("pnpm@"))
