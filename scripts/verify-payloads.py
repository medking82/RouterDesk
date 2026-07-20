#!/usr/bin/env python3
"""Round-trip verify: every install.sh heredoc payload must be byte-identical
to its repo source file. Same marker logic as regen-payloads.py.
Zero-arg; prints PASS/FAIL per payload; exits 1 on any failure."""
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


def main():
    data = INSTALL.read_bytes()
    fails = 0
    for name, rel in MAP.items():
        src = (REPO / rel).read_bytes()
        head = ("payload_%s() {\ncat <<'RD_PAYLOAD_EOF'\n" % name).encode()
        i = data.find(head)
        if i < 0 or data.find(head, i + 1) >= 0:
            print("FAIL %-12s marker missing/dup" % name)
            fails += 1
            continue
        start = i + len(head)
        j = data.find(b"\nRD_PAYLOAD_EOF\n}\n", start)
        if j < 0:
            print("FAIL %-12s closing delimiter missing" % name)
            fails += 1
            continue
        payload = data[start:j + 1]
        if payload == src:
            print("PASS %-12s %d bytes" % (name, len(src)))
        else:
            print("FAIL %-12s payload %d bytes != source %d bytes"
                  % (name, len(payload), len(src)))
            fails += 1
    if b"\r" in data:
        print("FAIL install.sh contains CR")
        fails += 1
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
