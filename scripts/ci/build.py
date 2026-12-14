"""构建 job 的上游选择与冒烟前校验。在仓库根执行，Arch 路径由 builder 用户运行。"""
import argparse
import json
import os
import platform
import re
import subprocess
from pathlib import Path

from release import (ARCH_PACKAGE, ARCH_SUFFIXES, FORMATS, PKGREL, arch_name,
                     check_tag, checksums, linux_names, pkgver_from_tag, upstream_version)


def package_metadata():
    # 保留 PKGBUILD 的 Bash 展开语义。NUL 分隔避免空值错位。
    raw = subprocess.check_output([
        "bash", "-ec", r'''source ./PKGBUILD >/dev/null
printf '%s\0' "$pkgname" "$pkgver" "$pkgrel" "$_tag" "$_commit" "$_pnpm_version"''',
    ])
    name, version, release, tag, commit, pnpm = raw.decode().removesuffix("\0").split("\0")
    if name != ARCH_PACKAGE or pkgver_from_tag(tag) != version or not re.fullmatch(PKGREL, release):
        raise ValueError(f"PKGBUILD 元数据不一致：{name} {version}-{release} ({tag})")
    if os.environ["GITHUB_EVENT_NAME"] == "push":
        check_tag(os.environ["GITHUB_REF_NAME"], version, release)
    return version, release, tag, commit, pnpm


def resolve_ref():
    version, _, tag, commit, _ = package_metadata()
    custom = os.environ.get("INPUT_REF", "")
    ref = custom or tag
    if not re.fullmatch(r"[A-Za-z0-9._/@+-]+", ref) or ref.startswith("-") or ".." in ref:
        raise ValueError(f"非法上游 ref：{ref!r}")
    expected = commit if ref == tag else ""
    if ref == tag and not re.fullmatch(r"[0-9a-f]{40}", expected):
        raise ValueError(f"缺少合法的上游 commit：{expected!r}")
    print(f"ref={ref}")
    print(f"expected_commit={expected}")
    print("is_default_ref=" + ("false" if custom else "true"))
    print("artifact_prefix=" + ("custom-" if custom else ""))
    print(f"upstream_ver={upstream_version(version)}")


def pnpm_version(for_arch_package):
    if for_arch_package:
        version = package_metadata()[-1]
    else:
        declared = json.loads(Path("upstream/package.json").read_text(encoding="utf8")).get("packageManager")
        if not isinstance(declared, str) or not declared.startswith("pnpm@"):
            raise ValueError(f"packageManager 未指定 pnpm：{declared!r}")
        version = declared[len("pnpm@"):]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?", version):
        raise ValueError(f"pnpm 版本格式非法：{version!r}")
    print(version)


def check_linux():
    arch = os.environ["TARGET_ARCH"]
    if arch not in ARCH_SUFFIXES:
        raise ValueError(f"不支持的架构：{arch!r}")
    directory = Path("upstream/apps/desktop/.desktop-build/targets") / f"linux-{arch}" / "unsigned-artifacts"
    names = []
    for fmt in FORMATS:
        files = list(directory.glob(f"*.{fmt}"))
        if len(files) != 1:
            raise ValueError(f"{directory} 中应恰有 1 个 {fmt}，实际 {len(files)} 个")
        names.append(files[0].name)
    if os.environ["IS_DEFAULT_REF"] not in ("true", "false"):
        raise ValueError("IS_DEFAULT_REF 必须为 true 或 false")
    if os.environ["IS_DEFAULT_REF"] == "true":
        expected = linux_names(os.environ["UPSTREAM_VER"], arch)
        if names != expected:
            raise ValueError(f"文件名不符，期望 {expected}，实际 {names}")
    print(checksums(directory, names), end="")


def check_arch():
    version, release, *_ = package_metadata()
    directory = Path("pkgbuild")
    expected = directory / arch_name(version, release, platform.machine())
    packages = list(directory.glob(f"{ARCH_PACKAGE}-*.pkg.tar.zst"))
    if packages != [expected] or not expected.is_file() or expected.is_symlink():
        raise ValueError(f"期望只有 {expected}，实际 {packages}")
    print(expected)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("resolve-ref", "pnpm", "arch-pnpm", "linux", "arch"))
    command = parser.parse_args().command
    try:
        if command == "resolve-ref":
            resolve_ref()
        elif command in ("pnpm", "arch-pnpm"):
            pnpm_version(command == "arch-pnpm")
        elif command == "linux":
            check_linux()
        else:
            check_arch()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from error
