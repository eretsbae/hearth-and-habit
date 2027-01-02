#!/usr/bin/env python3
"""Publish already-generated posts to Blogger via the Blogger API v3.

Scans config/topics.yml for topics with status "published" that don't yet
have a blogger_url recorded, finds their Markdown file in content/posts/,
converts it to HTML, rewrites local image paths to raw.githubusercontent.com
URLs (the post's images must already be pushed to GitHub — run this AFTER
committing and pushing content/), and creates the post on Blogger.

Requires these environment variables (GitHub Actions secrets):
    GOOGLE_CLIENT_ID
    GOOGLE_CLIENT_SECRET
    GOOGLE_REFRESH_TOKEN

Usage:
    python generator/blogger_publish.py
    python generator/blogger_publish.py --draft   # create as drafts for review
    python generator/blogger_publish.py --dry-run # render and check only, no API calls
"""

from __future__ import annotations

import argparse
import datetime
import html as html_text
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import quote, urlparse

import requests
import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "generator"))

from build_site import parse_frontmatter, md_to_html  # noqa: E402

SITE_CONFIG = ROOT / "config" / "site.yml"
TOPICS_CONFIG = ROOT / "config" / "topics.yml"
POSTS_DIR = ROOT / "content" / "posts"

TOKEN_URL = "https://oauth2.googleapis.com/token"
API_BASE = "https://www.googleapis.com/blogger/v3"


def load_yaml(path: Path) -> dict:
    with open(path, encoding="utf-8") as f:
        return yaml.safe_load(f)


def save_yaml(path: Path, data: dict) -> None:
    with open(path, "w", encoding="utf-8") as f:
        yaml.safe_dump(data, f, allow_unicode=True, sort_keys=False, width=100)


def get_access_token() -> str:
    resp = requests.post(
        TOKEN_URL,
        data={
            "client_id": os.environ["GOOGLE_CLIENT_ID"],
            "client_secret": os.environ["GOOGLE_CLIENT_SECRET"],
            "refresh_token": os.environ["GOOGLE_REFRESH_TOKEN"],
            "grant_type": "refresh_token",
        },
        timeout=30,
    )
    if not resp.ok:
        raise SystemExit(
            f"ERROR: Google token exchange failed ({resp.status_code}): {resp.text.strip()}\n"
            "If the error above says 'invalid_grant', the GOOGLE_REFRESH_TOKEN secret has\n"
            "expired or been revoked. Re-run generator/blogger_auth.py locally to mint a new\n"
            "refresh token and update the repository secret. See blogger/SETUP.md section B-5\n"
            "(publish the OAuth consent screen so tokens stop expiring after 7 days)."
        )
    return resp.json()["access_token"]


def get_blog_id(access_token: str, blog_url: str) -> str:
    resp = requests.get(
        f"{API_BASE}/blogs/byurl",
        params={"url": blog_url},
        headers={"Authorization": f"Bearer {access_token}"},
        timeout=30,
    )
    resp.raise_for_status()
    return resp.json()["id"]


def raw_asset_url(cfg: dict, relative_path: str) -> str:
    gh = cfg["github"]
    return f"https://raw.githubusercontent.com/{gh['owner']}/{gh['repo']}/{gh['branch']}/{relative_path.lstrip('/')}"


def rewrite_image_urls(cfg: dict, html: str) -> str:
    def repl(m: re.Match) -> str:
        return f'src="{raw_asset_url(cfg, "content" + m.group(1))}"'

    return re.sub(r'src="(/images/[^"]+)"', repl, html)


