# claude-publish.ps1 - scheduled post writer on the owner's Claude plan (PowerShell 5.1, ASCII only).
#
# Why (2026-10-11): the Anthropic API credit balance ran out, so generate_post.py
# in GitHub Actions can no longer write posts. The owner asked for the scheduled
# post to run on Claude Code session tokens instead.
# generate-and-publish.yml (13:17 UTC = 22:17 KST, Mon/Wed/Fri) publishes it.
#
# Two sessions, and fixed code between them (2026-12-31): a web page can carry
# hidden instructions, so no session that has seen page text may run commands,
# read the owner's files or push.
#   research  web tools only, in an empty folder; hands over its last message
#   write     file tools only, no web and no commands, in a folder of its own
#   publish_stage.py  checks both transcripts, copies only the expected files
#             into the worktree, checks them, commits and pushes (its last step)
# Both sessions work under StageRoot\<stamp>, outside the repository, so nothing a
# session writes is ever in a folder that code runs from. Overview:
# generator/CLAUDE_RUN.md. The code side runs in a detached worktree
# (.claude/worktrees/publish, git-ignored), reset to origin/main before use, so it
# never touches files another session is editing in the main checkout.
#
# Task: hearth_publish_mwf (Mon/Wed/Fri 20:43 local), registered by
# scripts/register-claude-publish.ps1. Logs: logs/claude-publish/ (git-ignored).
#
# Login wait (2026-12-17): before taking run.lock, wait up to 30 min for the claude
# CLI login (company\tools\claude-auth-wait\wait_claude_auth.ps1); still logged out
# -> exit 1 without starting claude.
# Approval: C:\workspace\company\decisions\2026-12-17-drive-expert-link.md (R4).
#
# Usage-limit retry (2026-12-31): on 2026-12-30 the run died on the plan's 5-hour
# limit (429) and no post was written. When, and only when, a session ended on the
# 5-hour window without a usable result, wait until resetsAt + RetryBufferSec and
# start that session once more (1 retry per run, run.lock held while waiting; the
# research is kept if the writing session hit the limit). A retry first checks that
# there is no post commit, pushed or not. No retry if it could not finish inside
# the task's 2 h limit (TaskLimitMin must match ExecutionTimeLimit in
# register-claude-publish.ps1).
# Exit code: 0 post pushed / already on main / locked / no topic / not enough
# evidence, 1 a publish_stage.py step broke, 3 a session ended without a result,
# 4 a check refused the session or the post, 5 no publish_stage.py on origin/main,
# 999 exception, otherwise claude's own code (also when the retry is skipped).
# Tests: scripts/test-claude-publish.ps1 (fake claude, local bare remote).
#
# Usage (manual run, any PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\hearth-and-habit\scripts\claude-publish.ps1
#   ... -DryRun     prepare the worktree and print the commands, do not start claude
#   ... -ClaudeCmd <path>   run this instead of claude, no login wait (tests)
#   ... -StageRoot <dir>    where the sessions work (default %LOCALAPPDATA%\hearth-publish)
#
# ASCII ONLY - PowerShell 5.1 reads BOM-less .ps1 as CP949.

param(
    [switch]$DryRun,
    [string]$Model = 'opus',
    [int]$MaxTurns = 200,
    [string]$ClaudeCmd = '',
    [int]$RetryBufferSec = 120,
    [int]$TaskLimitMin = 120,
    [int]$RunReserveMin = 40,
    [int]$MarginMin = 5,
    [string]$StageRoot = (Join-Path $env:LOCALAPPDATA 'hearth-publish')
)

# Before the login wait: the task's time limit counts from here.
$scriptStart = Get-Date

$repo    = Split-Path -Parent $PSScriptRoot
$wt      = Join-Path $repo '.claude\worktrees\publish'
$logDir  = Join-Path $repo 'logs\claude-publish'
$stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
$StageRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StageRoot)
$stage   = Join-Path $StageRoot $stamp
$maxFixes = 2        # writing sessions that only repair what publish_stage.py refused
$fixStartMaxMin = 100 # none of them starts later than this into the run
$log     = Join-Path $logDir "$stamp.log"
$utf8    = New-Object System.Text.UTF8Encoding($false)

