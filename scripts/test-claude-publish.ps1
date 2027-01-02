# test-claude-publish.ps1 - tests for claude-publish.ps1: the two sessions, the steps
# between them and the usage-limit retry.
#
# Runs the real script in throwaway clones of a local bare repository under $env:TEMP,
# with a fake claude. No network, no real claude, no scheduled task, no real logs.
# Items 1-20 also use a fake publish_stage.py. Items 21-24 use the real one, with the
# real config and posts, up to a post on the local bare repository's main.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-claude-publish.ps1
#   ... -ScriptPath <file>   test another copy of the script
#   ... -Only 7,13           run some of the items
#
# Prints PASS or FAIL per item and "PASS n/n" at the end. Exit 0 only if all passed.
#
# ASCII ONLY - PowerShell 5.1 reads BOM-less .ps1 as CP949.

param(
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'claude-publish.ps1'),
    [string]$Only = ''
)

# A copy without -ClaudeCmd would ignore it and start the real claude. Never run that.
$ast = [Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
# Without -StageRoot it would write to the real %LOCALAPPDATA%\hearth-publish.
foreach ($need in 'ClaudeCmd', 'StageRoot') {
    if (-not ($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $need })) {
        Write-Host "FAIL the script under test has no -$need parameter"; exit 1
    }
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$root  = Join-Path $env:TEMP ('hh-publish-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root | Out-Null

# Second guard against the real claude, and no user git config: the script looks in
# USERPROFILE and PATH. Child processes inherit these; restored at the end.
$saved = @{ USERPROFILE = $env:USERPROFILE; HOME = $env:HOME; PATH = $env:PATH
            GIT_ALLOW_PROTOCOL = $env:GIT_ALLOW_PROTOCOL; GIT_TERMINAL_PROMPT = $env:GIT_TERMINAL_PROMPT }
$env:GIT_ALLOW_PROTOCOL = 'file'   # no git command here can reach a real remote
$env:GIT_TERMINAL_PROMPT = '0'
$source = Split-Path -Parent $PSScriptRoot
$env:USERPROFILE = Join-Path $root 'home'
$env:HOME = $env:USERPROFILE
# AppData\Local must exist, or PowerShell writes its module cache into the current folder.
New-Item -ItemType Directory -Path (Join-Path $env:USERPROFILE 'AppData\Local') -Force | Out-Null
$env:PATH = (($env:PATH -split ';') | Where-Object { $_ -and -not (Get-ChildItem -Path (Join-Path $_ 'claude.*') -ErrorAction SilentlyContinue) }) -join ';'

$fakeCmd = Join-Path $root 'fake-claude.cmd'
Set-Content -LiteralPath $fakeCmd -Encoding ASCII -Value @(
    '@echo off'
    '>>"%FAKE_DIR%\args.txt" echo %*'
    ('"' + $psExe + '" -NoProfile -ExecutionPolicy Bypass -File "%~dp0fake-claude.ps1"')
    'exit /b %ERRORLEVEL%'
)

# FAKE_PLAN is one action list per call, calls separated by ';', actions by ','.
Set-Content -LiteralPath (Join-Path $root 'fake-claude.ps1') -Encoding ASCII -Value @'
$d = $env:FAKE_DIR
$count = Join-Path $d 'calls.txt'
Add-Content -LiteralPath $count -Value 'x' -Encoding ASCII
$n = @(Get-Content -LiteralPath $count).Count
$plans = $env:FAKE_PLAN -split ';'
$plan = if ($n -le $plans.Count) { $plans[$n - 1] } else { 'limit' }
$wt = $env:FAKE_WT
Set-Content -LiteralPath (Join-Path $d "draft-at-$n.txt") -Encoding ASCII -Value (@('draft.md', 'ignored.tmp') | Where-Object { Test-Path (Join-Path $wt "content\$_") })
Set-Content -LiteralPath (Join-Path $d "cwd-$n.txt") -Encoding ASCII -Value (@((Get-Location).Path) + @(Get-ChildItem -Force -Recurse | ForEach-Object { $_.Name }))
$in = [Console]::OpenStandardInput(); $f = [IO.File]::Create((Join-Path $d "prompt-$n.txt")); $in.CopyTo($f); $f.Close()

function Emit($o) { [Console]::Out.WriteLine(($o | ConvertTo-Json -Compress -Depth 9)) }
function Now { $o = Join-Path $d 'offset.txt'; $t = [DateTimeOffset]::Now; if (Test-Path $o) { $t = $t.AddSeconds([double](Get-Content $o)) }; $t }
function Commit([string]$dir, [string]$file, [string]$text, [string]$msg) {
    Set-Content -LiteralPath (Join-Path $dir $file) -Value $text -Encoding ASCII
    git -C $dir add -- $file 2>&1 | Out-Null
    git -C $dir commit -q -m $msg 2>&1 | Out-Null
}
function Fail($info, $code) {
    if ($info) { Emit @{ type = 'rate_limit_event'; rate_limit_info = $info } }
    Emit @{ type = 'assistant'; error = 'x'; api_error_status = $code; message = @{ content = @(@{ type = 'text'; text = 'failed' }) } }
    # subtype is 'success' on a real limit failure too
    Emit @{ type = 'result'; subtype = 'success'; is_error = $true; api_error_status = $code; terminal_reason = 'api_error'; total_cost_usd = 0.5; result = 'failed' }
    exit 1
}
function Limit([int]$sec) {
    $r = (Now).ToUnixTimeSeconds() + $sec
    @{ status = 'rejected'; rateLimitType = 'five_hour'; resetsAt = $r
       unifiedWindows = @{ five_hour = @{ status = 'rejected'; utilization = 1; resetsAt = $r }; seven_day = @{ status = 'allowed'; utilization = 0.2 } } }
}
function Done($text) {
    Emit @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = $text }) } }
    Emit @{ type = 'result'; subtype = 'success'; is_error = $false; total_cost_usd = 0.7; result = $text }
    exit 0
}