def hero_image_tag(cfg: dict, hero_image: str, alt: str = "", credit: str = "",
                   credit_url: str = "", license_url: str = "") -> str:
    """Hero <img>, plus an attribution caption when the hero is a licensed
    stock photo (2026-10-13: hero_credit/hero_credit_url/hero_license_url in
    the frontmatter, written by scripts/stock_photo.py). CC BY requires the
    author, source and license to stay with the image; CC0 photos keep the
    credit anyway so every photo on the site has a visible provenance."""
    if not hero_image:
        return ""
    url = raw_asset_url(cfg, "content" + hero_image)
    alt_esc = (alt or "").replace('"', "&quot;")
    img = (
        f'<img src="{url}" alt="{alt_esc}" '
        f'style="width:100%;max-width:900px;border-radius:14px;'
        f'margin:0 0 {"6px" if credit else "24px"};display:block;" />'
    )
    if not credit:
        return img + "<br/>\n"
    text = credit.replace("&", "&amp;").replace("<", "&lt;")
    if credit_url:
        text = f'<a href="{credit_url}" rel="nofollow noopener" target="_blank" style="color:inherit;">{text}</a>'
    if license_url:
        text += f' &middot; <a href="{license_url}" rel="license nofollow noopener" target="_blank" style="color:inherit;">license</a>'
    return (
        img
        + f'<p style="margin:0 0 24px;font-size:12px;color:#8a8078;">{text}</p>\n'
    )


# ── Structured data (JSON-LD) ────────────────────────────────────────────────
# FAQPage + Article schema make posts eligible for rich results in Google
# Search (expandable Q&A, article thumbnails) — same ranking, higher CTR.

FAQ_HEADING_RE = re.compile(r"^##\s+.*\b(faq|frequently asked|common questions)\b", re.I)


def parse_faq(md_body: str) -> list[tuple[str, str]]:
    """Extract (question, answer) pairs from a '## FAQ'-style section where
    each question is an H3. Answers are the plain text until the next heading."""
    lines = md_body.splitlines()
    pairs: list[tuple[str, str]] = []
    in_faq = False
    question: str | None = None
    answer: list[str] = []

    def flush():
        nonlocal question, answer
        if question and answer:
            text = " ".join(l.strip() for l in answer if l.strip())
            text = re.sub(r"[*_`]|\[([^\]]*)\]\([^)]*\)", lambda m: m.group(1) or "", text)
            if text:
                pairs.append((question, text.strip()))
        question, answer = None, []

    for line in lines:
        if line.startswith("## ") and not line.startswith("### "):
            flush()
            in_faq = bool(FAQ_HEADING_RE.match(line))
            continue
        if not in_faq:
            continue
        if line.startswith("### "):
            flush()
            question = line[4:].strip().rstrip("?") + "?"
        elif question is not None:
            answer.append(line)
    flush()
    return pairs


def json_ld_block(cfg: dict, fm: dict, hero_url: str, page_url: str, faq_pairs: list) -> str:
    graph: list[dict] = [
        {
            "@type": "Article",
            "headline": fm.get("title", ""),
            "description": fm.get("description", ""),
            "datePublished": str(fm.get("date", "")),
            "dateModified": str(fm.get("updated") or fm.get("date", "")),
            "image": [hero_url] if hero_url else [],
            "author": {"@type": "Organization", "name": cfg.get("site_name", "Hearth & Habit")},
            "publisher": {"@type": "Organization", "name": cfg.get("site_name", "Hearth & Habit")},
            **({"mainEntityOfPage": page_url} if page_url else {}),
        }
    ]
    if len(faq_pairs) >= 2:
        graph.append(
            {
                "@type": "FAQPage",
                "mainEntity": [
                    {
                        "@type": "Question",
                        "name": q,
                        "acceptedAnswer": {"@type": "Answer", "text": a},
                    }
                    for q, a in faq_pairs
                ],
            }
        )
    data = {"@context": "https://schema.org", "@graph": graph}
    text = json.dumps(data, ensure_ascii=False)
    # A "</script>" inside a string would end the block. These three characters occur
    # only inside JSON strings, where \u003c reads back as the same character.
    for ch in "<>&":
        text = text.replace(ch, f"\\u{ord(ch):04x}")
    return f'<script type="application/ld+json">{text}</script>\n'


def pillar_label_url(blog_url: str, pillar_name: str) -> str:
    return f"{blog_url.rstrip('/')}/search/label/{quote(pillar_name)}"


# Sentinels around the related-posts block so later runs can find and replace
# it in already-published posts (bidirectional linking: old posts learn about
# new ones instead of only new -> old).
RELATED_START = "<!-- hh:related -->"
RELATED_END = "<!-- /hh:related -->"
# The first publish batch (before sentinels existed) appended the block bare;
# it was always the last thing in the post, so replace from this marker on.
LEGACY_RELATED_MARKER = '<hr style="margin:40px 0 24px;border:none;border-top:1px solid #e4c7b2;" />'


