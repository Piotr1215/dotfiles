#!/usr/bin/env python3
# PROJECT: text-rewrite
# Formatted text for __text_rewrite.sh: is a copied HTML fragment formatted at
# all, and how does it go to a filter and come back with nothing lost.
#
#   formatted HTML             exit 0 when it carries formatting a plain paste would drop
#   pack HTML OUT KEEP         OUT gets the fragment, with each image as a numbered
#                              placeholder; KEEP remembers the real ones
#   unpack HTML KEEP OUT       puts the images back; exit 1 unless each is there once
import json
import re
import sys

# Tags and inline styles that mean formatting. The wrappers every browser puts
# around a copy (meta, div, p, span, br) do not.
TAGS = r"<(?:a|b|strong|i|em|u|s|del|strike|code|pre|ul|ol|li|h[1-6]|table|img|blockquote|sub|sup|mark)\b"
STYLES = r"font-weight:\s*(?:bold|[6-9]00)|font-style:\s*italic|text-decoration[\w-]*:\s*(?:underline|line-through)"


def read(path):
    data = open(path, "rb").read()
    # Firefox offers text/html as UTF-16.
    for bom, codec in ((b"\xff\xfe", "utf-16"), (b"\xfe\xff", "utf-16")):
        if data.startswith(bom):
            return data.decode(codec)
    return data.decode("utf-8", "surrogateescape")


def write(path, text):
    open(path, "w", newline="", encoding="utf-8", errors="surrogateescape").write(text)


def fragment(html):
    """What was selected: between the fragment markers, else without the document around it."""
    found = re.search(r"<!--StartFragment-->(.*)<!--EndFragment-->", html, re.S)
    if found:
        return found.group(1)
    html = re.sub(r"(?is)^.*<body[^>]*>|</body>.*$", "", html)
    return re.sub(r"(?i)<meta[^>]*>", "", html).strip("\n\x00")


def main(command, *paths):
    html = read(paths[0])
    if command == "formatted":
        body = fragment(html)
        return 0 if re.search(TAGS, body, re.I) or re.search(STYLES, body, re.I) else 1
    if command == "pack":
        kept = []

        def keep(match):
            kept.append(match.group())
            return f'<img data-keep="{len(kept)}">'

        write(paths[1], re.sub(r"(?i)<img\b[^>]*>", keep, fragment(html)))
        write(paths[2], json.dumps(kept))
        return 0
    if command == "unpack":
        kept = json.loads(read(paths[1]))
        for number, image in enumerate(kept, 1):
            mark = re.compile(rf'<img data-keep="{number}"\s*/?>')
            if len(mark.findall(html)) != 1:
                return 1
            html = mark.sub(lambda _m: image, html)
        write(paths[2], html)
        return 0
    return 2


sys.exit(main(*sys.argv[1:]))
