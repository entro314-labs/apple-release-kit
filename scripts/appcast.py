#!/usr/bin/env python3
"""Sparkle appcast tool: insert one item, report the newest build, validate a feed.

    appcast.py insert --appcast F --version V --build N --url U --signature S --length L
                      [--notes-file F] [--min-os X] [--channel C]
    appcast.py max-build --appcast F
    appcast.py check --appcast F [--build N [--url U] [--length L] [--signature S]]

Design notes:
* Parser based, namespace aware. Sparkle names are matched by namespace URI, not by the
  literal "sparkle:" prefix; the prefix written into new items is the one the feed binds.
* insert splices bytes: expat reports the byte offsets of every <item>, the new item is
  inserted before the newest one (or replaces the item with the same build, which makes
  re-runs idempotent), and every other byte of the file stays identical, so the diff of a
  release is exactly one item. The result is re-parsed and validated before an atomic
  replace; a failed validation leaves the file untouched.
* Sparkle compares sparkle:version (CFBundleVersion). Both forms are read: the element
  <sparkle:version> and the older enclosure attribute sparkle:version="...".
* Standard library only; runs on the macOS system python3 (3.9) and newer.
Logs go to stderr; the appcast path (or the max build) is the last line on stdout.
"""
import argparse
import base64
import binascii
import email.utils
import html
import os
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
import xml.parsers.expat

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
S = "{%s}" % SPARKLE_NS
VERSION_RE = re.compile(r"^[0-9]+(\.[0-9]+){0,2}$")      # CFBundleShortVersionString
BUILD_RE = re.compile(r"^[0-9]+(\.[0-9]+)*$")             # CFBundleVersion
CHANNEL_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def die(msg):
    print("appcast.py: error: " + msg, file=sys.stderr)
    sys.exit(1)


def warn(msg):
    print("appcast.py: warning: " + msg, file=sys.stderr)


def info(msg):
    print("appcast.py: " + msg, file=sys.stderr)


def build_key(v):
    """Sort key approximating Sparkle's comparator for dotted numeric builds."""
    key = []
    for part in re.split(r"[.]", v.strip()):
        key.append((1, int(part)) if part.isdigit() else (0, part))
    while key and key[-1] == (1, 0):   # 1.0 == 1
        key.pop()
    return key


def text_of(el):
    return (el.text or "").strip() if el is not None else ""


class Item(object):
    def __init__(self, el):
        enc = el.find("enclosure")
        self.enclosure = enc
        self.build = text_of(el.find(S + "version")) or (enc.get(S + "version", "").strip() if enc is not None else "")
        self.short = text_of(el.find(S + "shortVersionString")) or (
            enc.get(S + "shortVersionString", "").strip() if enc is not None else "")
        self.channel = text_of(el.find(S + "channel"))
        self.min_os = text_of(el.find(S + "minimumSystemVersion"))
        self.pubdate = text_of(el.find("pubDate"))
        self.has_notes = el.find("description") is not None or el.find(S + "releaseNotesLink") is not None
        self.informational = el.find(S + "informationalUpdate") is not None
        self.url = enc.get("url", "") if enc is not None else ""
        self.length = enc.get("length", "") if enc is not None else ""
        self.ed = enc.get(S + "edSignature", "") if enc is not None else ""
        self.dsa = enc.get(S + "dsaSignature", "") if enc is not None else ""

    def label(self):
        return "item %s (build %s)" % (self.short or "?", self.build or "?")


def parse_feed(data, path):
    """Return (channel element, [Item]) or die with a precise reason."""
    try:
        root = ET.fromstring(data)
    except ET.ParseError as e:
        die("%s is not well-formed XML: %s" % (path, e))
    if root.tag != "rss":
        die("%s: root element is <%s>, expected <rss>" % (path, root.tag))
    channel = root.find("channel")
    if channel is None:
        die("%s: no <channel> element" % path)
    for el in root.iter():
        for name in [el.tag] + list(el.attrib):
            if name.startswith("{") and "sparkle" in name and not name.startswith(S):
                die("%s: %s uses a sparkle namespace other than %s" % (path, name, SPARKLE_NS))
    return channel, [Item(el) for el in channel.findall("item")]


