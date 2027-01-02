# Scheduled post: how it is written

`scripts/claude-publish.ps1` (Mon, Wed, Fri 20:43 KST) writes, checks and commits ONE new post.
GitHub Actions publishes it to Blogger the same night. This replaced the API pipeline
(`generator/generate_post.py`) on 2026-10-11. Do not run anything that calls the Anthropic API.

This file is an overview for people and for sessions working on the repository. No session follows
it. The two headless sessions get these instead:

| Step | Who | Can use | Result |
|---|---|---|---|
| `plan` | `generator/publish_stage.py` | files, git | topic, research prompt |
| research | Claude, `generator/CLAUDE_RESEARCH.md` | WebSearch, WebFetch | dossier, as text |
| `research-done`, `photos` | `publish_stage.py` | files, Openverse | checked dossier, photo candidates |
| writing | Claude, `generator/CLAUDE_WRITE.md` | files in one folder | `out/post.md`, images, `out/meta.json` |
| `write-done`, `assemble` | `publish_stage.py` | files, Openverse | checked post in the worktree |
| `commit` | `publish_stage.py`, then `claude_post.py finalize` | git | commit and push to `main` |

Why it is split (2026-12-31): one session used to read the web and also run Python and push. A
hidden instruction on a web page could have reached all of that. Now the session that reads the web
has no files or commands, the session that writes has no web or commands, and only fixed code
commits. Keep it that way:
- Don't add a tool to either session. `RESEARCH_TOOLS` and `WRITE_TOOLS` in `publish_stage.py` and
  the arguments in `claude-publish.ps1` must match.
- Don't run code from the writing folder, and don't copy anything from it except the four files that
  `assemble` reads.
- Text that came from a session is data: never build a shell command from it.

The folders are in `%LOCALAPPDATA%\hearth-publish\<yyyy-MM-dd_HHmm>\`, outside the repository, and
are deleted after 14 days. `stage.log` there has the details behind each log line, and
`problems.txt` says why a post was refused. The run log and both transcripts are in
`logs/claude-publish/`.

To write or repair a post by hand, use a normal Claude Code session and
`python generator/check_post.py <slug>`.
