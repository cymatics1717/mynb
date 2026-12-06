"""Offline regression tests for the Windows Cronet packaging boundary."""

import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "script/deploy_windows.sh").resolve()
DUMMY_DLL = b"MZ\x00pinned Cronet test fixture, not a usable DLL\n"

MOCK_CURL = r'''#!/usr/bin/env python3
import hashlib
import os
from pathlib import Path
import sys

args = sys.argv[1:]
url = next((arg for arg in args if arg.startswith("https://")), "")
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(url + "\n")
if url.startswith("https://github.com/XTLS/Xray-core/releases/download/"):
    body = b"inert archive fixture"
    if os.environ["MOCK_SCENARIO"] == "xray_corrupt":
        body += b"corrupted"
else:
    sys.exit("Unexpected network request: " + url)
output = Path(args[args.index("-o") + 1])
output.write_bytes(body)
'''

MOCK_7Z = r'''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

dest = Path(next(arg[2:] for arg in sys.argv[1:] if arg.startswith("-o")))
stub = dest / "xray.exe"
stub.write_text("#!/bin/sh\nprintf 'Xray " + os.environ["MOCK_XRAY_VERSION"] + " test fixture\\n'\n")
stub.chmod(0o755)
'''


class CronetPackagingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for command in ("bash", "python3", "head", "cp", "mv", "rm", "mkdir", "grep"):
            if shutil.which(command) is None:
                raise unittest.SkipTest("Required test dependency is missing: " + command)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="nekobox cronet test ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for folder in ("script", "build", "res/public", "mock-bin", "deployment"):
            (self.root / folder).mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT, self.root / "script/deploy_windows.sh")
        shutil.copy2(ROOT / "script/env_deploy.sh", self.root / "script/env_deploy.sh")
        shutil.copy2(
            ROOT / "script/NekoBox-Portable.cmd",
            self.root / "script/NekoBox-Portable.cmd",
        )
        release = (ROOT / "script/xray_release.sh").read_text()
        self.xray_version = re.search(r'XRAY_VERSION="([0-9.]+)"', release)[1]
        fixture_hash = hashlib.sha256(b"inert archive fixture").hexdigest()
        release = re.sub(r'digest=[0-9a-f]{64}', "digest=" + fixture_hash, release)
        (self.root / "script/xray_release.sh").write_text(release)
        for file in (
            "srslist.json",
            "build/nekobox.exe",
            "build/nekobox_core.exe",
            "build/test.qm",
            "build/icu-test.dll",
            "res/languages.txt",
        ):
            (self.root / file).write_text("inert fixture\n")
        (self.root / "build/libcronet.dll").write_bytes(DUMMY_DLL)
        for name, body in (("curl", MOCK_CURL), ("7z", MOCK_7Z)):
            file = self.root / "mock-bin" / name
            file.write_text(body)
            file.chmod(0o755)
        self.log = self.root / "curl.log"

    def run_deploy(self, scenario="success", arch="x86_64"):
        env = os.environ.copy()
        env.update({
            "PATH": str(self.root / "mock-bin") + os.pathsep + env["PATH"],
            "NEKOBOX_ENV_DEPLOYED": "yes",
            "SRC_ROOT": str(self.root),
            "BUILD": str(self.root / "build"),
            "DEPLOYMENT": str(self.root / "deployment"),
            "EXECUTABLE_NAME": "nekobox",
            "INPUT_VERSION": "test",
            "version_standalone": "nekobox-test",
            "COMPILER": "MinGW",
            "SKIP_UPX": "true",
            "SKIP_NSIS": "true",
            "SKIP_ZIP": "true",
            "MOCK_SCENARIO": scenario,
            "MOCK_LOG": str(self.log),
            "MOCK_XRAY_VERSION": self.xray_version,
        })
        return subprocess.run(
            ["bash", "-c", 'source script/deploy_windows.sh "$1"', "test", arch],
            cwd=self.root,
            env=env,
            text=True,
            capture_output=True,
            timeout=15,
        )

    def network_requests(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def package_dir(self, arch="windows64"):
        return self.root / ("deployment/nekobox-test-" + arch)

    def test_pinned_cronet_is_copied_without_release_network_request(self):
        result = self.run_deploy()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.package_dir() / "libcronet.dll").read_bytes(), DUMMY_DLL)
        self.assertTrue(all("cronet-go" not in url for url in self.network_requests()))

    def test_missing_pinned_cronet_stops_deployment(self):
        (self.root / "build/libcronet.dll").unlink()
        result = self.run_deploy()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Go build artifact", result.stderr)
        self.assertFalse((self.root / "deployment/windows64/libcronet.dll").exists())
        self.assertFalse(self.log.exists())

    def test_corrupt_pinned_cronet_stops_deployment(self):
        (self.root / "build/libcronet.dll").write_bytes(b"Not a DLL")
        result = self.run_deploy()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Go build artifact", result.stderr)

    def test_x86_does_not_require_cronet(self):
        (self.root / "build/libcronet.dll").unlink()
        result = self.run_deploy(arch="x86")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.package_dir("windows32") / "libcronet.dll").exists())

    def test_corrupt_xray_archive_is_rejected_after_cronet_validation(self):
        result = self.run_deploy("xray_corrupt")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "deployment/windows64/xray.exe").exists())


if __name__ == "__main__":
    unittest.main()
