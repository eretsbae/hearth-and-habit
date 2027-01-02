#!/usr/bin/env python3
"""Check the HTML that is really published: posts, topic pages, related links.

publish_stage.content_issues looks at the Markdown source, and on 2026-12-31 two
reviews got a javascript: link past it (a reference definition inside a list
item) and a </script> through an FAQ answer. So this check renders the post with
the publisher's own code and compares the result with allow-lists of tags,
attributes and addresses. What is not on a list is refused.

The check is worth nothing if the publisher's Markdown reads the text differently
from ours: on 2026-12-31 a third review hid a link that 3.10 took for an abbreviation
and 3.11 for a link. So requirements.txt pins one version, any other version is
refused, and blogger_publish.py and blogger_pages.py run this same check on the HTML
they are about to send, in the process that sends it.

check_post.py runs it as a separate process with a time limit, because the
Markdown library needs minutes for some short hostile texts.

Usage:
    python generator/post_html.py <slug>      (prints a JSON list of problems)
"""

from __future__ import annotations

import html
import json
import re
import sys
import unicodedata

import markdown

import blogger_publish as bp
import check_post
import generate_post as gp
from build_site import MD_EXTENSIONS, parse_frontmatter

# Exactly what the renderer writes. A "<" that is not part of such a tag is refused,
# so there is no second HTML parser that could read the text differently from a browser.
TAG_RE = re.compile(r'<(/?)([a-z][a-z0-9]*)((?: [a-z][a-z-]*="[^"<>]*")*) ?/?>')
ATTR_RE = re.compile(r' ([a-z][a-z-]*)="([^"<>]*)"')
# No port, no user:password@, no IP address: the last label of the host is letters.
WEB_RE = re.compile(r"https?://(?:[a-z0-9_-]{1,63}\.){1,8}[a-z]{2,24}(?:[/?#][^\s\\<>\"]*)?", re.I)
IMAGE_RE = re.compile(r"/images/[a-z0-9][a-z0-9-]*\.(?:svg|jpg|jpeg|png|webp)")
MARKUP_RE = re.compile(r"<\s*[A-Za-z/!?]")
NEST_RE = re.compile(r"<(/?)(?:blockquote|ul|ol|dl)>")
MAX_NESTING = 5  # the deepest of the 103 posts so far has 1
LD_START, LD_END = '<script type="application/ld+json">', "</script>\n"

ID = {"id": re.compile(r"[a-z0-9_-]*")}
CELL = {"style": re.compile(r"text-align: (?:left|right|center);")}
PLAIN = ("p strong em ul ol li blockquote table thead tbody tr br hr code pre dl dt dd").split()
BODY_TAGS = {**{t: {} for t in PLAIN}, **{f"h{n}": ID for n in range(1, 7)}, "th": CELL, "td": CELL,
             "a": {"href": WEB_RE}, "img": {"src": IMAGE_RE, "alt": re.compile(r"[^<>]*")}}

# The publisher's templates add styles and link attributes. No parentheses, quotes or
# backslashes, so a style cannot load anything.
STYLE = {"style": re.compile(r"[a-z0-9:;#%. -]*")}
PAGE_TAGS = {**{t: {**attrs, **STYLE} for t, attrs in BODY_TAGS.items()}, "div": STYLE}
PAGE_TAGS["a"] |= {"rel": re.compile(r"[a-z ]*"), "target": re.compile("_blank")}
# The hand-written pages in content/pages also link to each other (/contact/) and to a mailbox.
STATIC_TAGS = {**PAGE_TAGS, "a": {**PAGE_TAGS["a"], "href": re.compile(
    rf"{WEB_RE.pattern}|/[a-z0-9-]+/?|mailto:[a-z0-9._-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)+", re.I)}}

# The one place that says which Markdown version the posts are checked and published with.
PIN_RE = re.compile(r"^markdown[ \t]*==[ \t]*([0-9][0-9.]*)[ \t]*(?:#.*)?$", re.I | re.M)


def version_issues() -> list[str]:
    """Two Markdown versions can turn the same text into different HTML."""
    try:
        pins = PIN_RE.findall((gp.ROOT / "requirements.txt").read_text(encoding="utf-8"))
    except OSError:
        pins = []
    if len(pins) != 1:
        return ["requirements.txt does not pin Markdown to one exact version (Markdown==x.y.z)"]
    if markdown.__version__ != pins[0]:
        return [f"Markdown {markdown.__version__} is installed but requirements.txt pins {pins[0]}, so this check "
                "would not see what gets published; run: pip install -r requirements.txt"]
    return []