if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
function Log([string]$m) { [IO.File]::AppendAllText($log, ((Get-Date -Format 's') + ' ' + $m + "`r`n"), $utf8); Write-Host $m }

# Scheduled tasks start with a thin PATH; make python and claude resolvable.
$extra = @("$env:USERPROFILE\.local\bin", "$env:LOCALAPPDATA\Programs\Python\Python312", "$env:LOCALAPPDATA\Programs\Python\Python312\Scripts")
$env:PATH = (($extra | Where-Object { Test-Path $_ }) -join ';') + ';' + $env:PATH
$env:PYTHONIOENCODING = 'utf-8'

# Login wait (see the header note). One call, before run.lock, never on -DryRun.
# Wait script missing -> run as before. It only reads `claude auth status`.
$authWait  = 'C:\workspace\company\tools\claude-auth-wait\wait_claude_auth.ps1'
$psExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$claudeAbs = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not $DryRun -and -not $ClaudeCmd -and (Test-Path -LiteralPath $authWait) -and (Test-Path -LiteralPath $claudeAbs)) {
    $aw = & $psExe -NoProfile -ExecutionPolicy Bypass -File $authWait -MaxMinutes 30 -IntervalSec 300 -ClaudeCmd $claudeAbs 2>&1
    $awRc = $LASTEXITCODE
    foreach ($l in @($aw)) { Log "[authwait] $l" }
    if ($awRc -ne 0) { Log "[exit] rc=1 authwait: still logged out after 30 min, claude not started"; exit 1 }
}

$lock = Join-Path $logDir 'run.lock'
if (Test-Path $lock) {
    $old = (Get-Content -LiteralPath $lock -ErrorAction SilentlyContinue | Select-Object -First 1)
    # Older than 3 h: past the task limit, so the PID was reused by something else.
    $lockItem = Get-Item -LiteralPath $lock -ErrorAction SilentlyContinue
    $stale = $lockItem -and ($lockItem.LastWriteTime -lt (Get-Date).AddHours(-3))
    if ($old -and -not $stale -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) { Log "[LOCKED] pid $old still running"; exit 0 }
}
Set-Content -LiteralPath $lock -Value "$PID" -Encoding ASCII

$postTitle = 'content: add scheduled post ('   # commit subject written by claude_post.py finalize

function Reset-PublishWorktree {
    if (-not (Test-Path (Join-Path $wt '.git'))) {
        & git -C $repo worktree prune 2>&1 | Out-Null
        $out = & git -C $repo worktree add --detach $wt origin/main 2>&1
        Log "[worktree] add: $out"
    }
    & git -C $wt checkout --quiet --force --detach origin/main 2>&1 | Out-Null
    & git -C $wt clean -fdxq 2>&1 | Out-Null   # -x: ignored files too, the steps run code from here
}

# This run's folder, new; and folders of earlier runs go after 14 days.
# A junction inside is removed itself, not what it points to (test item 20).
function Initialize-Stage {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Stop }
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    foreach ($d in Get-ChildItem -LiteralPath $StageRoot -Directory) {
        $made = [datetime]::MinValue
        if ([datetime]::TryParseExact($d.Name, 'yyyy-MM-dd_HHmm', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$made) -and
            $made -lt (Get-Date).AddDays(-14)) {
            try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop } catch { Log "[warn] could not remove $($d.FullName): $($_.Exception.Message)" }
        }
    }
}

# Parsed stream-json events of one type. Lines that do not parse are skipped.
function Get-StreamEvent([string]$file, [string]$type) {
    $hits = Select-String -LiteralPath $file -Pattern ('"type":\s*"' + $type + '"') -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($h in $hits) {
        $j = $null
        try { $j = $h.Line | ConvertFrom-Json } catch { continue }
        if ($j.type -eq $type) { $j }
    }
}

function Format-Iso([datetime]$t) { $t.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture) }

