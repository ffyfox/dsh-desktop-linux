"""用本地小样本检查 arm64 实验的输入捕获与成品归档。"""
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest


CI = Path(__file__).resolve().parents[1] / "scripts/ci"


class SharpArchiveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.src = self.root / "sharp-electron"
        self.work = self.root / "experiment"
        self.sharp = self.src / ".work/sharp"
        self.vips = self.src / ".work/sharp-libvips"
        self.inputs = self.vips / "inputs"
        self.lib = self.work / "patched/node_modules/@img/sharp-linux-arm64/lib"

    def write(self, path, text="sample"):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def call(self, *args, cwd=None, success=True):
        result = subprocess.run(args, cwd=cwd or self.root, text=True, timeout=20,
                                env={**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}"},
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def test_capture(self):
        # 模拟 FreeType 两次下载、管道传入补丁、末尾从 main 取许可清单。
        for cmd, body in {
            "curl": 'echo "$@" >> "$PACKAGE/requests"; echo "$@"',
            "cargo": 'if [[ $1 == vendor ]]; then umask 027; mkdir vendor; echo crate > vendor/lib.rs; echo config; fi',
            "tar": "cat >> extracted",
            "patch": "cat >> applied",
        }.items():
            self.write(self.root / cmd, "#!/bin/bash\n" + body + "\n")
            (self.root / cmd).chmod(0o755)
        self.write(self.vips / "THIRD-PARTY-NOTICES.md", "pinned")
        self.write(self.vips / "deps/rsvg/Cargo.lock")
        self.write(self.vips / "deps/vips/LICENSE")
        self.write(self.vips / "deps/glib/LICENSES/LGPL-2.1-or-later.txt")
        (self.vips / "deps/glib/COPYING").symlink_to("LICENSES/LGPL-2.1-or-later.txt")
        self.write(self.vips / "deps/aom/PATENTS")
        self.write(self.vips / "deps/jpeg/README.ijg")
        self.write(self.vips / "build/posix.sh", """
export PACKAGE=$PWD
DEPS=$PWD/deps
CURL=curl
for i in {1..27} 1; do
  $CURL https://example.org/$i.tar.gz | tar xzC fake
done
for i in {1..5}; do
  $CURL https://example.org/$i.patch | patch -p1
done
mkdir target
cd target
$CURL -O https://raw.githubusercontent.com/lovell/sharp-libvips/main/THIRD-PARTY-NOTICES.md
""")
        self.call("bash", CI / "sharp-libvips-inputs.sh", self.vips, cwd=self.vips)
        self.assertEqual(len((self.vips / "requests").read_text().splitlines()), 32)
        self.assertEqual((self.vips / "target/THIRD-PARTY-NOTICES.md").read_text(), "pinned")
        self.assertEqual(len((self.vips / "extracted").read_text().splitlines()), 28)
        self.assertEqual(len((self.vips / "applied").read_text().splitlines()), 5)
        for file in ("vips/LICENSE", "glib/LICENSES/LGPL-2.1-or-later.txt", "aom/PATENTS", "jpeg/README.ijg"):
            self.assertTrue((self.inputs / "licenses" / file).is_file(), file)
        self.assertTrue((self.inputs / ".cargo/config.toml").is_file())
        self.assertTrue((self.inputs / "vendor/lib.rs").stat().st_mode & 0o004)
        self.assertTrue((self.inputs / "vendor").stat().st_mode & 0o001)

    def test_unknown_download_rejected(self):
        self.write(self.vips / "build/posix.sh", '$CURL https://example.org/other > other\n')
        log = self.call("bash", CI / "sharp-libvips-inputs.sh", self.vips, success=False)
        self.assertIn("未捕获的下载命令", log)

    def fixture(self):
        for repo in (self.src, self.sharp, self.vips):
            self.write(repo / "LICENSE")
            self.write(repo / "THIRD-PARTY-NOTICES.md")
            self.write(repo / ".npmrc", "private")
            self.call("git", "init", "-q", cwd=repo)
            self.call("git", "add", "-f", "LICENSE", "THIRD-PARTY-NOTICES.md", ".npmrc", cwd=repo)
            self.call("git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                      "-c", "commit.gpgsign=false", "commit", "-qm", "fixture", cwd=repo)
        self.write(self.vips / "extra/glib_wrapper.c")
        self.write(self.vips / "extra/glib_wrapper.h")
        self.write(self.sharp / "package-lock.json", "{}")
        self.write(self.sharp / "node_modules/node-addon-api/LICENSE.md")
        self.write(self.sharp / "node_modules/node-addon-api/napi.h")
        self.write(self.src / "dist/linux-arm64/versions.json", "{}")
        self.write(self.src / "dist/linux-arm64/THIRD-PARTY-NOTICES.md")
        self.write(self.work / "stock/package-lock.json", "{}")
        self.write(self.work / "GPL-3")
        self.write(self.work / "LGPL-3")
        self.write(self.work / "logs/summary.md")
        self.write(self.inputs / "licenses/vips/LICENSE")
        self.write(self.inputs / "vendor/lib.rs")
        self.write(self.inputs / "Cargo.lock")
        self.write(self.inputs / ".cargo/config.toml")
        self.write(self.inputs / "sources.tsv")
        for i in range(32):
            self.write(self.inputs / f"files/{i}")
        self.write(self.inputs / "SHA256SUMS", self.call(
            "bash", "-c", "sha256sum files/*", cwd=self.inputs))
        self.write(self.lib / "sharp-linux-arm64-0.35.5.node")
        self.write(self.lib / "libvips-cpp.so.8.18.7")
        self.write(self.work / "logs/candidate.sha256", self.call(
            "bash", "-c", "sha256sum sharp-* libvips-*", cwd=self.lib))

    def test_archive(self):
        self.fixture()
        self.call("bash", CI / "sharp-archive.sh", self.src, self.work)
        out = self.work / "archive"
        self.call("sha256sum", "--check", "SHA256SUMS", cwd=out)
        with tarfile.open(out / "linux-arm64.tar.gz") as tar:
            self.assertIn("linux-arm64/libvips-cpp.so.8.18.7", tar.getnames())
            self.assertIn("linux-arm64/sharp-linux-arm64-0.35.5.node", tar.getnames())
            self.assertIn("linux-arm64/licenses/vips/LICENSE", tar.getnames())
            self.assertIn("linux-arm64/licenses/LGPL-3", tar.getnames())
        with tarfile.open(out / "sources.tar.gz") as tar:
            names = tar.getnames()
            self.assertIn("sources/inputs/Cargo.lock", names)
            self.assertIn("sources/inputs/files/0", names)
            self.assertIn("sources/node-addon-api/napi.h", names)
            self.assertIn("sources/sharp-libvips/extra/glib_wrapper.c", names)
            self.assertIn("sources/sharp-libvips/build/sharp-libvips-inputs.sh", names)
            self.assertFalse(any("/.git/" in name or name.endswith("/.npmrc") for name in names))

    def test_reject_changed_or_missing_inputs(self):
        self.fixture()
        for file in (self.lib / "libvips-cpp.so.8.18.7", self.inputs / "files/4",
                     self.inputs / "Cargo.lock", self.src / "THIRD-PARTY-NOTICES.md"):
            with self.subTest(file=file):
                if file.parent in (self.lib, self.inputs / "files"):
                    file.write_text("changed")
                else:
                    file.unlink()
                self.call("bash", CI / "sharp-archive.sh", self.src, self.work, success=False)
                self.assertFalse((self.work / "archive").exists())
                self.write(file)
