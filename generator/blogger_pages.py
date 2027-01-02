#!/usr/bin/env python3
"""Publish the static pages in content/pages/ to Blogger as Pages.

AdSense's "low value content" review looks hard at site completeness:
a live About, Contact, Privacy Policy, and Terms page is table stakes.
These have existed in the repo since the start but were never pushed to
Blogger — this script creates them (or updates them in place on re-run,
matched by title) via the Blogger Pages API.

The pages link to each other with root-relative Markdown links such as
``[contact page](/contact/)``. Those paths were written for the old static
site; Blogger serves pages at ``/p/<slug>.html`` and 404s on ``/contact/``.
So publishing runs in two phases: first make sure every page exists and
collect the URL Blogger actually assigned it, then upload each body with
its cross-links rewritten to those real URLs. Guessing ``/p/<slug>.html``
would usually work, but Blogger derives the slug from the title and adds
suffixes on collision, so the URL the API reports is the only safe source.

Requires the same env vars as blogger_publish.py:
    GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET / GOOGLE_REFRESH_TOKEN

Usage:
    python generator/blogger_pages.py
"""

from __future__ import annotations

import html
import re
import sys
from pathlib import Path

import requests

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "generator"))

from blogger_publish import (  # noqa: E402
    API_BASE, get_access_token, get_blog_id, hero_image_tag, load_yaml, print_refused, rewrite_image_urls,
)
from build_site import parse_frontmatter, md_to_html  # noqa: E402

SITE_CONFIG = ROOT / "config" / "site.yml"
PAGES_DIR = ROOT / "content" / "pages"

# Publish order = a sensible nav order if the user adds the Pages gadget.
# The five pillar hubs (2026-10-13) are static pages with a `pillar:` key;
# load_pages() appends the pillar's live posts to each, so a reader (or a
# reviewer) can reach every article in a topic from one curated page instead
# of the raw label archive.
PAGE_FILES = [
    "about.md", "contact.md",
    "home-maintenance.md", "cleaning-organization.md", "energy-savings.md",
    "kitchen-habits.md", "yard-outdoor.md",
    "privacy-policy.md", "terms.md",
]
TOPICS_CONFIG = ROOT / "config" / "topics.yml"
POSTS_DIR = ROOT / "content" / "posts"

# Markdown link whose target is a root-relative path: ](/contact/) or ](/contact)
_ROOT_LINK = re.compile(r"\]\(/([a-z0-9-]+)/?\)")


def rewrite_page_links(markdown: str, slug_to_url: dict[str, str]) -> tuple[str, list[str]]:
    """Point root-relative links at the URLs Blogger assigned those pages.

    Returns the rewritten Markdown and the slugs it could not resolve, so a
    link to a page that is not in PAGE_FILES surfaces as a warning instead
    of quietly shipping as a 404.
    """
    unresolved: list[str] = []

    def swap(m: re.Match) -> str:
        slug = m.group(1)
        url = slug_to_url.get(slug)
        if not url:
            unresolved.append(slug)
            return m.group(0)
        return f"]({url})"

    return _ROOT_LINK.sub(swap, markdown), unresolved


def existing_pages(access_token: str, blog_id: str) -> dict[str, dict]:
    """title -> {"id", "url"} for pages already on the blog."""
    resp = requests.get(
        f"{API_BASE}/blogs/{blog_id}/pages",
        params={"fetchBodies": "false", "maxResults": 50},
        headers={"Authorization": f"Bearer {access_token}"},
        timeout=30,
    )
    resp.raise_for_status()
    return {p["title"]: {"id": p["id"], "url": p.get("url", "")}
            for p in resp.json().get("items", [])}


def pillar_post_list(pillar_slug: str) -> str:
    """HTML list of the pillar's live posts, newest first, each with its
    one-line description, read from topics.yml + content/posts frontmatter.

    Titles and descriptions come from an unattended session that worked from web
    pages, so they never pass through Markdown: until 2026-12-31 this was a Markdown
    list, and "![a](/x){: onerror=... }" in a description became a script on the page.
    Escaped HTML has five characters to get right; escaped Markdown depends on every
    extension that is switched on."""
    topics = load_yaml(TOPICS_CONFIG)["topics"]
    rows = []
    for t in topics:
        if t.get("pillar") != pillar_slug or t.get("status") != "published" or not t.get("blogger_url"):
            continue
        slug = t.get("published_slug") or ""
        matches = list(POSTS_DIR.glob(f"*-{slug}.md")) if slug else []
        title, desc, date = t["title"], "", ""
        if matches:
            fm, _ = parse_frontmatter(matches[0])
            title = fm.get("title") or title
            desc = str(fm.get("description") or "").strip()
            date = str(fm.get("date") or "")
        rows.append((date, title, t["blogger_url"], desc))
    rows.sort(reverse=True)
    if not rows:
        return ""
    items = "".join(
        f'<li><a href="{html.escape(url)}">{html.escape(str(title))}</a>'
        + (f" \u2014 {html.escape(desc)}" if desc else "") + "</li>\n"
        for _, title, url, desc in rows
    )
    return f'\n<h2 id="all-{len(rows)}-guides-in-this-topic">All {len(rows)} guides in this topic</h2>\n<ul>\n{items}</ul>'