# $null unless the run ended on a 429. Otherwise @{ Skip; ResetsAt }: Skip is the
# reason not to retry, or '' for a five-hour limit with a usable reset time.
# The result event's subtype is 'success' even on a 429, so it is not used.
function Get-FiveHourLimit([string]$file) {
    $last = Get-StreamEvent $file 'result' | Select-Object -Last 1
    if (-not $last -or $last.is_error -ne $true -or [string]$last.api_error_status -ne '429') { return $null }

    $info = Get-StreamEvent $file 'rate_limit_event' | ForEach-Object { $_.rate_limit_info } |
            Where-Object { $_.status -eq 'rejected' } | Select-Object -Last 1
    if (-not $info) {
        $info = Get-StreamEvent $file 'assistant' | ForEach-Object { $_.api_error_params.rate_limit_info } |
                Where-Object { $_.status -eq 'rejected' } | Select-Object -Last 1
    }
    $type  = if ($info.rateLimitType) { [string]$info.rateLimitType } else { 'unknown' }
    $week  = if ($info.unifiedWindows.seven_day.status) { [string]$info.unifiedWindows.seven_day.status } else { 'unknown' }
    $util  = if ($null -ne $info.utilization) { $info.utilization } else { $info.unifiedWindows.five_hour.utilization }
    $sec   = $info.resetsAt -as [long]
    $now   = Get-Date
    $limit = @{ Skip = ''; ResetsAt = $null }
    $shown = 'none'
    if ($sec -gt 0) {
        # Compare in seconds first: a value in milliseconds would overflow the conversion.
        if ($sec -gt ([DateTimeOffset]$now).ToUnixTimeSeconds() + 310 * 60) { $shown = "$sec"; $limit.Skip = 'beyond-window' }
        else { $limit.ResetsAt = [DateTimeOffset]::FromUnixTimeSeconds($sec).LocalDateTime; $shown = Format-Iso $limit.ResetsAt }
    } else { $limit.Skip = 'no-resetsAt' }
    if ($type -ne 'five_hour' -or $week -eq 'rejected') { $limit.Skip = 'not-five-hour' }
    Log "[ratelimit] type=$type resetsAt=$shown utilization=$util seven_day=$week"
    return $limit
}

# First commit in $range whose subject is a scheduled post, '' if none, $null if git failed.
function Find-PostCommit([string]$dir, [string]$range) {
    $lines = & git -C $dir log '--format=%H %s' $range 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    foreach ($l in @($lines)) {
        $sha, $subject = ([string]$l) -split ' ', 2
        if ($subject -and $subject.StartsWith($postTitle)) { return $sha }
    }
    return ''
}

# '' as Reason means a second claude run cannot duplicate or destroy a post.
function Test-RetrySafe([string]$startSha) {
    & git -C $repo fetch --quiet origin main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not $startSha) { return @{ Reason = 'fetch-failed'; Commit = '' } }
    $c = Find-PostCommit $repo "$startSha..origin/main"
    if ($null -eq $c) { return @{ Reason = 'fetch-failed'; Commit = '' } }
    if ($c) { return @{ Reason = 'already-committed'; Commit = $c } }

    $c = Find-PostCommit $wt 'origin/main..HEAD'
    if (-not $c) {
        # finalize runs `git pull --rebase`. Stopped on a conflict, HEAD is upstream and
        # the post commit is only reachable from the rebase state.
        foreach ($d in 'rebase-merge', 'rebase-apply') {
            $state = & git -C $wt rev-parse --git-path "$d/orig-head" 2>$null
            if ($state -and -not [IO.Path]::IsPathRooted($state)) { $state = Join-Path $wt $state }
            if ($state -and (Test-Path -LiteralPath $state)) { $c = (Get-Content -LiteralPath $state | Select-Object -First 1); break }
        }
    }
    if ($null -eq $c) { return @{ Reason = 'unpushed-commit'; Commit = 'unknown' } }
    if ($c) { return @{ Reason = 'unpushed-commit'; Commit = $c } }
    return @{ Reason = ''; Commit = '' }
}

