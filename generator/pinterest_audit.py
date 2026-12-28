#!/usr/bin/env python3
"""Daily read-only check: do we still know every pin on the profile?

GET /v5/pins is not a complete list. On 2026-12-28 the profile showed 142
pins and the API listed 136; the six it left out all carried Pinterest's own
"unsafe" flag. One of them pointed at a pruned post, so the 2026-11-09
clean-up of dead-link pins never saw it and it kept sending people to a 404.

So the pins are remembered in data/pinterest_pins.json (id -> title, link).
Every run:

  1. adds the pins the API lists and the ids recorded in config/topics.yml;
  2. asks for each remembered pin the listing left out, one by one;
  3. compares the total with the pin count Pinterest reports for the account;
  4. finds pins whose link is not a live post.

Anything new is written to the run summary and sent by KakaoTalk once; it is
not repeated on later runs unless it goes away and comes back. This script
never creates, edits or deletes a pin, and a failure here is a warning, never
a failed run.

    python generator/pinterest_audit.py            # check, update the ledger, alert
    python generator/pinterest_audit.py --dry-run  # check only: no file, no message
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import requests

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "generator"))

import kakao_client  # noqa: E402
import pinterest_client as pc  # noqa: E402
from pinterest_bulk_sync import link_key, production_access_token  # noqa: E402
from pinterest_publish import TOPICS_CONFIG, load_yaml, step_summary  # noqa: E402

LEDGER = ROOT / "data" / "pinterest_pins.json"
PROFILE_URL = "https://www.pinterest.com/qo5928/_created/"


def load_ledger() -> dict:
    data = {}
    if LEDGER.exists():
        data = json.loads(LEDGER.read_text(encoding="utf-8"))
    data.setdefault("pins", {})
    data.setdefault("reported", [])
    return data


def save_ledger(data: dict) -> None:
    data["pins"] = dict(sorted(data["pins"].items()))
    data["reported"] = sorted(data["reported"])
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    LEDGER.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")


def recorded_pins(topics_data: dict) -> dict[str, dict]:
    """pin id -> {title, link} for the pins topics.yml says we created."""
    live = {t.get("published_slug"): t for t in topics_data.get("topics", []) if t.get("blogger_url")}
    out = {}
    for t in topics_data.get("topics", []):
        for key in ("pinterest_pin_id", "pinterest_refresh_pin_id", "pinterest_bulk_pin_id"):
            pid = str(t.get(key) or "")
            if pid.isdigit():
                out[pid] = {"title": t.get("title") or "",
                            "link": t.get("blogger_url") or t.get("drafted_url") or t.get("retired_url") or ""}
        for entry in t.get("pinterest_repin_queue") or []:
            pid = str(entry.get("pin_id") or "")
            if pid.isdigit():
                target = live.get(entry.get("target")) or {}
                out[pid] = {"title": entry.get("title") or "", "link": target.get("blogger_url") or ""}
    return out


def deleted_ids(topics_data: dict) -> set[str]:
    return {str(d.get("id")) for t in topics_data.get("topics", [])
            for d in t.get("pinterest_deleted_pins") or []}


def live_paths(topics_data: dict) -> set[str]:
    return {link_key(t["blogger_url"]) for t in topics_data.get("topics", [])
            if t.get("status") == "published" and t.get("blogger_url")}


def update_ledger(ledger: dict, topics_data: dict, listed: list[dict]) -> None:
    pins = ledger["pins"]
    for pid, info in recorded_pins(topics_data).items():
        pins.setdefault(pid, info)
    for pin in listed:
        # The API's own link wins: it is where the pin really goes.
        pins[str(pin["id"])] = {"title": pin.get("title") or "", "link": pin.get("link") or ""}
    for pid in deleted_ids(topics_data):
        pins.pop(pid, None)


def all_pins(token: str, topics_data: dict) -> list[dict]:
    """list_pins() plus the remembered pins it left out."""
    listed = pc.list_pins(token)
    ledger = load_ledger()
    update_ledger(ledger, topics_data, listed)
    seen = {str(p["id"]) for p in listed}
    return listed + [{"id": pid, **info, "unlisted": True}
                     for pid, info in ledger["pins"].items() if pid not in seen]


def find_problems(ledger: dict, topics_data: dict, unlisted: dict[str, int],
                  account_count: int | None) -> dict[str, str]:
    """key -> one line for a person. Keys are stable, so a known problem is
    reported once."""
    live, out = live_paths(topics_data), {}
    for pid, info in ledger["pins"].items():
        name = info.get("title") or pid
        if link_key(info.get("link")) not in live:
            out[f"dead:{pid}"] = f"없는 글로 가는 핀: {name}"
        if pid in unlisted:
            out[f"unlisted:{pid}"] = f"API 목록에 없는 핀(응답 {unlisted[pid]}): {name}"
    known = len(ledger["pins"])
    if account_count is not None and account_count != known:
        out[f"count:{account_count - known:+d}"] = (
            f"핀 수가 다름: Pinterest {account_count}개, 기록 {known}개")
    return out


def check(dry_run: bool) -> int:
    token = production_access_token()
    if token is None:
        print("::warning::Pinterest not configured; pin check skipped.")
        return 0
    topics_data = load_yaml(TOPICS_CONFIG)
    listed = pc.list_pins(token)
    account = pc.get_user_account(token)
    boards = pc.list_boards(token)

    ledger = load_ledger()
    update_ledger(ledger, topics_data, listed)
    seen = {str(p["id"]) for p in listed}
    unlisted = {}
    for pid in ledger["pins"]:
        if pid not in seen:
            unlisted[pid], _ = pc.get_pin(token, pid)

    count = account.get("pin_count")
    board_counts = [b.get("pin_count") for b in boards]
    print(f"Pins: {len(listed)} listed, {len(unlisted)} remembered but not listed, "
          f"{len(ledger['pins'])} known; account pin_count={count}, "
          f"boards={sum(c or 0 for c in board_counts)}")
    problems = find_problems(ledger, topics_data, unlisted,
                             count if isinstance(count, int) else None)
    new = [k for k in problems if k not in ledger["reported"]]
    for key, line in problems.items():
        print(f"  {'NEW ' if key in new else ''}[{key}] {line}")
    if dry_run:
        return 0

    ledger["reported"] = list(problems)
    save_ledger(ledger)
    if not new:
        print("Nothing new to report.")
        return 0
    lines = [problems[k] for k in new]
    print(f"::warning::Pinterest pin check: {len(new)} new finding(s)")
    step_summary("## ⚠️ Pinterest 핀 점검: 새로 확인된 것\n\n"
                 + "\n".join(f"- {line}" for line in lines)
                 + "\n\n핀은 자동으로 바꾸거나 지우지 않습니다.\n")
    try:
        kakao_client.notify("⚠️ Pinterest 핀 점검\n" + "\n".join(lines), PROFILE_URL, "핀 보기")
    except SystemExit as e:
        print(f"::warning::KakaoTalk alert failed: {e}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="Report only: write nothing, send nothing")
    args = ap.parse_args()
    try:
        return check(args.dry_run)
    except (SystemExit, requests.RequestException) as e:
        # Pinning and its records matter more than this check.
        print(f"::warning::Pinterest pin check skipped: {e}")
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