def tag_issues(where: str, text: str, tags: dict) -> tuple[list[str], dict[str, set[str]], str]:
    """(problems, {"href": addresses, "src": addresses}, the text without its tags)"""
    issues, found = [], {"href": set(), "src": set()}

    def visit(m: re.Match) -> str:
        name = m.group(2)
        if name not in tags:
            issues.append(f"{where}: <{name[:20]}> is not allowed")
            return " "
        for key, raw in ATTR_RE.findall(m.group(3)):
            value = html.unescape(raw)
            rule = tags[name].get(key)
            if rule is None:
                issues.append(f"{where}: attribute {key[:20]} on <{name}> is not allowed")
            elif not rule.fullmatch(value) or any(unicodedata.category(ch) in ("Cc", "Cf") for ch in value):
                issues.append(f"{where}: <{name}> has a {key} that is not allowed: {value[:100]!r}")
            if key in found:
                found[key].add(value)
        return " "

    rest = TAG_RE.sub(visit, text)
    if "<" in rest:
        at = rest.index("<")
        issues.append(f"{where}: unexpected markup: {rest[at:at + 60]!r}")
    return issues, found, rest


def body_issues(body: str) -> list[str]:
    """The article text, rendered with the settings the publisher uses."""
    md = markdown.Markdown(extensions=MD_EXTENSIONS)
    rendered = md.convert(body)
    issues, found, rest = tag_issues("post body", rendered, BODY_TAGS)
    # At some 280 levels Markdown quietly stops reading quotes, and the exact level depends
    # on the caller: the publisher could then see a link here where this check saw text.
    depth = deepest = 0
    for closing in NEST_RE.findall(rendered):
        depth += -1 if closing else 1
        deepest = max(deepest, depth)
    if deepest > MAX_NESTING:
        issues.append(f"post body: quotes or lists nested {deepest} deep (at most {MAX_NESTING})")
    if md.references:
        issues.append("post body: a reference-style link definition ([name]: address); every link must be "
                      f"[text](https://...): {', '.join(sorted(md.references))[:100]!r}")
    # The source check and the image check read the inline form only. An address that
    # reaches the page any other way was never compared with the dossier.
    for key, seen in (("href", gp.MD_LINK_RE.findall(body)),
                      ("src", [f"/images/{name}" for name in check_post.IMG_RE.findall(body)])):
        hidden = found[key] - {html.unescape(url) for url in seen}
        if hidden:
            issues.append(f"post body: an address that is not written as an inline link or image: {sorted(hidden)[0][:100]!r}")
    # Character references are resolved now: &#8203; or https&#58;//
    text = html.unescape(rest)
    if re.search(r"://", text) or any(unicodedata.category(ch) in ("Cc", "Cf", "Co", "Cn") and ch not in "\n\t" for ch in text):
        issues.append("post body: a web address or an invisible character written as a character reference (&#...;)")
    return issues


def strings(value) -> list[str]:
    if isinstance(value, dict):
        value = list(value.values())
    if isinstance(value, list):
        return [s for v in value for s in strings(v)]
    return [value] if isinstance(value, str) else []


def local_images(cfg: dict, page: str) -> str:
    """The publisher's own image addresses, back to the /images/... form the allow-list knows."""
    prefix = bp.raw_asset_url(cfg, "content/images/").removesuffix("images/").rstrip("/")
    return page.replace(f' src="{prefix}/images/', ' src="/images/')


def page_issues(cfg: dict, page: str) -> list[str]:
    """Everything the publisher sends to the blog: structured data, hero, body, footer, related links."""
    if not page.startswith(LD_START) or LD_END not in page:
        return ["published page: the structured data block is missing"]
    data, page = page[len(LD_START):].split(LD_END, 1)
    issues = []
    if re.search(r"[<>&]", data):
        issues.append("published page: the structured data contains an unescaped < > or &")
    for text in strings(json.loads(data)):
        m = MARKUP_RE.search(text)
        if m:
            issues.append("published page: text turns into markup once its formatting is removed (title, description "
                          f"or FAQ answer): {text[m.start():m.start() + 60]!r}")
    return issues + related_issues(local_images(cfg, page), "published page")


def related_issues(block: str, where: str = "related links") -> list[str]:
    """The "Keep reading" block, which is also written into posts that are already live."""
    for mark in (bp.RELATED_START, bp.RELATED_END):
        block = block.replace(mark, "", 1)
    return tag_issues(where, block, PAGE_TAGS)[0]


def static_page_issues(cfg: dict, page: str) -> list[str]:
    """One of content/pages as it is sent, with the list of posts in the topic."""
    return version_issues() or tag_issues("page", local_images(cfg, page), STATIC_TAGS)[0]


def publish_issues(cfg: dict, body: str, page: str) -> list[str]:
    """body is the Markdown of a post, page the exact HTML made from it that would be sent."""
    return version_issues() or body_issues(body) or page_issues(cfg, page)


def post_issues(slug: str) -> list[str]:
    cfg, topics = gp.load_yaml(gp.SITE_CONFIG), gp.load_yaml(gp.TOPICS_CONFIG)
    fm, body = parse_frontmatter(bp.find_post_file(slug))
    page = bp.render_post_html(cfg, topics, {p["slug"]: p for p in topics["pillars"]}, fm, body, slug,
                               cfg["blogger"]["blog_url"])
    return publish_issues(cfg, body, page)


if __name__ == "__main__":
    print(json.dumps(list(dict.fromkeys(post_issues(sys.argv[1])))[:20]))