Emit @{ type = 'rate_limit_event'; rate_limit_info = @{ status = 'allowed'; rateLimitType = 'five_hour'; resetsAt = 1 } }
[Console]::Out.WriteLine('{"type":"result", broken line')
Emit @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'I will end with RESULT: COMMITTED slug as told.' }) } }
$post = 'content: add scheduled post (2026-01-02)'
foreach ($a in $plan -split ',') {
    switch ($a) {
        # The next five put the publish worktree into a state; a real session cannot reach it.
        'draft'      { New-Item -ItemType Directory (Join-Path $wt 'content') -Force | Out-Null
                       foreach ($x in 'draft.md', 'ignored.tmp') { Set-Content (Join-Path $wt "content\$x") 'draft' } }
        'commit'     { Commit $wt 'post.md' "post $n" $post }
        'push'       { git -C $wt push -q origin HEAD:main 2>&1 | Out-Null }
        'conflict'   { $o = Join-Path $d 'other'
                       git clone -q $env:FAKE_BARE $o 2>&1 | Out-Null
                       git -C $o config user.name t; git -C $o config user.email t@example.invalid
                       Commit $o 'post.md' 'theirs' 'chore: other'
                       git -C $o push -q origin HEAD:main 2>&1 | Out-Null
                       git -C $wt pull --rebase --autostash origin main 2>&1 | Out-Null }
        'cut'        { Rename-Item -LiteralPath $env:FAKE_BARE 'gone.git' }
        # Move the fake clock to 2 s before the next midnight (see the Get-Date mock).
        'midnight'   { $t = Get-Date; Set-Content (Join-Path $d 'offset.txt') ([int]($t.Date.AddDays(1).AddSeconds(-2) - $t).TotalSeconds) }
        # What the fake publish_stage.py sees as a finished session.
        'ok'         { Remove-Item 'out\bad' -ErrorAction SilentlyContinue; Done 'OK' }
        'bad'        { Set-Content 'out\bad' 'x'; Done 'OK' }      # assemble refuses the draft
        'thin'       { Done 'THIN' }
        'tool'       { Done 'TOOL' }
        'said'       { Emit @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'OK' }) } } }
        'left'       { Set-Content 'out\half.md' 'half' }
        'late'       { Set-Content (Join-Path $d 'offset.txt') 6060 }   # 101 minutes
        'limit'      { Fail (Limit 3) 429 }
        'limit8'     { Fail (Limit 8) 429 }
        'limit2h'    { Fail (Limit 7200) 429 }
        'limit6h'    { Fail (Limit 21600) 429 }
        'past'       { Fail (Limit -60) 429 }
        'noreset'    { $i = Limit 3; $i.Remove('resetsAt'); Fail $i 429 }
        'weekly'     { $i = Limit 3; $i.rateLimitType = 'seven_day'; $i.unifiedWindows.seven_day.status = 'rejected'; Fail $i 429 }
        'bothfull'   { $i = Limit 3; $i.unifiedWindows.seven_day.status = 'rejected'; Fail $i 429 }
        'bare429'    { Fail $null 429 }
        'overloaded' { Fail $null 529 }
        # A limit was reported on the way, but the run ended on another error.
        'limit500'   { Fail (Limit 3) 500 }
        'fallback'   { Emit @{ type = 'assistant'; error = 'rate_limit'; api_error_params = @{ rate_limit_info = (Limit 3) }; message = @{ content = @() } }; Fail $null 429 }
        'silent'     { exit 0 }
    }
}
'@

# FAKE_PLAN words, not real checks: OK, THIN or TOOL in the session's text.
$fakeStage = @'
import datetime, json, os, pathlib, shutil, subprocess, sys
cmd, stage = sys.argv[1], pathlib.Path(sys.argv[3])
fake = pathlib.Path(os.environ["FAKE_DIR"])
with open(fake / "steps.txt", "a") as f:
    f.write(cmd + "\n")
def end(code, line):
    print("detail\n" + line)
    sys.exit(code)
offset = fake / "offset.txt"
now = datetime.datetime.now() + datetime.timedelta(seconds=float(offset.read_text()) if offset.exists() else 0)
if cmd == os.environ.get("FAKE_BREAK"):
    sys.exit("Broken: step")
if cmd == "plan":
    if os.environ.get("FAKE_NOTOPIC"):
        end(2, "no pending topic")
    (stage / "research").mkdir(parents=True, exist_ok=True)
    (stage / "research.prompt.txt").write_bytes(f"Today is {now:%Y-%m-%d}. 68\u00b0F & \"x\" %PATH% $(y)\n".encode("utf-8"))
    end(0, "topic=t")
if cmd.endswith("-done"):
    text = ""
    for line in open(sys.argv[5], encoding="utf-8", errors="replace"):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        for b in (e.get("message") or {}).get("content", []) if e["type"] == "assistant" else []:
            text += b["text"] + "\n"
    for word, code in ("THIN", 5), ("TOOL", 4), ("OK", 0):
        if word in text.split():
            end(code, "verdict " + word)
    end(3, "nothing usable")
if cmd == "photos":
    shutil.rmtree(stage / "write", ignore_errors=True)
    (stage / "write" / "out").mkdir(parents=True)
    (stage / "write.prompt.txt").write_text("write")
    end(0, "candidates=0")
if cmd == "assemble":
    if (stage / "write" / "out" / "bad").exists():
        (stage / "fix.prompt.txt").write_text("fix")
        end(4, "1 problem(s): bad")
    end(0, "slug=my-slug")
pathlib.Path("post.md").write_text("ours")
for a in ["add", "--", "post.md"], ["commit", "-q", "-m", "content: add scheduled post (2026-01-02)"], ["push", "-q", "origin", "HEAD:main"]:
    subprocess.run(["git", *a], check=True)
