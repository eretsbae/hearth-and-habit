# test-claude-publish.ps1 - tests for the usage-limit retry in claude-publish.ps1.
#
# Runs the real script in throwaway clones of a local bare repository under $env:TEMP,
# with a fake claude. No network, no real claude, no scheduled task, no real logs.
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
if (-not ($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ClaudeCmd' })) {
    Write-Host 'FAIL the script under test has no -ClaudeCmd parameter'; exit 1
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$root  = Join-Path $env:TEMP ('hh-publish-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root | Out-Null

# Second guard against the real claude, and no user git config: the script looks in
# USERPROFILE and PATH. Child processes inherit these; restored at the end.
$saved = @{ USERPROFILE = $env:USERPROFILE; HOME = $env:HOME; PATH = $env:PATH }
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
Set-Content -LiteralPath (Join-Path $d "draft-at-$n.txt") -Value (Test-Path 'content\draft.md') -Encoding ASCII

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
        'draft'      { New-Item -ItemType Directory content -Force | Out-Null; Set-Content 'content\draft.md' 'draft' }
        'commit'     { Commit '.' 'post.md' "post $n" $post }
        'push'       { git push -q origin HEAD:main 2>&1 | Out-Null }
        'conflict'   { $o = Join-Path $d 'other'
                       git clone -q $env:FAKE_BARE $o 2>&1 | Out-Null
                       git -C $o config user.name t; git -C $o config user.email t@example.invalid
                       Commit $o 'post.md' 'theirs' 'chore: other'
                       git -C $o push -q origin HEAD:main 2>&1 | Out-Null
                       git pull --rebase --autostash origin main 2>&1 | Out-Null }
        'cut'        { Rename-Item -LiteralPath $env:FAKE_BARE 'gone.git' }
        # Move the fake clock to 2 s before the next midnight (see the Get-Date mock).
        'midnight'   { $t = Get-Date; Set-Content (Join-Path $d 'offset.txt') ([int]($t.Date.AddDays(1).AddSeconds(-2) - $t).TotalSeconds) }
        'ok'         { Done "Report.`nRESULT: COMMITTED my-slug" }
        'okpush'     { Commit '.' 'post.md' "post $n" $post; git push -q origin HEAD:main 2>&1 | Out-Null; Done "RESULT: COMMITTED my-slug" }
        'none'       { Emit @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'RESULT: NONE no topic' }) } } }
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
& $target -ClaudeCmd $args[1] -RetryBufferSec 1 -TaskLimitMin 5000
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
    # An older post in the history must never count as this run's post.
    Set-Content -LiteralPath (Join-Path $c.Repo 'old.md') -Value 'old' -Encoding ASCII
    & git -C $c.Repo add -- old.md scripts/claude-publish.ps1 2>&1 | Out-Null
    & git -C $c.Repo commit -q -m 'content: add scheduled post (2026-01-01)' 2>&1 | Out-Null
    & git -C $c.Repo push -q origin main 2>&1 | Out-Null
    $c.Script = Join-Path $c.Repo 'scripts\claude-publish.ps1'
    $c.Logs   = Join-Path $c.Repo 'logs\claude-publish'
    $c.Lock   = Join-Path $c.Logs 'run.lock'
    $c.Wt     = Join-Path $c.Repo '.claude\worktrees\publish'
    return $c
}

function Set-FakeEnv($c) { $env:FAKE_DIR = $c.Dir; $env:FAKE_BARE = $c.Bare; $env:FAKE_PLAN = $c.Plan }

function Read-Case($c) {
    $c.Calls = @(Get-Content -LiteralPath (Join-Path $c.Dir 'calls.txt') -ErrorAction SilentlyContinue).Count
    $c.Log   = @(Get-ChildItem -Path (Join-Path $c.Logs '*.log') -ErrorAction SilentlyContinue | Sort-Object Name | Get-Content) -join "`n"
}