_POST_INDEX: dict[str, dict] | None = None


def post_index() -> dict[str, dict]:
    """slug -> {"tags": set, "date": str, "title": str} from content/posts
    frontmatter. Cached: related-link scoring runs once per live post."""
    global _POST_INDEX
    if _POST_INDEX is None:
        _POST_INDEX = {}
        for path in POSTS_DIR.glob("*.md"):
            try:
                fm, _ = parse_frontmatter(path)
            except ValueError:
                continue
            slug = fm.get("slug") or path.stem[11:]
            _POST_INDEX[slug] = {
                "tags": {str(t).lower() for t in fm.get("tags") or []},
                "date": str(fm.get("date", "")),
                "title": fm.get("title", ""),
            }
    return _POST_INDEX


def related_candidates(topics_data: dict, pillar_slug: str | None, current_slug: str | None,
                       limit: int = 3) -> list[dict]:
    """Rank live posts by relatedness to the current one: shared tags weigh
    most, same pillar breaks ties, newer posts break the rest.

    The old rule took the first N same-pillar topics in topics.yml order, so
    every post in a pillar linked to the same three oldest posts and the
    other ~45 posts never received a "Keep reading" link at all.
    """
    index = post_index()
    mine = index.get(current_slug or "", {}).get("tags", set())
    scored = []
    for t in topics_data.get("topics", []):
        slug = t.get("published_slug")
        if not t.get("blogger_url") or slug == current_slug or t.get("status") != "published":
            continue
        meta = index.get(slug, {})
        shared = len(mine & meta.get("tags", set()))
        same_pillar = t.get("pillar") == pillar_slug
        if not shared and not same_pillar:
            continue
        scored.append((shared * 2 + (1 if same_pillar else 0), meta.get("date", ""), t))
    scored.sort(key=lambda s: (s[0], s[1]), reverse=True)
    return [t for _, _, t in scored[:limit]]


def related_posts_html(
    topics_data: dict, pillar: dict, current_slug: str | None, blog_url: str, limit: int = 3
) -> str:
    """Internal links to the most related live posts, plus a link to the
    pillar's Blogger label archive. More pages/session and stronger
    topical-authority signal than a standalone post with no outbound links
    to the rest of the site.
    """
    if not pillar:
        return ""
    siblings = related_candidates(topics_data, pillar.get("slug"), current_slug, limit)
    index = post_index()
    items = "".join(
        f'<li style="margin:0 0 6px;"><a href="{t["blogger_url"]}">'
        f'{html_text.escape(str(index.get(t.get("published_slug"), {}).get("title") or t["title"]), quote=False)}</a></li>'
        for t in siblings
    )
    hub_link = ""
    if blog_url:
        hub_url = pillar_label_url(blog_url, pillar.get("name", ""))
        hub_link = (
            f'<p style="margin:0 0 24px;"><a href="{hub_url}">'
            f'Browse all {pillar.get("name", "")} posts &rarr;</a></p>'
        )
    if not items and not hub_link:
        return ""
    section = '<hr style="margin:40px 0 24px;border:none;border-top:1px solid #e4c7b2;" />\n'
    if items:
        section += (
            f'<div style="margin:0 0 8px;font-weight:600;color:#2e2a24;">Keep reading</div>\n'
            f'<ul style="margin:0 0 16px;padding-left:20px;">{items}</ul>\n'
        )
    section += hub_link
    return f"{RELATED_START}\n{section}{RELATED_END}"


def replace_related_block(content: str, new_block: str) -> str:
    """Swap the related-posts block inside existing post HTML (sentinel-aware,
    with a fallback for the pre-sentinel format); append if absent."""
    start = content.find(RELATED_START)
    if start != -1:
        end = content.find(RELATED_END)
        tail = content[end + len(RELATED_END):] if end != -1 else ""
        return content[:start] + new_block + tail
    legacy = content.rfind(LEGACY_RELATED_MARKER)
    if legacy != -1:
        return content[:legacy] + new_block
    return content + "\n" + new_block