# One step of generator/publish_stage.py. @{ Rc; Line }, Line being its last output line.
function Invoke-Stage([string]$cmd, [string]$transcript = '') {
    $argv = @('generator\publish_stage.py', $cmd, '--stage', $stage)
    if ($transcript) { $argv += @('--transcript', $transcript) }
    Push-Location -LiteralPath $wt
    try { $out = @(& python $argv 2>&1); $code = $LASTEXITCODE } finally { Pop-Location }
    $line = [string]($out | Where-Object { "$_".Trim() } | Select-Object -Last 1)
    $name = $cmd -replace '-done$', ''
    Log "$(if ($cmd -eq 'plan') { '[plan]' } else { "[stage] name=$name" }) rc=$code $line"
    return @{ Rc = $code; Line = $line }
}

# Arguments of the 'research' or 'write' session. The two sets must not overlap: what
# has read the web gets no files, what has files gets no web, and neither gets a shell.
# publish_stage.py checks in the transcript that the session really had only these.
function Get-SessionArg([string]$name) {
    $a = @('-p', '--model', $Model, '--restricted', '--strict-mcp-config', '--disallowedTools', '"mcp__*"')
    if ($name -eq 'research') { $a += @('--tools', '"WebSearch,WebFetch"', '--allowedTools', '"WebSearch,WebFetch"') }
    # Read, Edit and Write are not in allowedTools: a bare name there would allow every
    # path. acceptEdits covers the session's own folder and nothing outside it.
    else { $a += @('--tools', '"Read,Edit,Write,Glob,Grep,Agent"', '--allowedTools', '"Agent"', '--permission-mode', 'acceptEdits') }
    return $a + @('--permission-prompts', 'none', '--max-turns', "$MaxTurns", '--output-format', 'stream-json', '--verbose')
}

$script:attempts = 0
$script:retried  = $false
$script:cost     = [double]0

# One claude run in <stage>\<name>. $label goes into the log and the transcript names.
# The prompt goes in through standard input only: it can contain text from web pages.
function Invoke-ClaudeAttempt([string]$name, [string]$label, [string]$promptFile) {
    $stdoutFile = Join-Path $logDir "$stamp.$label.stdout.jsonl"
    $stderrFile = Join-Path $logDir "$stamp.$label.stderr.txt"
    $proc = Start-Process -FilePath $claudePath -ArgumentList (Get-SessionArg $name) -WorkingDirectory (Join-Path $stage $name) `
              -RedirectStandardInput $promptFile -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile `
              -NoNewWindow -PassThru -ErrorAction Stop
    $null = $proc.Handle   # PS 5.1: keep the handle so ExitCode is not $null later
    Log "[pid] $($proc.Id)"
    $proc.WaitForExit()
    $code = $proc.ExitCode

    $script:attempts++
    $cost = (Get-StreamEvent $stdoutFile 'result' | Select-Object -Last 1).total_cost_usd -as [double]
    if ($cost) { $script:cost += $cost }
    Log "[attempt] n=$($script:attempts) stage=$label rc=$code cost_usd_equiv=$(Format-Cost $cost)"
    return @{ Rc = $code; StdoutFile = $stdoutFile }
}

function Format-Cost($usd) { ([double]$usd).ToString('0.####', [Globalization.CultureInfo]::InvariantCulture) }

# After a failed session: wait for the limit to reset if a retry is allowed.
# Returns 'retry', 'done' (the post is already on main) or 'fail'. Logs why.
function Wait-ForRetry([string]$file, [string]$startSha) {
    $limit = Get-FiveHourLimit $file
    if (-not $limit) { return @{ Next = 'fail' } }
    if ($limit.Skip) { Log "[retry] skip reason=$($limit.Skip)"; return @{ Next = 'fail' } }

    # Checked twice. Before the wait: the limit can hit after finalize pushed, and then
    # there is nothing to wait for (a failed fetch is not final yet, the network may
    # return). After the wait: someone else may have written the post meanwhile.
    $safe = Test-RetrySafe $startSha
    if ($safe.Reason -in '', 'fetch-failed') {
        $now = Get-Date
        $until = $limit.ResetsAt
        if ($until -lt $now) { $until = $now }
        $until = $until.AddSeconds($RetryBufferSec)
        if ($until.AddMinutes($RunReserveMin) -gt $scriptStart.AddMinutes($TaskLimitMin - $MarginMin)) {
            Log '[retry] skip reason=beyond-window'
            return @{ Next = 'fail' }
        }
        Log "[retry] wait until=$(Format-Iso $until) attempt=1/1"
        while (($left = ($until - (Get-Date)).TotalSeconds) -gt 0) {
            Start-Sleep -Seconds ([int][Math]::Min(60, [Math]::Ceiling($left)))
        }
        $safe = Test-RetrySafe $startSha
    }
    if (-not $safe.Reason) { return @{ Next = 'retry' } }
    Log ("[retry] skip reason=$($safe.Reason)" + $(if ($safe.Commit) { " commit=$($safe.Commit)" } else { '' }))
    return @{ Next = $(if ($safe.Reason -eq 'already-committed') { 'done' } else { 'fail' }); Commit = $safe.Commit }
}