function Invoke-Case($c, [string[]]$more = @()) {
    Set-FakeEnv $c
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $c.Script -ClaudeCmd $fakeCmd -RetryBufferSec 1 @more 2>&1 | Out-Null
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

$tests = [ordered]@{
    '1 limit, then success' = {
        $c = New-Case 't1' 'limit;okpush'; Invoke-Case $c
        Check 'calls=2' ($c.Calls -eq 2); Check 'rc=0' ($c.Rc -eq 0)
        Check 'retry start' ($c.Log -match '\[retry\] start head=[0-9a-f]+ today=\d{4}-\d\d-\d\d')
        Check 'ratelimit line' ($c.Log -match '\[ratelimit\] type=five_hour resetsAt=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d utilization=1 seven_day=allowed')
        Check 'attempt lines' ($c.Log -match '\[attempt\] n=1 rc=1 cost_usd_equiv=0\.5' -and $c.Log -match '\[attempt\] n=2 rc=0 cost_usd_equiv=0\.7')
        Check 'one exit line, last' ([regex]::Matches($c.Log, '\[exit\]').Count -eq 1 -and $c.Log -match '\[exit\] rc=0 RESULT: COMMITTED my-slug cost_usd_equiv=0\.7$')
        Check 'retry1 transcript' (Test-Path (Join-Path $c.Logs '*.retry1.stdout.jsonl'))
        Check 'one post on remote' ((Count-RemotePost $c) -eq 1)
        Check 'lock removed' (-not (Test-Path $c.Lock))
        $a = @(Get-Content (Join-Path $c.Dir 'args.txt'))
        Check 'same arguments twice' ($a.Count -eq 2 -and $a[0] -eq $a[1] -and $a[0] -like '*--allowedTools "Read,Edit,*Bash(git diff:*)" --permission-mode acceptEdits*')
        # Reset already past, and limit details only in the assistant event.
        $c = New-Case 't1b' 'past;ok'; Invoke-Case $c; Check 'past reset retries' ($c.Calls -eq 2 -and $c.Rc -eq 0)
        $c = New-Case 't1c' 'fallback;ok'; Invoke-Case $c; Check 'assistant fallback retries' ($c.Calls -eq 2 -and $c.Rc -eq 0)
    }
    '2 limit twice' = {
        $c = New-Case 't2' 'limit;limit;ok'; Invoke-Case $c
        Check 'calls=2' ($c.Calls -eq 2); Check 'rc=1' ($c.Rc -eq 1)
        Check 'one exit line' ([regex]::Matches($c.Log, '\[exit\]').Count -eq 1)
    }
    '3 failure that is not a limit' = {
        foreach ($p in 'overloaded', 'limit500', 'none,limit') {
            $c = New-Case ('t3' + $p.Replace(',', '')) "$p;ok"; Invoke-Case $c
            Check "$p calls=1" ($c.Calls -eq 1); Check "$p rc=1" ($c.Rc -eq 1); Check "$p no wait" ($c.Log -notmatch '\[retry\] (wait|start)')
        }
        $c = New-Case 't3silent' 'silent;ok'; Invoke-Case $c; Check 'no RESULT gives rc=3' ($c.Calls -eq 1 -and $c.Rc -eq 3)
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
        $c = New-Case 't7' 'commit,push,limit;okpush'; Invoke-Case $c; Check-Skip $c 'already-committed'
        Check 'rc=0' ($c.Rc -eq 0); Check 'one post on remote' ((Count-RemotePost $c) -eq 1)
        $sha = & git -C $c.Bare rev-parse main
        Check 'sha logged' ($c.Log -match "\[retry\] skip reason=already-committed commit=$sha" -and $c.Log -match "\[exit\] rc=0 RESULT: COMMITTED \(detected $sha\)$")

        # Someone else pushes the post while the script waits.
        $c = New-Case 't7b' 'limit8;okpush'; Set-FakeEnv $c
        $p = Start-Process -FilePath $psExe -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $c.Dir 'out.txt') `
             -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $c.Script + '" -ClaudeCmd "' + $fakeCmd + '" -RetryBufferSec 2')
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
        $c = New-Case 't8' 'commit,draft,limit;okpush'; Invoke-Case $c; Check-Skip $c 'unpushed-commit'
        $sha = & git -C $c.Wt rev-parse HEAD
        Check 'rc=1' ($c.Rc -eq 1); Check 'sha logged' ($c.Log -match "unpushed-commit commit=$sha")
        Check 'commit kept' ((& git -C $c.Wt log -1 --format=%s) -eq 'content: add scheduled post (2026-01-02)' -and (Count-RemotePost $c) -eq 0)
        Check 'worktree not cleaned' (Test-Path (Join-Path $c.Wt 'content\draft.md'))
        # finalize's rebase stopped on a conflict: HEAD is upstream, not the post.
        $c = New-Case 't8b' 'commit,conflict,limit;okpush'; Invoke-Case $c; Check-Skip $c 'unpushed-commit'
        $sha = ([regex]'commit=([0-9a-f]{40})').Match($c.Log).Groups[1].Value
        Check 'rebase: logged commit is the post' ($sha -and (& git -C $c.Wt log -1 --format=%s $sha) -eq 'content: add scheduled post (2026-01-02)')
        Check 'rebase: rc=1' ($c.Rc -eq 1)
    }
    '9 remote unreachable' = { $c = New-Case 't9' 'cut,limit;ok'; Invoke-Case $c; Check-Skip $c 'fetch-failed'; Check 'rc=1' ($c.Rc -eq 1) }
    '10 leftover draft removed' = {
        $c = New-Case 't10' 'draft,limit;ok'; Invoke-Case $c
        Check 'calls=2' ($c.Calls -eq 2)
        Check 'draft gone at retry' ((Get-Content (Join-Path $c.Dir 'draft-at-2.txt')) -eq 'False')
    }
    '11 lock' = {
        $dead = Start-Process -FilePath $env:ComSpec -ArgumentList '/c exit' -NoNewWindow -PassThru; $dead.WaitForExit()
        foreach ($k in 'dead', 'stale', 'live') {
            $c = New-Case "t11$k" 'ok'
            New-Item -ItemType Directory -Path $c.Logs -Force | Out-Null
            Set-Content -LiteralPath $c.Lock -Value $(if ($k -eq 'dead') { $dead.Id } else { $PID }) -Encoding ASCII
            if ($k -eq 'stale') { (Get-Item -LiteralPath $c.Lock).LastWriteTime = (Get-Date).AddMinutes(-181) }
            Invoke-Case $c
            Check "$k rc=0" ($c.Rc -eq 0)
            if ($k -eq 'live') { Check 'live LOCKED' ($c.Calls -eq 0 -and $c.Log -match '\[LOCKED\]'); Check 'live lock kept' (Test-Path $c.Lock) }
            else { Check "$k proceeds" ($c.Calls -eq 1); Check "$k lock removed" (-not (Test-Path $c.Lock)) }
        }
    }
    '12 dry run' = {
        $c = New-Case 't12' 'ok'; Invoke-Case $c @('-DryRun')
        Check 'calls=0' ($c.Calls -eq 0); Check 'rc=0' ($c.Rc -eq 0); Check 'logged' ($c.Log -match '\[dry-run\]')
    }
    '13 retry after midnight uses the new date' = {
        $c = New-Case 't13' 'midnight,limit;ok'; Set-FakeEnv $c
        $today = Get-Date
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $clockWrapper $c.Script $fakeCmd 2>&1 | Out-Null
        $c.Rc = $LASTEXITCODE; Read-Case $c
        $first = Get-ChildItem (Join-Path $c.Logs '*.prompt.txt') | Where-Object { $_.Name -notlike '*.retry1.*' } | Get-Content
        $again = Get-Content (Join-Path $c.Logs '*.retry1.prompt.txt')
        Check 'calls=2 rc=0' ($c.Calls -eq 2 -and $c.Rc -eq 0)
        Check 'first prompt today' ($first -like "*Today is $($today.ToString('yyyy-MM-dd')).*")
        Check 'retry prompt tomorrow' ($again -like "*Today is $($today.AddDays(1).ToString('yyyy-MM-dd')).*")
        Check 'late line' ($c.Log -match '\[publish\] late: committed after 22:17 KST schedule; check Actions run')
    }
    '14 success without a limit' = {
        $c = New-Case 't14' 'okpush;ok'; Invoke-Case $c
        Check 'calls=1' ($c.Calls -eq 1); Check 'rc=0' ($c.Rc -eq 0)
        Check 'start line' ($c.Log -match '\[start\] worktree=.+ head=[0-9a-f]+ model=opus')
        Check 'exit line' ($c.Log -match '\[exit\] rc=0 RESULT: COMMITTED my-slug cost_usd_equiv=0\.7$')
        Check 'no retry lines' ($c.Log -notmatch '\[retry\]|\[ratelimit\]|\[publish\]')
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
    foreach ($k in 'FAKE_DIR', 'FAKE_BARE', 'FAKE_PLAN') { [Environment]::SetEnvironmentVariable($k, $null) }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Write-Host "[warn] could not remove $root" }
}
Write-Host "$(if ($passed -eq $total -and $total) { 'PASS' } else { 'FAIL' }) $passed/$total"
exit $(if ($passed -eq $total -and $total) { 0 } else { 1 })
