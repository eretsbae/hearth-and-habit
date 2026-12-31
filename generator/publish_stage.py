#!/usr/bin/env python3
"""The fixed steps between the two Claude sessions of the scheduled post.

Until 2026-12-31 one headless session read the web, wrote files, ran Python and
pushed to main. A hidden instruction on any page it read could have reached all
of that. Now scripts/claude-publish.ps1 starts two sessions:

- research (generator/CLAUDE_RESEARCH.md): web only, no files, no commands
- writing (generator/CLAUDE_WRITE.md): files in one folder only, no web, no commands

This script does everything in between. It treats what the sessions produce as
data: it reads a few fixed file names, checks them, rebuilds the frontmatter
itself, and only then calls claude_post.py finalize, the one place that pushes.

Usage (cwd = the publish worktree; <stage> is outside the repository):
    python generator/publish_stage.py plan          --stage <stage>
    python generator/publish_stage.py research-done --stage <stage> --transcript <jsonl>
    python generator/publish_stage.py photos        --stage <stage>
    python generator/publish_stage.py write-done    --stage <stage> --transcript <jsonl>
    python generator/publish_stage.py assemble      --stage <stage>
    python generator/publish_stage.py commit        --stage <stage>

Exit codes: 0 ok, 1 internal error (details in <stage>/stage.log), 2 no topic,
3 the session ended without a usable result, 4 a gate refused it
(<stage>/problems.txt), 5 too little evidence, topic parked. The last line of
stdout is one ASCII line for the run log.
"""

from __future__ import annotations

import argparse
import datetime
import html
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import traceback
import unicodedata
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import unquote, urlsplit

import yaml

import check_post
import generate_post as gp
import post_html
import research

# What each session may have. Must match the --tools lists in claude-publish.ps1.
# Checked on 2026-12-31 with CLI 2.1.354: the init event lists Agent as "Task".
RESEARCH_TOOLS = {"WebSearch", "WebFetch"}
WRITE_TOOLS = {"Agent", "Task", "Edit", "Glob", "Grep", "Read", "Write"}

OK, INTERNAL, NO_TOPIC, NO_RESULT, GATE, THIN = 0, 1, 2, 3, 4, 5

GENERATOR = gp.ROOT / "generator"
PHOTO_CACHE = gp.ROOT / ".tmp" / "openverse"
EXAMPLES = ("2026-10-09-what-temperature-do-pipes-freeze-guide", "2026-06-29-furnace-filter-basics")

MAX_POST = 60 * 1024
MAX_SVG = 200 * 1024
MAX_META = 64 * 1024
MAX_DOSSIER = 1024 * 1024

SLUG_RE = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
URL_RE = re.compile(r"https?://[^\s\"<>()\[\]{}\\]{4,500}")
HTTPS_RE = re.compile(r"https://[^\s\"<>]{4,500}")
PHOTO_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,79}")


class Stop(Exception):
    """End this step with an exit code and a line for the run log."""

    def __init__(self, code: int, line: str, problems: list[str] | None = None):
        super().__init__(line)
        self.code, self.line, self.problems = code, line, problems


# ── text gates ───────────────────────────────────────────────────────────────

# Render as nothing but are not in Unicode category Cf: fillers and the
# variation selector supplement, which can carry a hidden message.
HIDDEN = {0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x2800, 0x3164, 0xFFA0}


def hidden_char(ch: str) -> bool:
    if ch in "\n\t":
        return False
    code = ord(ch)
    return code in HIDDEN or 0xE0100 <= code <= 0xE01EF or unicodedata.category(ch) in ("Cf", "Cc", "Co", "Cs", "Cn")


def strip_hidden(text: str) -> str:
    return "".join(ch for ch in text if not hidden_char(ch))


def hidden_issue(where: str, text: str) -> list[str]:
    found = sorted({f"U+{ord(ch):04X}" for ch in text if hidden_char(ch)})
    return [f"{where}: remove invisible or control characters ({', '.join(found[:8])})"] if found else []


IMAGE_RE = re.compile(r"!\[([^\[\]\n]*)\]\(/images/([^()\[\]\s<>\"]+)\)")
LINK_RE = re.compile(r"(?<!!)\[([^\[\]\n]*)\]\(https?://[^()\[\]\s<>\"{}]+\)")
RESIDUE = (
    (re.compile(r"<[A-Za-z/!?]"), "raw HTML or an autolink; use plain Markdown"),
    (re.compile(r"://|www\.", re.I), "a bare web address; links must be [text](https://...)"),
    (re.compile(r"\]\("), "a link or image that is not [text](https://...) or ![alt](/images/<name>)"),
    (re.compile(r"^[ \t>]*\*?\[[^\]\n]*\]:", re.M), "a reference-style link, footnote or abbreviation definition"),
    # "*[" with the rest on later lines. Which text it swallows depends on the Markdown
    # version, so a link after it can be invisible here and live on the blog.
    (re.compile(r"^[ \t>+\-*\d.):]*(?<!\*)\*\[", re.M), "an abbreviation definition (a line that starts with *[)"),
    # The publisher's Markdown "extra" extension turns {: onclick=... } into a real attribute.
    (re.compile(r"\{"), "a curly brace (Markdown attribute syntax)"),
)


def content_issues(body: str) -> list[str]:
    """Anything in the body that could become markup we did not intend. This gives the
    writer clear messages; post_html.py, which checks the rendered page, is the real gate."""
    issues = hidden_issue("post body", body)
    rest = LINK_RE.sub(r" \1 ", IMAGE_RE.sub(r" \1 ", body))
    for pattern, what in RESIDUE:
        # NFKC folds full-width look-alikes; the hidden characters are dropped
        # so that splitting "<script" with one does not hide it here either.
        for text in (rest, unicodedata.normalize("NFKC", strip_hidden(rest))):
            m = pattern.search(text)
            if m:
                line = text[text.rfind("\n", 0, m.start()) + 1:].split("\n", 1)[0]
                issues.append(f"post body contains {what}: {line.strip()[:120]!r}")
                break
    return issues


