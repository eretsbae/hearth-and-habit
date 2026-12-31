"""The last gate before the blog: what blogger_publish.py and blogger_pages.py send.

Run from the repository root (needs the Markdown version pinned in requirements.txt):
    python -m unittest discover -s generator -p "test_*.py"

No network: the calls to Blogger are replaced, and a test fails if one is made for
a post or page that should have been refused.
"""

import contextlib
import html
import io
import re
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import blogger_pages as pages  # noqa: E402
import blogger_publish as bp  # noqa: E402
import check_post  # noqa: E402
import generate_post as gp  # noqa: E402
import post_html  # noqa: E402

# Markdown 3.10 reads these as abbreviations, 3.11 as links and images.
VERSION_TRICK = "[open the checklist][a]\n\n![x][p]\n\n*[\n[\na]: {link}\n\n*[\n[\np]: {image}\n"
ADDRESSES = ("javascript:alert(document.cookie)", "data:text/html,x", "vbscript:x", "//evil.example/", "https&#58;//evil.example/",
             "java&#115;cript:alert(1)", "https://evil.example/")
# What a person or a merge could put into a post file without any of the earlier checks.
BAD_BODIES = {
    "javascript link": "[open](javascript:alert(1))",
    "protocol-relative image": "![x](//evil.example/p.gif)",
    "event attribute on an image": "Text <img src=x onerror=alert(1)> here.",
    "event attribute on a heading": '<h2 onclick="alert(1)">Heading</h2>',
    "attribute list": "[a](https://e.example/){: onclick=alert(1) }",
    "script": "<script>alert(1)</script>",
    "reference link": "[a][b]\n\n[b]: javascript:alert(1)",
    "version trick": VERSION_TRICK.format(link="javascript:alert(1)", image="//evil.example/p.gif"),
}
# Titles and descriptions that became markup on the topic pages.
BAD_META = (
    "![a](/x){: onerror=alert(document.domain) }",
    "*now*{: onmouseover=alert(1) }",
    "[read this](javascript:alert(1)){: onclick=alert(2) }",
    "![p](//evil.example/p.gif)",
    '<img src=x onerror="alert(1)"> & "quotes"',
    "</li></ul><script>alert(1)</script>",
    "&lt;script&gt; &#60;b&#62;",
)


def attributes(page):
    return re.findall(r"<[^>]*?\s(on\w+|srcset|formaction)\s*=", page)


def addresses(page):
    return [html.unescape(v) for v in re.findall(r'(?:href|src)="([^"]*)"', page)]