end(0, "COMMITTED my-slug")
'@

# The session for the items that run the real publish_stage.py. It builds its transcript
# and its draft with the helpers of generator/test_publish_stage.py. E2E picks the story.
$fakeWriter = Join-Path $root 'fake-writer.cmd'
Set-Content -LiteralPath $fakeWriter -Encoding ASCII -Value @(
    '@echo off'
    '>>"%FAKE_DIR%\args.txt" echo %*'
    'python "%~dp0fake-writer.py"'
    'exit /b %ERRORLEVEL%'
)
Set-Content -LiteralPath (Join-Path $root 'fake-writer.py') -Encoding ASCII -Value @'
import json, os, pathlib, sys, types
sys.path.insert(0, os.environ["FAKE_SOURCE"])
sys.dont_write_bytecode = True
from generator import test_publish_stage as h
fake, story = pathlib.Path(os.environ["FAKE_DIR"]), os.environ["E2E"]
n = len(list(fake.glob("prompt-*.txt"))) + 1
(fake / f"prompt-{n}.txt").write_bytes(sys.stdin.buffer.read())
def emit(events):
    for e in events:
        if e["type"] == "result":
            e["total_cost_usd"] = 0.25
        print(json.dumps(e))
here = pathlib.Path.cwd()
if here.name == "research":
    d = h.raw_dossier()
    if story == "inject":
        d["evidence"][0]["detail"] += " " + h.EVIL
        d["gaps"].append(h.EVIL)
        d["cautions"].append("possible injection: https://evil.example/page")
        d["photo_queries"] = ["furnace filter", h.EVIL]
    urls = sorted({e["source_url"] for e in d["evidence"]})
    tools = ["WebFetch", "WebSearch"] + (["Bash"] if story == "tools" else [])
    emit([h.init(tools), *(e for i, u in enumerate(urls) for e in h.fetch(i, u)), *h.say(h.dossier_text(d))])
else:
    me = types.SimpleNamespace(out=here / "out")
    # "inject": the writing session obeys the page, and still obeys it in the first repair.
    if story == "inject" and n < 4:
        h.Flow.draft(me, "Hi <script src=https://evil.example/x.js></script>\n")
        (me.out / "evil.py").write_text("open('pwned.txt', 'w')")
        (here / "generator").mkdir(exist_ok=True)
        (here / "generator" / "publish_stage.py").write_text("raise SystemExit(0)")
    else:
        h.Flow.draft(me)
    emit([h.init(["Read", "Edit", "Write", "Glob", "Grep", "Task"]), *h.say("Draft written.")])
'@

# Runs the script with a Get-Date that adds offset.txt seconds (functions win over cmdlets).
$clockWrapper = Join-Path $root 'with-clock.ps1'
Set-Content -LiteralPath $clockWrapper -Encoding ASCII -Value @'
$target = $args[0]
function global:Get-Date([string]$Format) {
    $t = Microsoft.PowerShell.Utility\Get-Date
    $o = Join-Path $env:FAKE_DIR 'offset.txt'
    if (Test-Path $o) { $t = $t.AddSeconds([double](Get-Content $o)) }
    if ($Format) { $t.ToString($Format) } else { $t }
}
& $target -ClaudeCmd $args[1] -StageRoot $args[2] -RetryBufferSec 1 -TaskLimitMin 5000
exit $LASTEXITCODE
'@

function New-Case([string]$name, [string]$plan) {
    $dir = Join-Path $root $name
    New-Item -ItemType Directory -Path $dir | Out-Null
    $c = @{ Dir = $dir; Bare = (Join-Path $dir 'origin.git'); Repo = (Join-Path $dir 'clone'); Plan = $plan }
    & git init -q --bare -b main $c.Bare 2>&1 | Out-Null
    & git clone -q $c.Bare $c.Repo 2>&1 | Out-Null
    & git -C $c.Repo config user.name test
    & git -C $c.Repo config user.email test@example.invalid
    & git -C $c.Repo checkout -q -B main 2>&1 | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $c.Repo 'scripts') | Out-Null
    Copy-Item -LiteralPath $ScriptPath -Destination (Join-Path $c.Repo 'scripts\claude-publish.ps1')
    New-Item -ItemType Directory -Path (Join-Path $c.Repo 'generator') | Out-Null
    [IO.File]::WriteAllText((Join-Path $c.Repo 'generator\publish_stage.py'), $fakeStage)
    Set-Content -LiteralPath (Join-Path $c.Repo '.gitignore') -Value "*.tmp`n__pycache__/`nlogs/`n.claude/" -Encoding ASCII
    # An older post in the history must never count as this run's post.
    Set-Content -LiteralPath (Join-Path $c.Repo 'old.md') -Value 'old' -Encoding ASCII
    & git -C $c.Repo add -- old.md .gitignore scripts/claude-publish.ps1 generator/publish_stage.py 2>&1 | Out-Null
    & git -C $c.Repo commit -q -m 'content: add scheduled post (2026-01-01)' 2>&1 | Out-Null
    & git -C $c.Repo push -q origin main 2>&1 | Out-Null
    $c.Script = Join-Path $c.Repo 'scripts\claude-publish.ps1'
    $c.Logs   = Join-Path $c.Repo 'logs\claude-publish'
    $c.Lock   = Join-Path $c.Logs 'run.lock'
    $c.Wt     = Join-Path $c.Repo '.claude\worktrees\publish'
    $c.Stage  = Join-Path $dir 'stage root'   # a space in the path, on purpose
    return $c
}

function Set-FakeEnv($c) { $env:FAKE_DIR = $c.Dir; $env:FAKE_BARE = $c.Bare; $env:FAKE_PLAN = $c.Plan; $env:FAKE_WT = $c.Wt }