def print_refused(name: str, issues: list[str]) -> bool:
    """Say why something is not sent to the blog. True if it is refused."""
    if issues:
        print(f"REFUSED: {name} is not published")
        for issue in list(dict.fromkeys(issues))[:20]:
            print(f"  - {issue}")
    return bool(issues)


def refused_post(cfg: dict, fm: dict, body: str, page: str) -> bool:
    """The last gate, on the exact HTML that would be sent and in the environment that
    sends it. What passed the checks when the post was written may render differently here."""
    import post_html  # imports this module

    return print_refused(str(fm.get("slug")), post_html.publish_issues(cfg, body, page))


def blogger_post_path(blogger_url: str) -> str:
    return urlparse(blogger_url).path


def refresh_related_on_published(
    access_token: str, blog_id: str, blog_url: str, topics_data: dict,
    pillar_by_slug: dict, touched_pillars: set[str], skip_slugs: set[str],
) -> int:
    """After new posts go live, rewrite the related-posts block of the other
    live posts in the same pillars so old posts link forward to new ones.
    Returns how many blocks the HTML check refused; those posts stay as they are."""
    import post_html  # imports this module

    refused = 0
    headers = {"Authorization": f"Bearer {access_token}", "Content-Type": "application/json"}
    for topic in topics_data.get("topics", []):
        if (
            topic.get("pillar") not in touched_pillars
            or not topic.get("blogger_url")
            or topic.get("published_slug") in skip_slugs
        ):
            continue
        try:
            post_id = topic.get("blogger_post_id")
            if not post_id:
                resp = requests.get(
                    f"{API_BASE}/blogs/{blog_id}/posts/bypath",
                    params={"path": blogger_post_path(topic["blogger_url"])},
                    headers=headers,
                    timeout=30,
                )
                if not resp.ok:
                    print(f"WARN: could not resolve post id for '{topic['title']}'; skipping refresh")
                    continue
                post_id = resp.json()["id"]
                topic["blogger_post_id"] = post_id

            resp = requests.get(f"{API_BASE}/blogs/{blog_id}/posts/{post_id}", headers=headers, timeout=30)
            if not resp.ok:
                print(f"WARN: could not fetch post {post_id} for '{topic['title']}'; skipping refresh")
                continue
            content = resp.json().get("content", "")

            pillar = pillar_by_slug.get(topic["pillar"], {})
            block = related_posts_html(topics_data, pillar, topic.get("published_slug"), blog_url)
            if not block:
                continue
            if print_refused(f"related links on '{topic['title']}'", post_html.related_issues(block)):
                refused += 1
                continue
            updated = replace_related_block(content, block)
            if updated == content:
                continue
            resp = requests.patch(
                f"{API_BASE}/blogs/{blog_id}/posts/{post_id}",
                json={"content": updated},
                headers=headers,
                timeout=30,
            )
            if resp.ok:
                print(f"  refreshed related links on: {topic['title']}")
            else:
                print(f"WARN: failed to refresh '{topic['title']}' ({resp.status_code}): {resp.text[:200]}")
        except requests.exceptions.RequestException as e:
            # A single transient network error (timeout, connection reset,
            # etc.) shouldn't stop the other posts in this pass from being
            # refreshed — skip and keep going.
            print(f"WARN: network error refreshing '{topic['title']}', skipping ({e})")
    return refused


def find_post_file(slug: str) -> Path | None:
    matches = list(POSTS_DIR.glob(f"*-{slug}.md"))
    return matches[0] if matches else None


def editorial_footer(cfg: dict, fm: dict) -> str:
    """Byline block at the END of the post: who is accountable for the page
    and when it was last reviewed.

    Until 2026-10-13 the "Last reviewed" line sat at the top of the body, so
    it became the first words of every homepage card, og:description and
    search snippet on all 71 posts ("Last reviewed October 11, 2026 ...") and
    read as a mass edit. The site also showed no named editor anywhere. The
    reviewed date still matches dateModified in the JSON-LD."""
    author = str(cfg.get("author") or "").strip()
    parts = []
    if author:
        parts.append(f"Researched and written with AI for {cfg.get('site_name', 'Hearth & Habit')}, run by <strong>{author}</strong>")
    updated = fm.get("updated")
    if updated:
        try:
            d = datetime.date.fromisoformat(str(updated))
            parts.append(f'Last updated {d.strftime("%B")} {d.day}, {d.year}')
        except ValueError:
            pass
    if not parts:
        return ""
    return (
        '<p style="margin:32px 0 0;font-size:14px;color:#8a8078;">'
        + " &middot; ".join(parts)
        + "</p>\n"
    )


