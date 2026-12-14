"""构建、溯源签发和草稿上传共用的版本规则与产物清单。仅依赖标准库。"""
import argparse
import hashlib
import re
from pathlib import Path

BASE = r"[0-9]+\.[0-9]+\.[0-9]+"
STAGE = r"alpha|beta|rc"
PKGVER = rf"{BASE}(?:(?:{STAGE})[0-9]+)?"
PKGREL = r"[1-9][0-9]*"
ARCH_PACKAGE = "dsh-desktop-linux"
FORMATS = ("AppImage", "deb", "rpm")
ARCH_SUFFIXES = {
    "x64": ("x86_64", "amd64", "x86_64"),
    "arm64": ("arm64", "arm64", "aarch64"),
}


def pkgver_from_tag(tag):
    match = re.fullmatch(rf"dsh-v({BASE})(?:-({STAGE})\.([0-9]+))?", tag)
    if not match:
        raise ValueError(f"非法上游 tag：{tag!r}")
    return "".join(match.groups(default=""))


def upstream_version(pkgver):
    match = re.fullmatch(rf"({BASE})(?:({STAGE})([0-9]+))?", pkgver)
    if not match:
        raise ValueError(f"非法 pkgver：{pkgver!r}")
    base, stage, number = match.groups()
    return f"{base}-{stage}.{number}" if stage else base


def check_tag(tag, pkgver=None, pkgrel=None):
    match = re.fullmatch(rf"v({PKGVER})(?:-({PKGREL}))?", tag)
    if not match:
        raise ValueError(f"非法发布 tag：{tag!r}")
    if pkgver is not None and tag not in (f"v{pkgver}", f"v{pkgver}-{pkgrel}"):
        raise ValueError(f"发布 tag {tag!r} 与包版本 {pkgver}-{pkgrel} 不一致")


def linux_names(version, arch):
    return [f"deepseek-harness-{version}-linux-{suffix}-unsigned.{fmt}"
            for fmt, suffix in zip(FORMATS, ARCH_SUFFIXES[arch])]


def arch_name(pkgver, pkgrel, arch):
    return f"{ARCH_PACKAGE}-{pkgver}-{pkgrel}-{arch}.pkg.tar.zst"


def release_names(pkgver, pkgrel):
    version = upstream_version(pkgver)
    return (linux_names(version, "x64") + linux_names(version, "arm64")
            + [arch_name(pkgver, pkgrel, arch) for arch in ("x86_64", "aarch64")])


def validate_assets(directory, tag):
    # 从实际下载的 Arch 包独立推导版本，空跑没有 tag，热修 tag 还需核对 pkgrel。
    packages = list(directory.glob(f"{ARCH_PACKAGE}-*-x86_64.pkg.tar.zst"))
    if len(packages) != 1:
        raise ValueError(f"期望 1 个 x86_64 Arch 包，实际 {len(packages)} 个")
    match = re.fullmatch(rf"{ARCH_PACKAGE}-({PKGVER})-({PKGREL})-x86_64\.pkg\.tar\.zst", packages[0].name)
    if not match:
        raise ValueError(f"Arch 包名格式非法：{packages[0].name}")
    pkgver, pkgrel = match.groups()
    if tag is not None:
        check_tag(tag, pkgver, pkgrel)
    expected = set(release_names(pkgver, pkgrel))
    actual = {p.name for p in directory.iterdir()}
    if expected != actual:
        raise ValueError(f"产物清单不符，缺少 {sorted(expected-actual)}，多出 {sorted(actual-expected)}")
    return sorted(expected)


def checksums(directory, names):
    # 文件名只含 ASCII，按名称排序与 LC_ALL=C sort -k2 一致。
    lines = []
    for name in names:
        path = directory / name
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"产物必须为普通文件：{path}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        lines.append(f"{digest.hexdigest()}  {name}\n")
    return "".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check-tag").add_argument("tag")
    manifest = commands.add_parser("manifest")
    mode = manifest.add_mutually_exclusive_group(required=True)
    mode.add_argument("--tag")
    mode.add_argument("--dry-run", action="store_true")
    manifest.add_argument("--attest-output", type=Path)
    args = parser.parse_args()
    if args.command == "check-tag":
        check_tag(args.tag)
        return
    directory = Path("assets")
    names = validate_assets(directory, args.tag)
    data = checksums(directory, names)
    Path("SHA256SUMS").write_text(data, encoding="ascii")
    if args.attest_output:
        subjects = data + checksums(Path("."), ["SHA256SUMS"])
        lines = subjects.splitlines()
        if len(lines) != 9 or any(not re.fullmatch(r"[0-9a-f]{64}  [A-Za-z0-9._+~-]+", line)
                                  or ".." in line for line in lines):
            raise ValueError("溯源签发清单必须恰好包含 9 条有效记录")
        args.attest_output.write_text(subjects, encoding="ascii")
        print(subjects, end="")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        raise SystemExit(str(error)) from error
