#!/usr/bin/env python3
"""Check that every slice of a signed Mach-O carries the digests iOS 9 needs.

Usage: python3 -I scripts/check_code_digests.py <mach-o> [arch ...]

Old iOS versions read only the primary CodeDirectory and need it to be SHA-1.
Newer versions use the SHA-256 one. codesign adds both by default for an iOS 9
minimum, but nothing asks it to, so a toolchain change could drop SHA-1 without
any other check noticing: `codesign --verify` accepts a SHA-256-only signature.

With arch arguments, the file must contain exactly those slices. Exits non-zero
if any slice is unsigned, has a non-SHA-1 primary CodeDirectory, or has no
SHA-256 CodeDirectory. This checks which digests are present, not whether the
signature is valid; run `codesign --verify` for that.
"""
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSSLOT_CODEDIRECTORY = 0
HASH_TYPE_OFFSET = 37
HASH_NAMES = {1: "sha1", 2: "sha256", 3: "sha256-truncated", 4: "sha384"}
ARCH_NAMES = {(12, 9): "armv7", (0x0100000C, 0): "arm64"}


class DigestError(Exception):
    """The file is not a Mach-O this script can read."""


def arch_name(cputype, cpusubtype):
    subtype = cpusubtype & 0x00FFFFFF
    return ARCH_NAMES.get((cputype, subtype), f"cpu {cputype:#x}/{subtype}")


def slices(data):
    """Yield (arch, bytes) for each slice of a fat or thin Mach-O."""
    if struct.unpack_from(">I", data)[0] == FAT_MAGIC:
        for index in range(struct.unpack_from(">I", data, 4)[0]):
            cputype, cpusubtype, offset, size, _ = struct.unpack_from(">5I", data, 8 + 20 * index)
            yield arch_name(cputype, cpusubtype), data[offset:offset + size]
    else:
        cputype, cpusubtype = struct.unpack_from("<2I", data, 4)
        yield arch_name(cputype, cpusubtype), data


def code_directories(macho):
    """Return {slot: digest name} for one thin Mach-O; empty if unsigned."""
    magic, _, _, _, ncmds = struct.unpack_from("<5I", macho)
    if magic not in (MH_MAGIC, MH_MAGIC_64):
        raise DigestError(f"unexpected Mach-O magic {magic:#x}")
    position = 32 if magic == MH_MAGIC_64 else 28
    for _ in range(ncmds):
        command, command_size = struct.unpack_from("<2I", macho, position)
        if command == LC_CODE_SIGNATURE:
            start = struct.unpack_from("<I", macho, position + 8)[0]
            break
        position += command_size
    else:
        return {}

    magic, _, count = struct.unpack_from(">3I", macho, start)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        raise DigestError(f"unexpected signature magic {magic:#x}")
    found = {}
    for index in range(count):
        slot, offset = struct.unpack_from(">2I", macho, start + 12 + 8 * index)
        if struct.unpack_from(">I", macho, start + offset)[0] == CSMAGIC_CODEDIRECTORY:
            hash_type = macho[start + offset + HASH_TYPE_OFFSET]
            found[slot] = HASH_NAMES.get(hash_type, f"unknown type {hash_type}")
    return found


def check(data, expected_archs=()):
    """Return (report lines, error lines) for the bytes of a Mach-O file."""
    report, errors, seen = [], [], []
    try:
        for arch, macho in slices(data):
            seen.append(arch)
            found = code_directories(macho)
            digests = ", ".join(found[slot] for slot in sorted(found)) or "none"
            report.append(f"{arch}: CodeDirectory digests: {digests}")
            if found.get(CSSLOT_CODEDIRECTORY) != "sha1":
                errors.append(f"{arch}: primary CodeDirectory is not SHA-1 (iOS 9 needs it)")
            if "sha256" not in found.values():
                errors.append(f"{arch}: no SHA-256 CodeDirectory")
    except (struct.error, IndexError) as error:
        raise DigestError(f"truncated or malformed file: {error}") from error
    if expected_archs and sorted(seen) != sorted(expected_archs):
        errors.append(f"expected slices {sorted(expected_archs)}, found {sorted(seen)}")
    return report, errors


def main(argv):
    if len(argv) < 2:
        print("usage: check_code_digests.py <mach-o> [arch ...]", file=sys.stderr)
        return 2
    try:
        with open(argv[1], "rb") as binary:
            report, errors = check(binary.read(), argv[2:])
    except (OSError, DigestError) as error:
        print(f"❌ {argv[1]}: {error}", file=sys.stderr)
        return 1
    # stderr throughout: build.sh returns its app path on stdout.
    for line in report:
        print(line, file=sys.stderr)
    for line in errors:
        print(f"❌ {line}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