def render_post_html(
    cfg: dict, topics_data: dict, pillar_by_slug: dict, fm: dict, body: str,
    slug: str, blog_url: str, page_url: str = "",
) -> str:
    """The complete Blogger post body for one Markdown post. Used both when a
    post is first created and when a live post is re-synced from the repo, so
    the two paths can't drift apart."""
    html = rewrite_image_urls(cfg, md_to_html(body))
    pillar = pillar_by_slug.get(fm.get("pillar"), {})
    hero_url = raw_asset_url(cfg, "content" + fm["hero_image"]) if fm.get("hero_image") else ""
    return (
        json_ld_block(cfg, fm, hero_url, page_url, parse_faq(body))
        + hero_image_tag(cfg, fm.get("hero_image", ""), fm.get("hero_alt", fm.get("title", "")),
                         fm.get("hero_credit", ""), fm.get("hero_credit_url", ""), fm.get("hero_license_url", ""))
        + html
        + editorial_footer(cfg, fm)
        + related_posts_html(topics_data, pillar, slug, blog_url)
    )


def post_labels(fm: dict, pillar: dict) -> list[str]:
    labels = list(dict.fromkeys([pillar.get("name", "")] + fm.get("tags", [])))[:20]
    return [l for l in labels if l]


def changed_post_slugs(since_ref: str) -> set[str]:
    """Slugs of posts whose Markdown changed between since_ref and HEAD."""
    out = subprocess.run(
        ["git", "diff", "--name-only", since_ref, "HEAD", "--", "content/posts"],
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return {Path(line).stem[11:] for line in out.split() if line.endswith(".md")}


def sync_live_posts(cfg: dict, topics_data: dict, pillar_by_slug: dict,
                    only: set[str] | None, dry_run: bool = False) -> int:
    """Re-render live posts from content/posts and PATCH them on Blogger
    (title, body, labels). The repo is the source of truth: a correction
    merged into content/posts only reaches readers through this. URL and
    publish date stay the same; anything edited by hand in the Blogger
    editor is overwritten."""
    blog_url = (cfg.get("blogger") or {}).get("blog_url", "").strip()
    live = [
        t for t in topics_data["topics"]
        if t.get("status") == "published" and t.get("blogger_url")
        and (only is None or t.get("published_slug") in only)
    ]
    print(f"Syncing {len(live)} live post(s) from content/posts -> Blogger"
          + (" (dry run: render only)" if dry_run else ""))
    headers = {}
    blog_id = ""
    if not dry_run:
        access_token = get_access_token()
        blog_id = (cfg["blogger"].get("blog_id") or "").strip() or get_blog_id(access_token, blog_url)
        headers = {"Authorization": f"Bearer {access_token}", "Content-Type": "application/json"}

    failed = refused = 0
    for topic in live:
        slug = topic.get("published_slug")
        path = find_post_file(slug) if slug else None
        if not path:
            print(f"WARN: no post file for '{topic['title']}' (slug={slug}); skipping")
            continue
        fm, body = parse_frontmatter(path)
        pillar = pillar_by_slug.get(fm.get("pillar"), {})
        html = render_post_html(cfg, topics_data, pillar_by_slug, fm, body, slug, blog_url,
                                page_url=topic["blogger_url"])
        if refused_post(cfg, fm, body, html):
            refused += 1
            continue
        if dry_run:
            print(f"  would sync: {fm['title']} ({len(html)} chars) -> {topic['blogger_url']}")
            continue
        try:
            post_id = topic.get("blogger_post_id")
            if not post_id:
                resp = requests.get(
                    f"{API_BASE}/blogs/{blog_id}/posts/bypath",
                    params={"path": blogger_post_path(topic["blogger_url"])},
                    headers=headers, timeout=30,
                )
                resp.raise_for_status()
                post_id = resp.json()["id"]
            resp = requests.patch(
                f"{API_BASE}/blogs/{blog_id}/posts/{post_id}",
                json={"title": fm["title"], "content": html, "labels": post_labels(fm, pillar)},
                headers=headers, timeout=30,
            )
            resp.raise_for_status()
            print(f"  synced: {fm['title']} -> {resp.json().get('url', topic['blogger_url'])}")
        except requests.exceptions.RequestException as e:
            failed += 1
            print(f"WARN: failed to sync '{topic['title']}': {e}")
    if failed:
        print(f"{failed} post(s) failed to sync; re-run to retry (sync is idempotent).")
    if refused:
        print(f"ERROR: {refused} post(s) refused by the HTML check; the live version was left as it is.")
    return 1 if failed or refused else 0


def create_post(access_token: str, blog_id: str, title: str, html: str, labels: list[str], is_draft: bool) -> dict:
    payload = {"kind": "blogger#post", "title": title, "content": html, "labels": labels}
    resp = requests.post(
        f"{API_BASE}/blogs/{blog_id}/posts",
        params={"isDraft": "true" if is_draft else "false"},
        json=payload,
        headers={"Authorization": f"Bearer {access_token}", "Content-Type": "application/json"},
        timeout=30,
    )
    resp.raise_for_status()
    return resp.json()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--draft", action="store_true", help="Create posts as drafts instead of publishing live")
    ap.add_argument(
        "--check-auth",
        action="store_true",
        help="Only verify the Google credentials work (token exchange), then exit. "
        "Run before the Claude generation step so a dead refresh token fails the "
        "workflow before any generation cost is incurred.",
    )
    ap.add_argument(
        "--relink-all",
        action="store_true",
        help="Do not publish anything; rewrite the related-posts block on every live "
        "post so its internal links use the current blogger.blog_url. Run once "
        "after a domain change (blogspot -> custom domain) so in-content links "
        "point at the new domain directly instead of bouncing through the 301.",
    )
    ap.add_argument(
        "--sync-content",
        nargs="*",
        metavar="SLUG",
        help="Do not publish anything new; re-render live posts from content/posts and "
        "update them on Blogger (title, body, labels). No slugs = every live post.",
    )
    ap.add_argument(
        "--changed-since",
        metavar="GIT_REF",
        help="With --sync-content: only posts whose Markdown changed since this git ref.",
    )
    ap.add_argument(
        "--dry-run",
        action="store_true",
        help="Render and check what would be published (or, with --sync-content, synced), no API calls.",
    )
    args = ap.parse_args()

    if args.check_auth:
        get_access_token()
        print("Blogger credentials OK (token exchange succeeded).")
        return 0

    cfg = load_yaml(SITE_CONFIG)
    topics_data = load_yaml(TOPICS_CONFIG)
    pillar_by_slug = {p["slug"]: p for p in topics_data["pillars"]}

    if args.sync_content is not None:
        only: set[str] | None = set(args.sync_content) or None
        if args.changed_since:
            changed = changed_post_slugs(args.changed_since)
            only = changed if only is None else only & changed
            if not only:
                print(f"No post Markdown changed since {args.changed_since}; nothing to sync.")
                return 0
        return sync_live_posts(cfg, topics_data, pillar_by_slug, only, dry_run=args.dry_run)

    if args.relink_all:
        blog_url = (cfg.get("blogger") or {}).get("blog_url", "").strip()
        if not blog_url:
            print("ERROR: config/site.yml -> blogger.blog_url is not set")
            return 1
        access_token = get_access_token()
        blog_id = (cfg["blogger"].get("blog_id") or "").strip() or get_blog_id(access_token, blog_url)
        live = [t for t in topics_data["topics"] if t.get("blogger_url")]
        print(f"Relinking related-posts blocks on {len(live)} live posts -> {blog_url}")
        refused = refresh_related_on_published(
            access_token, blog_id, blog_url, topics_data,
            pillar_by_slug, set(pillar_by_slug), set(),
        )
        # Nothing new was published, so there is no publish record to
        # protect; only persist if the refresh cached a missing post id.
        save_yaml(TOPICS_CONFIG, topics_data)
        return 1 if refused else 0

    to_publish = [
        t for t in topics_data["topics"]
        if t.get("status") == "published" and not t.get("blogger_url")
    ]
    if not to_publish:
        print("Nothing pending for Blogger; all published topics are already synced.")
        return 0

    blog_url = (cfg.get("blogger") or {}).get("blog_url", "").strip()
    if not blog_url:
        print("ERROR: config/site.yml -> blogger.blog_url is not set")
        return 1

    # Render and check every pending post before the first one goes live. A non-zero exit
    # makes the workflow skip the step that commits blogger_url to topics.yml, so
    # publishing some of them and failing on another would publish the first ones again
    # on the next run.
    ready, refused = [], 0
    for topic in to_publish:
        slug = topic.get("published_slug")
        path = find_post_file(slug) if slug else None
        if not path:
            print(f"WARN: no post file found for '{topic['title']}' (slug={slug}); skipping")
            continue

        fm, body = parse_frontmatter(path)
        pillar = pillar_by_slug.get(fm.get("pillar"), {})
        full_html = render_post_html(cfg, topics_data, pillar_by_slug, fm, body, slug, blog_url)
        if refused_post(cfg, fm, body, full_html):
            refused += 1
        else:
            ready.append((topic, slug, fm, full_html, post_labels(fm, pillar)))
    if refused:
        print(f"ERROR: {refused} of {len(to_publish)} pending post(s) refused by the HTML check; nothing was published.")
        return 1
    if args.dry_run:
        for _, _, fm, full_html, _ in ready:
            print(f"  would publish: {fm['title']} ({len(full_html)} chars)")
        return 0

    access_token = get_access_token()
    blog_id = (cfg["blogger"].get("blog_id") or "").strip() or get_blog_id(access_token, blog_url)

    published_any = False
    touched_pillars: set[str] = set()
    new_slugs: set[str] = set()
    for topic, slug, fm, full_html, labels in ready:
        print(f"Publishing to Blogger: {fm['title']}")
        result = create_post(access_token, blog_id, fm["title"], full_html, labels, args.draft)
        topic["blogger_url"] = result.get("url", "")
        if result.get("id"):
            topic["blogger_post_id"] = result["id"]
        print(f"  -> {topic['blogger_url']}")
        published_any = True
        touched_pillars.add(fm.get("pillar"))
        new_slugs.add(slug)
        # Save after each post, not after the loop: if create_post raises on
        # the next topic, the ones already live must stay recorded or the
        # next run re-publishes them as duplicates. Same rule as
        # pinterest_publish.py. Normally one post per run, but a backlog
        # (e.g. after an auth outage) publishes several in one go.
        save_yaml(TOPICS_CONFIG, topics_data)

    if published_any:
        # Every post was saved as it was created (above); this is just the
        # belt to that suspenders before the best-effort related-links
        # refresh below, which is purely cosmetic and must never cost us a
        # publish record (to_publish selects on status=="published" and no
        # blogger_url, so a lost record means a duplicate next run).
        save_yaml(TOPICS_CONFIG, topics_data)
        if not args.draft:
            try:
                # Posts of one batch were rendered before any of them had an address, so
                # they get their links to each other here. A refused block only leaves an
                # old post as it is; failing now would lose the publish record.
                refresh_related_on_published(
                    access_token, blog_id, blog_url, topics_data,
                    pillar_by_slug, touched_pillars, new_slugs if len(new_slugs) == 1 else set(),
                )
            except requests.exceptions.RequestException as e:
                # Cosmetic step (backfilling links on already-live posts);
                # never let a transient network error fail the whole run
                # after the actual publish record is already safely saved.
                print(f"WARN: refresh_related_on_published failed, skipping ({e})")
            else:
                # Re-save to persist any blogger_post_id values resolved
                # and cached during the refresh (avoids re-resolving them
                # via bypath on every future run).
                save_yaml(TOPICS_CONFIG, topics_data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