class PinnedMarkdown(unittest.TestCase):
    def test_installed_version_is_the_pinned_one(self):
        self.assertEqual(post_html.version_issues(), [])

    def test_any_other_version_is_refused(self):
        cfg = gp.load_yaml(gp.SITE_CONFIG)
        for version in ("3.10.2", "3.11.4", "3.11.50", "3.12", ""):
            with mock.patch.object(post_html.markdown, "__version__", version):
                self.assertRegex(post_html.version_issues()[0], r"pins 3\.\d+.*pip install -r requirements\.txt")
                self.assertTrue(post_html.publish_issues(cfg, "Fine.", "<p>Fine.</p>"))
                self.assertTrue(post_html.static_page_issues(cfg, "<p>Fine.</p>"))

    def test_the_pin_must_be_one_exact_version(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(gp, "ROOT", Path(tmp)):
            self.assertIn("does not pin", post_html.version_issues()[0])  # no file
            for text in ("", "Markdown>=3.5\n", "Markdown~=3.11.5\n", "Markdown==3.11.*\n", "# Markdown==3.11.5\n", "markdown-it-py==3.11.5\n",
                         "Markdown==3.11.5\nMarkdown==3.10.2\n"):
                (Path(tmp) / "requirements.txt").write_text(text)
                self.assertIn("does not pin", post_html.version_issues()[0], text)
            for text in ("Markdown==3.11.5", "requests>=2\r\nmarkdown == 3.11.5  # why\r\n"):
                (Path(tmp) / "requirements.txt").write_text(text, newline="")
                with mock.patch.object(post_html.markdown, "__version__", "3.11.5"):
                    self.assertEqual(post_html.version_issues(), [], text)

    def test_text_that_reads_differently_per_version(self):
        for address in ADDRESSES:
            for body in (VERSION_TRICK.format(link=address, image="/images/x.svg"), VERSION_TRICK.format(link="https://e.example/", image=address)):
                self.assertTrue(post_html.body_issues(body), address)


class Publisher(unittest.TestCase):
    """blogger_publish.main() on two waiting posts, one of them edited by the test."""

    GOOD = "The answer is 3 months.\n\n## Why\n\nSee [the source](https://e.example/a).\n"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.topics = {"pillars": [{"slug": "p", "name": "Home Maintenance"}], "topics": [
            {"title": f"Topic {s}", "pillar": "p", "status": "published", "published_slug": s} for s in ("one", "two")]}
        for name, value in {"TOPICS_CONFIG": self.root / "topics.yml", "POSTS_DIR": self.root, "_POST_INDEX": None}.items():
            patch = mock.patch.object(bp, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.calls = {}
        for name, result in {"get_access_token": "t", "get_blog_id": "b", "create_post": None}.items():
            patch = mock.patch.object(bp, name, return_value=result)
            self.calls[name] = patch.start()
            self.addCleanup(patch.stop)
        self.calls["create_post"].side_effect = lambda *a: {"id": a[2], "url": f"https://www.hearth-habit.com/2026/12/{a[2][-3:]}.html"}
        self.http = {}
        for name in ("get", "post", "patch", "put"):
            patch = mock.patch.object(bp.requests, name, side_effect=AssertionError(f"network: {name}"))
            self.http[name] = patch.start()
            self.addCleanup(patch.stop)
        self.write("one")
        self.write("two")

    def write(self, slug, body=GOOD, title=None, description="A short description."):
        front = {"title": title or f"Post {slug}", "slug": slug, "date": "2026-12-31", "description": description, "pillar": "p", "tags": []}
        (self.root / f"2026-12-31-{slug}.md").write_text(f"---\n{gp.yaml.safe_dump(front)}---\n\n{body}", encoding="utf-8")

    def run_main(self, *argv, live=False):
        for t in self.topics["topics"]:
            t.pop("blogger_url", None)
            if live:
                t.update(blogger_url=f"https://www.hearth-habit.com/2026/12/{t['published_slug']}.html", blogger_post_id=t["published_slug"])
        bp.save_yaml(bp.TOPICS_CONFIG, self.topics)
        bp._POST_INDEX = None
        for m in (*self.calls.values(), *self.http.values()):
            m.reset_mock()
        out = io.StringIO()
        with mock.patch.object(sys, "argv", ["blogger_publish.py", *argv]), contextlib.redirect_stdout(out):
            code = bp.main()
        return code, out.getvalue()

    def test_good_posts_are_published(self):
        with mock.patch.object(bp, "refresh_related_on_published", return_value=0):
            code, out = self.run_main()
        self.assertEqual((code, self.calls["create_post"].call_count), (0, 2), out)
        self.assertEqual([t["blogger_url"][-8:] for t in bp.load_yaml(bp.TOPICS_CONFIG)["topics"]], ["one.html", "two.html"])

    def test_one_bad_post_stops_the_batch(self):
        for name, bad in BAD_BODIES.items():
            for argv in ((), ("--dry-run",), ("--draft",)):
                with self.subTest(name, argv=argv):
                    self.write("two", self.GOOD + "\n" + bad + "\n")
                    code, out = self.run_main(*argv)
                    self.assertEqual(code, 1, out)
                    self.assertIn("REFUSED: two", out)
                    self.assertNotIn("REFUSED: one", out)
                    for m in self.calls.values():
                        m.assert_not_called()
                    self.assertNotIn("blogger_url", bp.TOPICS_CONFIG.read_text(encoding="utf-8"))

    def test_bad_title_or_description(self):
        for field in ("title", "description"):
            self.write("two", **{field: "</script><img src=x onerror=alert(1)>"})
            self.assertEqual(self.run_main()[0], 1, field)
            self.calls["create_post"].assert_not_called()

    def test_dry_run_calls_nothing(self):
        code, out = self.run_main("--dry-run")
        self.assertEqual((code, out.count("would publish")), (0, 2), out)
        for m in self.calls.values():
            m.assert_not_called()

    def test_wrong_markdown_version_publishes_nothing(self):
        with mock.patch.object(post_html.markdown, "__version__", "3.10.2"):
            for argv, live in (((), False), (("--sync-content",), True), (("--sync-content", "--dry-run"), True)):
                code, out = self.run_main(*argv, live=live)
                self.assertEqual(code, 1)
                self.assertIn("pip install -r requirements.txt", out)
        self.calls["create_post"].assert_not_called()

    def test_sync_leaves_a_bad_post_as_it_is(self):
        """The other changed posts are still updated, and the run ends as failed."""
        for name, bad in BAD_BODIES.items():
            with self.subTest(name):
                self.write("one", self.GOOD + "\n" + bad + "\n")
                code, out = self.run_main("--sync-content", "--dry-run", live=True)
                self.assertEqual((code, out.count("would sync"), out.count("REFUSED: one")), (1, 1, 1), out)
                self.http["patch"].side_effect = None
                code, out = self.run_main("--sync-content", live=True)
                self.assertEqual(code, 1, out)
                self.assertEqual([c.args[0].rsplit("/", 1)[1] for c in self.http["patch"].call_args_list], ["two"])
        self.write("one")
        self.assertEqual(self.run_main("--sync-content", live=True)[0], 0)
        self.assertEqual(self.http["patch"].call_count, 2)

    def test_related_links(self):
        """The block that is also written into posts that are already live."""
        def content(*_, **__):
            return mock.Mock(status_code=200, json=lambda: {"content": "<p>Old.</p>"})
        self.http["get"].side_effect = content
        self.http["patch"].side_effect = None
        self.write("one", title='<img src=x onerror="alert(1)"> & more')
        code, out = self.run_main("--relink-all", live=True)
        sent = [c.kwargs["json"]["content"] for c in self.http["patch"].call_args_list]
        self.assertEqual((code, len(sent)), (0, 2), out)
        self.assertIn("&lt;img src=x", " ".join(sent))
        self.assertEqual([attributes(s) for s in sent], [[], []])
        with mock.patch.object(bp, "related_posts_html", return_value='<div onclick="x">'):
            code, out = self.run_main("--relink-all", live=True)
        self.assertEqual((code, out.count("REFUSED")), (1, 2), out)
        self.http["patch"].assert_not_called()

    def test_check_post_says_the_same(self):
        """The command a person runs before merging. It is a separate process on the real files,
        so it gets the text from here. Same call as the last lines of post_html.py."""
        script = ("import json, sys, blogger_publish as bp, post_html; from pathlib import Path; bp.POSTS_DIR = Path(sys.argv[2]); "
                  "print(json.dumps(post_html.post_issues(sys.argv[1])))")
        real = check_post.subprocess.run

        def run(argv, **kw):
            return real([argv[0], "-c", script, argv[2], str(self.root)], **{**kw, "cwd": gp.ROOT / "generator"})
        cfg = gp.load_yaml(gp.SITE_CONFIG)
        with mock.patch.object(check_post.subprocess, "run", run), mock.patch.object(gp, "POSTS_DIR", self.root):
            before = check_post.check("one", cfg, set())  # what else is missing in this short post
            self.assertEqual(check_post.rendered_issues("one"), [])
            for name, bad in BAD_BODIES.items():
                self.write("one", self.GOOD + "\n" + bad + "\n")
                issues = check_post.rendered_issues("one")
                self.assertTrue(issues, name)
                self.assertNotIn("cannot be rendered", issues[0], name)
                self.assertLessEqual(set(issues), set(check_post.check("one", cfg, set())) - set(before), name)


class TopicPages(unittest.TestCase):
    def setUp(self):
        self.cfg = gp.load_yaml(gp.SITE_CONFIG)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name, value in {"TOPICS_CONFIG": self.root / "topics.yml", "POSTS_DIR": self.root}.items():
            patch = mock.patch.object(pages, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def hub(self, title="A title", description="What it says.", url="https://www.hearth-habit.com/2026/12/a.html"):
        front = gp.yaml.safe_dump({"title": title, "slug": "a", "date": "2026-12-31", "description": description}, allow_unicode=True)
        (self.root / "2026-12-31-a.md").write_text(f"---\n{front}---\n\nBody\n", encoding="utf-8")
        bp.save_yaml(pages.TOPICS_CONFIG, {"topics": [{"title": "t", "pillar": "home-maintenance", "status": "published",
                                                       "published_slug": "a", "blogger_url": url}]})
        return next(p for p in pages.load_pages() if p["slug"] == "home-maintenance")

    def test_title_and_description_stay_text(self):
        """The values here never passed plain_issues: they are written straight into the post file."""
        clean = pages.page_html(self.cfg, self.hub(), self.hub()["body"])
        for text in BAD_META:
            for field in ("title", "description"):
                with self.subTest(text, field=field):
                    page = self.hub(**{field: text})
                    out = pages.page_html(self.cfg, page, page["body"])
                    self.assertEqual(attributes(out), [])
                    self.assertEqual(addresses(out), addresses(clean))
                    self.assertEqual(out.count("<"), clean.count("<"))
                    self.assertIn(text, html.unescape(out))  # shown to the reader exactly as written
                    self.assertEqual(post_html.static_page_issues(self.cfg, out), [])

    def test_real_pages_pass(self):
        mock.patch.stopall()
        real = {"TOPICS_CONFIG": gp.TOPICS_CONFIG, "POSTS_DIR": gp.POSTS_DIR}
        with mock.patch.multiple(pages, **real):
            found = {p["slug"]: pages.page_html(self.cfg, p, p["body"]) for p in pages.load_pages()}
        self.assertEqual(len(found), 9)
        self.assertEqual({s: i for s, h in found.items() if (i := post_html.static_page_issues(self.cfg, h))}, {})
        posts = [t for t in gp.load_yaml(gp.TOPICS_CONFIG)["topics"] if t.get("status") == "published" and t.get("blogger_url")]
        self.assertEqual(sum(h.count("<li><a href=") for h in found.values()) >= len(posts), True)

    def run_main(self, page):
        api = {"get_access_token": "t", "get_blog_id": "b", "load_pages": [page],
               "existing_pages": {page["title"]: {"id": "1", "url": "https://www.hearth-habit.com/p/a.html"}}}
        out = io.StringIO()
        with mock.patch.multiple(pages, **{k: mock.Mock(return_value=v) for k, v in api.items()}), \
                mock.patch.object(pages.requests, "post") as post, mock.patch.object(pages.requests, "put") as put, \
                contextlib.redirect_stdout(out):
            code = pages.main()
            return code, post.call_count + put.call_count, pages.get_access_token.call_count, out.getvalue()

    def test_bad_page_is_not_sent(self):
        good = self.hub()
        self.assertEqual(self.run_main(good)[:3], (0, 1, 1))
        for change in ({"body": '<img src="x" onerror="alert(1)">'}, {"body": "[a](javascript:alert(1))"}, {"body": "![a](/x){: onerror=alert(1) }"},
                       {"posts_html": '<li><a href="javascript:x">a</a></li>'}, {"posts_html": "<li onclick=x>"}):
            code, sent, logins, out = self.run_main({**good, **change})
            self.assertEqual((code, sent, logins), (1, 0, 0), change)
            self.assertIn("REFUSED: home-maintenance", out)
        code, sent, _, _ = self.run_main(self.hub(url="javascript:alert(1)"))
        self.assertEqual((code, sent), (1, 0))
        with mock.patch.object(post_html.markdown, "__version__", "3.10.2"):
            self.assertEqual(self.run_main(good)[:3], (1, 0, 0))

    def test_page_that_turns_bad_when_links_are_resolved(self):
        with mock.patch.object(pages, "rewrite_page_links", return_value=("[a](javascript:x)", [])):
            self.assertEqual(self.run_main(self.hub())[:3], (1, 0, 1))

    def test_static_links(self):
        def issues(href):
            return post_html.static_page_issues(self.cfg, f'<a href="{href}">x</a>')
        for good in ("/contact/", "/privacy-policy", "https://www.hearth-habit.com/p/a.html", "mailto:hello@hearth.example"):
            self.assertEqual(issues(good), [], good)
        for bad in ("//evil.example/", "/a//b", "/../x", "/a/b", "javascript:x", "mailto:a@b.example?bcc=c@d.example", "mailto:a", "data:x", "/\\evil.example"):
            self.assertTrue(issues(bad), bad)
        started = time.monotonic()
        for text in ("mailto:" + "a@" * 30_000, "mailto:a@" + "a." * 30_000, "/" + "a-" * 30_000 + "!"):
            self.assertTrue(issues(text))
        self.assertLess(time.monotonic() - started, 3)


if __name__ == "__main__":
    unittest.main()