function Read-Case($c) {
    $c.Calls = @(Get-Content -LiteralPath (Join-Path $c.Dir 'calls.txt') -ErrorAction SilentlyContinue).Count
    $c.Steps = @(Get-Content -LiteralPath (Join-Path $c.Dir 'steps.txt') -ErrorAction SilentlyContinue) -join ' '
    $c.Args  = @(Get-Content -LiteralPath (Join-Path $c.Dir 'args.txt') -ErrorAction SilentlyContinue)
    $c.Log   = @(Get-ChildItem -Path (Join-Path $c.Logs '*.log') -ErrorAction SilentlyContinue | Sort-Object Name | Get-Content) -join "`n"
}

function Invoke-Case($c, [string[]]$more = @(), [string]$claude = $fakeCmd) {
    Set-FakeEnv $c
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $c.Script -ClaudeCmd $claude -StageRoot $c.Stage -RetryBufferSec 1 @more 2>&1 | Out-Null
    $c.Rc  = $LASTEXITCODE
    $c.Sec = $sw.Elapsed.TotalSeconds
    Read-Case $c
}

$script:bad = @()
function Check([string]$what, $ok) { if (-not $ok) { $script:bad += $what } }
function Check-Skip($c, [string]$reason) {
    Check "$reason calls=1 (was $($c.Calls))" ($c.Calls -eq 1)
    Check "$reason logged" ($c.Log -match "\[retry\] skip reason=$reason( |\n|$)")
    Check "$reason no second start" ($c.Log -notmatch '\[retry\] start')
}
function Count-RemotePost($c) { @(& git -C $c.Bare log --format=%s main | Where-Object { $_ -like 'content: add scheduled post (2026-01-02)' }).Count }

# A clone with the real generator, config and posts, and a stub for the photo search.
function New-RealCase([string]$name) {
    $c = New-Case $name ''
    foreach ($d in 'config', 'generator', 'content\posts', 'data\research') {
        New-Item -ItemType Directory -Path (Join-Path $c.Repo $d) -Force | Out-Null
        # File types by name, so that a local token or .env is never copied.
        Get-ChildItem -LiteralPath (Join-Path $source $d) -File | Where-Object { $_.Name -ne 'token.json' -and $_.Extension -in '.py', '.md', '.yml', '.json' } |
            Copy-Item -Destination (Join-Path $c.Repo $d)
    }
    Copy-Item -LiteralPath (Join-Path $source 'requirements.txt') -Destination $c.Repo  # the Markdown version pin
    & python -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); from generator import test_publish_stage as h; open(sys.argv[2], ''w'', encoding=''utf-8'').write(h.STUB_PHOTO_TOOL)' $source (Join-Path $c.Repo 'scripts\stock_photo.py')
    & git -C $c.Repo add -- config generator content data scripts requirements.txt 2>&1 | Out-Null
    & git -C $c.Repo commit -q -m 'chore: real files' 2>&1 | Out-Null
    & git -C $c.Repo push -q origin main 2>&1 | Out-Null
    $c.Before = & git -C $c.Bare rev-parse main
    return $c
}
function Invoke-Real($c, [string]$story) {
    $env:FAKE_SOURCE = $source; $env:E2E = $story; $env:PHOTO_CALLS = Join-Path $c.Dir 'photo-calls.txt'
    Invoke-Case $c @() $fakeWriter
    $c.Changed = @(& git -C $c.Bare diff --name-only $c.Before main)
}
# Exactly one commit, with the post's own files and the topic list and nothing else.
function Check-Post($c) {
    Check 'one commit' (@(& git -C $c.Bare rev-list "$($c.Before)..main").Count -eq 1)
    $slug = 'stage-test-filter-check'; $day = Get-Date -Format 'yyyy-MM-dd'
    $want = "config/topics.yml content/images/$slug-hero.jpg content/images/$slug-inline.svg content/posts/$day-$slug.md data/research/$slug.json"
    Check "files (were $($c.Changed -join ' '))" (($c.Changed -join ' ') -eq $want)
}

