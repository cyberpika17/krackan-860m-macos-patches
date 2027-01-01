# SPDX-License-Identifier: MIT
"""Exercise real temporary directories and links. Simulate the macOS signer."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from tools import runtime as rt


class LinkedRuntime(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name)
        self.src = base / "PhxGPU"
        self.output = base / "offline"
        self.built = base / "new.dylib"
        self.built.write_bytes(b"rebuilt")
        for name in (rt.PLUGIN, rt.CONVERTER, rt.RADV, rt.ICD):
            file = self.src / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(b"original")
        (self.src / rt.ICD).write_text(json.dumps({
            "ICD": {"library_path": "/Library/GPUBundles/nvmtl/libvulkan_radeon.dylib"}
        }))
        self.calls = []
        mock = patch.object(subprocess, "run", side_effect=self.signer)
        self.addCleanup(mock.stop)
        mock.start()
        uid = patch.object(os, "geteuid", return_value=501)
        self.addCleanup(uid.stop)
        uid.start()

    def signer(self, cmd, *, check, timeout):
        self.assertTrue(check)
        self.assertGreater(timeout, 0)
        self.assertEqual(cmd[0], "/usr/bin/codesign")
        file = Path(cmd[-1])
        self.calls.append(cmd[1])
        if cmd[1:-1] == ["--force", "--sign", "-"]:
            self.assertEqual(file.read_bytes(), b"rebuilt")
            file.write_bytes(b"signed")
        else:
            self.assertEqual(cmd[1:-1], ["--verify", "--strict"])
            if file.read_bytes() != b"signed":
                raise subprocess.CalledProcessError(1, cmd)

    def stage(self):
        rt.stage(self.src, self.built, self.output)

    def test_restores_links_and_signs_only_new_copy(self):
        self.stage()
        self.assertEqual(self.calls, ["--force", "--verify"])
        rt.check(self.output)
        for name in rt.ITEMS:
            link = self.output / rt.LINKS / name
            self.assertTrue(link.is_symlink())
            self.assertEqual(link.resolve(), self.output / rt.GPU / name)
        self.assertEqual(self.built.read_bytes(), b"rebuilt")
        self.assertEqual((self.src / rt.RADV).read_bytes(), b"original")
        with self.assertRaises(ValueError):
            self.stage()

    def test_hp_cleanup(self):
        self.stage()
        for name in rt.ITEMS:
            link = self.output / rt.LINKS / name
            target = os.readlink(link)
            for bad in (None, "gone", str(self.src / name)):
                with self.subTest(name=name, bad=bad):
                    link.unlink()
                    if bad:
                        link.symlink_to(bad)
                    with self.assertRaises((ValueError, OSError)):
                        rt.check(self.output)
                    if bad:
                        link.unlink()
                    link.symlink_to(target)
        rt.check(self.output)

    def test_unsigned_library(self):
        self.stage()
        (self.output / rt.GPU / rt.RADV).write_bytes(b"unsigned")
        with self.assertRaises(subprocess.CalledProcessError):
            rt.check(self.output)

    def test_sign_or_verification_failure_does_not_publish(self):
        for flag in ("--force", "--verify"):
            def fail(cmd, **kwargs):
                if flag in cmd:
                    raise subprocess.CalledProcessError(1, cmd)
                self.signer(cmd, **kwargs)
            with patch.object(subprocess, "run", side_effect=fail):
                with self.assertRaises(subprocess.CalledProcessError):
                    self.stage()
            self.assertFalse(self.output.exists())

    def test_wrong_icd_and_missing_converter(self):
        (self.src / rt.ICD).write_text('{"ICD":{"library_path":"wrong"}}')
        with self.assertRaisesRegex(ValueError, "library_path"):
            self.stage()
        (self.src / rt.CONVERTER).unlink()
        with self.assertRaisesRegex(ValueError, "libvcnvt"):
            self.stage()
        self.assertFalse(self.output.exists())

    def test_link_escape(self):
        original = self.src / rt.RADV
        original.unlink()
        original.symlink_to(self.built)
        with self.assertRaises(ValueError):
            self.stage()
        self.assertEqual(self.built.read_bytes(), b"rebuilt")
        self.assertFalse(self.calls)

    def snapshot(self, folder):
        return sorted((str(p), p.is_symlink(), p.read_bytes() if p.is_file() else None)
                      for p in folder.rglob("*"))

    def test_linked_parent_into_forbidden_root(self):
        base = self.src.parent
        forbidden = base / "fake-root" / "Library"
        (forbidden / "GPUBundles").mkdir(parents=True)
        (base / "alias").symlink_to(forbidden / "GPUBundles")
        before = self.snapshot(base)
        for output in (base / "alias" / "offline", forbidden / "offline", base / "alias" / ".." / "new"):
            with self.subTest(output=output):
                with self.assertRaisesRegex(ValueError, "refusing output inside"):
                    rt.stage(self.src, self.built, output, forbidden=(forbidden,))
        self.assertEqual(self.snapshot(base), before)
        self.assertFalse(self.calls)
        # The same linked parent is usable when it is not forbidden, and the result is the resolved path.
        rt.stage(self.src, self.built, base / "alias" / "offline", forbidden=())
        rt.check(forbidden / "GPUBundles" / "offline")

    def test_real_forbidden_roots(self):
        for output in ("/Library/x/offline", "/System/offline", "/usr/local/offline", "/bin/offline",
                       "/sbin/offline", "/private/var/db/offline"):
            if Path(output).parent.is_dir():
                with self.subTest(output=output):
                    with self.assertRaisesRegex(ValueError, "refusing output inside"):
                        rt.stage(self.src, self.built, Path(output))
        with self.assertRaises(ValueError):
            rt.stage(self.src, self.built, Path("/"))
        self.assertFalse(self.calls)

    def test_link_inside_source(self):
        base = self.src.parent
        outside = base / "outside"
        outside.mkdir()
        (outside / "secret").write_bytes(b"secret")
        cases = {"file": (self.src / "nvmtl" / "extra.dylib", outside / "secret"),
                 "directory": (self.src / "NVMTLDriver.bundle" / "Contents" / "Resources", outside),
                 "dangling": (self.src / "nvmtl" / "gone", base / "missing"),
                 "top": (self.src / "notes", outside)}
        for kind, (link, target) in cases.items():
            with self.subTest(kind=kind):
                link.symlink_to(target)
                before = self.snapshot(base)
                with self.assertRaisesRegex(ValueError, "refusing link inside the input"):
                    self.stage()
                self.assertEqual(self.snapshot(base), before)
                self.assertFalse(self.output.exists())
                link.unlink()
        self.assertFalse(self.calls)
        self.stage()

    def test_check_writes_nothing(self):
        self.stage()
        before = self.snapshot(self.output)
        stat = {p: p.lstat().st_mtime_ns for p in self.output.rglob("*")}
        self.calls.clear()
        rt.check(self.output)
        self.assertEqual(self.calls, ["--verify"])
        self.assertEqual(self.snapshot(self.output), before)
        self.assertEqual({p: p.lstat().st_mtime_ns for p in self.output.rglob("*")}, stat)
