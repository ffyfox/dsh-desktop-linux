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
        for name in ("PKGBUILD", "dsh-desktop-linux.install", "patches"):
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

    def test_flatten_default_in_place(self):
        out = self.root / "pkgbuild"
        out.mkdir()
        inode = out.stat().st_ino
        (out / "PKGBUILD").write_text("touch ran-old-build\n")
        (out / "cached.tar.gz").write_bytes(b"cache")
        for _ in range(2):
            self.call("scripts/pkgbuild-dir.sh")
            self.assertEqual(out.stat().st_ino, inode)
            self.assertFalse(list(self.root.rglob("ran-old-build")))
            self.assertEqual((out / "PKGBUILD").read_bytes(), (ROOT / "PKGBUILD").read_bytes())
            self.assertEqual((out / "cached.tar.gz").read_bytes(), b"cache")
            self.assertIn("PKGBUILD", (out / ".dsh-pkgbuild-dir").read_text().splitlines())

    def test_flatten_retires_tray_png(self):
        out = self.root / "pkgbuild"
        out.mkdir()
        marker = out / ".dsh-pkgbuild-dir"
        marker.write_text("tray-linux.png\n")
        (out / "tray-linux.png").touch()
        (out / "mine.png").touch()
        self.call("scripts/pkgbuild-dir.sh")
        self.assertFalse((out / "tray-linux.png").exists())
        self.assertNotIn("tray-linux.png", marker.read_text())
        self.assertNotIn("tray-linux.png", (out / "PKGBUILD").read_text())
        self.assertTrue((out / "mine.png").is_file())

    def test_tray_icon(self):
        source = self.upstream / "apps/desktop/resources/icon-windows.png"
        source.parent.mkdir(parents=True)
        source.write_bytes(b"icon")
        out = self.root / "unpacked"
        icon = out / "resources/icon.png"
        icon.parent.mkdir(parents=True)
        command = ["bash", "-c", "source scripts/verify-package.sh; ok() { :; }; bad() { exit 1; }; verify_tray_icon"]
        env = {"UPSTREAM": str(self.upstream), "UNPACKED": str(out)}
        self.call(*command, success=False, **env)
        icon.write_bytes(b"oops")
        self.call(*command, success=False, **env)
        shutil.copyfile(source, icon)
        self.call(*command, **env)

    def test_flatten_rebuild(self):
        out = self.root / "arch build"
        self.call("scripts/pkgbuild-dir.sh", out)
        name, version, release = self.call(
            "bash", "-c", 'source PKGBUILD && echo "$pkgname $pkgver $pkgrel"'
        ).split()
        package = f"{name}-{version}-{release}-{platform.machine()}.pkg.tar.zst"
        remove = [package, package + ".sig", f"{name}-0.1.7rc2-1-aarch64.pkg.tar.xz",
                  f"{name}-0.2.3alpha4-2-x86_64.pkg.tar.zst.sig"]
        keep = [out / f"{name}-{version}.tar.gz", out / ("other-" + package),
                out / f"{name}-tools-1.0-1-x86_64.pkg.tar.zst",
                out / (package + ".backup"), self.root / package]
        for filename in remove:
            (out / filename).touch()
        for path in keep:
            path.write_bytes(b"keep")
        output = self.call("scripts/pkgbuild-dir.sh", out)
        for filename in remove:
            self.assertFalse((out / filename).exists(), filename)
        for path in keep:
            self.assertEqual(path.read_bytes(), b"keep")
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

    def test_flatten_manifest_rejects_paths(self):
        out = self.root / "pkgbuild"
        out.mkdir()
        marker = out / ".dsh-pkgbuild-dir"
        marker.symlink_to("missing")
        self.call("scripts/pkgbuild-dir.sh", success=False)
        marker.unlink()
        marker.write_text("../outside.patch\nnotes.txt\n")
        outside = self.root / "outside.patch"
        outside.touch()
        (out / "notes.txt").touch()
        self.call("scripts/pkgbuild-dir.sh")
        self.assertTrue(outside.is_file())
        self.assertTrue((out / "notes.txt").is_file())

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

    def build_env(self):
        (self.upstream / "apps/desktop").mkdir(parents=True)
        self.stub("pnpm", """case "$1" in
  --version) echo 11.28.5 ;;
  run) [[ "$*" == "run --silent probe" ]] ;;
  --dir) shift 2; echo "build: $* formats=$DSH_DESKTOP_TARGET_FORMATS" ;;
  *) exit 1 ;;
esac""")
        return dict(PATH=f"{self.root}:{os.environ['PATH']}", DSH_DESKTOP_LINUX_HOME="build-home")

    def test_build_targets_and_formats(self):
        env = self.build_env()
        env["DSH_DESKTOP_TARGET_FORMATS"] = "rpm"  # 本次选择要覆盖外部环境，尤其是 --dir。
        self.stub("uname", 'echo "$MACHINE"')
        self.stub("rpmbuild", '[[ "$*" == --version ]] && touch "$HOME/probed"')
        for machine, target in [("x86_64", "linux-x64"), ("aarch64", "linux-arm64")]:
            for mode, formats in [("--appimage", "AppImage"), ("--deb", "deb"), ("--rpm", "rpm"),
                                  ("--all", "AppImage,deb,rpm"), ("--dir", "")]:
                with self.subTest(machine=machine, mode=mode):
                    probe = self.root / "probed"
                    probe.unlink(missing_ok=True)
                    output = self.call("scripts/build.sh", mode, MACHINE=machine, **env)
                    directory = " --dir" if mode == "--dir" else ""
                    self.assertIn(f"build: run package {target} --unsigned{directory} formats={formats}\n", output)
                    self.assertEqual(probe.exists(), mode in ("--rpm", "--all"))

    def test_build_stops_before_packaging_if_rpmbuild_fails(self):
        env = self.build_env()
        self.stub("rpmbuild", "exit 1")
        for mode in ("--rpm", "--all"):
            with self.subTest(mode=mode):
                output = self.call("scripts/build.sh", mode, success=False, **env)
                self.assertIn("rpmbuild", output)
                self.assertNotIn("build: run", output)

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

    def test_verify_package_arches(self):
        if platform.machine() == "x86_64":
            arch, deb_arch, rpm_arch = "x64", "amd64", "x86_64"
        else:
            arch, deb_arch, rpm_arch = "arm64", "arm64", "aarch64"
        out = self.upstream / "apps/desktop/.desktop-build/targets" / f"linux-{arch}" / "unsigned-artifacts"
        out.mkdir(parents=True)
        version = self.call("bash", "-c", 'source PKGBUILD && echo "${_tag#dsh-v}"').strip()
        deb = f"deepseek-harness-{version}-linux-{deb_arch}-unsigned.deb"
        rpm = f"deepseek-harness-{version}-linux-{rpm_arch}-unsigned.rpm"
        (out / deb).write_text("deb")
        (out / rpm).write_text("rpm")
        self.stub("dpkg-deb", '''[[ "$1" == "-f" && "$3" == "Architecture" ]] || exit 1
printf '%s' "${FAKE_DEB_ARCH:-amd64}"''')
        self.stub("rpm", '''[[ "$1" == "-qp" && "$2" == "--qf" && "$3" == "%{ARCH}" ]] || exit 1
printf '%s' "${FAKE_RPM_ARCH:-x86_64}"''')
        path = f"{self.root}:{os.environ['PATH']}"
        result = self.call("scripts/verify.sh", success=False, PATH=path,
                           FAKE_DEB_ARCH=deb_arch, FAKE_RPM_ARCH=rpm_arch)
        self.assertIn(f"[PASS] {deb} 的 Architecture 是 {deb_arch}", result)
        self.assertIn(f"[PASS] {rpm} 的 ARCH 是 {rpm_arch}", result)
        result = self.call("scripts/verify.sh", success=False, PATH=path,
                           FAKE_DEB_ARCH="x64-wrong", FAKE_RPM_ARCH="wrong")
        self.assertIn(f"[FAIL] {deb} 的 Architecture 是 x64-wrong（期望 {deb_arch}）", result)
        self.assertIn(f"[FAIL] {rpm} 的 ARCH 是 wrong（期望 {rpm_arch}）", result)


if __name__ == "__main__":
    unittest.main()