# A session, then publish_stage.py's verdict on its transcript. The verdict decides, not
# claude's exit code: 3 means there is nothing to use, and only then is a limit retried.
# Returns @{ Rc; Line } of the verdict, plus Done (a commit) if the post is already on main.
function Invoke-Session([string]$name, [string]$label, [string]$prompt, [string]$startSha) {
    $promptFile = Join-Path $stage $prompt
    $run = Invoke-ClaudeAttempt $name $label $promptFile
    $r = Invoke-Stage "$name-done" $run.StdoutFile
    if ($r.Rc -eq 3 -and -not $script:retried) {
        $w = Wait-ForRetry $run.StdoutFile $startSha
        if ($w.Next -eq 'done') { return @{ Rc = 0; Line = $r.Line; Done = $w.Commit } }
        if ($w.Next -eq 'retry') {
            $script:retried = $true
            Reset-PublishWorktree
            Log "[retry] start head=$(& git -C $wt rev-parse --short HEAD) today=$(Get-Date -Format 'yyyy-MM-dd')"
            # Research starts over, with today's date: a retry can pass midnight. Writing
            # starts over from the same research in a new folder. A repair continues on
            # the files that are there, because it was only asked to change parts of them.
            $again = if ($name -eq 'research') { 'plan' } elseif ($prompt -eq 'write.prompt.txt') { 'photos' } else { '' }
            if ($again) {
                $p = Invoke-Stage $again
                if ($p.Rc) { return @{ Rc = 1; Line = "$again failed before the retry: $($p.Line)" } }
            }
            $run = Invoke-ClaudeAttempt $name "$label.retry1" $promptFile
            $r = Invoke-Stage "$name-done" $run.StdoutFile
        }
    }
    if ($r.Rc -eq 3 -and $run.Rc -and $run.Rc -ne 5) { $r.Rc = $run.Rc }   # 5 means 'thin research' to the caller
    return $r
}

# The whole run: @{ Rc; Text }, Text being what follows 'RESULT: '.
function Invoke-Publish([string]$startSha) {
    foreach ($label in 'research', 'research2') {
        $r = Invoke-Stage 'plan'
        if ($r.Rc -eq 2) { return @{ Rc = 0; Text = "NONE $($r.Line)" } }
        if ($r.Rc) { return @{ Rc = $r.Rc; Text = "NONE plan: $($r.Line)" } }
        $r = Invoke-Session 'research' $label 'research.prompt.txt' $startSha
        if ($r.Rc -ne 5) { break }
        Reset-PublishWorktree
    }
    if ($r.Rc -eq 5) { return @{ Rc = 0; Text = 'NONE not enough evidence, two topics tried' } }
    if ($r.Done) { return @{ Rc = 0; Text = "COMMITTED (detected $($r.Done))" } }
    if ($r.Rc) { return @{ Rc = $r.Rc; Text = "NONE research: $($r.Line)" } }

    $r = Invoke-Stage 'photos'
    if ($r.Rc) { return @{ Rc = $r.Rc; Text = "NONE photos: $($r.Line)" } }

    $r = Invoke-Session 'write' 'write' 'write.prompt.txt' $startSha
    for ($fix = 1; ; $fix++) {
        if ($r.Done) { return @{ Rc = 0; Text = "COMMITTED (detected $($r.Done))" } }
        if ($r.Rc) { return @{ Rc = $r.Rc; Text = "NONE write: $($r.Line)" } }
        Reset-PublishWorktree
        $r = Invoke-Stage 'assemble'
        if (-not $r.Rc) { break }
        $late = (Get-Date) -gt $scriptStart.AddMinutes($fixStartMaxMin)
        if ($r.Rc -ne 4 -or $fix -gt $maxFixes -or $late) {
            return @{ Rc = $r.Rc; Text = "NONE assemble: $($r.Line)$(if ($r.Rc -eq 4 -and $late) { ' (no time left for a repair)' })" }
        }
        $r = Invoke-Session 'write' "write.fix$fix" 'fix.prompt.txt' $startSha
    }

    # The only step that commits and pushes.
    $r = Invoke-Stage 'commit'
    if ($r.Rc) { return @{ Rc = $r.Rc; Text = "NONE commit: $($r.Line)" } }
    return @{ Rc = 0; Text = $r.Line }
}