def load_pages() -> list[dict]:
    pages = []
    for name in PAGE_FILES:
        path = PAGES_DIR / name
        if not path.exists():
            print(f"WARN: {path} missing; skipping")
            continue
        fm, body = parse_frontmatter(path)
        pages.append({"title": fm["title"], "slug": fm.get("slug") or path.stem, "body": body, "fm": fm,
                      "posts_html": pillar_post_list(fm["pillar"]) if fm.get("pillar") else ""})
    return pages


def page_html(cfg: dict, page: dict, markdown: str) -> str:
    """Hero photo (if the page frontmatter has one) + body, with /images/
    paths rewritten to raw.githubusercontent.com exactly like posts, + the
    list of the topic's posts."""
    fm = page.get("fm", {})
    hero = hero_image_tag(cfg, fm.get("hero_image", ""), fm.get("hero_alt", fm.get("title", "")),
                          fm.get("hero_credit", ""), fm.get("hero_credit_url", ""),
                          fm.get("hero_license_url", ""))
    return hero + rewrite_image_urls(cfg, md_to_html(markdown)) + page.get("posts_html", "")


def refused_pages(cfg: dict, contents: dict[str, str]) -> int:
    """How many of these pages (slug -> the exact HTML to send) must not be published."""
    import post_html  # imports blogger_publish; only needed when something is about to be sent

    return sum(print_refused(slug, post_html.static_page_issues(cfg, content)) for slug, content in contents.items())


def main() -> int:
    cfg = load_yaml(SITE_CONFIG)
    pages = load_pages()
    # All or nothing: the pages link to each other.
    first = {p["slug"]: page_html(cfg, p, p["body"]) for p in pages}
    if refused_pages(cfg, first):
        print("ERROR: nothing was published.")
        return 1

    access_token = get_access_token()
    blog_url = cfg["blogger"]["blog_url"].strip()
    blog_id = (cfg["blogger"].get("blog_id") or "").strip() or get_blog_id(access_token, blog_url)
    headers = {"Authorization": f"Bearer {access_token}", "Content-Type": "application/json"}
    pages_api = f"{API_BASE}/blogs/{blog_id}/pages"

    current = existing_pages(access_token, blog_id)

    # Phase 1: every page must exist before any body is finalized, because
    # the bodies link to each other and we need Blogger's URL for each.
    for page in pages:
        if page["title"] in current:
            continue
        resp = requests.post(
            pages_api,
            json={"title": page["title"], "content": first[page["slug"]],
                  "kind": "blogger#page"},
            headers=headers, timeout=30,
        )
        resp.raise_for_status()
        created = resp.json()
        current[page["title"]] = {"id": created["id"], "url": created.get("url", "")}
        print(f"created: {page['title']} -> {created.get('url', '')}")

    slug_to_url = {p["slug"]: current[p["title"]]["url"] for p in pages
                   if current.get(p["title"], {}).get("url")}

    # Phase 2: upload the final body for every page, cross-links resolved.
    final = {}
    for page in pages:
        markdown, unresolved = rewrite_page_links(page["body"], slug_to_url)
        for slug in unresolved:
            print(f"WARN: {page['slug']}: link to /{slug}/ has no matching page; left as-is")
        final[page["slug"]] = page_html(cfg, page, markdown)
    if refused_pages(cfg, final):
        print("ERROR: no page was updated.")
        return 1
    for page in pages:
        page_id = current[page["title"]]["id"]
        resp = requests.put(
            f"{pages_api}/{page_id}",
            json={"id": page_id, "title": page["title"], "content": final[page["slug"]],
                  "kind": "blogger#page"},
            headers=headers, timeout=30,
        )
        resp.raise_for_status()
        print(f"updated: {page['title']} -> {resp.json().get('url', '')}")

    print("\nDone. One manual step remains (2 min): Blogger -> Layout -> add the")
    print("'Pages' gadget (top nav or sidebar) and check the four pages, so")
    print("visitors and the AdSense reviewer can actually reach them.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
