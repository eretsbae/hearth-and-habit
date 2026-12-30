# claude-publish.ps1 - scheduled post writer on the owner's Claude plan (PowerShell 5.1, ASCII only).
#
# Why (2026-10-11): the Anthropic API credit balance ran out, so generate_post.py
# in GitHub Actions can no longer write posts. The owner asked for the scheduled
# post to run on Claude Code session tokens instead. This script starts a
# headless `claude -p` that follows generator/CLAUDE_RUN.md: research, write,
# verify, then `claude_post.py finalize` commits the post and pushes to main.
# generate-and-publish.yml (13:17 UTC = 22:17 KST, Mon/Wed/Fri) publishes it.
#
# The session runs in its own detached worktree (.claude/worktrees/publish, git-
# ignored), reset to origin/main each run, so it never touches files another
# session is editing in the main checkout.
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
# limit (429) and no post was written. When, and only when, the run ended on the
# 5-hour window without a RESULT line, wait until resetsAt + RetryBufferSec and run
# claude once more (at most 1 retry, run.lock held while waiting). finalize pushes
# to main, so a retry first checks that the failed run left no post commit, pushed
# or not. No retry if it could not finish inside the task's 2 h limit
# (TaskLimitMin must match ExecutionTimeLimit in register-claude-publish.ps1).
# Exit code: 0 done / locked / post already on main, 3 no RESULT line, 999 exception,
# otherwise claude's own code (also when the retry is skipped).
# Tests: scripts/test-claude-publish.ps1 (fake claude, local bare remote).
#
# Usage (manual run, any PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\hearth-and-habit\scripts\claude-publish.ps1
#   ... -DryRun     prepare the worktree and print the command, do not start claude
#   ... -ClaudeCmd <path>   run this instead of claude, no login wait (tests)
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
    [int]$MarginMin = 5
)

# Before the login wait: the task's time limit counts from here.
$scriptStart = Get-Date

$repo    = Split-Path -Parent $PSScriptRoot
$wt      = Join-Path $repo '.claude\worktrees\publish'
$logDir  = Join-Path $repo 'logs\claude-publish'
$stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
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
    & git -C $wt clean -fdq 2>&1 | Out-Null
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

# One claude run. $suffix is '' or '.retry1' and goes into the transcript file names.
function Invoke-ClaudeAttempt([string]$suffix) {
    # Take the date now: finalize checks it against today, and a retry can pass midnight.
    $prompt = 'Follow generator/CLAUDE_RUN.md in this directory exactly. Today is ' + (Get-Date -Format 'yyyy-MM-dd') + '. This run is unattended: never ask questions, make the reasonable choice and note it in the report. No later session will continue this one: never checkpoint, hand off, or stop for context size. Run every step through finalize in this session and end with the RESULT line.'
    $promptFile = Join-Path $logDir "$stamp$suffix.prompt.txt"
    $stdoutFile = Join-Path $logDir "$stamp$suffix.stdout.jsonl"
    $stderrFile = Join-Path $logDir "$stamp$suffix.stderr.txt"
    Set-Content -LiteralPath $promptFile -Value $prompt -Encoding ASCII

    $proc = Start-Process -FilePath $claudePath -ArgumentList $argList -WorkingDirectory $wt `
              -RedirectStandardInput $promptFile -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile `
              -NoNewWindow -PassThru -ErrorAction Stop
    $null = $proc.Handle   # PS 5.1: keep the handle so ExitCode is not $null later
    Log "[pid] $($proc.Id)"
    $proc.WaitForExit()
    $code = $proc.ExitCode

    # The verdict is a line of its own in the session's own text (CLAUDE_RUN.md): the
    # whole line must be the RESULT. Do not grep the raw transcript: tool calls and
    # file contents quote the RESULT format mid-sentence, which logged a run that
    # never committed as COMMITTED (#55). The report is not always the last result
    # event (a late subagent report or a Stop hook starts another turn), so scan the
    # assistant text blocks and the result events, and keep the last match.
    $result = $null
    $events = Select-String -LiteralPath $stdoutFile -Pattern 'RESULT: ' -SimpleMatch -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($ev in $events) {
        try {
            $j = $ev.Line | ConvertFrom-Json
            $texts = @()
            if ($j.type -eq 'result') { $texts += [string]$j.result }
            elseif ($j.type -eq 'assistant') { $texts += @($j.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text }) }
            foreach ($line in (($texts -join "`n") -split "`r?`n")) {
                if ($line.Trim() -match '^RESULT: (COMMITTED [a-z0-9-]+|NONE .+)$') { $result = $Matches[0] }
            }
        } catch { Log "[warn] could not parse a transcript line: $($_.Exception.Message)" }
    }
    $cost = Select-String -LiteralPath $stdoutFile -Pattern '"total_cost_usd":\s*([0-9.]+)' -ErrorAction SilentlyContinue | Select-Object -Last 1
    # No verdict means the session stopped early: fail the task instead of reporting 0.
    if (-not $result -and $code -eq 0) { $code = 3 }
    return @{ Rc = $code; Result = $result; StdoutFile = $stdoutFile
              Cost = $(if ($cost) { ' cost_usd_equiv=' + $cost.Matches[0].Groups[1].Value } else { '' }) }
}

# After a failed first run: wait for the limit to reset if a retry is allowed.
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

$rc = 1
try {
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

    $tools = 'Read,Edit,Write,Glob,Grep,WebFetch,WebSearch,Agent,Bash(python:*),Bash(git pull:*),Bash(git status:*),Bash(git log:*),Bash(git diff:*)'
    # Turn off the owner's global Stop hook (~/.claude/hooks/auto_handoff.py) for this
    # run. Above 150K context it blocks the stop and tells the session to write a
    # handoff for "the next session". An unattended run has none: on 2026-11-30 the
    # session wrote the handoff at 166K and exited before finalize (#55).
    $env:AUTO_HANDOFF = '0'
    $argList = @('-p', '--model', $Model, '--allowedTools', ('"' + $tools + '"'),
                 '--permission-mode', 'acceptEdits', '--max-turns', "$MaxTurns",
                 '--output-format', 'stream-json', '--verbose')
    if ($DryRun) { Log ("[dry-run] " + $claudePath + ' ' + ($argList -join ' ')); $rc = 0; exit 0 }

    $run = Invoke-ClaudeAttempt ''
    Log "[attempt] n=1 rc=$($run.Rc)$($run.Cost)"
    $detected = ''
    if (-not $run.Result) {
        $w = Wait-ForRetry $run.StdoutFile $startSha
        if ($w.Next -eq 'done') { $detected = $w.Commit }
        elseif ($w.Next -eq 'retry') {
            Reset-PublishWorktree
            Log "[retry] start head=$(& git -C $wt rev-parse --short HEAD) today=$(Get-Date -Format 'yyyy-MM-dd')"
            $run = Invoke-ClaudeAttempt '.retry1'
            Log "[attempt] n=2 rc=$($run.Rc)$($run.Cost)"
            # generate-and-publish.yml runs at 22:17 KST and does not see a later commit.
            if ($run.Result -like 'RESULT: COMMITTED *' -and (Get-Date) -ge $scriptStart.Date.AddMinutes(22 * 60 + 17)) {
                Log '[publish] late: committed after 22:17 KST schedule; check Actions run'
            }
        }
    }
    if ($detected) {
        $rc = 0
        Log "[exit] rc=0 RESULT: COMMITTED (detected $detected)"
    } else {
        $rc = $run.Rc
        Log ("[exit] rc=$rc " + $(if ($run.Result) { $run.Result } else { 'RESULT: (none found)' }) + $run.Cost)
    }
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