def scan_offsets(data):
    """Byte offsets via expat: item spans directly under <channel>, the </channel> offset,
    and the prefix bound to the Sparkle namespace on <rss>."""
    p = xml.parsers.expat.ParserCreate()
    stack, starts, spans = [], [], []
    state = {"channel_end": None, "prefix": None}

    def start(name, attrs):
        if name == "rss":
            for k, v in attrs.items():
                if k.startswith("xmlns:") and v == SPARKLE_NS:
                    state["prefix"] = k[len("xmlns:"):]
        if name == "item" and stack[-1:] == ["channel"]:
            starts.append(p.CurrentByteIndex)
        stack.append(name)

    def end(name):
        stack.pop()
        idx = p.CurrentByteIndex
        if name == "item" and stack[-1:] == ["channel"]:
            s = starts.pop()
            if data[idx:idx + 2] == b"</":
                e = data.index(b">", idx) + 1
            else:   # self-closing <item/>
                e = data.index(b">", s) + 1
            spans.append((s, e))
        elif name == "channel" and state["channel_end"] is None:
            state["channel_end"] = idx

    p.StartElementHandler = start
    p.EndElementHandler = end
    p.Parse(data, True)
    return spans, state["channel_end"], state["prefix"]


def line_indent(data, offset):
    """Whitespace between the start of the line and offset ('' if other text precedes)."""
    ls = data.rfind(b"\n", 0, offset) + 1
    seg = data[ls:offset]
    return seg.decode("utf-8") if seg.strip() == b"" else ""


def md_inline(s):
    s = html.escape(s, quote=False)
    s = re.sub(r"\x60([^\x60]+)\x60", r"<code>\1</code>", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"(?<![*\w])\*([^*]+)\*(?![*\w])", r"<em>\1</em>", s)
    s = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)",
               lambda m: '<a href="%s">%s</a>' % (html.escape(html.unescape(m.group(2)), quote=True), m.group(1)), s)
    return s


def markdown_to_html(md):
    """Small, predictable Markdown subset: headings, -/*/+ and numbered lists, paragraphs,
    **bold**, *em*, inline code, [links](https://...). HTML comments are dropped."""
    md = re.sub(r"<!--.*?-->", "", md, flags=re.S)
    out, para, lst = [], [], None

    def flush():
        nonlocal para, lst
        if para:
            out.append("<p>%s</p>" % md_inline(" ".join(para)))
            para = []
        if lst:
            out.append("</%s>" % lst)
            lst = None

    for raw in md.splitlines():
        line = raw.strip()
        if not line:
            flush()
            continue
        m = re.match(r"^(#{1,6})\s+(.*)$", line)
        if m:
            flush()
            out.append("<h%d>%s</h%d>" % (len(m.group(1)), md_inline(m.group(2)), len(m.group(1))))
            continue
        m = re.match(r"^(?:[-*+]|(\d+)[.)])\s+(.*)$", line)
        if m:
            kind = "ol" if m.group(1) else "ul"
            if para:
                out.append("<p>%s</p>" % md_inline(" ".join(para)))
                para = []
            if lst != kind:
                if lst:
                    out.append("</%s>" % lst)
                out.append("<%s>" % kind)
                lst = kind
            out.append("<li>%s</li>" % md_inline(m.group(2)))
            continue
        if lst:
            out.append("</%s>" % lst)
            lst = None
        para.append(line)
    flush()
    return "\n".join(out)


