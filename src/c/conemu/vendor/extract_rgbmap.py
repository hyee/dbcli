#!/usr/bin/env python3
"""extract_rgbmap.py -- pull ConEmu's RgbMap[256] out of upstream's Ansi.cpp as a two-column table.

Usage:  extract_rgbmap.py <path-to-Ansi.cpp> <out-dir>      ->  <out-dir>/conemu-rgbmap.txt

Why this file exists next to gen_rgbmap.sh: ColorCheck's replica formula (xterm cube plus greyscale ramp)
disagrees with upstream's table on 15 entries, so the folding can only be checked against the real table --
and a table copied by one parser is only as good as that parser. gen_rgbmap.sh anchors on the two
declarations with awk, copies the block verbatim and lets the C compiler read the literals; this one reads
the initializer as a *token stream* and refuses unless it counts 256 entries with no gap, so a moved block,
a comment that swallowed a literal, or an upstream edit that added a 257th entry fails here in a different
way than it fails there. Two independent readings of one source is the point; if either misreads,
RenderCheck's "RgbMap identity" assertion goes red instead of blessing the mistake.

Output format is what ColorCheck::load_table parses: one "<index> <decimalCOLORREF>" per line, 256 lines.
The value is the DWORD as written (0x00BBGGRR in conhost's COLORREF order), printed in decimal because the
reader uses %u.
"""

import re
import sys

SRC_DEFAULT = "/mnt/d/ConEmu-master/src/ConEmuHk/Ansi.cpp"


def read_source(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read().replace("\r\n", "\n")


def strip_comments(text):
    """Drop // and /* */ comments. The awk generator does not need this because it copies lines wholesale;
    reading literals out of a comment would be exactly the mistake this parser exists to catch, so the
    comment text is removed *before* anything is counted."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            if j < 0:
                raise SystemExit("unterminated block comment in the source")
            i = j + 2
            out.append(" ")
            continue
        if c == '"' or c == "'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            i = j + 1
            out.append("0")          # a string is not a colour; blank it without shifting offsets' meaning
            continue
        out.append(c)
        i += 1
    return "".join(out)


def find_table(text):
    """The declaration, then the balanced braces after it. Balanced by counting, not by a regex over the
    whole body -- gen_rgbmap.sh ends its block on the first line that looks like `};`, which is the
    difference in parser strategy this file is here to have."""
    m = re.search(r"RgbMap\s*\[\s*256\s*\]\s*(?:=\s*)?\{", text)
    if not m:
        raise SystemExit("no `RgbMap[256] {` in the source -- upstream moved, look before regenerating")
    depth = 0
    start = m.end() - 1
    i = start
    n = len(text)
    while i < n:
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start + 1:i]
        i += 1
    raise SystemExit("the RgbMap initializer is never closed")


LITERAL = re.compile(r"0[xX][0-9a-fA-F]+|\d+")


def eval_item(text, where):
    """One initializer element: a literal, or a literal plus a literal. Upstream writes the first sixteen
       that way (`8+0, 8+4, ...` for the bright half of the ANSI block), so a parser that only counts
       literals reads 264 of them and calls that a table -- which is the mistake this file exists to be
       unable to make. Anything more arithmetic than `a+b` is refused rather than guessed at."""
    parts = [t.strip() for t in text.split("+")]
    if len(parts) > 2:
        raise SystemExit("arithmetic beyond a+b in RgbMap entry %r (%s)" % (text, where))
    total = 0
    for p in parts:
        m = re.fullmatch(r"0[xX][0-9a-fA-F]+|\d+", p)
        if not m:
            raise SystemExit("unparseable RgbMap entry %r" % text)
        v = int(p, 16) if p.lower().startswith("0x") else int(p)
        total += v
    if total > 0xFFFFFFFF:
        raise SystemExit("an entry wider than a DWORD: %r" % text)
    return total


def parse(body):
    """Split on commas at depth zero. The block has no nested braces today; if upstream ever adds one, the
       depth counter keeps the split honest instead of silently producing 257 entries."""
    items, depth, cur = [], 0, ""
    for ch in body:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        if ch == "," and depth == 0:
            items.append(cur)
            cur = ""
            continue
        cur += ch
    if cur.strip():
        items.append(cur)
    values = [eval_item(i, "#%d" % n) for n, i in enumerate(items) if i.strip()]
    if len(values) != 256:
        raise SystemExit("found %d entries in RgbMap, expected 256" % len(values))
    return values


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else SRC_DEFAULT
    out_dir = sys.argv[2] if len(sys.argv) > 2 else "."
    if src.lower().endswith("conemuhk") or src.endswith("src"):
        src = src.rstrip("/") + "/ConEmuHk/Ansi.cpp"
    text = strip_comments(read_source(src))
    values = parse(find_table(text))
    path = out_dir.rstrip("/") + "/conemu-rgbmap.txt"
    with open(path, "w", encoding="ascii", newline="\n") as f:
        for i, v in enumerate(values):
            f.write("%d %u\n" % (i, v))
    print("wrote %s (%d entries, checksum %08X)" %
          (path, len(values), __import__("functools").reduce(lambda a, b: (a ^ b) & 0xFFFFFFFF, values)))


if __name__ == "__main__":
    main()