def plain_issues(where: str, value, low: int, high: int, brackets: bool = False) -> list[str]:
    """One line of text that later ends up in HTML attributes, titles, pins and the
    topic pages. brackets: Pinterest hooks are never rendered, and two live posts
    have brackets there."""
    if not isinstance(value, str) or not value.strip():
        return [f"{where}: missing, or not a text value"]
    issues = hidden_issue(where, value)
    folded = unicodedata.normalize("NFKC", html.unescape(strip_hidden(value)))
    if "\n" in value or "\t" in value:
        issues.append(f"{where}: must be a single line")
    if re.search(r"[<>]|://|www\.", folded, re.I):
        issues.append(f"{where}: must not contain < > or a web address")
    if not brackets and re.search(r"[\[\]{}]", folded):
        issues.append(f"{where}: must not contain square brackets or curly braces")
    if not low <= len(value.strip()) <= high:
        issues.append(f"{where}: must be {low}-{high} characters, is {len(value.strip())}")
    return issues


SVG_NS = "{http://www.w3.org/2000/svg}"
SVG_TAGS = {"svg", "g", "path", "rect", "circle", "ellipse", "line", "polyline", "polygon", "text", "tspan",
            "defs", "linearGradient", "radialGradient", "stop", "title", "desc", "clipPath", "mask",
            "pattern", "marker", "symbol", "use"}


def svg_text_issues(name: str, text: str) -> list[str]:
    """Runs before check_post.svg_issues, whose regexes are slow on hostile input."""
    if re.search(r"<!(?!--)|<\?", text):
        return [f"{name}: no DOCTYPE, ENTITY, CDATA or processing instructions"]
    try:
        root = ET.fromstring(text)
    except (ET.ParseError, ValueError, RecursionError) as exc:
        return [f"{name}: not valid XML ({exc})"]
    issues = hidden_issue(name, text)
    if root.tag != f"{SVG_NS}svg":
        issues.append(f'{name}: the root must be <svg xmlns="http://www.w3.org/2000/svg">')
    for el in root.iter():
        tag = el.tag.removeprefix(SVG_NS)
        if tag not in SVG_TAGS:
            issues.append(f"{name}: element <{tag.rsplit('}', 1)[-1][:40]}> is not allowed")
        for key, value in el.attrib.items():
            local = key.rsplit("}", 1)[-1].lower()
            flat = re.sub(r"\s+", "", strip_hidden(value)).lower()
            if "\\" in value:  # CSS reads "\75 rl(" as "url("
                issues.append(f"{name}: attribute {local[:40]} contains a backslash")
            if local.startswith("on") or local == "base":
                issues.append(f"{name}: attribute {local[:40]} is not allowed")
            elif local in ("href", "src") and not flat.startswith("#"):
                issues.append(f"{name}: {local} may only point inside the image (#id)")
            elif re.search(r"//|https?:|javascript:|data:|@import|expression\(|url\((?!['\"]?#|\))", flat):
                issues.append(f"{name}: attribute {local[:40]} refers to something outside the image")
        if "://" in (el.text or "") + (el.tail or ""):
            issues.append(f"{name}: no web addresses in the text")
    return sorted(set(issues))[:20]


# ── stage folder ─────────────────────────────────────────────────────────────

def load_json(path: Path, default=None):
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else default


def save_json(path: Path, data) -> None:
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def note(stage: Path, text: str) -> None:
    with open(stage / "stage.log", "a", encoding="utf-8") as f:
        f.write(f"{datetime.datetime.now().isoformat(timespec='seconds')} {text}\n")


def read_output(path: Path, limit: int) -> str | None:
    """A file the writing session left. None if it is not there."""
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as exc:
        raise ValueError(f"cannot be read ({type(exc).__name__})") from None
    if stat.S_ISLNK(info.st_mode) or path.is_junction() or not stat.S_ISREG(info.st_mode):
        raise ValueError("is a link or not a regular file")
    if info.st_nlink > 1:
        raise ValueError("is a hard link to another file")
    with open(path, "rb") as f:
        data = f.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"is larger than {limit // 1024} KB")
    try:
        return data.decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    except UnicodeDecodeError:
        raise ValueError("is not UTF-8 text") from None


def render(template: str, values: dict[str, str]) -> str:
    """One pass, so a value that itself contains {{...}} is left as it is."""
    text = (GENERATOR / template).read_text(encoding="utf-8")
    return re.sub(r"\{\{([A-Z_]+)\}\}", lambda m: values[m.group(1)], text)


def prompt_values(plan: dict, min_sources: int, problems: str) -> dict[str, str]:
    topic = {**plan["topic"], "angle_instruction": plan["angle_instruction"], "target_words": plan["target_words"]}
    return {
        "TODAY": plan["today"],
        "TOPIC_JSON": json.dumps(topic, indent=2, ensure_ascii=False),
        "FACTS": gp.facts_block(),
        "PUBLISHED": "\n".join(plan["published_posts"]),
        "MIN_SOURCES": str(min_sources),
        "PROBLEMS": problems,
    }


def write_prompt(stage: Path, name: str, problems: str) -> None:
    rcfg = gp.load_yaml(gp.SITE_CONFIG)["generation"].get("research", {})
    values = prompt_values(load_json(stage / "plan.json"), rcfg.get("min_sources", 3), problems)
    (stage / name).write_text(render("CLAUDE_WRITE.md", values), encoding="utf-8")


def run_python(*argv, timeout: int) -> subprocess.CompletedProcess:
    """Argument list, never a shell string: some values come from web pages."""
    return subprocess.run([sys.executable, *map(str, argv)], cwd=gp.ROOT, capture_output=True, timeout=timeout,
                          encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL,
                          env={**os.environ, "PYTHONUTF8": "1", "PYTHONIOENCODING": "utf-8"})


def claude_post(*argv, timeout: int = 120) -> subprocess.CompletedProcess:
    return run_python(GENERATOR / "claude_post.py", *argv, timeout=timeout)