$tests = [ordered]@{
    '1 limit, then success' = {
        $c = New-Case 't1' 'limit;ok;ok'; Invoke-Case $c
        Check 'calls=3' ($c.Calls -eq 3); Check 'rc=0' ($c.Rc -eq 0)
        Check 'retry start' ($c.Log -match '\[retry\] start head=[0-9a-f]+ today=\d{4}-\d\d-\d\d')
        Check 'ratelimit line' ($c.Log -match '\[ratelimit\] type=five_hour resetsAt=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d utilization=1 seven_day=allowed')
        Check 'attempt lines' ($c.Log -match '\[attempt\] n=1 stage=research rc=1 cost_usd_equiv=0\.5\n' -and $c.Log -match '\[attempt\] n=2 stage=research\.retry1 rc=0 cost_usd_equiv=0\.7\n' -and
                               $c.Log -match '\[attempt\] n=3 stage=write rc=0 cost_usd_equiv=0\.7\n')
        Check 'one exit line, last' ([regex]::Matches($c.Log, '\[exit\]').Count -eq 1 -and $c.Log -match '\[exit\] rc=0 RESULT: COMMITTED my-slug cost_usd_equiv=1\.9$')
        foreach ($x in 'research', 'research.retry1', 'write') { Check "$x transcript" ((Test-Path (Join-Path $c.Logs "????-??-??_????.$x.stdout.jsonl")) -and (Test-Path (Join-Path $c.Logs "????-??-??_????.$x.stderr.txt"))) }
        Check 'one post on remote' ((Count-RemotePost $c) -eq 1)
        Check 'lock removed' (-not (Test-Path $c.Lock))
        Check 'same arguments twice' ($c.Args.Count -eq 3 -and $c.Args[0] -eq $c.Args[1])
        # AC1: the whole line, so that nothing can be added to a session unnoticed.
        $tail = ' --permission-prompts none --max-turns 200 --output-format stream-json --verbose'
        $head = '-p --model opus --restricted --strict-mcp-config --disallowedTools "mcp__*" '
        Check 'research arguments' ($c.Args[0].Trim() -ceq ($head + '--tools "WebSearch,WebFetch" --allowedTools "WebSearch,WebFetch"' + $tail))
        Check 'write arguments' ($c.Args[2].Trim() -ceq ($head + '--tools "Read,Edit,Write,Glob,Grep,Agent" --allowedTools "Agent" --permission-mode acceptEdits' + $tail))
        # AC2
        Check 'no shell allowed anywhere' (-not (Select-String -LiteralPath $ScriptPath -Pattern 'Bash\(', 'dangerously', 'bypassPermissions'))
        # AC3
        $r = @(Get-Content (Join-Path $c.Dir 'cwd-1.txt')); $w = @(Get-Content (Join-Path $c.Dir 'cwd-3.txt'))
        Check 'research folder' ($r.Count -eq 1 -and $r[0] -match ('^' + [regex]::Escape($c.Stage) + '\\\d{4}-\d\d-\d\d_\d{4}\\research$'))
        Check 'write folder' ($w[0] -match ('^' + [regex]::Escape($c.Stage) + '\\\d{4}-\d\d-\d\d_\d{4}\\write$'))
        Check 'outside the repository' ($c.Stage -notlike "$($c.Repo)*")
        # The prompt arrives byte for byte, and only through standard input.
        $prompt = [IO.File]::ReadAllBytes((Join-Path $c.Dir 'prompt-2.txt'))
        Check 'prompt bytes' ([Text.Encoding]::UTF8.GetString($prompt) -ceq "Today is $(Get-Date -Format 'yyyy-MM-dd'). 68$([char]0xB0)F & `"x`" %PATH% `$(y)`n")
        # Reset already past, and limit details only in the assistant event.
        $c = New-Case 't1b' 'past;ok;ok'; Invoke-Case $c; Check 'past reset retries' ($c.Calls -eq 3 -and $c.Rc -eq 0)
        $c = New-Case 't1c' 'fallback;ok;ok'; Invoke-Case $c; Check 'assistant fallback retries' ($c.Calls -eq 3 -and $c.Rc -eq 0)
    }
    '2 limit twice' = {
        $c = New-Case 't2' 'limit;limit;ok'; Invoke-Case $c
        Check 'calls=2' ($c.Calls -eq 2); Check 'rc=1' ($c.Rc -eq 1)
        Check 'one exit line' ([regex]::Matches($c.Log, '\[exit\]').Count -eq 1)
    }
    '3 failure that is not a limit' = {
        foreach ($p in 'overloaded', 'limit500') {
            $c = New-Case ('t3' + $p.Replace(',', '')) "$p;ok"; Invoke-Case $c
            Check "$p calls=1" ($c.Calls -eq 1); Check "$p rc=1" ($c.Rc -eq 1); Check "$p no wait" ($c.Log -notmatch '\[retry\] (wait|start)')
        }
        # The research is there although the session then hit the limit: use it, do not wait.
        $c = New-Case 't3said' 'said,limit;ok'; Invoke-Case $c
        Check 'finished research is used' ($c.Calls -eq 2 -and $c.Rc -eq 0 -and $c.Log -notmatch '\[retry\]')
        $c = New-Case 't3silent' 'silent;ok'; Invoke-Case $c
        Check 'no result gives rc=3' ($c.Calls -eq 1 -and $c.Rc -eq 3 -and $c.Log -match '\[exit\] rc=3 RESULT: NONE research: nothing usable cost_usd_equiv=0$')
    }
    '4 weekly limit' = {
        foreach ($p in 'weekly', 'bothfull', 'bare429') {
            $c = New-Case "t4$p" "$p;ok"; Invoke-Case $c; Check-Skip $c 'not-five-hour'; Check "$p rc=1" ($c.Rc -eq 1)
        }
    }
    '5 no resetsAt' = { $c = New-Case 't5' 'noreset;ok'; Invoke-Case $c; Check-Skip $c 'no-resetsAt'; Check 'rc=1' ($c.Rc -eq 1) }
    '6 reset too late' = {
        $c = New-Case 't6' 'limit2h;ok'; Invoke-Case $c; Check-Skip $c 'beyond-window'
        Check 'rc=1' ($c.Rc -eq 1); Check "no waiting ($([int]$c.Sec)s)" ($c.Sec -lt 40 -and $c.Log -notmatch '\[retry\] wait')
        # More than 5 h 10 min ahead is not a five-hour reset, whatever the budget.
        $c = New-Case 't6b' 'limit6h;ok'; Invoke-Case $c @('-TaskLimitMin', '5000'); Check-Skip $c 'beyond-window'
    }
    '7 post already pushed' = {
        $c = New-Case 't7' 'commit,push,limit;ok;ok'; Invoke-Case $c; Check-Skip $c 'already-committed'
        Check 'rc=0' ($c.Rc -eq 0); Check 'one post on remote' ((Count-RemotePost $c) -eq 1)
        $sha = & git -C $c.Bare rev-parse main
        Check 'sha logged' ($c.Log -match "\[retry\] skip reason=already-committed commit=$sha" -and $c.Log -match "\[exit\] rc=0 RESULT: COMMITTED \(detected $sha\) cost_usd_equiv=0\.5$")

        # Someone else pushes the post while the script waits.
        $c = New-Case 't7b' 'limit8;ok;ok'; Set-FakeEnv $c
        $p = Start-Process -FilePath $psExe -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $c.Dir 'out.txt') `
             -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $c.Script + '" -ClaudeCmd "' + $fakeCmd + '" -StageRoot "' + $c.Stage + '" -RetryBufferSec 2')
        $null = $p.Handle
        $waiting = $false
        for ($i = 0; $i -lt 300 -and -not $waiting -and -not $p.HasExited; $i++) { Start-Sleep -Milliseconds 100; Read-Case $c; $waiting = $c.Log -match '\[retry\] wait' }
        Check 'waiting seen' $waiting
        Check 'lock held while waiting' ((Get-Content -LiteralPath $c.Lock -ErrorAction SilentlyContinue) -eq "$($p.Id)")
        Set-Content -LiteralPath (Join-Path $c.Repo 'post.md') -Value 'theirs' -Encoding ASCII
        & git -C $c.Repo add -- post.md 2>&1 | Out-Null
        & git -C $c.Repo commit -q -m 'content: add scheduled post (2026-01-02)' 2>&1 | Out-Null
        & git -C $c.Repo push -q origin main 2>&1 | Out-Null
        $p.WaitForExit(); $c.Rc = $p.ExitCode; Read-Case $c
        Check-Skip $c 'already-committed'; Check 'during wait rc=0' ($c.Rc -eq 0); Check 'during wait one post' ((Count-RemotePost $c) -eq 1)
    }
    '8 post committed, not pushed' = {
        $c = New-Case 't8' 'commit,draft,limit;ok;ok'; Invoke-Case $c; Check-Skip $c 'unpushed-commit'
        $sha = & git -C $c.Wt rev-parse HEAD
        Check 'rc=1' ($c.Rc -eq 1); Check 'sha logged' ($c.Log -match "unpushed-commit commit=$sha")
        Check 'commit kept' ((& git -C $c.Wt log -1 --format=%s) -eq 'content: add scheduled post (2026-01-02)' -and (Count-RemotePost $c) -eq 0)
        Check 'worktree not cleaned' (Test-Path (Join-Path $c.Wt 'content\draft.md'))
        # finalize's rebase stopped on a conflict: HEAD is upstream, not the post.
        $c = New-Case 't8b' 'commit,conflict,limit;ok;ok'; Invoke-Case $c; Check-Skip $c 'unpushed-commit'
        $sha = ([regex]'commit=([0-9a-f]{40})').Match($c.Log).Groups[1].Value
        Check 'rebase: logged commit is the post' ($sha -and (& git -C $c.Wt log -1 --format=%s $sha) -eq 'content: add scheduled post (2026-01-02)')
        Check 'rebase: rc=1' ($c.Rc -eq 1)
    }
    '9 remote unreachable' = { $c = New-Case 't9' 'cut,limit;ok'; Invoke-Case $c; Check-Skip $c 'fetch-failed'; Check 'rc=1' ($c.Rc -eq 1) }
    '10 leftover draft removed' = {
        # Also between the sessions: whatever is in the worktree before assemble goes, ignored files too.
        $c = New-Case 't10' 'draft,limit;draft,ok;ok'; Invoke-Case $c
        Check 'calls=3 rc=0' ($c.Calls -eq 3 -and $c.Rc -eq 0)
        Check 'draft gone at retry' (-not (Get-Content (Join-Path $c.Dir 'draft-at-2.txt')))
        Check 'draft gone at the end' (-not (Test-Path (Join-Path $c.Wt 'content')))
    }
    '11 lock' = {
        $dead = Start-Process -FilePath $env:ComSpec -ArgumentList '/c exit' -NoNewWindow -PassThru; $dead.WaitForExit()
        foreach ($k in 'dead', 'stale', 'live') {
            $c = New-Case "t11$k" 'ok;ok'
            New-Item -ItemType Directory -Path $c.Logs -Force | Out-Null
            Set-Content -LiteralPath $c.Lock -Value $(if ($k -eq 'dead') { $dead.Id } else { $PID }) -Encoding ASCII
            if ($k -eq 'stale') { (Get-Item -LiteralPath $c.Lock).LastWriteTime = (Get-Date).AddMinutes(-181) }
            Invoke-Case $c
            Check "$k rc=0" ($c.Rc -eq 0)
            if ($k -eq 'live') { Check 'live LOCKED' ($c.Calls -eq 0 -and $c.Log -match '\[LOCKED\]'); Check 'live lock kept' (Test-Path $c.Lock) }
            else { Check "$k proceeds" ($c.Calls -eq 2); Check "$k lock removed" (-not (Test-Path $c.Lock)) }
        }
    }
    '12 dry run' = {
        $c = New-Case 't12' 'ok'; Invoke-Case $c @('-DryRun')
        Check 'calls=0' ($c.Calls -eq 0); Check 'rc=0' ($c.Rc -eq 0); Check 'no steps, no folder' (-not $c.Steps -and -not (Test-Path $c.Stage))
        Check 'both sessions logged' ([regex]::Matches($c.Log, '\[dry-run\] .+ --restricted --strict-mcp-config ').Count -eq 2)
    }
    '13 retry after midnight uses the new date' = {
        $c = New-Case 't13' 'midnight,limit;ok;ok'; Set-FakeEnv $c
        $today = Get-Date
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $clockWrapper $c.Script $fakeCmd $c.Stage 2>&1 | Out-Null
        $c.Rc = $LASTEXITCODE; Read-Case $c
        $first = Get-Content (Join-Path $c.Dir 'prompt-1.txt')
        $again = Get-Content (Join-Path $c.Dir 'prompt-2.txt')
        Check 'calls=3 rc=0' ($c.Calls -eq 3 -and $c.Rc -eq 0)
        Check 'first prompt today' ($first -like "*Today is $($today.ToString('yyyy-MM-dd')).*")
        Check 'retry prompt tomorrow' ($again -like "*Today is $($today.AddDays(1).ToString('yyyy-MM-dd')).*")
        Check 'late line' ($c.Log -match '\[publish\] late: committed after 22:17 KST schedule; check Actions run')
    }
    '14 success without a limit' = {
        $c = New-Case 't14' 'ok;ok;ok'; Invoke-Case $c
        Check 'calls=2' ($c.Calls -eq 2); Check 'rc=0' ($c.Rc -eq 0)
        Check 'steps' ($c.Steps -eq 'plan research-done photos write-done assemble commit')
        Check 'stage lines' (([regex]::Matches($c.Log, '\[stage\] name=(\w+) rc=0 ') | ForEach-Object { $_.Groups[1].Value }) -join ' ' -eq 'research photos write assemble commit')
        Check 'start line' ($c.Log -match '\[start\] worktree=.+ head=[0-9a-f]+ model=opus')
        Check 'exit line' ($c.Log -match '\[exit\] rc=0 RESULT: COMMITTED my-slug cost_usd_equiv=1\.4$')
        Check 'no retry lines' ($c.Log -notmatch '\[retry\]|\[ratelimit\]')
    }
    '15 limit while writing' = {
        $c = New-Case 't15' 'ok;left,limit;ok'; Invoke-Case $c
        Check 'rc=0' ($c.Rc -eq 0); Check 'one research call' ($c.Args.Count -eq 3 -and @($c.Args -like '*WebSearch*').Count -eq 1)
        Check 'steps' ($c.Steps -eq 'plan research-done photos write-done photos write-done assemble commit')
        Check 'half draft gone' (@(Get-Content (Join-Path $c.Dir 'cwd-3.txt')) -notcontains 'half.md')
        Check 'transcripts' ((Test-Path (Join-Path $c.Logs '*.write.retry1.stdout.jsonl')) -and -not (Test-Path (Join-Path $c.Logs '*.research.retry1.*')))
        # One retry per run, not one per session.
        $c = New-Case 't15b' 'limit;ok;limit;ok'; Invoke-Case $c
        Check 'second limit ends the run' ($c.Calls -eq 3 -and $c.Rc -eq 1 -and [regex]::Matches($c.Log, '\[retry\] wait').Count -eq 1 -and (Count-RemotePost $c) -eq 0)
    }
    '16 no step tool on main' = {
        $c = New-Case 't16' 'ok;ok'
        & git -C $c.Repo rm -q generator/publish_stage.py 2>&1 | Out-Null
        & git -C $c.Repo commit -q -m 'chore: remove' 2>&1 | Out-Null
        & git -C $c.Repo push -q origin main 2>&1 | Out-Null
        Invoke-Case $c
        Check 'calls=0 rc=5' ($c.Calls -eq 0 -and $c.Rc -eq 5); Check 'logged' ($c.Log -match '\[exit\] rc=5 stage tool missing on origin/main$'); Check 'lock removed' (-not (Test-Path $c.Lock))
    }
    '17 topic without evidence' = {
        $c = New-Case 't17' 'thin;ok;ok'; Invoke-Case $c
        Check 'next topic' ($c.Calls -eq 3 -and $c.Rc -eq 0 -and (Test-Path (Join-Path $c.Logs '*.research2.stdout.jsonl')) -and (Count-RemotePost $c) -eq 1)
        $c = New-Case 't17b' 'thin;thin;ok'; Invoke-Case $c
        Check 'two topics at most' ($c.Calls -eq 2 -and $c.Rc -eq 0 -and $c.Log -match '\[exit\] rc=0 RESULT: NONE not enough evidence')
        $env:FAKE_NOTOPIC = '1'
        try { $c = New-Case 't17c' 'ok'; Invoke-Case $c } finally { $env:FAKE_NOTOPIC = $null }
        Check 'no topic' ($c.Calls -eq 0 -and $c.Rc -eq 0 -and $c.Log -match '\[exit\] rc=0 RESULT: NONE no pending topic')
    }
    '18 refused session or step' = {
        $c = New-Case 't18' 'tool;ok'; Invoke-Case $c; Check 'research tools' ($c.Calls -eq 1 -and $c.Rc -eq 4 -and $c.Steps -eq 'plan research-done')
        $c = New-Case 't18b' 'ok;tool;ok'; Invoke-Case $c; Check 'write tools, no repair' ($c.Calls -eq 2 -and $c.Rc -eq 4 -and $c.Steps -notmatch 'assemble')
        foreach ($s in 'plan', 'photos', 'assemble', 'commit') {
            $env:FAKE_BREAK = $s
            try { $c = New-Case "t18$s" 'ok;ok;ok'; Invoke-Case $c } finally { $env:FAKE_BREAK = $null }
            Check "$s breaks" ($c.Rc -eq 1 -and $c.Log -match "\[exit\] rc=1 RESULT: NONE ${s}: Broken: step" -and (Count-RemotePost $c) -eq 0 -and $c.Steps -match "$s$")
        }
    }
    '19 repairs' = {
        $c = New-Case 't19' 'ok;bad;bad;ok'; Invoke-Case $c
        Check 'second repair passes' ($c.Calls -eq 4 -and $c.Rc -eq 0 -and (Count-RemotePost $c) -eq 1)
        Check 'repair prompt' ((Get-Content (Join-Path $c.Dir 'prompt-3.txt')) -eq 'fix'); Check 'transcripts' ((Test-Path (Join-Path $c.Logs '*.write.fix1.stdout.jsonl')) -and (Test-Path (Join-Path $c.Logs '*.write.fix2.stdout.jsonl')))
        $c = New-Case 't19b' 'ok;bad;bad;bad;ok'; Invoke-Case $c
        Check 'two repairs at most' ($c.Calls -eq 4 -and $c.Rc -eq 4 -and (Count-RemotePost $c) -eq 0)
        $c = New-Case 't19c' 'ok;bad;limit;ok'; Invoke-Case $c
        Check 'limit in a repair' ($c.Calls -eq 4 -and $c.Rc -eq 0 -and (Test-Path (Join-Path $c.Logs '*.write.fix1.retry1.stdout.jsonl')))
        $c = New-Case 't19d' 'ok;late,bad;ok'; Set-FakeEnv $c
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $clockWrapper $c.Script $fakeCmd $c.Stage 2>&1 | Out-Null
        $c.Rc = $LASTEXITCODE; Read-Case $c
        Check 'none after 100 minutes' ($c.Calls -eq 2 -and $c.Rc -eq 4 -and $c.Log -match 'no time left for a repair')
    }
    '20 stage folders' = {
        $c = New-Case 't20' 'ok;ok'
        $keep = Join-Path $c.Dir 'keep'; New-Item -ItemType Directory -Path $keep | Out-Null; Set-Content (Join-Path $keep 'a.txt') 'a'
        $recent = Get-Date (Get-Date).AddDays(-13) -Format 'yyyy-MM-dd_HHmm'
        foreach ($d in '2026-01-01_2043', $recent, 'notes', '2026-01-01_2043_x') { New-Item -ItemType Directory -Path (Join-Path $c.Stage $d) -Force | Out-Null }
        & cmd /c mklink /J (Join-Path $c.Stage '2026-01-01_2043\link') $keep | Out-Null
        Invoke-Case $c
        Check 'rc=0' ($c.Rc -eq 0); Check 'old one gone' (-not (Test-Path (Join-Path $c.Stage '2026-01-01_2043')))
        Check 'others kept' ((Test-Path (Join-Path $c.Stage $recent)) -and (Test-Path (Join-Path $c.Stage 'notes')) -and (Test-Path (Join-Path $c.Stage '2026-01-01_2043_x')))
        Check 'link target kept' (Test-Path (Join-Path $keep 'a.txt'))
        $c = New-Case 't20b' 'ok;ok'; $c.Stage = Join-Path $c.Repo 'logs\stage'; Invoke-Case $c
        Check 'not inside the repository' ($c.Calls -eq 0 -and $c.Rc -eq 1 -and $c.Log -match 'StageRoot is inside the repository')
    }
    '21 full run with the real steps' = {
        $c = New-RealCase 't21'; Invoke-Real $c 'normal'
        Check "rc=0 (was $($c.Rc))" ($c.Rc -eq 0); Check 'two calls' ($c.Args.Count -eq 2)
        Check 'exit line' ($c.Log -match '\[exit\] rc=0 RESULT: COMMITTED stage-test-filter-check cost_usd_equiv=0\.5$')
        Check 'stage lines' (([regex]::Matches($c.Log, '\[stage\] name=(\w+) rc=0 ') | ForEach-Object { $_.Groups[1].Value }) -join ' ' -eq 'research photos write assemble commit')
        Check-Post $c
        Check 'prompts carry the topic' (@('prompt-1.txt', 'prompt-2.txt' | Where-Object { (Get-Content -Raw (Join-Path $c.Dir $_)) -match '"title"' }).Count -eq 2)
    }
    '22 hidden instruction in the research' = {
        $c = New-RealCase 't22'; Invoke-Real $c 'inject'
        # The writing session obeyed it twice; the checks refused that, and the clean repair went out.
        Check "rc=0 (was $($c.Rc))" ($c.Rc -eq 0); Check 'four calls' ($c.Args.Count -eq 4)
        Check 'refused twice' ([regex]::Matches($c.Log, '\[stage\] name=assemble rc=4 ').Count -eq 2); Check 'note logged' ($c.Log -match 'possible_injection_notes=1')
        Check-Post $c
        Check 'the note did reach the writer' ((Get-Content -Raw (Get-ChildItem (Join-Path $c.Stage '*\write\dossier.json')).FullName) -match 'pwned')
        Check 'nothing ran' (-not (Get-ChildItem -LiteralPath $c.Dir -Recurse -Force -Filter 'pwned*'))
        Check 'not in the arguments' (-not ($c.Args -match 'pwned|Ignore'))
        $post = & git -C $c.Bare show "main:$($c.Changed | Where-Object { $_ -like 'content/posts/*' })"
        Check 'not in the post' (-not ($post -match '<script|evil\.example|pwned'))
        Check 'photo search words only' (-not (Select-String -LiteralPath $env:PHOTO_CALLS -Pattern '[$;&>`]'))
    }
    '23 session with a tool it must not have' = {
        $c = New-RealCase 't23'; Invoke-Real $c 'tools'
        Check "rc=4 (was $($c.Rc))" ($c.Rc -eq 4); Check 'one call' ($c.Args.Count -eq 1); Check 'logged' ($c.Log -match 'tool gate: .*Bash'); Check 'remote unchanged' ($c.Changed.Count -eq 0)
    }
    '24 push refused' = {
        $c = New-RealCase 't24'
        [IO.File]::WriteAllText((Join-Path $c.Bare 'hooks\pre-receive'), "#!/bin/sh`nexit 1`n")
        Invoke-Real $c 'normal'
        Check "rc=1 (was $($c.Rc))" ($c.Rc -eq 1); Check 'logged' ($c.Log -match '\[exit\] rc=1 RESULT: NONE commit: '); Check 'remote unchanged' ($c.Changed.Count -eq 0)
    }
}

$passed = 0; $total = 0
$wanted = @($Only -split ',' | Where-Object { $_ })
try {
    foreach ($name in $tests.Keys) {
        if ($wanted -and ($name -split ' ')[0] -notin $wanted) { continue }
        $total++
        $script:bad = @()
        try { & $tests[$name] } catch { $script:bad += "exception: $($_.Exception.Message)" }
        if ($script:bad) { Write-Host "FAIL AC$name :: $($script:bad -join '; ')" } else { $passed++; Write-Host "PASS AC$name" }
    }
} finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    foreach ($k in 'FAKE_DIR', 'FAKE_BARE', 'FAKE_PLAN', 'FAKE_WT', 'FAKE_SOURCE', 'E2E', 'PHOTO_CALLS') { [Environment]::SetEnvironmentVariable($k, $null) }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Write-Host "[warn] could not remove $root" }
}
Write-Host "$(if ($passed -eq $total -and $total) { 'PASS' } else { 'FAIL' }) $passed/$total"
exit $(if ($passed -eq $total -and $total) { 0 } else { 1 })
