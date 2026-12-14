"""打包工程的离线静态检查和上游资产解析，供 check-static.sh 调用。"""
import argparse
import glob
import hashlib
import os
import re
import subprocess
import tarfile
from pathlib import Path

from ci.pnpm import checked_version, upstream_pnpm
from ci.release import PKGREL, pkgver_from_tag

root = Path(__file__).resolve().parents[1]


def emit(tag, msg):
    clean = str(msg).replace("\t", " ").replace("\n", " | ").strip()
    print(f"{tag}\t{clean}")


def read_metadata(pkg_stream_path):
    raw_items = open(pkg_stream_path, "rb").read().split(b"\0")
    scalars = {}
    depends = []
    sources = []
    sha256sums = []
    for item in raw_items:
        if not item:
            continue
        k, v = item.decode("utf-8", errors="replace").split("\t", 1)
        if k == "depends":
            depends.append(v)
        elif k == "source":
            sources.append(v)
        elif k == "sha256sums":
            sha256sums.append(v)
        else:
            scalars[k] = v
    return scalars, depends, sources, sha256sums


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        for chunk in iter(lambda: fp.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_apply_patches_assets():
    txt = open(os.path.join(root, "scripts", "apply-patches.sh"), encoding="utf-8").read()
    m = re.search(r"^ASSETS=\(\s*(.*?)\s*^\)", txt, re.M | re.S)
    if not m:
        return None
    entries = []
    for line in m.group(1).splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m_entry = re.match(r"""^(['"])([^'"]+)\1$""", line)
        if not m_entry or ":" not in m_entry.group(2):
            return None
        src, dst = m_entry.group(2).split(":", 1)
        entries.append((src, dst))
    return entries


def check_package(scalars, depends, sources, sha256sums):
    # == 2. PKGBUILD 元数据与校验和 ==
    print("HEAD\t== 2. PKGBUILD 元数据与 source/sha256sums ==")

    meta_errors = []
    pkgname = scalars.get("pkgname", "")
    pkgver = scalars.get("pkgver", "")
    pkgrel = scalars.get("pkgrel", "")
    _tag = scalars.get("_tag", "")
    _commit = scalars.get("_commit", "")
    _srcdirname = scalars.get("_srcdirname", "")
    install_file = scalars.get("install", "")

    if not re.match(r"^[a-z0-9@._+-]+$", pkgname):
        meta_errors.append(f"pkgname 非法：{pkgname!r}")
    try:
        expected_pkgver = pkgver_from_tag(_tag)
    except ValueError as error:
        meta_errors.append(str(error))
    else:
        if pkgver != expected_pkgver:
            meta_errors.append(f"pkgver ({pkgver!r}) 与 _tag ({_tag!r}) 推导值 {expected_pkgver!r} 不一致")
    try:
        checked_version(scalars.get("_pnpm_version", ""))
    except ValueError as error:
        meta_errors.append(f"_pnpm_version {error}")
    if not re.fullmatch(PKGREL, pkgrel):
        meta_errors.append(f"pkgrel 应为正整数：{pkgrel!r}")
    if not re.match(r"^[0-9a-f]{40}$", _commit):
        meta_errors.append(f"_commit 应为 40 位小写 hex：{_commit!r}")
    if _srcdirname != f"deepseek-harness-{_tag}":
        meta_errors.append(f"_srcdirname ({_srcdirname!r}) 应为 {f'deepseek-harness-{_tag}'!r}")
    if not install_file or not os.path.isfile(os.path.join(root, install_file)):
        meta_errors.append(f"install 文件缺失：{install_file!r}")
    if any(d == "libxss" or d.startswith(("libxss=", "libxss>", "libxss<")) for d in depends):
        meta_errors.append("depends 中不允许包含 libxss")

    if meta_errors:
        for err in meta_errors:
            emit("FAIL", f"PKGBUILD 元数据：{err}")
    else:
        emit("PASS", f"PKGBUILD 元数据与版本推导一致（{pkgname} {pkgver}-{pkgrel}，{_tag} @ {_commit[:8]}）")

    # source 与 sha256sums
    src_errors = []
    if not sources or len(sources) != len(sha256sums):
        src_errors.append(f"source ({len(sources)}) 与 sha256sums ({len(sha256sums)}) 数量不匹配或为空")

    for idx, digest in enumerate(sha256sums):
        if not re.match(r"^[0-9a-f]{64}$", digest):
            src_errors.append(f"sha256sums[{idx}] 不是 64 位小写 hex（禁止 SKIP）：{digest!r}")

    disk_patches = sorted(os.path.basename(p) for p in glob.glob(os.path.join(root, "patches", "*.patch")))
    pkg_patches = []
    pkg_assets = []

    if sources:
        s0 = sources[0]
        url0 = s0.split("::", 1)[1] if "::" in s0 else s0
        expected_suffix = f"/archive/refs/tags/{_tag}.tar.gz"
        if not (url0.startswith("https://") and url0.endswith(expected_suffix)):
            src_errors.append(f"source[0] URL 应以 {expected_suffix} 结尾：{url0!r}")

        for idx, entry in enumerate(sources[1:], start=1):
            if "://" in entry or "::" in entry or "/" in entry:
                src_errors.append(f"source[{idx}] 应为平铺本地文件名：{entry!r}")
                continue
            if entry.endswith(".patch"):
                pkg_patches.append(entry)
                fpath = os.path.join(root, "patches", entry)
            else:
                pkg_assets.append(entry)
                fpath = os.path.join(root, "assets", entry)
            if not os.path.isfile(fpath):
                src_errors.append(f"source[{idx}] 对应本地文件缺失：{os.path.relpath(fpath, root)}")
            elif idx < len(sha256sums) and re.match(r"^[0-9a-f]{64}$", sha256sums[idx]):
                actual = sha256_file(fpath)
                if actual != sha256sums[idx]:
                    src_errors.append(f"sha256 不一致：{entry} 期望 {sha256sums[idx]} 实际 {actual}")

    if pkg_patches != disk_patches:
        missing_in_pkg = [p for p in disk_patches if p not in pkg_patches]
        extra_in_pkg = [p for p in pkg_patches if p not in disk_patches]
        if missing_in_pkg or extra_in_pkg:
            src_errors.append(f"PKGBUILD 补丁清单与 patches/ 不一致（漏列={missing_in_pkg}, 多余={extra_in_pkg}）")
        else:
            src_errors.append("PKGBUILD 补丁顺序与 patches/ 排序顺序不一致")

    assets_entries = parse_apply_patches_assets()
    if assets_entries is None:
        src_errors.append("无法解析 scripts/apply-patches.sh 中的 ASSETS 数组")
    else:
        declared_asset_names = []
        for src_rel, _ in assets_entries:
            src_abs = os.path.join(root, src_rel)
            if not os.path.isfile(src_abs):
                src_errors.append(f"apply-patches.sh ASSETS 源文件缺失：{src_rel}")
            declared_asset_names.append(os.path.basename(src_rel))
        if sorted(pkg_assets) != sorted(declared_asset_names):
            src_errors.append(f"PKGBUILD 本地资产 {pkg_assets} 与 apply-patches.sh ASSETS {declared_asset_names} 不一致")

    if src_errors:
        for err in src_errors:
            emit("FAIL", f"PKGBUILD source/sha256：{err}")
    else:
        emit("PASS", f"PKGBUILD source 与 sha256sums 强一致（1 源码包 + {len(pkg_patches)} 补丁 + {len(pkg_assets)} 资产）")
    return disk_patches


def check_patches(disk_patches, _tag, _commit):
    # == 3. 补丁系列规范与跨文件登记 ==
    print("HEAD\t== 3. 补丁系列、verify.sh 与 patches/README.md 一致性 ==")

    patch_errors = []
    seen_ids = {}
    patch_ids = []
    for pname in disk_patches:
        m_name = re.match(r"^([0-9]{4})-[a-z0-9-]+\.patch$", pname)
        if not m_name:
            patch_errors.append(f"补丁文件名格式不规范：{pname}")
            continue
        pid = m_name.group(1)
        if pid in ("0014", "0015"):
            patch_errors.append(f"不得复用已作废的空号 {pid}：{pname}")
        if pid in seen_ids:
            patch_errors.append(f"补丁编号重复 {pid}：{seen_ids[pid]} 与 {pname}")
        seen_ids[pid] = pname
        patch_ids.append(pid)

        ptxt = open(os.path.join(root, "patches", pname), encoding="utf-8", errors="replace").read()
        if not ptxt.strip():
            patch_errors.append(f"补丁文件为空：{pname}")
        elif not (re.search(r"^diff --git ", ptxt, re.M) and re.search(r"^\+\+\+ ", ptxt, re.M)):
            patch_errors.append(f"补丁缺少标准 diff 头：{pname}")
        if "GIT binary patch" in ptxt:
            patch_errors.append(f"禁止出现 GIT binary patch（GNU patch 不支持）：{pname}")

    verify_txt = open(os.path.join(root, "scripts", "verify.sh"), encoding="utf-8").read()
    m_cov = re.search(r"declare -A PATCH_COVERAGE=\(\s*(.*?)\s*\)", verify_txt, re.S)
    if not m_cov:
        patch_errors.append("scripts/verify.sh 中找不到 PATCH_COVERAGE 声明")
    else:
        cov_body = re.sub(r"#.*$", "", m_cov.group(1), flags=re.M)
        entries = re.findall(r"\[(\d{4})\]=([A-Za-z0-9_-]+)", cov_body)
        leftover = re.sub(r"\[\d{4}\]=[A-Za-z0-9_-]+", "", cov_body).strip()
        if leftover:
            patch_errors.append(f"PATCH_COVERAGE 存在未识别项：{leftover!r}")
        cov_map = dict(entries)
        bad_vals = {k: v for k, v in cov_map.items() if v not in {"verify", "tests", "matrix", "pending"}}
        if bad_vals:
            patch_errors.append(f"PATCH_COVERAGE 存在非法覆盖级别：{bad_vals}")
        if len(entries) != len(cov_map):
            patch_errors.append("PATCH_COVERAGE 存在重复编号键")
        missing_cov = sorted(set(patch_ids) - set(cov_map))
        extra_cov = sorted(set(cov_map) - set(patch_ids))
        if missing_cov:
            patch_errors.append(f"patches/ 新增补丁尚未在 verify.sh PATCH_COVERAGE 登记：{missing_cov}")
        if extra_cov:
            patch_errors.append(f"verify.sh PATCH_COVERAGE 存在无对应文件的冗余编号：{extra_cov}")

    patches_readme = open(os.path.join(root, "patches", "README.md"), encoding="utf-8").read()
    missing_readme_patches = [p for p in disk_patches if p not in patches_readme]
    if missing_readme_patches:
        patch_errors.append(f"patches/README.md 漏记补丁文件名：{missing_readme_patches}")

    m_base = re.search(r"全部相对上游 `([0-9a-f]{7,40})`（tag `([^`]+)`）", patches_readme)
    if not m_base:
        patch_errors.append("patches/README.md 开头找不到「全部相对上游 `<sha>`（tag `<tag>`）」基线声明")
    else:
        short_sha, readme_tag = m_base.groups()
        if readme_tag != _tag:
            patch_errors.append(f"patches/README.md 基线 tag ({readme_tag!r}) 与 PKGBUILD _tag ({_tag!r}) 不一致")
        if not _commit.startswith(short_sha):
            patch_errors.append(f"patches/README.md 基线提交 ({short_sha!r}) 不是 PKGBUILD _commit ({_commit!r}) 前缀")

    if patch_errors:
        for err in patch_errors:
            emit("FAIL", err)
    else:
        emit("PASS", f"补丁命名、文本 diff 约束、verify.sh PATCH_COVERAGE 与 patches/README.md 基线完全一致（{len(disk_patches)} 个补丁）")


def check_documents():
    # == 4. 双语 README 标题结构与 Markdown 本地链接 ==
    print("HEAD\t== 4. 双语 README 标题与 Markdown 本地链接 ==")

    def iter_non_code_lines(path):
        fence_char = None
        fence_len = 0
        with open(path, encoding="utf-8") as fp:
            for lineno, line in enumerate(fp, 1):
                stripped = line.lstrip()
                if fence_char is None:
                    m_open = re.match(r"^(`{3,}|~{3,})", stripped)
                    if m_open:
                        fence_char = m_open.group(1)[0]
                        fence_len = len(m_open.group(1))
                        continue
                    yield lineno, line
                else:
                    m_close = re.match(rf"^({re.escape(fence_char)}{{{fence_len},}})\s*$", stripped)
                    if m_close:
                        fence_char = None
                        fence_len = 0

    def extract_headings(path):
        out = []
        for lineno, line in iter_non_code_lines(path):
            m = re.match(r"^(#{1,6})\s+(.+?)\s*$", line)
            if m:
                out.append((lineno, len(m.group(1)), m.group(2)))
        return out

    zh_headings = extract_headings(os.path.join(root, "README.md"))
    en_headings = extract_headings(os.path.join(root, "README.en.md"))
    zh_levels = [lvl for _, lvl, _ in zh_headings]
    en_levels = [lvl for _, lvl, _ in en_headings]
    if zh_levels == en_levels and len(zh_headings) > 0:
        emit("PASS", f"中英 README 标题数量与层级序列逐项一致（{len(zh_headings)}:{len(en_headings)}）")
    else:
        emit("FAIL", f"中英 README 标题数量或层级不一致（README.md={len(zh_headings)} {zh_levels}, README.en.md={len(en_headings)} {en_levels}）")

    md_files = ["README.md", "README.en.md", "CONTRIBUTING.md", "AGENTS.md", "patches/README.md"]
    link_errors = []
    link_count = 0
    for rel_md in md_files:
        abs_md = os.path.join(root, rel_md)
        base_dir = os.path.dirname(rel_md) or "."
        for lineno, line in iter_non_code_lines(abs_md):
            clean_line = re.sub(r"`+[^`]*`+", "", line)
            targets = re.findall(r"""\[[^\]]*\]\(([^)\s]+)(?:\s+"[^"]*")?\)""", clean_line)
            targets += re.findall(r"""<img\b[^>]*\bsrc=['"]([^'"]+)['"]""", clean_line)
            for target in targets:
                if target.startswith(("http://", "https://", "mailto:", "#")):
                    continue
                path_only = target.split("#", 1)[0].split("?", 1)[0]
                if not path_only:
                    continue
                link_count += 1
                resolved = os.path.normpath(os.path.join(base_dir, path_only))
                if (rel_md, resolved) == ("AGENTS.md", "pkgbuild"):
                    continue
                if resolved.startswith(".."):
                    link_errors.append(f"{rel_md}:{lineno} 链接越出仓库根：{target!r}")
                    continue
                abs_target = os.path.join(root, resolved)
                if not os.path.exists(abs_target):
                    link_errors.append(f"{rel_md}:{lineno} 本地链接目标不存在：{target!r} -> {resolved}")
                    continue
                ign = subprocess.run(["git", "-C", root, "check-ignore", "-q", "--", resolved], capture_output=True)
                if ign.returncode == 0:
                    link_errors.append(f"{rel_md}:{lineno} 本地链接指向了被 .gitignore 忽略的路径：{target!r} -> {resolved}")

    if link_errors:
        for err in link_errors:
            emit("FAIL", err)
    else:
        emit("PASS", f"文档本地链接与图片目标检查通过（{len(md_files)} 份文档共 {link_count} 处相对链接）")


def check_workflows():
    # == 5. GitHub Workflow / Dependabot YAML 与 Action SHA 锁定 ==
    print("HEAD\t== 5. GitHub Workflow / Dependabot YAML 与 Action SHA 锁定 ==")

    wf_files = sorted(
        glob.glob(os.path.join(root, ".github", "workflows", "*.yml"))
        + glob.glob(os.path.join(root, ".github", "workflows", "*.yaml"))
    )
    if not wf_files:
        emit("FAIL", ".github/workflows/ 下没有找到 workflow 文件")
        return
    try:
        import yaml
    except ImportError:
        emit("FAIL", "缺少 PyYAML（python3 无法 import yaml），请安装 python-yaml / python3-yaml")
        return

    wf_errors = []
    pinned_count = 0

    def collect_uses(node, path):
        out = []
        if isinstance(node, dict):
            for k, v in node.items():
                if k == "uses":
                    out.append((f"{path}.uses", v))
                else:
                    out.extend(collect_uses(v, f"{path}.{k}"))
        elif isinstance(node, list):
            for i, item in enumerate(node):
                out.extend(collect_uses(item, f"{path}[{i}]"))
        return out

    for wf in wf_files:
        rel_wf = os.path.relpath(wf, root)
        try:
            doc = yaml.safe_load(open(wf, encoding="utf-8"))
        except yaml.YAMLError as exc:
            wf_errors.append(f"{rel_wf} YAML 解析失败：{exc}")
            continue
        if not isinstance(doc, dict) or not isinstance(doc.get("jobs"), dict):
            wf_errors.append(f"{rel_wf} 缺少有效的顶层 jobs 映射")
            continue
        for loc, val in collect_uses(doc.get("jobs"), "jobs"):
            if not isinstance(val, str):
                wf_errors.append(f"{rel_wf} ({loc}) uses 非字符串：{val!r}")
                continue
            if val.startswith("./"):
                continue
            if not re.match(r"^[^@\s]+@[0-9a-f]{40}$", val):
                wf_errors.append(f"{rel_wf} ({loc}) 未锁定为 40 位 commit SHA：{val!r}")
            else:
                pinned_count += 1

    if wf_errors:
        for err in wf_errors:
            emit("FAIL", err)
    else:
        emit("PASS", f"全部 Workflow YAML 语法有效，且 {pinned_count} 处外部 Action 均锁定 40 位 SHA（{len(wf_files)} 个文件）")
    check_dependabot(yaml)


def check_dependabot(yaml):
    dep_yml = os.path.join(root, ".github", "dependabot.yml")
    dep_yaml = os.path.join(root, ".github", "dependabot.yaml")
    has_yml = os.path.isfile(dep_yml)
    has_yaml = os.path.isfile(dep_yaml)
    dep_errors = []
    dep_updates = []
    if has_yml and has_yaml:
        dep_errors.append("同时存在 .github/dependabot.yml 与 .github/dependabot.yaml")
    elif not has_yml and not has_yaml:
        dep_errors.append(".github/dependabot.yml 缺失")
    elif has_yaml:
        dep_errors.append("请统一命名为 .github/dependabot.yml（当前为 .github/dependabot.yaml）")
    else:
        try:
            dep_doc = yaml.safe_load(open(dep_yml, encoding="utf-8"))
        except yaml.YAMLError as exc:
            dep_errors.append(f".github/dependabot.yml YAML 解析失败：{exc}")
        else:
            if not isinstance(dep_doc, dict) or dep_doc.get("version") != 2:
                dep_errors.append(".github/dependabot.yml 顶层必须包含 version: 2")
            updates = dep_doc.get("updates") if isinstance(dep_doc, dict) else None
            if not isinstance(updates, list) or len(updates) == 0:
                dep_errors.append(".github/dependabot.yml 的 updates 必须为非空列表")
            else:
                dep_updates = updates
                check_updates(updates, dep_errors)

    if dep_errors:
        for err in dep_errors:
            emit("FAIL", err)
    else:
        emit("PASS", f".github/dependabot.yml 语法与 version: 2 基础结构有效（{len(dep_updates)} 项生态配置）")


def check_updates(updates, dep_errors):
    for idx, item in enumerate(updates):
        prefix = f".github/dependabot.yml updates[{idx}]"
        if not isinstance(item, dict):
            dep_errors.append(f"{prefix} 必须为映射")
            continue
        eco = item.get("package-ecosystem")
        if not isinstance(eco, str) or not eco.strip():
            dep_errors.append(f"{prefix} 缺少非空字符串 package-ecosystem")
        directory = item.get("directory")
        directories = item.get("directories")
        has_dir = isinstance(directory, str) and bool(directory.strip())
        has_dirs = (
            isinstance(directories, list)
            and len(directories) > 0
            and all(isinstance(d, str) and bool(d.strip()) for d in directories)
        )
        if not (has_dir or has_dirs):
            dep_errors.append(f"{prefix} 缺少有效 directory 或 directories")
        sched = item.get("schedule")
        if not isinstance(sched, dict) or not isinstance(sched.get("interval"), str) or not sched["interval"].strip():
            dep_errors.append(f"{prefix}.schedule 缺少非空字符串 interval")
        if "cooldown" in item:
            cd = item.get("cooldown")
            if not isinstance(cd, dict):
                dep_errors.append(f"{prefix}.cooldown 必须为映射")
            else:
                for ck in ("default-days", "semver-major-days", "semver-minor-days", "semver-patch-days"):
                    if ck in cd:
                        cv = cd[ck]
                        if isinstance(cv, bool) or not isinstance(cv, int) or cv <= 0:
                            dep_errors.append(f"{prefix}.cooldown.{ck} 必须为正整数")
        if "commit-message" in item and not isinstance(item.get("commit-message"), dict):
            dep_errors.append(f"{prefix}.commit-message 必须为映射")


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("offline").add_argument("metadata")
    pnpm = commands.add_parser("pnpm")
    pnpm.add_argument("metadata")
    pnpm.add_argument("manifest", type=Path)
    commands.add_parser("assets")
    commands.add_parser("first-member").add_argument("tarball")
    args = parser.parse_args()
    if args.command == "offline":
        scalars, depends, sources, sums = read_metadata(args.metadata)
        patches = check_package(scalars, depends, sources, sums)
        check_patches(patches, scalars.get("_tag", ""), scalars.get("_commit", ""))
        check_documents()
        check_workflows()
    elif args.command == "pnpm":
        scalars, *_ = read_metadata(args.metadata)
        try:
            pinned = checked_version(scalars.get("_pnpm_version", ""))
            upstream = upstream_pnpm(args.manifest)
        except (ValueError, OSError) as error:
            raise SystemExit(f"无法校验 _pnpm_version：{error}") from error
        if pinned != upstream:
            raise SystemExit(f"_pnpm_version={pinned} 与上游 packageManager=pnpm@{upstream} 不一致")
        print(f"_pnpm_version 与上游 packageManager 一致（pnpm@{pinned}）")
    elif args.command == "assets":
        entries = parse_apply_patches_assets()
        if not entries:
            raise SystemExit("ASSETS 为空或格式错误")
        for src, dst in entries:
            print(f"{src}:{dst}")
    else:
        with tarfile.open(args.tarball, "r|gz") as archive:
            for member in archive:
                if member.name not in ("pax_global_header", "."):
                    print(member.name)
                    break


if __name__ == "__main__":
    main()