def load_notes(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            raw = f.read()
    except OSError as e:
        die("cannot read notes file: %s" % e)
    low = path.lower()
    if low.endswith((".md", ".markdown")):
        body = markdown_to_html(raw)
    elif low.endswith((".html", ".htm")):
        body = re.sub(r"<!--.*?-->", "", raw, flags=re.S).strip()
    else:
        die("notes file must be .md/.markdown or .html/.htm: %s" % path)
    if not re.sub(r"<[^>]+>", "", body).strip():
        die("notes file %s is empty after removing comments; an item without notes can hang "
            "the Sparkle update window when SUShowReleaseNotes is on" % path)
    return body


def validate_signature(sig):
    try:
        raw = base64.b64decode(sig, validate=True)
    except (binascii.Error, ValueError):
        return False
    return len(raw) == 64


def check_items(items, errors, warnings):
    seen = {}
    for it in items:
        lab = it.label()
        if not it.build:
            errors.append("%s: no sparkle:version (element or enclosure attribute)" % lab)
        elif it.build in seen:
            errors.append("duplicate sparkle:version %s" % it.build)
        else:
            seen[it.build] = it
        if not it.short:
            warnings.append("%s: no sparkle:shortVersionString; users see the build number" % lab)
        if it.channel == "stable":
            errors.append("%s: sparkle:channel 'stable' hides the item from default updaters; "
                          "omit the channel for regular releases" % lab)
        if it.informational and it.enclosure is None:
            continue
        if it.enclosure is None:
            errors.append("%s: no <enclosure>" % lab)
            continue
        if not it.url.startswith("https://"):
            errors.append("%s: enclosure url is not https: %r" % (lab, it.url))
        if not it.length.isdigit() or int(it.length) <= 0:
            errors.append("%s: enclosure length %r is not a positive integer" % (lab, it.length))
        if not it.ed:
            errors.append("%s: no sparkle:edSignature%s" % (lab, " (dsaSignature only; DSA is not "
                          "accepted by Sparkle 2)" if it.dsa else ""))
        elif not validate_signature(it.ed):
            errors.append("%s: sparkle:edSignature is not base64 of 64 bytes" % lab)
        if it.pubdate:
            try:
                if email.utils.parsedate_to_datetime(it.pubdate) is None:
                    raise ValueError
            except (TypeError, ValueError):
                errors.append("%s: pubDate %r is not RFC 822 (generate it with LC_ALL=C)" % (lab, it.pubdate))
        else:
            warnings.append("%s: no pubDate" % lab)
        if not it.min_os:
            warnings.append("%s: no sparkle:minimumSystemVersion" % lab)
        if not it.has_notes:
            warnings.append("%s: no <description> or sparkle:releaseNotesLink" % lab)


def read_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError as e:
        die("cannot read %s: %s" % (path, e))


def cmd_max_build(a):
    _, items = parse_feed(read_bytes(a.appcast), a.appcast)
    builds = [it.build for it in items if it.build]
    print(max(builds, key=build_key) if builds else "0")


def cmd_check(a):
    _, items = parse_feed(read_bytes(a.appcast), a.appcast)
    errors, warnings = [], []
    check_items(items, errors, warnings)
    if a.build:
        match = [it for it in items if it.build == a.build]
        if not match:
            errors.append("no item with sparkle:version %s" % a.build)
        else:
            it = match[0]
            for name, want, got in (("url", a.url, it.url), ("length", a.length, it.length),
                                    ("edSignature", a.signature, it.ed)):
                if want is not None and want != got:
                    errors.append("build %s: %s is %r, expected %r" % (a.build, name, got, want))
    for w in warnings:
        warn(w)
    for e in errors:
        print("appcast.py: FAIL: " + e, file=sys.stderr)
    if errors:
        sys.exit(1)
    info("%s: %d item(s), valid" % (a.appcast, len(items)))
    print(a.appcast)


SKELETON = (b'<?xml version="1.0" encoding="utf-8"?>\n'
            b'<rss version="2.0" xmlns:sparkle="' + SPARKLE_NS.encode() + b'">\n'
            b'  <channel>\n'
            b'    <title>Updates</title>\n'
            b'  </channel>\n'
            b'</rss>\n')


def cmd_insert(a):
    if not VERSION_RE.match(a.version):
        die("--version %r: use at most three period-separated integers, e.g. 1.4.0" % a.version)
    if not BUILD_RE.match(a.build):
        die("--build %r: use an integer (or dotted integers), e.g. 42" % a.build)
    if not a.url.startswith("https://"):
        die("--url must be https: %s" % a.url)
    if not a.length.isdigit() or int(a.length) <= 0:
        die("--length must be a positive integer byte count: %r" % a.length)
    if not validate_signature(a.signature):
        die("--signature is not an EdDSA signature (base64 of 64 bytes)")
    if a.min_os and not VERSION_RE.match(a.min_os):
        die("--min-os %r is not a macOS version like 14.0" % a.min_os)
    if a.channel is not None:
        if a.channel == "stable" or not CHANNEL_RE.match(a.channel):
            die("--channel %r: channels are for prereleases only; an item with any channel, "
                "including 'stable', is skipped by default updaters. Omit --channel for a "
                "regular release" % a.channel)
    if not a.min_os:
        warn("no --min-os: users on older macOS would be offered an update they cannot launch")
    notes = load_notes(a.notes_file) if a.notes_file else None
    if notes is None:
        warn("no --notes-file: the update window shows no release notes")

    if os.path.exists(a.appcast):
        data = read_bytes(a.appcast)
    else:
        info("%s does not exist; creating a new feed" % a.appcast)
        data = SKELETON
    _, items = parse_feed(data, a.appcast)
    spans, channel_end, prefix = scan_offsets(data)
    if prefix is None:
        die("%s: <rss> does not declare xmlns:<prefix>=\"%s\"" % (a.appcast, SPARKLE_NS))
    if len(spans) != len(items):
        die("internal: expat found %d items, ElementTree %d" % (len(spans), len(items)))

    same = [i for i, it in enumerate(items) if it.build == a.build]
    if len(same) > 1:
        die("build %s appears %d times in the feed" % (a.build, len(same)))
    if same and items[same[0]].short and items[same[0]].short != a.version:
        die("build %s is already published as version %s" % (a.build, items[same[0]].short))
    if not same:
        newer = [it.build for it in items if it.build and build_key(it.build) >= build_key(a.build)]
        if newer:
            die("build %s is not greater than published build(s) %s; Sparkle compares "
                "CFBundleVersion, so users would never be offered it" % (a.build, ", ".join(newer)))
        dup_short = [it.build for it in items if it.short == a.version]
        if dup_short:
            warn("version %s is already in the feed with build(s) %s" % (a.version, ", ".join(dup_short)))

    # Indentation: copy the feed's own.
    if spans:
        ind = line_indent(data, spans[0][0])
        first_child = re.search(rb"<item[^>]*>\s*?\n([ \t]*)<", data[spans[0][0]:spans[0][1]])
        child = first_child.group(1).decode("utf-8") if first_child else ind + "  "
    else:
        ch = line_indent(data, channel_end)
        ind, child = ch + "  ", ch + "    "

    p = prefix + ":"
    esc = lambda s: html.escape(s, quote=True)
    # A re-run replaces its own item; the release date stays the original one.
    pubdate = items[same[0]].pubdate if same and items[same[0]].pubdate else email.utils.formatdate(usegmt=True)
    lines = ["<item>",
             "%s<title>Version %s</title>" % (child, esc(a.version)),
             "%s<pubDate>%s</pubDate>" % (child, esc(pubdate)),
             "%s<%sversion>%s</%sversion>" % (child, p, esc(a.build), p),
             "%s<%sshortVersionString>%s</%sshortVersionString>" % (child, p, esc(a.version), p)]
    if a.min_os:
        lines.append("%s<%sminimumSystemVersion>%s</%sminimumSystemVersion>" % (child, p, esc(a.min_os), p))
    if a.channel:
        lines.append("%s<%schannel>%s</%schannel>" % (child, p, esc(a.channel), p))
    if notes is not None:
        lines.append("%s<description><![CDATA[%s]]></description>"
                     % (child, notes.replace("]]>", "]]]]><![CDATA[>")))
    lines.append('%s<enclosure url="%s" length="%s" type="application/octet-stream" %sedSignature="%s"/>'
                 % (child, esc(a.url), a.length, p, esc(a.signature)))
    lines.append(ind + "</item>")
    item = "\n".join(lines).encode("utf-8")

    if same:
        s, e = spans[same[0]]
        new = data[:s] + item + data[e:]
        info("replacing the existing item for build %s" % a.build)
    elif spans:
        s = spans[0][0]
        new = data[:s] + item + b"\n" + ind.encode("utf-8") + data[s:]
    else:
        ls = data.rfind(b"\n", 0, channel_end) + 1
        if data[ls:channel_end].strip() == b"":      # </channel> starts its own line
            new = data[:ls] + ind.encode("utf-8") + item + b"\n" + data[ls:]
        else:
            new = data[:channel_end] + item + data[channel_end:]

    # Validate the result before it replaces anything.
    _, new_items = parse_feed(new, a.appcast + " (result)")
    errors, warnings = [], []
    check_items(new_items, errors, warnings)
    mine = [it for it in new_items if it.build == a.build]
    if len(mine) != 1 or mine[0].url != a.url or mine[0].length != a.length or mine[0].ed != a.signature:
        errors.append("the inserted item does not read back with the given url/length/signature")
    for e in errors:
        print("appcast.py: FAIL: " + e, file=sys.stderr)
    if errors:
        die("result is invalid; %s left unchanged" % a.appcast)

    d = os.path.dirname(os.path.abspath(a.appcast))
    fd, tmp = tempfile.mkstemp(prefix=".appcast.", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(new)
        if os.path.exists(a.appcast):
            os.chmod(tmp, os.stat(a.appcast).st_mode & 0o7777)
        else:
            os.chmod(tmp, 0o644)
        os.replace(tmp, a.appcast)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    info("%s: build %s (%s) -> %s" % (a.appcast, a.build, a.version, a.url))
    print(a.appcast)


def main(argv):
    ap = argparse.ArgumentParser(prog="appcast.py", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", metavar="{insert,max-build,check}")
    sub.required = True

    pi = sub.add_parser("insert", help="insert (or idempotently replace) one release item")
    pi.add_argument("--appcast", required=True, help="feed file; created if missing")
    pi.add_argument("--version", required=True, help="CFBundleShortVersionString, e.g. 1.4.0")
    pi.add_argument("--build", required=True, help="CFBundleVersion; must exceed every published build")
    pi.add_argument("--url", required=True, help="https enclosure URL of the exact published file")
    pi.add_argument("--signature", required=True, help="sparkle:edSignature from sign_update")
    pi.add_argument("--length", required=True, help="byte length of the published file")
    pi.add_argument("--notes-file", help="release notes (.md converted to HTML, or .html)")
    pi.add_argument("--min-os", help="LSMinimumSystemVersion read from the built app")
    pi.add_argument("--channel", help="prerelease channel name, e.g. beta (never 'stable')")
    pi.set_defaults(fn=cmd_insert)

    pm = sub.add_parser("max-build", help="print the highest sparkle:version (0 if no items)")
    pm.add_argument("--appcast", required=True)
    pm.set_defaults(fn=cmd_max_build)

    pc = sub.add_parser("check", help="validate a feed; optionally assert one item's fields")
    pc.add_argument("--appcast", required=True)
    pc.add_argument("--build", help="require an item with this sparkle:version")
    pc.add_argument("--url", help="with --build: expected enclosure url")
    pc.add_argument("--length", help="with --build: expected enclosure length")
    pc.add_argument("--signature", help="with --build: expected sparkle:edSignature")
    pc.set_defaults(fn=cmd_check)

    a = ap.parse_args(argv)
    if a.cmd == "check" and not a.build and (a.url or a.length or a.signature):
        die("--url/--length/--signature need --build")
    a.fn(a)


if __name__ == "__main__":
    main(sys.argv[1:])
