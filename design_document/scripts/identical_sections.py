#!/usr/bin/env python3
"""Compare two ELF files section by section.

Used to back the claim that enabling --prefetch-insertion on a workload with no
gather loop produces exactly the same code: every section is byte identical
except .note.bolt_info, which records the BOLT command line of the run.

usage: identical_sections.py A B     (exit status 1 if a section other than
                                      .note.bolt_info differs)
"""

import re
import subprocess
import sys

# "<name> <type> <address> <offset> <size> ..." as printed by readelf -SW
LINE = re.compile(r"^\s*\[\s*\d+\]\s+(\S+)\s+(\S+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)")


def sections(path):
    out = subprocess.run(["readelf", "-SW", path], capture_output=True, text=True,
                         check=True).stdout
    result = {}
    for line in out.splitlines():
        m = LINE.match(line)
        if m:
            result[m.group(1)] = (int(m.group(4), 16), int(m.group(5), 16))
    return result


def main():
    a, b = sys.argv[1], sys.argv[2]
    sa, sb = sections(a), sections(b)
    da, db = open(a, "rb").read(), open(b, "rb").read()
    same, differ = 0, []
    for name in sorted(set(sa) & set(sb)):
        off, size = sa[name]
        if da[off:off + size] == db[off:off + size]:
            same += 1
        else:
            differ.append(name)
    print(f"{same} sections byte identical")
    for name in differ:
        print(f"  differs: {name}")
    unexpected = [n for n in differ if n != ".note.bolt_info"]
    print(f"{len(differ)} sections differ"
          + ("" if not unexpected else f" (unexpected: {', '.join(unexpected)})"))
    return 1 if unexpected else 0


if __name__ == "__main__":
    sys.exit(main())