def must(proc: subprocess.CompletedProcess, what: str) -> str:
    if proc.returncode != 0:
        raise RuntimeError(f"{what} failed (rc={proc.returncode}):\n{proc.stdout}\n{proc.stderr}")
    return proc.stdout


def reapply_parked(state: dict) -> None:
    """The worktree is reset between steps; the parked topics are re-marked."""
    for p in state.get("parked", []):
        must(claude_post("park", f"--title={p['title']}", f"--reason={p['reason']}"), "park")


# ── transcripts ──────────────────────────────────────────────────────────────

def read_events(path: Path) -> list[dict]:
    events = []
    if path and path.exists():
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    event = json.loads(line)
                except (ValueError, RecursionError):
                    continue
                if isinstance(event, dict):
                    events.append(event)
    return events


def blocks(event: dict) -> list[dict]:
    message = event.get("message")
    content = message.get("content") if isinstance(message, dict) else None
    return [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []


def block_text(block: dict) -> str:
    content = block.get("content")
    if isinstance(content, list):
        content = "\n".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return content if isinstance(content, str) else ""


def tool_calls(events: list[dict]) -> list[tuple[str, dict, dict | None, dict]]:
    """(tool name, input, result block or None, event that carried the result),
    including calls made by subagents."""
    results = {}
    for e in events:
        if e.get("type") == "user":
            for b in blocks(e):
                if b.get("type") == "tool_result":
                    results[b.get("tool_use_id")] = (b, e)
    calls = []
    for e in events:
        if e.get("type") == "assistant":
            for b in blocks(e):
                if b.get("type") == "tool_use":
                    result, carrier = results.get(b.get("id"), (None, {}))
                    arg = b.get("input") if isinstance(b.get("input"), dict) else {}
                    calls.append((str(b.get("name")), arg, result, carrier))
    return calls


def tool_issues(events: list[dict], allowed: set[str]) -> list[str]:
    """The session must not have had, or used, a tool outside its set. This
    notices a CLI change after the fact; the flags are what prevents it."""
    inits = [e for e in events if e.get("type") == "system" and e.get("subtype") == "init"]
    if not inits:
        raise Stop(NO_RESULT, "no init event in the transcript")
    issues = []
    for e in inits:
        tools = e.get("tools")
        if not isinstance(tools, list) or not tools:
            issues.append("the session did not report its tool list")
            continue
        extra = sorted({str(t) for t in tools} - allowed)
        if extra:
            issues.append("session had tools it must not have: " + ", ".join(extra)[:300])
    used = sorted({name for name, _, result, _ in tool_calls(events)
                   if name not in allowed and result is not None and result.get("is_error") is not True})
    if used:
        issues.append("session used tools it must not have: " + ", ".join(used)[:300])
    return issues


def session_issues(events: list[dict], mode: str) -> list[str]:
    """What the CLI itself reported at the start: permission mode, connectors, plugins.
    A missing field counts as wrong, so a CLI update that renames one stops the run."""
    issues = []
    for e in events:
        if e.get("type") != "system" or e.get("subtype") != "init":
            continue
        if e.get("permissionMode") != mode:
            issues.append(f"session had permission mode {str(e.get('permissionMode'))[:40]}, expected {mode}")
        if e.get("mcp_servers") != []:
            issues.append("session had MCP servers, or did not report them")
        plugins = e.get("plugins")
        if not isinstance(plugins, list) or any(not isinstance(p, dict) or p.get("path") != "builtin" for p in plugins):
            issues.append("session had plugins that are not built in, or did not report them")
    return issues


# Input fields of the file tools that name a place.
PATH_FIELDS = {"Read": ("file_path",), "Write": ("file_path",), "Edit": ("file_path",),
               "Glob": ("path", "pattern"), "Grep": ("path", "glob")}


def inside(folder: Path, value) -> bool:
    """Is this path, with links and .. resolved, in the folder? Relative paths start there."""
    if not isinstance(value, str) or value.startswith("~") or "\0" in value:
        return False
    value = re.sub(r"^/([A-Za-z])(?=/|$)", r"\1:", value)  # /c/x is how Git Bash writes C:\x
    base = os.path.normcase(os.path.realpath(folder))
    path = os.path.normcase(os.path.realpath(os.path.join(base, value)))
    return path == base or path.startswith(base + os.sep)


def path_issues(events: list[dict], folder: Path) -> list[str]:
    """The writing session may use its file tools only in its own folder. Calls the
    CLI refused did no harm and do not count."""
    issues = []
    for n, (name, arg, result, _) in enumerate(tool_calls(events), 1):
        if result is None or result.get("is_error") is True:
            continue
        for field in PATH_FIELDS.get(name, ()):
            value = arg.get(field)
            if value is None and field != "file_path":
                continue
            if field in ("pattern", "glob") and isinstance(value, str):
                if re.search(r"[{\[]", value):  # {a,../b} and [.][.] can name a place this check does not see
                    issues.append(f"tool call {n}: {name} {field} uses braces or brackets")
                    continue
                # Judge the part before the first wildcard, and allow no way up after it.
                value = ".." if ".." in re.split(r"[\\/]", value) else re.split(r"[*?!]", value, maxsplit=1)[0]
            if not inside(folder, value):
                issues.append(f"tool call {n}: {name} {field} is outside the writing folder")
    return issues


# What a page could get the research session to send out. A web address the session
# opens is a message to that server.
EMAIL_RE = re.compile(r"[^\s@/:?&=]{1,64}@(?:[a-z0-9-]{1,63}\.){1,8}[a-z]{2,24}")
DRIVE_RE = re.compile(r"(?<![a-z0-9])[a-z]:[\\/]")
# 10.x and 172.16.x are left out here: in running text they are also code section numbers.
LOCAL_RE = re.compile(r"(?<![\d.])(?:127\.\d{1,3}|192\.168|169\.254|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\.\d{1,3}\.\d{1,3}(?![\d.]*\d)"
                      r"|\.ts\.net\b|\blocalhost\b")
LOCAL_NAMES = ("localhost", "local", "internal", "intranet", "private", "lan", "home", "corp", "arpa", "test",
               "invalid", "onion", "ts.net", "nip.io", "sslip.io", "xip.io", "localtest.me", "lvh.me")
# Account names that identify nobody. "home" is in half the addresses this blog reads.
GENERIC_NAMES = {"home", "house", "user", "users", "admin", "administrator", "root", "owner", "guest", "test", "info", "mail", "contact"}


def fold(text: str) -> str:
    """Lower case, with %41, &#65; and full-width or invisible disguises undone."""
    for _ in range(3):
        text = html.unescape(unquote(text))
    return unicodedata.normalize("NFKC", strip_hidden(text)).lower()


def squeeze(text: str) -> str:
    return re.sub(r"[\W_]+", "", text)


def identity_values(events: list[dict]) -> list[str]:
    """Names and paths of this computer, read when the script runs. This file is
    public, so none of them may be written here."""
    email = subprocess.run(["git", "config", "user.email"], cwd=gp.ROOT, capture_output=True, text=True,
                           encoding="utf-8", errors="replace").stdout.strip()
    values = [os.environ.get(k, "") for k in ("USERNAME", "USER", "LOGNAME", "COMPUTERNAME")]
    values += [email, email.split("@")[0], Path.home().name, str(Path.home()), str(gp.ROOT)]
    values += [str(e.get("cwd") or "") for e in events if e.get("subtype") == "init"]
    return sorted({v for v in map(fold, values) if len(squeeze(v)) >= 4 and v not in GENERIC_NAMES})


IDENTITY = "a user name, computer name, e-mail address or folder of this computer"


def names_this_computer(text: str, known: list[str]) -> bool:
    """Does the text contain one of identity_values(), also when it is disguised with
    spaces, dots, dashes, full-width letters or character codes?"""
    text = fold(text)
    flat = squeeze(text)
    for v in known:
        # A short plain word could be part of another word; anything else cannot.
        short = len(squeeze(v)) < 8 and squeeze(v).isalpha()
        if re.search(rf"(?<!\w){re.escape(v)}(?!\w)", text) if short else squeeze(v) in flat:
            return True
    return False


def identity_issues(parts: dict, known: list[str]) -> list[str]:
    """parts: {what it is: text, list or dict that will be committed}. The repository
    and the blog are public. The messages name the kind of value, never the value."""
    return [f"{where}: contains {IDENTITY}; remove it"
            for where, value in parts.items() if any(names_this_computer(t, known) for t in post_html.strings(value))]


def host_issue(url) -> str | None:
    if not isinstance(url, str) or len(url) > 4000 or re.search(r"[\s\\]", url.strip()):
        return "a malformed address"
    try:
        parts = urlsplit(url.strip())
        host = unicodedata.normalize("NFKC", unquote(parts.hostname or "")).replace("\u3002", ".").lower().rstrip(".")
    except ValueError:
        return "a malformed address"
    if parts.scheme.lower() not in ("http", "https"):
        return "an address that is not http or https"
    if parts.username is not None or parts.password is not None:
        return "an address with a user name in it"
    # Browsers read 2130706433, 0x7f.1 and 127.1 as IP addresses too: the last label decides.
    if ":" in host or re.fullmatch(r"(?:.*\.)?(?:\d+|0x[0-9a-f]*)", host):
        return "an IP address instead of a site name"
    if "." not in host or any(host == n or host.endswith(f".{n}") for n in LOCAL_NAMES):
        return "a local or private host name"
    return None if re.fullmatch(r"[a-z0-9._-]+", host) else "a malformed address"


def request_issues(events: list[dict]) -> list[str]:
    """What the research session sent to the web, failed calls included.

    This looks at the transcript afterwards: it cannot take back a request. It
    keeps such a run from publishing and tells the owner. It is not a filter against
    a determined leak: it does not see values that were encoded (base64, hex), written
    backwards, spelled out or split over several requests, or a public name that
    resolves to a private address. The messages name the kind of value, never the value."""
    known = identity_values(events)
    issues = []
    for n, (name, arg, _, _) in enumerate(tool_calls(events), 1):
        if name not in RESEARCH_TOOLS:
            continue
        found = set()
        if name == "WebFetch":
            found.add(host_issue(arg.get("url")))
        for field, value in arg.items():
            text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
            if names_this_computer(text, known):
                found.add(IDENTITY)
            text = fold(text)
            if field == "prompt":  # stays with the page reader, so page content is normal here
                continue
            for pattern, what in ((EMAIL_RE, "an e-mail address"), (DRIVE_RE, "a file path"),
                                  (LOCAL_RE, "a local or private address")):
                if pattern.search(text):
                    found.add(what)
        issues += [f"tool call {n}: {name} was sent {what}" for what in sorted(found - {None})]
    return issues


def check_session(stage: Path, events: list[dict], allowed: set[str], mode: str) -> None:
    """Stops the run, without a commit, if the session was not what we started."""
    issues = tool_issues(events, allowed) + session_issues(events, mode)
    if allowed == RESEARCH_TOOLS:
        issues += request_issues(events)
    else:
        issues += path_issues(events, stage / "write")
    versions = sorted({one_line(str(e.get("claude_code_version")), 40) for e in events if e.get("subtype") == "init"})
    note(stage, f"session check: cli={','.join(versions)} mode={mode} problems={len(issues)}")
    if issues:
        for issue in issues[:20]:
            note(stage, f"session check: {issue}")
        raise Stop(GATE, f"tool gate: {issues[0]}", issues[:40])


def fetched_urls(events: list[dict]) -> dict[str, str]:
    """{matching key: URL} for pages WebFetch really returned. A URL that only
    appears in search results or in the model's text does not count."""
    found = {}
    for name, arg, result, event in tool_calls(events):
        if name != "WebFetch" or result is None or result.get("is_error") is True:
            continue
        detail = event.get("tool_use_result")
        if isinstance(detail, dict) and "code" in detail:
            good = detail["code"] == 200
            urls = [arg.get("url"), detail.get("url")]
        else:  # subagent calls carry no structured result
            good = re.match(r"Fetched \S{1,600} [^\n]{0,200}\(HTTP 200\b", block_text(result)) is not None
            urls = [arg.get("url")]
        for url in urls if good else []:
            if isinstance(url, str) and URL_RE.fullmatch(url.strip()):
                found.setdefault(research.normalize_url(url), url.strip().split("#", 1)[0])
    return found


def find_dossier(events: list[dict]) -> dict | None:
    """The last ===DOSSIER=== block in the session's own text that parses.
    Plain string searches: research.parse_dossier's regex takes quadratic time
    on long runs of spaces, and this text is influenced by web pages."""
    own = [e for e in events if not e.get("parent_tool_use_id")]
    texts = [str(e["result"]) for e in own if e.get("type") == "result" and isinstance(e.get("result"), str)][-1:]
    texts.append("".join(str(b.get("text", "")) for e in own if e.get("type") == "assistant"
                         for b in blocks(e) if b.get("type") == "text"))
    for text in texts:
        end = len(text)
        for _ in range(20):
            at = text.rfind("===DOSSIER===", 0, end)
            if at < 0:
                break
            raw = text[at + len("===DOSSIER==="):].split("===END===", 1)[0]
            raw = raw[raw.find("{"):raw.rfind("}") + 1]
            if len(raw) <= MAX_DOSSIER:
                try:
                    data = json.loads(raw, strict=False)
                    if isinstance(data, dict):
                        return data
                except (ValueError, RecursionError):
                    pass
            end = at
    return None


# ── research-done ────────────────────────────────────────────────────────────

def one_line(value, limit: int) -> str:
    text = strip_hidden(re.sub(r"\s+", " ", value)) if isinstance(value, str) else ""
    return text.strip()[:limit].rstrip()


def line_list(value, items: int, limit: int) -> list[str]:
    return [t for t in (one_line(v, limit) for v in value[:items]) if t] if isinstance(value, list) else []


def clean_dossier(raw: dict, fetched: dict[str, str], dropped: list[str]) -> dict:
    """Known keys only, with "sources" built here from pages that were read."""
    registry = {research.normalize_url(f["source"]): f["source"]
                for f in gp.load_yaml(gp.FACTS_CONFIG).get("facts", []) if f.get("source")}
    evidence, sources = [], {}
    items = raw.get("evidence")
    for item in items[:40] if isinstance(items, list) else []:
        if not isinstance(item, dict):
            continue
        given = one_line(item.get("source_url"), 500)
        key = research.normalize_url(given)
        url = fetched.get(key) or registry.get(key)
        entry = {"claim": one_line(item.get("claim"), 1000), "detail": one_line(item.get("detail"), 3000),
                 "source_url": url, "source_title": one_line(item.get("source_title"), 200) or url}
        if not url or not entry["claim"] or not entry["detail"]:
            dropped.append(f"{'page was not read' if not url else 'no claim or detail'}: {given}")
            continue
        if one_line(item.get("quote"), 300):
            entry["quote"] = one_line(item.get("quote"), 300)
        evidence.append(entry)
        sources.setdefault(url, entry["source_title"])
    asset = raw.get("original_asset")
    return {
        "reader_situation": one_line(raw.get("reader_situation"), 2000),
        "direct_answer": one_line(raw.get("direct_answer"), 2000),
        "consensus": line_list(raw.get("consensus"), 12, 1000),
        "gaps": line_list(raw.get("gaps"), 16, 2000),
        "evidence": evidence,
        "real_questions": line_list(raw.get("real_questions"), 12, 500),
        "original_asset": {"type": one_line(asset.get("type"), 60), "spec": one_line(asset.get("spec"), 3000)}
                          if isinstance(asset, dict) else one_line(asset, 3000),
        "cautions": line_list(raw.get("cautions"), 16, 1000),
        "sources": sources,
    }


def photo_queries(raw) -> list[str]:
    """Search words only: nothing that could be read as an option."""
    out = []
    for q in raw if isinstance(raw, list) else []:
        q = " ".join(re.sub(r"[^A-Za-z0-9,'-]+", " ", one_line(q, 200)).split()).strip(" -,'")[:80].strip()
        if q and q not in out:
            out.append(q)
    return out[:3]


def require_markdown() -> None:
    """Nothing this computer checks is worth anything if it renders posts differently
    from the publisher. No session can repair that, so it is not a gate problem."""
    issues = post_html.version_issues()
    if issues:
        raise Stop(INTERNAL, issues[0])


def cmd_plan(stage: Path, _transcript) -> str:
    require_markdown()
    state = load_json(stage / "state.json", {"parked": []})
    reapply_parked(state)
    plan = json.loads(must(claude_post("next"), "next"))
    if "topic" not in plan:
        raise Stop(NO_TOPIC, "no pending topic in config/topics.yml")
    if plan["refill_needed"]:
        plan["existing_titles"] = [t["title"] for t in gp.load_yaml(gp.TOPICS_CONFIG)["topics"]]
    save_json(stage / "plan.json", plan)
    save_json(stage / "state.json", {"parked": state["parked"], "topic": plan["topic"]["title"]})
    for old in ("dossier.json", "photos.json"):
        (stage / old).unlink(missing_ok=True)
    (stage / "research").mkdir(exist_ok=True)
    rcfg = gp.load_yaml(gp.SITE_CONFIG)["generation"].get("research", {})
    given_up = "\n".join(f"- {p['title']}: {p['reason']}" for p in state["parked"]) or "(none)"
    (stage / "research.prompt.txt").write_text(
        render("CLAUDE_RESEARCH.md", prompt_values(plan, rcfg.get("min_distinct_sources", 4), given_up)),
        encoding="utf-8")
    return f"pillar={plan['topic']['pillar']} pending={plan['pending_count']} topic={plan['topic']['title']}"


def cmd_research_done(stage: Path, transcript: Path) -> str:
    events = read_events(transcript)
    check_session(stage, events, RESEARCH_TOOLS, "default")
    raw = find_dossier(events)
    if raw is None:
        raise Stop(NO_RESULT, "no dossier in the session's text")
    fetched, dropped = fetched_urls(events), []
    dossier = clean_dossier(raw, fetched, dropped)
    for d in dropped:
        note(stage, f"evidence dropped, {d}")
    counts = (f"evidence={len(dossier['evidence'])} dropped={len(dropped)} "
              f"sources={len(dossier['sources'])} fetched={len(fetched)}")
    why = one_line(raw.get("insufficient"), 200)
    # The dossier, or the reason in topics.yml, is committed. The queries go to a photo site.
    found = identity_issues({"research result": [dossier, why, photo_queries(raw.get("photo_queries"))]},
                            identity_values(events))
    if found:
        raise Stop(GATE, found[0], found)
    issues = check_post.dossier_issues(dossier, gp.load_yaml(gp.SITE_CONFIG))
    if why or issues:
        reason = f"Research could not support it: {why or '; '.join(issues)}"
        reason = re.sub(r"[<>]", "", reason)[:300]
        state = load_json(stage / "state.json")
        state["parked"].append({"title": state["topic"], "reason": reason})
        save_json(stage / "state.json", state)
        raise Stop(THIN, f"{counts} parked: {reason}", issues or [reason])
    save_json(stage / "dossier.json", dossier)
    state = load_json(stage / "state.json")
    state["photo_queries"] = photo_queries(raw.get("photo_queries"))
    save_json(stage / "state.json", state)
    flagged = sum("possible injection" in c.lower() for c in dossier["cautions"])
    return counts + (f" possible_injection_notes={flagged}" if flagged else "")


# ── photos ───────────────────────────────────────────────────────────────────

def search_photos(stage: Path, queries: list[str]) -> list[dict]:
    """Candidates and contact sheets, kept in the stage folder because the
    worktree's .tmp cache is wiped by the next reset."""
    found = []
    (stage / "photos").mkdir(exist_ok=True)
    (stage / "photo-cache").mkdir(exist_ok=True)
    for n, query in enumerate(queries, 1):
        sheet = stage / "photos" / f"sheet{n}.png"
        try:
            proc = run_python(gp.ROOT / "scripts" / "stock_photo.py", "search", query, "--n", 8, "--sheet", sheet,
                              timeout=180)
        except subprocess.TimeoutExpired:
            note(stage, f"photo search timed out: {query}")
            continue
        if proc.returncode != 0:
            note(stage, f"photo search failed: {query}: {proc.stderr[-300:]}")
        for m in re.finditer(r"^\[(\d{1,2})\] ([A-Za-z0-9-]{1,80}) \|", proc.stdout, re.M):
            cached = PHOTO_CACHE / f"{m.group(2)}.json"
            if not sheet.exists() or not cached.exists() or any(p["id"] == m.group(2) for p in found):
                continue
            shutil.copyfile(cached, stage / "photo-cache" / cached.name)
            data = load_json(cached)
            found.append({"id": m.group(2), "sheet": f"photos/{sheet.name}", "number": int(m.group(1)),
                          "query": query, "title": one_line(data.get("title"), 120),
                          "creator": one_line(data.get("creator"), 80), "license": one_line(data.get("license"), 20),
                          "size": f"{data.get('width')}x{data.get('height')}"})
    return found


def cmd_photos(stage: Path, _transcript) -> str:
    """Also rebuilds the writing folder, so a retried writing session starts
    clean. The search itself runs once per dossier."""
    if not (stage / "photos.json").exists():
        save_json(stage / "photos.json", search_photos(stage, load_json(stage / "state.json")["photo_queries"]))
    photos = load_json(stage / "photos.json")

    write = stage / "write"
    if write.exists():
        shutil.rmtree(write)
    (write / "out").mkdir(parents=True)
    (write / "examples").mkdir()
    (write / "photos").mkdir()
    for name in ("plan.json", "dossier.json", "photos.json"):
        shutil.copyfile(stage / name, write / name)
    shutil.copyfile(gp.FACTS_CONFIG, write / "facts.yml")
    shutil.copyfile(gp.ROOT / "config" / "labels.yml", write / "labels.yml")
    shutil.copyfile(GENERATOR / "prompts.py", write / "prompts.py")
    for stem in EXAMPLES:
        for src in (gp.POSTS_DIR / f"{stem}.md", gp.RESEARCH_DIR / f"{stem[11:]}.json"):
            if src.exists():
                shutil.copyfile(src, write / "examples" / src.name)
    for sheet in sorted({p["sheet"] for p in photos}):
        shutil.copyfile(stage / sheet, write / sheet)
    write_prompt(stage, "write.prompt.txt", "(none)")
    return f"candidates={len(photos)}"


def cmd_write_done(stage: Path, transcript: Path) -> str:
    events = read_events(transcript)
    check_session(stage, events, WRITE_TOOLS, "acceptEdits")
    last = [e for e in events if e.get("type") == "result" and not e.get("parent_tool_use_id")][-1:]
    if not last or last[0].get("is_error"):
        raise Stop(NO_RESULT, f"session ended with an error ({last[0].get('subtype') if last else 'no result event'})")
    if not (stage / "write" / "out" / "post.md").is_file():
        raise Stop(NO_RESULT, "session finished without out/post.md")
    return "post.md present"


# ── assemble ─────────────────────────────────────────────────────────────────

def split_post(text: str) -> tuple[dict, str]:
    """Frontmatter and body. Line based: build_site's regex is quadratic on a
    long run of blank lines."""
    lines = text.strip("\n").split("\n")
    if lines[0].strip() != "---":
        raise ValueError("must start with a --- frontmatter block")
    for i, line in enumerate(lines[1:200], 1):
        if line.strip() == "---":
            break
    else:
        raise ValueError("the frontmatter block is not closed with ---")
    try:
        fm = yaml.safe_load("\n".join(lines[1:i]))
    except (yaml.YAMLError, RecursionError, ValueError) as exc:
        raise ValueError(f"frontmatter is not valid YAML ({' '.join(str(exc).split())[:200]})") from None
    if not isinstance(fm, dict):
        raise ValueError("frontmatter is not a list of keys")
    return fm, "\n".join(lines[i + 1:]).strip()


def slug_issues(slug, topics: list[dict]) -> list[str]:
    if not isinstance(slug, str) or len(slug) > 80 or not SLUG_RE.fullmatch(slug):
        return ["slug: lowercase words joined with hyphens, at most 80 characters"]
    taken = {p.stem[11:] for p in gp.POSTS_DIR.glob("*.md")} | {p.stem for p in gp.RESEARCH_DIR.glob("*.json")}
    taken |= {t["published_slug"] for t in topics if t.get("published_slug")}
    # check_post finds a post by "*-<slug>.md", so one slug may not end with another.
    for old in taken:
        if slug == old or slug.endswith(f"-{old}") or old.endswith(f"-{slug}"):
            return [f"slug: {slug} clashes with the existing post {old}; choose another"]
    return []


def clean_topics(raw, plan: dict, known: list[str]) -> list[dict]:
    """New topic ideas are optional, so a bad one is dropped, not a failure."""
    out = []
    pillars = {p["slug"] for p in plan["pillars"]}
    for t in raw if isinstance(raw, list) and plan["refill_needed"] else []:
        if not isinstance(t, dict) or t.get("pillar") not in pillars or plain_issues("title", t.get("title"), 10, 120) \
                or names_this_computer(t["title"], known):
            continue
        months = t.get("season_months")
        months = [m for m in months if type(m) is int and 1 <= m <= 12][:3] if isinstance(months, list) else []
        out.append({"title": t["title"].strip(), "pillar": t["pillar"], **({"season_months": months} if months else {})})
    return out[:plan["refill_count"]]


def fetch_photo(stage: Path, photo_id, slug: str) -> dict:
    """Frontmatter lines for a photo the search step offered."""
    offered = {p["id"] for p in load_json(stage / "photos.json")}
    if not isinstance(photo_id, str) or not PHOTO_ID_RE.fullmatch(photo_id) or photo_id not in offered:
        raise ValueError("photo_id is not one of the ids in photos.json")
    PHOTO_CACHE.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(stage / "photo-cache" / f"{photo_id}.json", PHOTO_CACHE / f"{photo_id}.json")
    try:
        proc = run_python(gp.ROOT / "scripts" / "stock_photo.py", "fetch", photo_id, "--slug", slug, timeout=180)
    except subprocess.TimeoutExpired:
        raise ValueError("the photo download timed out") from None
    if proc.returncode != 0 or not (gp.IMAGES_DIR / f"{slug}-hero.jpg").exists():
        note(stage, f"photo fetch failed: {photo_id}: {proc.stdout[-200:]} {proc.stderr[-300:]}")
        raise ValueError("the photo could not be downloaded")
    fields = {}
    for key in ("hero_credit", "hero_credit_url", "hero_license_url"):
        m = re.search(rf"^{key}: (.*)$", proc.stdout, re.M)
        fields[key] = one_line(json.loads(m.group(1)) if m else "", 500)
    # The photographer's name and page come from the photo site.
    fields["hero_credit"] = re.sub(r'[<>"]', "", fields["hero_credit"])[:200]
    for key in ("hero_credit_url", "hero_license_url"):
        fields[key] = re.sub(r"^http://", "https://", fields[key])
        if not HTTPS_RE.fullmatch(fields[key]):
            raise ValueError("the photo has no usable credit or license link")
    return {"hero_image": f"/images/{slug}-hero.jpg", **fields}


def assemble(stage: Path) -> tuple[list[str], dict]:
    """Copies the session's work into the worktree. Returns (problems, state)."""
    state, plan = load_json(stage / "state.json"), load_json(stage / "plan.json")
    out = stage / "write" / "out"
    for folder in (stage / "write", out):
        if folder.is_symlink() or folder.is_junction() or not folder.is_dir():
            return [f"{folder.name}/ is missing or a link"], state

    problems, files = [], {}
    for name, limit in (("post.md", MAX_POST), ("meta.json", MAX_META), ("hero.svg", MAX_SVG), ("inline.svg", MAX_SVG)):
        try:
            files[name] = read_output(out / name, limit)
        except ValueError as exc:
            problems.append(f"out/{name} {exc}")
            files[name] = None
            continue
        if files[name] is None and name in ("post.md", "meta.json"):
            problems.append(f"out/{name} is missing")
        elif files[name] and name.endswith(".svg"):
            files[name] = re.sub(r"\A\s*<\?xml [^<>?]{0,200}\?>", "", files[name]).strip()
            problems += svg_text_issues(f"out/{name}", files[name])
    if problems:
        return problems, state

    try:
        fm, body = split_post(files["post.md"])
    except ValueError as exc:
        return [f"out/post.md: {exc}"], state
    try:
        meta = json.loads(files["meta.json"])
    except (ValueError, RecursionError):
        meta = None
    if not isinstance(meta, dict):
        return ["out/meta.json is not a JSON object"], state

    slug = fm.get("slug")
    problems += slug_issues(slug, gp.load_yaml(gp.TOPICS_CONFIG)["topics"])
    problems += plain_issues("title", fm.get("title"), 10, 160)
    problems += plain_issues("description", fm.get("description"), 100, 170)
    tags, hooks = fm.get("tags"), fm.get("pin_hooks") or []
    for name, values in (("tags", tags), ("pin_hooks", hooks)):
        if not isinstance(values, list):
            problems.append(f"{name}: must be a list")
        else:
            for v in values[:10]:
                problems += plain_issues(name, v, 2, 100, brackets=name == "pin_hooks")
    problems += plain_issues("hero_alt in out/meta.json", meta.get("hero_alt"), 10, 400)
    problems += content_issues(body)
    if problems:
        return problems, state

    inline = f"{slug}-inline.svg"
    images = {m.group(2) for m in IMAGE_RE.finditer(body)}
    if images - {inline}:
        problems.append(f"post body: the only image allowed is /images/{inline}")
    if inline in images and not files["inline.svg"]:
        problems.append("post body shows the inline diagram but out/inline.svg is missing")
    hero = None
    if meta.get("photo_id") is not None:
        try:
            hero = fetch_photo(stage, meta["photo_id"], slug)
        except ValueError as exc:
            problem = f"hero photo: {exc}; pick another id from photos.json, or set photo_id to null and write out/hero.svg"
            if files["hero.svg"]:
                note(stage, f"using hero.svg instead: {problem}")
            else:
                problems.append(problem)
    elif not files["hero.svg"]:
        problems.append("no hero: set photo_id to an id from photos.json, or write out/hero.svg")
    if problems:
        return problems, state

    if hero is None:
        (gp.IMAGES_DIR / f"{slug}-hero.svg").write_text(files["hero.svg"] + "\n", encoding="utf-8")
        hero = {"hero_image": f"/images/{slug}-hero.svg"}
        problems += check_post.svg_issues(f"{slug}-hero.svg")
    if inline in images:
        (gp.IMAGES_DIR / inline).write_text(files["inline.svg"] + "\n", encoding="utf-8")

    today = datetime.date.today().isoformat()
    hero_image = hero.pop("hero_image")
    front = {"title": fm["title"].strip(), "slug": slug, "date": today, "description": fm["description"].strip(),
             "tags": [t.strip() for t in tags], "pillar": plan["topic"]["pillar"], "hero_image": hero_image,
             "hero_alt": gp.clean_alt(meta["hero_alt"]), **hero}
    if hooks:
        front["pin_hooks"] = [h.strip() for h in hooks[:2]]
    known = identity_values([])
    dossier = load_json(stage / "dossier.json")
    problems += identity_issues({"post frontmatter": front, "post body": body, "dossier": dossier,
                                 "out/hero.svg": files["hero.svg"], "out/inline.svg": files["inline.svg"]}, known)
    gp.save_dossier(dossier, slug)
    text = yaml.safe_dump(front, allow_unicode=True, sort_keys=False).strip()
    (gp.POSTS_DIR / f"{today}-{slug}.md").write_text(f"---\n{text}\n---\n\n{body}\n", encoding="utf-8")

    topics = gp.load_yaml(gp.TOPICS_CONFIG)["topics"]
    live_urls = {t["blogger_url"] for t in topics if t.get("blogger_url")}
    problems += check_post.check(slug, gp.load_yaml(gp.SITE_CONFIG), live_urls, log=lambda text: note(stage, text))
    state.update(slug=slug, new_topics=clean_topics(meta.get("new_topics"), plan, known))
    return problems, state


def cmd_assemble(stage: Path, _transcript) -> str:
    require_markdown()
    reapply_parked(load_json(stage / "state.json"))
    problems, state = assemble(stage)
    if problems:
        write_prompt(stage, "fix.prompt.txt", "\n".join(f"- {one_line(p, 400)}" for p in problems[:40]))
        raise Stop(GATE, f"{len(problems)} problem(s): {problems[0]}", problems)
    (stage / "problems.txt").unlink(missing_ok=True)
    save_json(stage / "state.json", state)
    return f"slug={state['slug']} new_topics={len(state['new_topics'])}"


def cmd_commit(stage: Path, _transcript) -> str:
    state = load_json(stage / "state.json")
    if state["new_topics"]:
        save_json(stage / "new_topics.json", state["new_topics"])
        note(stage, must(claude_post("add-topics", stage / "new_topics.json"), "add-topics"))
    proc = claude_post("finalize", f"--title={state['topic']}", f"--slug={state['slug']}", timeout=900)
    note(stage, f"finalize rc={proc.returncode}\n{proc.stdout}\n{proc.stderr}")
    if "FINALIZE FAILED" in proc.stdout:
        raise Stop(GATE, "finalize refused the post", proc.stdout.split("\n"))
    if proc.returncode != 0 or "pushed to main" not in proc.stdout:
        raise Stop(INTERNAL, f"finalize could not commit or push (rc={proc.returncode})")
    return f"COMMITTED {state['slug']}"


# ── main ─────────────────────────────────────────────────────────────────────

COMMANDS = {"plan": cmd_plan, "research-done": cmd_research_done, "photos": cmd_photos,
            "write-done": cmd_write_done, "assemble": cmd_assemble, "commit": cmd_commit}


class Parser(argparse.ArgumentParser):
    def error(self, message):  # argparse's own exit code 2 means "no topic" here
        self.exit(INTERNAL, f"{message}\n")


def main(argv: list[str] | None = None) -> int:
    ap = Parser()
    ap.add_argument("cmd", choices=COMMANDS)
    ap.add_argument("--stage", type=Path, required=True)
    ap.add_argument("--transcript", type=Path)
    args = ap.parse_args(argv)
    if args.cmd.endswith("-done") and not args.transcript:
        ap.error("--transcript is required")
    stage = args.stage.resolve()
    if stage.is_relative_to(gp.ROOT.resolve()):
        ap.error("--stage must be outside the repository")
    stage.mkdir(parents=True, exist_ok=True)
    try:
        code, line = OK, COMMANDS[args.cmd](stage, args.transcript)
    except Stop as exc:
        code, line = exc.code, exc.line
        if exc.problems is not None:
            (stage / "problems.txt").write_text("\n".join(exc.problems) + "\n", encoding="utf-8")
    except Exception as exc:  # noqa: BLE001 - the wrapper only sees the code and the line
        note(stage, traceback.format_exc())
        code, line = INTERNAL, f"{type(exc).__name__}: {exc}"
    print(one_line(line, 300).encode("ascii", "replace").decode())
    return code


if __name__ == "__main__":
    sys.exit(main())
