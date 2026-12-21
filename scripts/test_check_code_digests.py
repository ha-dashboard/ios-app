#!/usr/bin/env python3
"""Self-test for scripts/check_code_digests.py.

Run with: python3 -I scripts/test_check_code_digests.py

The synthetic cases need nothing. To also test against a real release (macOS
only, uses codesign), point HA_TEST_IPA at a published universal IPA:

    HA_TEST_IPA=/path/to/HADashboard-universal.ipa \\
        python3 -I scripts/test_check_code_digests.py
"""
import contextlib
import glob
import io
import os
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import check_code_digests as cd  # noqa: E402

SHA1, SHA256 = 1, 2
ARMV7, ARM64 = (12, 9), (0x0100000C, 0)
BOTH = {0: SHA1, 0x1000: SHA256}


def make_slice(cpu, directories):
    """A minimal thin Mach-O. directories: {slot: hash type}, None = unsigned."""
    is_64 = cpu == ARM64
    header_size = 32 if is_64 else 28
    # An unrelated command first, so the parser has to walk the list.
    commands = struct.pack("<4I", 0x1B, 16, 0, 0)
    signature = b""
    if directories is not None:
        index, blobs = b"", b""
        for slot, hash_type in directories.items():
            index += struct.pack(">2I", slot, 12 + 8 * len(directories) + len(blobs))
            blob = bytearray(44)
            struct.pack_into(">2I", blob, 0, cd.CSMAGIC_CODEDIRECTORY, len(blob))
            blob[cd.HASH_TYPE_OFFSET] = hash_type
            blobs += bytes(blob)
        body = index + blobs
        signature = struct.pack(
            ">3I", cd.CSMAGIC_EMBEDDED_SIGNATURE, 12 + len(body), len(directories)) + body
        offset = header_size + len(commands) + 16
        commands += struct.pack("<4I", cd.LC_CODE_SIGNATURE, 16, offset, len(signature))
    magic = cd.MH_MAGIC_64 if is_64 else cd.MH_MAGIC
    header = struct.pack("<7I", magic, *cpu, 2, len(commands) // 16, len(commands), 0)
    return header.ljust(header_size, b"\0") + commands + signature


def make_fat(*entries):
    """entries: (cpu, directories) pairs."""
    header = struct.pack(">2I", cd.FAT_MAGIC, len(entries))
    offset, body = 8 + 20 * len(entries), b""
    for cpu, directories in entries:
        macho = make_slice(cpu, directories)
        header += struct.pack(">5I", *cpu, offset + len(body), len(macho), 0)
        body += macho
    return header + body


class SyntheticTests(unittest.TestCase):
    def errors(self, data, archs=("armv7", "arm64")):
        return cd.check(data, archs)[1]

    def test_both_digests_in_both_slices_pass(self):
        report, errors = cd.check(make_fat((ARMV7, BOTH), (ARM64, BOTH)), ("armv7", "arm64"))
        self.assertEqual(errors, [])
        self.assertEqual(report, [
            "armv7: CodeDirectory digests: sha1, sha256",
            "arm64: CodeDirectory digests: sha1, sha256",
        ])

    def test_one_sha256_only_slice_fails_and_is_named(self):
        for bad, name in ((ARMV7, "armv7"), (ARM64, "arm64")):
            with self.subTest(name):
                entries = [(cpu, {0: SHA256} if cpu == bad else BOTH) for cpu in (ARMV7, ARM64)]
                errors = self.errors(make_fat(*entries))
                self.assertEqual(len(errors), 1)
                self.assertTrue(errors[0].startswith(f"{name}: primary CodeDirectory is not SHA-1"))

    def test_sha1_only_fails(self):
        errors = self.errors(make_fat((ARMV7, {0: SHA1}), (ARM64, BOTH)))
        self.assertEqual(errors, ["armv7: no SHA-256 CodeDirectory"])

    def test_sha1_outside_the_primary_slot_fails(self):
        errors = self.errors(make_fat((ARMV7, {0: SHA256, 0x1000: SHA1}), (ARM64, BOTH)))
        self.assertEqual(len(errors), 1)
        self.assertIn("primary CodeDirectory is not SHA-1", errors[0])

    def test_unsigned_slice_fails(self):
        self.assertEqual(len(self.errors(make_fat((ARMV7, None), (ARM64, BOTH)))), 2)

    def test_missing_slice_fails(self):
        errors = self.errors(make_slice(ARM64, BOTH))
        self.assertEqual(errors, ["expected slices ['arm64', 'armv7'], found ['arm64']"])

    def test_not_a_mach_o_is_an_error(self):
        for data in (b"", b"PK\x03\x04", b"not a mach-o file, just some text"):
            with self.subTest(data), self.assertRaises(cd.DigestError):
                cd.check(data)


@unittest.skipUnless(os.environ.get("HA_TEST_IPA"), "HA_TEST_IPA is not set")
class RealIPATests(unittest.TestCase):
    def test_published_passes_and_sha256_only_copy_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            subprocess.run(["ditto", "-x", "-k", os.environ["HA_TEST_IPA"], directory], check=True)
            app = glob.glob(os.path.join(glob.escape(directory), "Payload", "*.app"))[0]
            command = ["", os.path.join(app, "HA Dashboard"), "armv7", "arm64"]
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(cd.main(command), 0)

            subprocess.run(["codesign", "--force", "--sign", "-", "--digest-algorithm=sha256", app],
                           check=True, capture_output=True)
            # The reason this script exists: codesign is happy with this copy.
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            output = io.StringIO()
            with contextlib.redirect_stderr(output):
                self.assertEqual(cd.main(command), 1)
            for arch in ("armv7", "arm64"):
                self.assertIn(f"{arch}: primary CodeDirectory is not SHA-1", output.getvalue())


if __name__ == "__main__":
    unittest.main()
