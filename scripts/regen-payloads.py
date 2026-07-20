#!/usr/bin/env python3
"""Regenerate install.sh embedded heredoc payloads from the repo source files.

Mechanical pattern: replace the bytes between
    payload_<name>() {\\ncat <<'RD_PAYLOAD_EOF'\\n
and
    \\nRD_PAYLOAD_EOF\\n}
with the exact bytes of the mapped source file. Binary-safe, LF preserved.

Usage: python scripts/regen-payloads.py <payload> [<payload> ...]
Run scripts/verify-payloads.py afterwards; all payloads must PASS.
"""
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
INSTALL = REPO / "install.sh"

# payload fn suffix -> source file (repo-relative, POSIX separators)
MAP = {
    "S98hbbr":     "opt/etc/init.d/S98hbbr",
    "S99hbbs":     "opt/etc/init.d/S99hbbs",
    "update":      "opt/rustdesk/update.sh",
    "rustdesk":    "opt/bin/rustdesk",
    "uninstall":   "uninstall.sh",
    "mount_webui": "webui/mount-webui.sh",
    "webui_asp":   "webui/rustdesk.asp",
}


def print_usage():
    print("usage: python scripts/regen-payloads.py <payload> [<payload> ...]")
    print("Re-embeds the named payload(s) in install.sh from their repo source files.")
    print("Valid payload names:")
    for name in sorted(MAP):
        print("  %-12s <- %s" % (name, MAP[name]))


def main():
    names = sys.argv[1:]
    if not names:
        print_usage()
        sys.exit(1)
    bad = [n for n in names if n not in MAP]
    if bad:
        print("FATAL: unknown payload name(s): %s" % ", ".join(bad))
        print_usage()
        sys.exit(1)

    data = INSTALL.read_bytes()
    if b"\r" in data:
        print("FATAL: CR found in install.sh before regen")
        sys.exit(1)

    for name in names:
        src_path = REPO / MAP[name]
        src = src_path.read_bytes()
        if b"\r" in src:
            print("FATAL: CR in source %s" % src_path)
            sys.exit(1)
        if not src.endswith(b"\n"):
            print("FATAL: %s does not end with newline" % src_path)
            sys.exit(1)
        if b"\nRD_PAYLOAD_EOF\n" in src or src.startswith(b"RD_PAYLOAD_EOF\n"):
            print("FATAL: %s contains the heredoc delimiter" % src_path)
            sys.exit(1)

        head_marker = ("payload_%s() {\ncat <<'RD_PAYLOAD_EOF'\n" % name).encode()
        i = data.find(head_marker)
        if i < 0:
            print("FATAL: payload_%s marker not found" % name)
            sys.exit(1)
        if data.find(head_marker, i + 1) >= 0:
            print("FATAL: payload_%s marker not unique" % name)
            sys.exit(1)
        start = i + len(head_marker)          # first byte of payload content
        tail_marker = b"\nRD_PAYLOAD_EOF\n}\n"
        j = data.find(tail_marker, start)
        if j < 0:
            print("FATAL: closing delimiter for payload_%s not found" % name)
            sys.exit(1)
        # payload content runs [start, j+1) -- content includes its own final \n,
        # then the delimiter line follows. Rebuild: content = src exactly.
        new = data[:start] + src + b"RD_PAYLOAD_EOF\n}\n" + data[j + len(tail_marker):]
        print("regen payload_%s: %d -> %d bytes" % (name, (j + 1) - start, len(src)))
        data = new

    INSTALL.write_bytes(data)
    print("OK: install.sh payloads regenerated (%s)" % ", ".join(names))


if __name__ == "__main__":
    main()