$rc = 1
try {
    if (("$StageRoot\").StartsWith("$repo\", [StringComparison]::OrdinalIgnoreCase)) { Log '[exit] rc=1 StageRoot is inside the repository'; exit 1 }

    # Fresh detached worktree at origin/main.
    & git -C $repo fetch --quiet origin main 2>&1 | Out-Null
    # Baseline for the duplicate check. After a failed fetch origin/main is stale and an
    # older post would look new, so leave it empty: that rules out a retry.
    $startSha = if ($LASTEXITCODE -eq 0) { [string](& git -C $repo rev-parse origin/main) } else { '' }
    Reset-PublishWorktree
    $head = (& git -C $wt rev-parse --short HEAD)
    Log "[start] worktree=$wt head=$head model=$Model"

    $claudePath = if ($ClaudeCmd) { $ClaudeCmd } else { (Get-Command claude -ErrorAction SilentlyContinue).Source }
    if (-not $claudePath) { Log '[exit] claude not on PATH'; exit 1 }

    # origin/main without the step tool: stop. Never fall back to one session with a shell.
    if (-not (Test-Path -LiteralPath (Join-Path $wt 'generator\publish_stage.py'))) {
        $rc = 5; Log '[exit] rc=5 stage tool missing on origin/main'; exit 5
    }
    # Turn off the owner's global Stop hook (~/.claude/hooks/auto_handoff.py) for this
    # run. Above 150K context it blocks the stop and tells the session to write a
    # handoff for "the next session". An unattended run has none: on 2026-11-30 the
    # session wrote the handoff at 166K and exited before finalize (#55).
    $env:AUTO_HANDOFF = '0'
    if ($DryRun) {
        foreach ($n in 'research', 'write') { Log "[dry-run] $claudePath $((Get-SessionArg $n) -join ' ')" }
        $rc = 0; exit 0
    }

    Initialize-Stage
    $end = Invoke-Publish $startSha
    $rc = $end.Rc
    # generate-and-publish.yml runs at 22:17 KST and does not see a later commit.
    $cutoff = $scriptStart.Date.AddMinutes(22 * 60 + 17)
    if ($end.Text -like 'COMMITTED *' -and $end.Text -notlike 'COMMITTED (*' -and (Get-Date) -ge $cutoff -and ($script:retried -or $scriptStart -lt $cutoff)) {
        Log '[publish] late: committed after 22:17 KST schedule; check Actions run'
    }
    Log "[exit] rc=$rc RESULT: $($end.Text) cost_usd_equiv=$(Format-Cost $script:cost)"
} catch {
    Log "[exception] $($_.Exception.Message)"
    $rc = 999
} finally {
    # Only our own lock: a run that took over a stale lock owns the file now.
    if ((Get-Content -LiteralPath $lock -ErrorAction SilentlyContinue | Select-Object -First 1) -eq "$PID") {
        Remove-Item -LiteralPath $lock -ErrorAction SilentlyContinue
    }
}
exit $rc
