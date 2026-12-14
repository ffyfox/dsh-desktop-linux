"""离线回归测试。只在临时目录里运行脚本副本，不需要下载上游或安装应用。"""
import os
from pathlib import Path
import platform
import shlex
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ScriptTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.upstream = self.root / "upstream"
        shutil.copytree(ROOT / "scripts", self.root / "scripts")
        for name in ("PKGBUILD", "dsh-desktop-linux.install", "assets", "patches"):
            (self.root / name).symlink_to(ROOT / name)

    def call(self, *args, success=True, **env):
        result = subprocess.run(args, cwd=self.root, text=True, timeout=30,
                                env={**os.environ, "HOME": str(self.root), **env},
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def test_home(self):
        real = self.root / ".dsh"
        real.mkdir()
        (self.root / "alias").symlink_to(real)
        command = ['bash', '-c', 'source scripts/common.sh && dsh_isolate_home && echo "$DSH_HOME"']
        for path in ["", "   ", "~/.dsh", "~\\.dsh", str(real) + "/", "./alias/subdir", "a/../.dsh"]:
            with self.subTest(path=path):
                self.call(*command, success=False, DSH_DESKTOP_LINUX_HOME=path)
        output = self.call(*command, DSH_HOME=str(real), DSH_DESKTOP_LINUX_HOME="test dir")
        self.assertEqual(output.strip(), str(self.root / "test dir"))
        self.call(*command, success=False, HOME="")
        self.call("env", "-u", "HOME", *command, success=False)
        self.call(*command, NODE_OPTIONS="--invalid-option", DSH_DESKTOP_LINUX_HOME="isolated")

    def test_flatten(self):
        out = self.root / "out"
        out.mkdir()
        sentinel = out / ".keep"
        sentinel.touch()
        self.call("scripts/pkgbuild-dir.sh", out, success=False)
        self.assertTrue(sentinel.is_file())
        sentinel.unlink()
        self.call("scripts/pkgbuild-dir.sh", out)
        sentinel.touch()
        self.call("scripts/pkgbuild-dir.sh", out)
        self.assertTrue(sentinel.is_file())
        self.assertEqual((out / "PKGBUILD").read_bytes(), (ROOT / "PKGBUILD").read_bytes())

    def test_flatten_legacy_default_in_place(self):
        out = self.root / "pkgbuild"
        for pkg in ("dsh-desktop-linux", "deepseek-harness-desktop"):
            with self.subTest(pkg=pkg):
                out.mkdir()
                inode = out.stat().st_ino
                (out / "PKGBUILD").write_text(f"pkgname={pkg}\ntouch ran-old-build\n")
                (out / f"{pkg}.install").touch()
                keep = ["cached.tar.gz", "old.pkg.tar.zst", "retired.patch", ".keep"]
                for name in keep:
                    (out / name).write_bytes(b"preserve")
                for _ in range(2):
                    self.call("scripts/pkgbuild-dir.sh")
                    self.assertEqual(out.stat().st_ino, inode)
                    self.assertFalse(list(self.root.rglob("ran-old-build")))
                    self.assertEqual((out / "PKGBUILD").read_bytes(), (ROOT / "PKGBUILD").read_bytes())
                    self.assertIn("PKGBUILD", (out / ".dsh-pkgbuild-dir").read_text().splitlines())
                    for name in keep:
                        self.assertEqual((out / name).read_bytes(), b"preserve")
                shutil.rmtree(out)

    def test_flatten_rejects_unrecognized_legacy_output(self):
        out = self.root / "pkgbuild"
        out.mkdir()
        pkgbuild = out / "PKGBUILD"
        install = out / "dsh-desktop-linux.install"
        pkgbuild.write_text("pkgname=dsh-desktop-linux\n")
        self.call("scripts/pkgbuild-dir.sh", success=False)
        install.symlink_to(ROOT / install.name)
        self.call("scripts/pkgbuild-dir.sh", success=False)
        install.unlink()
        install.touch()
        pkgbuild.write_text("pkgname=another-project\n")
        self.call("scripts/pkgbuild-dir.sh", success=False)
        self.assertEqual(pkgbuild.read_text(), "pkgname=another-project\n")
        pkgbuild.unlink()
        pkgbuild.symlink_to(ROOT / "PKGBUILD")
        self.call("scripts/pkgbuild-dir.sh", success=False)
        pkgbuild.unlink()
        pkgbuild.write_text("pkgname=dsh-desktop-linux\n")
        marker = out / ".dsh-pkgbuild-dir"
        marker.symlink_to("missing")
        self.call("scripts/pkgbuild-dir.sh", success=False)
        marker.unlink()
        custom = out.rename(self.root / "custom")
        self.call("scripts/pkgbuild-dir.sh", custom, success=False)
        self.assertEqual(set(custom.iterdir()), {custom / pkgbuild.name, custom / install.name})

    def test_flatten_rebuild(self):
        out = self.root / "arch build"
        self.call("scripts/pkgbuild-dir.sh", out)
        # 修改构建输入但不升版本，makepkg -si 不能再复用同名旧包。
        pkgbuild = self.root / "PKGBUILD"
        pkgbuild.unlink()
        pkgbuild.write_bytes((ROOT / "PKGBUILD").read_bytes() + b"\n# rebuild\n")
        name, version, release = self.call(
            "bash", "-c", 'source PKGBUILD && echo "$pkgname $pkgver $pkgrel"'
        ).split()
        arch = platform.machine()
        other = "aarch64" if arch == "x86_64" else "x86_64"
        package = out / f"{name}-{version}-{release}-{arch}.pkg.tar.zst"
        signature = out / f"{package.name}.sig"
        signature.touch()
        keep = [out / f"{name}-{version}-{release}-{other}.pkg.tar.zst",
                out / f"{name}-{version}-{release}0-{arch}.pkg.tar.zst",
                out / f"other-{version}-{release}-{arch}.pkg.tar.zst",
                out / f"{package.name}.backup", self.root / package.name]
        for path in keep:
            path.write_bytes(b"keep")
        archive = out / f"{name}-{version}.tar.gz"
        package.write_bytes(b"previous build")
        archive.write_bytes(b"cached source")
        output = self.call("scripts/pkgbuild-dir.sh", out)
        self.assertEqual((out / "PKGBUILD").read_bytes(), pkgbuild.read_bytes())
        self.assertFalse(package.exists())
        self.assertFalse(signature.exists())
        for path in keep:
            self.assertEqual(path.read_bytes(), b"keep")
        self.assertEqual(archive.read_bytes(), b"cached source")
        self.assertEqual(shlex.split(output.splitlines()[-1]),
                         ["cd", str(out), "&&", "makepkg", "-si"])

    def test_flatten_rejects_unsafe_paths(self):
        alias = self.root / "alias"
        target = self.root / "empty"
        target.mkdir()
        alias.symlink_to(target)
        for path in (self.root, alias, f"{alias}/"):
            with self.subTest(path=path):
                self.call("scripts/pkgbuild-dir.sh", path, success=False)
        self.assertEqual(list(target.iterdir()), [])

    def test_retired_files(self):
        patches = self.root / "patches"
        patches.unlink()
        patches.mkdir()
        (patches / "keep.patch").touch()
        for name in ("old.patch", "edited.patch", "link.patch"):
            (patches / name).touch()
        out = self.root / "out"
        self.call("scripts/pkgbuild-dir.sh", out)
        for name in ("old.patch", "edited.patch", "link.patch"):
            (patches / name).unlink()
        (out / "edited.patch").write_text("local")
        (out / "link.patch").unlink()
        (out / "link.patch").symlink_to("keep.patch")
        (out / "mine.patch").touch()
        (out / "old.pkg.tar.zst").touch()
        (out / "src").mkdir()
        self.call("scripts/pkgbuild-dir.sh", out)
        self.assertFalse((out / "old.patch").exists())
        self.assertFalse((out / "edited.patch").exists())
        self.assertTrue((out / "link.patch").is_symlink())
        for name in ("keep.patch", "mine.patch", "old.pkg.tar.zst", "src"):
            self.assertTrue((out / name).exists())

    def test_flatten_upgrades_hash_manifest(self):
        out = self.root / "pkgbuild"
        out.mkdir()
        marker = out / ".dsh-pkgbuild-dir"
        old_hash = "0" * 64
        marker.write_text(f"{old_hash}  retired.png\n{old_hash}  ../outside.patch\n"
                          "invalid  unrelated.patch\nnotes.txt\n")
        (out / "retired.png").write_text("edited")
        keep = [self.root / "outside.patch", out / "unrelated.patch", out / "notes.txt"]
        for path in keep:
            path.touch()
        self.call("scripts/pkgbuild-dir.sh")
        self.assertFalse((out / "retired.png").exists())
        for path in keep:
            self.assertTrue(path.is_file())
        names = marker.read_text().splitlines()
        self.assertEqual(set(names), {p.name for p in out.iterdir()} - {marker.name, "unrelated.patch", "notes.txt"})
        self.call("scripts/pkgbuild-dir.sh")
        self.assertEqual(names, marker.read_text().splitlines())

    def test_check_patches_in_order(self):
        self.call("git", "init", "-q", self.upstream)
        def git(*args):
            return self.call("git", "-C", self.upstream, *args)

        target = self.upstream / "file"
        target.write_text("base\n")
        git("add", "file")
        git("-c", "user.name=test", "-c", "user.email=test@example.org", "commit", "-qm", "base")
        patches = self.root / "patches"
        patches.unlink()
        patches.mkdir()
        for i, (old, new) in enumerate([("base", "first"), ("first", "second")]):
            (patches / f"{i}.patch").write_text(f"--- a/file\n+++ b/file\n@@ -1 +1 @@\n-{old}\n+{new}\n")
        target.write_text("staged\n")
        git("add", "file")
        target.write_text("local\n")
        objects = self.upstream / ".git/objects"
        before = set(objects.rglob("*"))
        self.call("scripts/apply-patches.sh", "--check")
        (patches / "0.patch").unlink()
        self.call("scripts/apply-patches.sh", "--check", success=False)
        self.assertEqual(set(objects.rglob("*")), before)
        self.assertEqual(git("show", ":file"), "staged\n")
        self.assertEqual(target.read_text(), "local\n")

    def stub(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)
        return path

    def test_smoke_fatal_dialog(self):
        app = self.stub("app", "exec /bin/sleep 20")
        self.stub("Xvfb", "exec /bin/sleep 20")
        self.stub("sleep", "exec /bin/sleep 0.05")
        self.stub("xdotool", """[[ "$*" == *"--all"* && "${!#}" == '%@' ]] || exit 1
echo Main
if [[ -e "$SMOKE_OUT/seen" ]]; then echo 'DeepSeek Harness 无法使用'; fi
touch "$SMOKE_OUT/seen" """)
        self.stub("import", 'touch "$3"')
        output = self.call("scripts/smoke-display.sh", app, "test", success=False,
                           SMOKE_OUT=str(self.root), PATH=f"{self.root}:{os.environ['PATH']}")
        self.assertIn("应用弹出了启动失败对话框", output)
        self.assertTrue((self.root / "startup-test.png").is_file())

    def test_large_readelf(self):
        directory = self.root / "elf"
        directory.mkdir()
        (directory / "node").write_bytes(b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00")
        self.stub("readelf", "head -c 1200000 /dev/zero; echo ' GLIBC_2.31'")
        result = self.call("node", "scripts/verify-elf.mjs", directory, "x64",
                           PATH=f"{self.root}:{os.environ['PATH']}")
        self.assertIn("最高 GLIBC 2.31", result)

    def test_fetch(self):
        remote = self.root / "repo"
        self.call("git", "init", "-q", "-b", "main", remote)
        self.call("git", "-C", remote, "-c", "user.name=test", "-c", "user.email=test@example.org",
                  "commit", "--allow-empty", "-qm", "fixture")
        env = dict(REPO_URL=remote.as_uri(), REFRESH="1")
        self.upstream.mkdir()
        sentinel = self.upstream / "keep"
        sentinel.touch()
        self.call("scripts/fetch-upstream.sh", "main", success=False, **env)
        self.assertTrue(sentinel.is_file())
        sentinel.unlink()
        self.call("scripts/fetch-upstream.sh", "main", **env)
        sentinel.touch()
        self.call("scripts/fetch-upstream.sh", "missing", success=False, **env)
        self.assertTrue(sentinel.is_file())
        self.call("scripts/fetch-upstream.sh", "--commit", "0" * 40, "main", success=False, **env)
        self.assertTrue(sentinel.is_file())
        self.call("scripts/fetch-upstream.sh", "main", **env)
        self.assertFalse(sentinel.exists())

    def test_verify_modes(self):
        arch, image, unpacked = ("x64", "x86_64", "linux-unpacked") if platform.machine() == "x86_64" else (
            "arm64", "arm64", "linux-arm64-unpacked")
        out = self.upstream / "apps/desktop/.desktop-build/targets" / f"linux-{arch}" / "unsigned-artifacts"
        out.mkdir(parents=True)
        version = self.call("bash", "-c", 'source PKGBUILD && echo "${_tag#dsh-v}"').strip()
        (out / "deepseek-harness-old-linux-amd64-unsigned.deb").touch()
        result = self.call("scripts/verify.sh", success=False)
        self.assertIn(f"[FAIL] {unpacked}/deepseek-harness", result)
        (out / f"deepseek-harness-{version}-linux-{image}-unsigned.AppImage").touch()
        result = self.call("scripts/verify.sh", "--all", success=False)
        self.assertIn("不是非空的安装包文件", result)
        for fmt in ("AppImage", "deb", "rpm"):
            self.assertIn(f"[FAIL] 缺少 {version} 的 {fmt}", result)
        result = self.call("scripts/verify.sh", "--dir", success=False)
        self.assertNotIn("unsigned.AppImage", result)
        self.assertNotIn("unsigned.deb", result)
        self.call("scripts/verify.sh", "--dir", "--all", success=False)


if __name__ == "__main__":
    unittest.main()
