#!/usr/bin/env python3
"""Read the Windows version resource from a PE executable.

Usage: python3 exe-version.py path/to/Growbuildo.exe

Prints the normalized major.minor.patch version (for example 1.0.9) to stdout.
Exits non-zero with a message on stderr when no valid version is found.
Uses only the Python standard library.
"""

import re
import struct
import sys


def u16(buf, off):
    return struct.unpack_from("<H", buf, off)[0]


def u32(buf, off):
    return struct.unpack_from("<I", buf, off)[0]


def align4(off):
    return (off + 3) & ~3


def wide_string(buf, off):
    """Read a NUL-terminated UTF-16LE string; return (text, offset_after_nul)."""
    pos = off
    while pos + 2 <= len(buf):
        if buf[pos] == 0 and buf[pos + 1] == 0:
            return buf[off:pos].decode("utf-16le", "replace"), pos + 2
        pos += 2
    return None, off


def resource_dir_entries(buf, off):
    named = u16(buf, off + 12)
    by_id = u16(buf, off + 14)
    entries = []
    for i in range(named + by_id):
        pos = off + 16 + i * 8
        entries.append((u32(buf, pos), u32(buf, pos + 4)))
    return entries


def pe_version_resource(data):
    """Return (fixed_tuple, string_dict) from a PE file's RT_VERSION resource."""
    if len(data) < 64 or data[:2] != b"MZ":
        raise ValueError("not a PE executable")
    pe_off = u32(data, 0x3C)
    if pe_off + 24 > len(data) or data[pe_off : pe_off + 4] != b"PE\0\0":
        raise ValueError("invalid PE header")

    coff = pe_off + 4
    section_count = u16(data, coff + 2)
    opt_size = u16(data, coff + 16)
    opt = coff + 20
    if opt + 2 > len(data):
        raise ValueError("truncated optional header")
    magic = u16(data, opt)
    if magic == 0x10B:  # PE32
        dirs_off = opt + 96
    elif magic == 0x20B:  # PE32+
        dirs_off = opt + 112
    else:
        raise ValueError("unsupported PE optional header magic")

    num_dirs = u32(data, dirs_off - 4)
    if num_dirs <= 2 or dirs_off + 3 * 8 > len(data):
        raise ValueError("no resource data directory")
    rsrc_rva = u32(data, dirs_off + 2 * 8)

    sections = opt + opt_size
    sec_ranges = []
    for i in range(section_count):
        s = sections + i * 40
        if s + 40 > len(data):
            break
        virtual_size = u32(data, s + 8)
        virtual_addr = u32(data, s + 12)
        raw_size = u32(data, s + 16)
        raw_ptr = u32(data, s + 20)
        sec_ranges.append((virtual_addr, max(virtual_size, raw_size), raw_ptr, raw_size))

    def rva_to_offset(rva):
        for vaddr, span, raw_ptr, raw_size in sec_ranges:
            if vaddr <= rva < vaddr + span:
                delta = rva - vaddr
                if delta < raw_size:
                    return raw_ptr + delta
        raise ValueError("resource RVA outside PE sections")

    if not rsrc_rva:
        raise ValueError("no resource directory")

    root = rva_to_offset(rsrc_rva)
    # Directory offsets use bit 31 to mark a subdirectory; clear it when following.
    version_dir = None
    for name, offset in resource_dir_entries(data, root):
        if name == 16 and (offset & 0x80000000):  # RT_VERSION = 16
            version_dir = root + (offset & 0x7FFFFFFF)
            break
    if version_dir is None:
        raise ValueError("RT_VERSION resource missing")

    lang_dir = None
    for _name, offset in resource_dir_entries(data, version_dir):
        if offset & 0x80000000:
            lang_dir = root + (offset & 0x7FFFFFFF)
            break
    data_entry = None
    if lang_dir is not None:
        for _name, offset in resource_dir_entries(data, lang_dir):
            if not (offset & 0x80000000):
                data_entry = root + offset
                break
    if data_entry is None:
        raise ValueError("empty RT_VERSION resource")

    payload_rva = u32(data, data_entry)
    payload_size = u32(data, data_entry + 4)
    payload_off = rva_to_offset(payload_rva)
    blob = data[payload_off : payload_off + payload_size]
    return parse_vs_version_info(blob)


def parse_vs_version_info(blob):
    if len(blob) < 6:
        raise ValueError("truncated VS_VERSIONINFO")
    length, value_length, _value_type = struct.unpack_from("<HHH", blob, 0)
    key, pos = wide_string(blob, 6)
    if key != "VS_VERSION_INFO":
        raise ValueError("unexpected version resource key")

    value_off = align4(pos)
    fixed = None
    if value_length >= 52 and value_off + 52 <= len(blob):
        if u32(blob, value_off) == 0xFEEF04BD:  # VS_FFI_SIGNATURE
            ms = u32(blob, value_off + 8)
            ls = u32(blob, value_off + 12)
            fixed = (ms >> 16, ms & 0xFFFF, ls >> 16, ls & 0xFFFF)

    strings = {}
    children_off = align4(value_off + value_length)
    end = min(length, len(blob))
    walk_version_children(blob, children_off, end, strings)
    return fixed, strings


def walk_version_children(blob, off, end, strings):
    while off + 6 <= end:
        length, value_length, value_type = struct.unpack_from("<HHH", blob, off)
        if length < 6 or off + length > end:
            break
        key, pos = wide_string(blob, off + 6)
        if key is None:
            break

        value_off = align4(pos)
        value_bytes = value_length if value_type == 0 else value_length * 2
        next_off = align4(value_off + value_bytes)
        child_end = off + length

        if key in ("StringFileInfo", "VarFileInfo"):
            if key == "StringFileInfo":
                walk_version_children(blob, next_off, child_end, strings)
        elif re.fullmatch(r"[0-9A-Fa-f]{8}", key):
            walk_version_children(blob, next_off, child_end, strings)
        elif key not in strings and value_length > 0 and value_type == 1:
            text = blob[value_off : value_off + value_bytes].decode("utf-16le", "replace")
            strings[key] = text.rstrip("\0")

        if next_off <= off:
            break
        off = next_off


def normalize_version(value):
    match = re.search(r"(\d+)\.(\d+)\.(\d+)", str(value or ""))
    if not match:
        return None
    parts = [int(group) for group in match.groups()]
    if any(part > 999 for part in parts):
        return None
    return "{}.{}.{}".format(*parts)


def main():
    if len(sys.argv) != 2:
        print("usage: exe-version.py <path-to-exe>", file=sys.stderr)
        return 2

    with open(sys.argv[1], "rb") as handle:
        data = handle.read()

    try:
        fixed, strings = pe_version_resource(data)
    except (ValueError, struct.error) as exc:
        print("failed to read PE version: {}".format(exc), file=sys.stderr)
        return 1

    candidates = [
        strings.get("ProductVersion"),
        strings.get("FileVersion"),
        "{}.{}.{}".format(*fixed) if fixed else None,
        strings.get("FileDescription"),
    ]
    version = None
    for candidate in candidates:
        version = normalize_version(candidate)
        if version:
            break

    if not version:
        print("no major.minor.patch version found in PE version resource", file=sys.stderr)
        return 1

    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main())
