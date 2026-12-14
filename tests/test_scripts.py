"""离线回归测试。只在临时目录里运行脚本副本，不需要下载上游或安装应用。"""
import os
from pathlib import Path
import platform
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
