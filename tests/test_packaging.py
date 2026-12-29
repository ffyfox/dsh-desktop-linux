"""离线测试 CI 的版本、文件名、摘要规则和两条构建路径的 pnpm 选择。"""
import os
import platform
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BUILD = ["python3", "-B", ROOT / "scripts/ci/build.py"]
RELEASE = ["python3", "-B", ROOT / "scripts/ci/release.py"]


class PackagingTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(os.environ, HOME=tmp.name, GITHUB_EVENT_NAME="workflow_dispatch", INPUT_REF="")
        (self.root / "PKGBUILD").write_text(
            "pkgname=dsh-desktop-linux\npkgver=1.2.3rc4\npkgrel=2\n"
            "_tag=dsh-v1.2.3-rc.4\n_commit=" + "a" * 40 + "\n_pnpm_version=11.2.3\n"
        )

    def call(self, *args, success=True, **env):
        result = subprocess.run(args, cwd=self.root, env={**self.env, **env}, timeout=20,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stderr + result.stdout)
        return result.stdout

    def test_refs(self):
        default = self.call(*BUILD, "resolve-ref")
        self.assertIn("ref=dsh-v1.2.3-rc.4\n", default)
        self.assertIn("expected_commit=" + "a" * 40, default)
        self.assertIn("is_default_ref=true\nartifact_prefix=\n", default)
        custom = self.call(*BUILD, "resolve-ref", INPUT_REF="feature/one")
        self.assertIn("expected_commit=\nis_default_ref=false\nartifact_prefix=custom-\n", custom)
        pinned = self.call(*BUILD, "resolve-ref", INPUT_REF="dsh-v1.2.3-rc.4")
        self.assertIn("expected_commit=" + "a" * 40, pinned)
        self.assertIn("artifact_prefix=custom-", pinned)
        self.call(*BUILD, "resolve-ref", INPUT_REF="bad..ref", success=False)
        self.call(*BUILD, "resolve-ref", GITHUB_EVENT_NAME="push", GITHUB_REF_NAME="v1.2.3rc4-3",
                  success=False)

    def test_package_checks(self):
        for arch, suffixes in [("x64", ("x86_64", "amd64", "x86_64")),
                               ("arm64", ("arm64", "arm64", "aarch64"))]:
            directory = self.root / f"upstream/apps/desktop/.desktop-build/targets/linux-{arch}/unsigned-artifacts"
            directory.mkdir(parents=True)
            env = dict(TARGET_ARCH=arch, IS_DEFAULT_REF="true", UPSTREAM_VER="1.2.3-rc.4")
            for suffix, fmt in zip(suffixes, ("AppImage", "deb", "rpm")):
                (directory / f"deepseek-harness-1.2.3-rc.4-linux-{suffix}-unsigned.{fmt}").write_text(fmt)
            result = self.call(*BUILD, "linux", **env)
            self.assertEqual(len(result.splitlines()), 3)
            (directory / "duplicate.deb").touch()
            self.call(*BUILD, "linux", success=False, **env)
        (self.root / "pkgbuild").mkdir()
        arch_path = Path(f"pkgbuild/dsh-desktop-linux-1.2.3rc4-2-{platform.machine()}.pkg.tar.zst")
        (self.root / arch_path).touch()
        self.assertEqual(self.call(*BUILD, "arch").strip(), str(arch_path))
        self.call(*BUILD, "arch", GITHUB_EVENT_NAME="push", GITHUB_REF_NAME="v1.2.3rc4-3", success=False)
        duplicate = self.root / "pkgbuild/dsh-desktop-linux-older.pkg.tar.zst"
        duplicate.touch()
        self.call(*BUILD, "arch", success=False)
        duplicate.unlink()
        (self.root / arch_path).unlink()
        (self.root / arch_path).symlink_to(self.root / "PKGBUILD")
        self.call(*BUILD, "arch", success=False)

    def test_release(self):
        assets = self.root / "assets"
        assets.mkdir()
        for stage in ("", "alpha", "beta", "rc"):
            with self.subTest(stage=stage):
                pkg = "1.2.3" + (stage + "4" if stage else "")
                version = "1.2.3" + (f"-{stage}.4" if stage else "")
                for suffix in ("x86_64-unsigned.AppImage", "amd64-unsigned.deb", "x86_64-unsigned.rpm",
                               "arm64-unsigned.AppImage", "arm64-unsigned.deb", "aarch64-unsigned.rpm"):
                    (assets / f"deepseek-harness-{version}-linux-{suffix}").write_text(suffix)
                for arch in ("x86_64", "aarch64"):
                    (assets / f"dsh-desktop-linux-{pkg}-2-{arch}.pkg.tar.zst").write_text(arch)
                expected = self.call("bash", "-ec", "cd assets; LC_ALL=C sha256sum -- * | LC_ALL=C sort -k2")
                self.call(*RELEASE, "manifest", "--dry-run", "--attest-output", "subjects")
                self.assertEqual((self.root / "subjects").read_text(),
                                 expected + self.call("sha256sum", "SHA256SUMS"))
                for tag in (f"v{pkg}", f"v{pkg}-2"):
                    self.call(*RELEASE, "manifest", "--tag", tag)
                    self.assertEqual((self.root / "SHA256SUMS").read_text(), expected)
                self.call(*RELEASE, "manifest", "--tag", f"v{pkg}-3", success=False)
                files = list(assets.iterdir())
                files[0].rename(assets / "unexpected.deb")
                self.call(*RELEASE, "manifest", "--dry-run", success=False)
                for file in assets.iterdir():
                    file.unlink()

    def test_pnpm_pin(self):
        metadata = self.root / "pkg.nul"
        manifest = self.root / "package.json"
        manifest.write_text('{"packageManager":"pnpm@11.2.3"}')
        command = ["python3", "-B", ROOT / "scripts/check_static.py", "pnpm", metadata, manifest]
        for version in ("", "latest", "11.2", "11.2.3.", "11.2.4"):
            with self.subTest(version=version):
                metadata.write_bytes(f"_pnpm_version\t{version}\0".encode())
                self.call(*command, success=False)
        metadata.write_bytes(b"_pnpm_version\t11.2.3\0")
        self.assertIn("pnpm@11.2.3", self.call(*command))
        manifest.write_text('{"packageManager":"npm@11.2.3"}')
        self.call(*command, success=False)

    def test_missing_environment(self):
        self.env.pop("TARGET_ARCH", None)
        result = subprocess.run([*BUILD, "linux"], cwd=self.root, env=self.env,
                                text=True, capture_output=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("TARGET_ARCH", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_arch_workflow_uses_checked_package(self):
        import yaml

        workflow = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())
        steps = workflow["jobs"]["arch"]["steps"]
        checked = "${{ steps.arch_package.outputs.path }}"
        upload, = [s["with"] for s in steps if s.get("with", {}).get("name") == "${{ matrix.artifact }}"]
        self.assertEqual(upload["path"], checked)
        report, = [s for s in steps if "NAMCAP_LOG" in s.get("env", {})]
        self.assertEqual(report["env"]["ARCH_PACKAGE"], checked)
        self.assertIn('namcap "$ARCH_PACKAGE"', report["run"])

    def test_arm64_deb_smoke_in_workflow(self):
        import yaml

        workflow = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())
        steps = workflow["jobs"]["package"]["steps"]
        smoke, = [i for i, s in enumerate(steps)
                  if s.get("if") == "matrix.arch == 'arm64'"
                  and "/usr/bin/deepseek-harness" in s.get("run", "")]
        step = steps[smoke]
        self.assertIn("apt-get install", step["run"])
        self.assertIn("*.deb", step["run"])
        self.assertEqual(step["env"]["SMOKE_OUT"], "${{ runner.temp }}/dsh-smoke-deb")
        recheck = next(i for i, s in enumerate(steps) if s.get("name") == "复核产物未被冒烟改写")
        self.assertLess(smoke, recheck)
        upload, = [s for s in steps if s.get("with", {}).get("name") == "linux-deb-smoke-arm64"]
        self.assertEqual(upload["with"]["path"], "${{ runner.temp }}/dsh-smoke-deb/*.png")

    def test_arm64_rpm_smoke_in_workflow(self):
        import yaml

        workflow = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())
        package_steps = workflow["jobs"]["package"]["steps"]
        uploads = [s["with"] for s in package_steps
                   if s.get("uses", "").startswith("actions/upload-artifact")]
        for artifact in uploads:
            self.assertNotIn("arm64-deb-only", artifact["name"])
            self.assertNotIn("arm64-rpm-only", artifact["name"])
        bundle_name = ("${{ steps.upstream.outputs.artifact_prefix }}"
                       "deepseek-harness-desktop-linux-${{ matrix.arch }}")
        bundle, = [a for a in uploads if a["name"] == bundle_name]
        self.assertIn("*.rpm", bundle["path"])

        job = workflow["jobs"]["rpm-smoke"]
        self.assertIn("package", job["needs"])
        self.assertEqual(job["runs-on"], "ubuntu-26.04-arm")
        self.assertEqual(job["container"]["image"], "fedora:44")
        steps = job["steps"]
        download, = [s for s in steps
                     if s.get("uses", "").startswith("actions/download-artifact")]
        self.assertEqual(download["with"]["pattern"], "*deepseek-harness-desktop-linux-arm64")
        install, = [s for s in steps if s.get("name") == "安装 arm64 rpm"]
        self.assertIn("dnf install", install["run"])
        self.assertIn("rpm-pkg/*.rpm", install["run"])
        smoke, = [s for s in steps if s.get("name") == "启动冒烟（arm64 rpm）"]
        self.assertEqual(smoke["env"]["SMOKE_OUT"], "${{ runner.temp }}/dsh-smoke-rpm")
        self.assertIn("/usr/bin/deepseek-harness", smoke["run"])
        self.assertIn("smoke-display.sh", smoke["run"])
        upload, = [s for s in steps if s.get("with", {}).get("name") == "linux-rpm-smoke-arm64"]
        self.assertEqual(upload["with"]["path"], "${{ runner.temp }}/dsh-smoke-rpm/*.png")
        self.assertIn("rpm-smoke", workflow["jobs"]["attest"]["needs"])

    def test_ui_metric_streams(self):
        # 用两次采样代替真实轮询。失败时即使 stdout 仍有合法值，也不能判通过。
        probe = r"""
source "$1"
seq() { echo '1 2'; }
sleep() { :; }
ok() { echo "PASS $1"; }
bad() { echo "FAIL $1"; }
ui_metric() {
    if [[ "$2" == nodes ]]; then echo 123; else echo true; fi
    if [[ "$MODE" == error ]]; then
        echo "probe failed: $2" >&2
        return 3
    fi
    echo 'Node warning' >&2
}
verify_ui 0 "$PWD/ui.err"
"""
        command = ["bash", "-uc", probe, "_", ROOT / "scripts/verify-desktop.sh"]
        output = self.call(*command, MODE="warning")
        self.assertEqual(output.count("PASS "), 3, output)
        self.assertNotIn("Node warning", output)
        output = self.call(*command, MODE="error")
        self.assertEqual(output.count("FAIL "), 3, output)
        for metric in ("nodes", "titlebar", "menu"):
            self.assertIn(f"probe failed: {metric}", output)

    def test_ui_diagnostic(self):
        # 拦截本进程内的 fetch，不需要浏览器或监听端口。
        fixture = self.root / "probe.mjs"
        fixture.write_text("""
globalThis.fetch = async () => ({
  json: async () => [{ type: 'page', url: 'dsh-app://app-other/failed?token=private#fragment' }],
})
await import(process.argv[4])
""")
        result = subprocess.run(["node", fixture, "0", "nodes", ROOT / "scripts/verify-ui.mjs"],
                                cwd=self.root, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("dsh-app://app-other/failed", result.stderr)
        self.assertNotIn("private", result.stderr)
        self.assertNotIn("fragment", result.stderr)

    def test_pnpm(self):
        self.assertEqual(self.call(*BUILD, "arch-pnpm").strip(), "11.2.3")
        (self.root / "upstream").mkdir()
        (self.root / "upstream/package.json").write_text('{"packageManager":"pnpm@11.5.0"}')
        self.assertEqual(self.call(*BUILD, "pnpm").strip(), "11.5.0")
        fallback = self.root / ".local/share/dsh-pnpm-11/node_modules/.bin/pnpm"
        system = self.root / "bin/pnpm"
        for path, code in [(system, 1), (fallback, 0)]:
            path.parent.mkdir(parents=True)
            path.write_text('#!/bin/bash\nif [[ "$1" == --version ]]; then echo 11.7.0; exit 0; fi\n'
                            '[[ "$*" == "run --silent probe" && -s probe.cjs ]] || exit 2\n'
                            f'exit {code}\n')
            path.chmod(0o755)
        self.env["PATH"] = f"{system.parent}:{os.environ['PATH']}"
        shutil.copy2(ROOT / "PKGBUILD", self.root)
        for command in ('source "$1"; echo "$PNPM"', 'source ./PKGBUILD; _dsh_select_pnpm'):
            output = self.call("bash", "-euc", command, "_", ROOT / "scripts/select-pnpm.sh")
            self.assertEqual(output.strip(), str(fallback))
        fallback.unlink()
        self.call("bash", "-ec", 'source "$1"', "_", ROOT / "scripts/select-pnpm.sh", success=False)


if __name__ == "__main__":
    unittest.main()
