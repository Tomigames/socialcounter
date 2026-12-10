<#
    FIRST Robotics Instagram follower counter
    ------------------------------------------
    Pulls the current follower count for both accounts from brightdata,
    logs it to history.csv, and rewrites counter.html.

    >>> WHERE THE API KEY GOES <<<
    Put it in  api-key.txt  (same folder as this script), one line, nothing else.
    Or set an environment variable instead:  $env:BD_TOKEN = "your-key"
    The env variable wins if both are present.

    Run it:        .\Update-Counts.ps1
    Then open:     counter.html
#>

[CmdletBinding()]
param(
    # Internal: skip the API and use fake numbers, to check the page renders.
    [switch]$MockTest,
    # Rebuild counter.html from history.csv without calling the API.
    # Costs no credits and logs nothing. Use it after changing the layout.
    [switch]$PageOnly,
    # Don't open the page when finished.
    [switch]$NoOpen,
    # Page filename to write, relative to this script. CI uses index.html
    # because GitHub Pages serves that by default.
    [string]$OutFile = 'counter.html'
)

$ErrorActionPreference = 'Stop'

# Needed on Windows PowerShell 5.1, which still defaults to TLS 1.0.
# Harmless on PowerShell 7, where it may be unsupported, hence the try.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$root = $PSScriptRoot
if (-not $root) { $root = Split-Path -Parent $MyInvocation.MyCommand.Definition }

$historyPath = Join-Path $root 'history.csv'
$pagePath    = Join-Path $root $OutFile
$keyPath     = Join-Path $root 'api-key.txt'

$datasetId = 'gd_l1vikfch901nx3by4'   # brightdata "Instagram profiles" dataset
$scrapeUri = "https://api.brightdata.com/datasets/v3/scrape?dataset_id=$datasetId&format=json&include_errors=true"
$triggerUri = "https://api.brightdata.com/datasets/v3/trigger?dataset_id=$datasetId&include_errors=true"

# ---- the two accounts and their starting points -------------------------
$accounts = @(
    [pscustomobject]@{
        Username = 'first.texas'
        Label    = 'FIRST Texas'
        Baseline = 6168
    },
    [pscustomobject]@{
        Username = 'firstroboticscalifornia'
        Label    = 'FIRST Robotics California'
        Baseline = 6706
    }
)

# ---- helpers ------------------------------------------------------------

function Get-BdApiKey {
    param([string]$KeyFile)

    # api-key.txt wins over the environment variable, so a stale BD_TOKEN left
    # over in a shell can't quietly override the key you actually edited.
    if (Test-Path $KeyFile) {
        $lines = Get-Content $KeyFile
        foreach ($line in $lines) {
            $t = $line.Trim()
            if ($t -and -not $t.StartsWith('#')) {
                Write-Host "  key source: api-key.txt" -ForegroundColor DarkGray
                return $t
            }
        }
    }
    if ($env:BD_TOKEN -and $env:BD_TOKEN.Trim()) {
        Write-Host "  key source: BD_TOKEN environment variable" -ForegroundColor DarkGray
        return $env:BD_TOKEN.Trim()
    }
    throw "No brightdata API key found. Put your key on the first line of $KeyFile, or set `$env:BD_TOKEN. Create a key at https://brightdata.com/cp/setting/users"
}

function Get-HttpErrorBody {
    param($ErrorRecord)

    # PowerShell 7 puts the response body here; 5.1 leaves it empty.
    $text = ''
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $text = $ErrorRecord.ErrorDetails.Message
    }

    $resp = $ErrorRecord.Exception.Response
    $status = ''
    if ($resp) {
        try { $status = [int]$resp.StatusCode } catch { }
    }

    # 5.1 route: read the body off the stream. PowerShell 7's response object
    # has no GetResponseStream, so this is wrapped and simply skipped there.
    if (-not $text -and $resp) {
        try {
            $stream = $resp.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $text = $reader.ReadToEnd()
            $reader.Close()
        }
        catch { }
    }

    if ($text) {
        if ($text.Length -gt 600) { $text = $text.Substring(0, 600) + ' ...[cut]' }
        if ($status) { return "HTTP $status - $text" }
        return $text
    }
    if ($status) { return "HTTP $status - $($ErrorRecord.Exception.Message)" }
    return $ErrorRecord.Exception.Message
}

function Get-SnapshotWhenReady {
    param(
        [string]$Token,
        [string]$SnapshotId,
        [int]$TimeoutSeconds = 300
    )

    $headers = @{ Authorization = "Bearer $Token" }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10
        $progress = Invoke-RestMethod -Method Get -Uri "https://api.brightdata.com/datasets/v3/progress/$SnapshotId" -Headers $headers
        Write-Verbose "snapshot $SnapshotId status: $($progress.status)"

        if ($progress.status -eq 'ready') {
            return Invoke-RestMethod -Method Get -Uri "https://api.brightdata.com/datasets/v3/snapshot/$SnapshotId`?format=json" -Headers $headers
        }
        if ($progress.status -eq 'failed' -or $progress.status -eq 'canceled') {
            throw "brightdata snapshot $SnapshotId ended as '$($progress.status)'."
        }
    }
    throw "brightdata snapshot $SnapshotId was still running after $TimeoutSeconds seconds."
}

function Get-ProfileRecord {
    param(
        [string]$Token,
        [string]$Username
    )

    $headers = @{ Authorization = "Bearer $Token" }
    $profileUrl = "https://www.instagram.com/$Username/"
    $body = ConvertTo-Json @(@{ url = $profileUrl }) -Compress

    # The synchronous endpoint waits up to 60s. If the scrape outlasts that it
    # answers 202 with a snapshot id instead of data, so fall through to polling.
    try {
        $resp = Invoke-WebRequest -Method Post -Uri $scrapeUri -Headers $headers `
                                  -ContentType 'application/json' -Body $body -UseBasicParsing
    }
    catch {
        throw "brightdata rejected the request for ${Username}: $(Get-HttpErrorBody $_)"
    }

    $payload = $resp.Content | ConvertFrom-Json

    if ($resp.StatusCode -eq 202) {
        if (-not $payload.snapshot_id) {
            throw "brightdata returned 202 without a snapshot_id for $Username."
        }
        Write-Host "    still running, polling snapshot $($payload.snapshot_id)..." -ForegroundColor DarkGray
        $payload = Get-SnapshotWhenReady -Token $Token -SnapshotId $payload.snapshot_id
    }

    $record = $payload
    if ($payload -is [array]) {
        if ($payload.Count -eq 0) { throw "brightdata returned no records for $Username." }
        $record = $payload[0]
    }

    if ($null -ne $record.error -and $record.error) {
        throw "brightdata reported an error for ${Username}: $($record.error)"
    }
    if ($null -eq $record.followers) {
        throw "No 'followers' field came back for $Username. The profile may be private, renamed, or deleted."
    }

    return [int64]$record.followers
}

function Get-LastKnownCount {
    param([string]$HistoryFile, [string]$Username)

    if (-not (Test-Path $HistoryFile)) { return $null }
    $rows = @(Import-Csv $HistoryFile | Where-Object { $_.username -eq $Username } | Sort-Object timestamp)
    if ($rows.Count -eq 0) { return $null }
    $last = $rows[-1]
    return [pscustomobject]@{
        Followers = [int64]$last.followers
        CheckedAt = $last.timestamp
    }
}

function Get-SeriesForUser {
    param([string]$HistoryFile, [string]$Username)

    if (-not (Test-Path $HistoryFile)) { return @() }
    $rows = @(Import-Csv $HistoryFile | Where-Object { $_.username -eq $Username } | Sort-Object timestamp)
    $values = @()
    foreach ($r in $rows) { $values += [int64]$r.followers }
    return $values
}

function New-Sparkline {
    param(
        [int64[]]$Values,
        [int64]$Baseline,
        [int]$Width = 260,
        [int]$Height = 44
    )

    if ($Values.Count -lt 2) {
        $n = $Values.Count
        if ($n -eq 1) { $msg = 'Trend line appears after a second reading.' }
        else { $msg = 'No readings logged yet.' }
        return "<p class=""spark-empty"">$msg</p>"
    }

    # The vertical scale always includes the starting count, so the line shows
    # growth measured against where you began. Scaling to the readings' own
    # min/max instead would stretch a one-follower wobble to full height.
    $min = ($Values | Measure-Object -Minimum).Minimum
    $max = ($Values | Measure-Object -Maximum).Maximum
    if ($Baseline -lt $min) { $min = $Baseline }
    if ($Baseline -gt $max) { $max = $Baseline }

    $span = $max - $min
    if ($span -eq 0) { $span = 1 }

    $pad = 5
    $plot = $Height - 2 * $pad

    $points = @()
    for ($i = 0; $i -lt $Values.Count; $i++) {
        $x = $pad + ($i / [double]($Values.Count - 1)) * ($Width - 2 * $pad)
        $y = ($Height - $pad) - (($Values[$i] - $min) / [double]$span) * $plot
        $points += ('{0:N1},{1:N1}' -f $x, $y)
    }
    $poly = $points -join ' '
    $lastPoint = $points[-1].Split(',')

    $baseY = ($Height - $pad) - (($Baseline - $min) / [double]$span) * $plot
    $baseLabel = 'start {0:N0}' -f $Baseline

    return @"
<svg class="spark" viewBox="0 0 $Width $Height" preserveAspectRatio="none" role="img" aria-label="$baseLabel">
  <line x1="0" y1="$('{0:N1}' -f $baseY)" x2="$Width" y2="$('{0:N1}' -f $baseY)"
        stroke="currentColor" stroke-width="1" stroke-dasharray="3 3" opacity="0.35" />
  <polyline points="$poly" fill="none" stroke="currentColor" stroke-width="2"
            stroke-linejoin="round" stroke-linecap="round" />
  <circle cx="$($lastPoint[0])" cy="$($lastPoint[1])" r="3" fill="currentColor" />
</svg>
<p class="spark-caption">dashed line = starting count ($('{0:N0}' -f $Baseline))</p>
"@
}

# ---- collect the numbers ------------------------------------------------

Write-Host ''
Write-Host 'FIRST Robotics follower counter' -ForegroundColor Cyan
Write-Host '--------------------------------'

$token = $null
if (-not $MockTest -and -not $PageOnly) {
    $token = Get-BdApiKey -KeyFile $keyPath
}
if ($PageOnly) {
    Write-Host '  rebuilding page from history.csv, no API calls' -ForegroundColor DarkGray
}

$now = Get-Date
# history.csv is always UTC. Runs happen both here and on a GitHub runner,
# so recording each machine's local clock would interleave two timezones in
# one column and make the ordering meaningless.
$nowUtc = $now.ToUniversalTime()
$stamp = $nowUtc.ToString('yyyy-MM-dd HH:mm:ss')
$results = @()
$mockCounts = @{ 'first.texas' = 6291; 'firstroboticscalifornia' = 6744 }

foreach ($acct in $accounts) {
    Write-Host ("  {0,-26} " -f $acct.Username) -NoNewline

    $previous = Get-LastKnownCount -HistoryFile $historyPath -Username $acct.Username
    $current = $null
    $stale = $false
    $problem = ''

    if ($PageOnly) {
        if ($previous) { $current = $previous.Followers }
        else { $problem = 'Nothing logged for this account yet.' }
    }
    elseif ($MockTest) {
        $current = [int64]$mockCounts[$acct.Username]
    }
    else {
        try {
            $current = Get-ProfileRecord -Token $token -Username $acct.Username
        }
        catch {
            $problem = $_.Exception.Message
            if ($previous) {
                $current = $previous.Followers
                $stale = $true
            }
        }
    }

    if ($null -eq $current) {
        Write-Host 'FAILED' -ForegroundColor Red
        Write-Host "    $problem" -ForegroundColor Red
    }
    elseif ($stale) {
        Write-Host ("{0:N0}  (stale, kept from {1})" -f $current, $previous.CheckedAt) -ForegroundColor Yellow
        Write-Host "    $problem" -ForegroundColor DarkYellow
    }
    else {
        $gain = $current - $acct.Baseline
        Write-Host ("{0:N0}   ({1}{2:N0} since start)" -f $current, $(if ($gain -ge 0) { '+' } else { '' }), $gain) -ForegroundColor Green

        # only log real, fresh readings
        if (-not $PageOnly) {
            [pscustomobject]@{
                timestamp = $stamp
                username  = $acct.Username
                followers = $current
            } | Export-Csv -Path $historyPath -NoTypeInformation -Append
        }
    }

    $results += [pscustomobject]@{
        Account  = $acct
        Current  = $current
        Stale    = $stale
        Problem  = $problem
        Previous = $previous
    }
}

# ---- build the page -----------------------------------------------------

$cardTemplate = @'
    <section class="card">
      <header>
        <span class="dot"></span>
        <h2>__LABEL__</h2>
        <a class="handle" href="https://www.instagram.com/__USER__/" target="_blank" rel="noopener">@__USER__</a>
      </header>
      <p class="count">__COUNT__</p>
      <p class="count-label">followers now</p>
      <div class="spark-wrap">__SPARK__</div>
      <dl>
        <div><dt>Started at</dt><dd>__BASELINE__</dd></div>
        <div><dt>Gained</dt><dd class="__GAINCLASS__">__GAIN__</dd></div>
        <div><dt>Growth</dt><dd class="__GAINCLASS__">__PCT__</dd></div>
      </dl>
      __NOTE__
    </section>
'@

$cards = ''
foreach ($r in $results) {
    $acct = $r.Account
    $card = $cardTemplate

    if ($null -eq $r.Current) {
        $countText = '--'
        $gainText = '--'
        $pctText = '--'
        $gainClass = 'neutral'
    }
    else {
        $gain = $r.Current - $acct.Baseline
        $pct = ($gain / [double]$acct.Baseline) * 100
        $countText = '{0:N0}' -f $r.Current

        # &#9650; is an up triangle, &#9660; a down one. Kept as HTML entities so
        # this script file stays pure ASCII and PowerShell 5.1 can't mangle it.
        if ($gain -gt 0) {
            $gainClass = 'up'
            $gainText = '<span class="arrow">&#9650;</span>+{0:N0}' -f $gain
            $pctText  = '<span class="arrow">&#9650;</span>+{0:N2}%' -f $pct
        }
        elseif ($gain -lt 0) {
            $gainClass = 'down'
            $gainText = '<span class="arrow">&#9660;</span>{0:N0}' -f $gain
            $pctText  = '<span class="arrow">&#9660;</span>{0:N2}%' -f $pct
        }
        else {
            $gainClass = 'neutral'
            $gainText = '0'
            $pctText = '0.00%'
        }
    }

    $note = ''
    if ($r.Stale) {
        $note = '<p class="note warn">Could not reach brightdata on this run &mdash; showing the last good reading.</p>'
    }
    elseif ($null -eq $r.Current) {
        $note = '<p class="note warn">No reading yet. Check the API key and run the script again.</p>'
    }

    $series = Get-SeriesForUser -HistoryFile $historyPath -Username $acct.Username
    $spark = New-Sparkline -Values $series -Baseline $acct.Baseline

    $card = $card.Replace('__LABEL__', $acct.Label)
    $card = $card.Replace('__USER__', $acct.Username)
    $card = $card.Replace('__COUNT__', $countText)
    $card = $card.Replace('__BASELINE__', ('{0:N0}' -f $acct.Baseline))
    $card = $card.Replace('__GAIN__', $gainText)
    $card = $card.Replace('__PCT__', $pctText)
    $card = $card.Replace('__GAINCLASS__', $gainClass)
    $card = $card.Replace('__SPARK__', $spark)
    $card = $card.Replace('__NOTE__', $note)

    $cards += $card
}

$combinedGain = 0
$haveAll = $true
foreach ($r in $results) {
    if ($null -eq $r.Current) { $haveAll = $false } else { $combinedGain += ($r.Current - $r.Account.Baseline) }
}
if ($haveAll) {
    if ($combinedGain -ge 0) { $combinedText = '+{0:N0}' -f $combinedGain } else { $combinedText = '{0:N0}' -f $combinedGain }
} else {
    $combinedText = '--'
}

$pageTemplate = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>FIRST Robotics follower counter</title>
<style>
  :root {
    color-scheme: light dark;
    --bg: #0e1116;
    --panel: #161b22;
    --line: #262d38;
    --text: #e6edf3;
    --muted: #8b949e;
    --up: #3fb950;
    --down: #f85149;
    --warn: #d29922;
    --accent: #58a6ff;
  }
  @media (prefers-color-scheme: light) {
    :root {
      --bg: #f6f8fa;
      --panel: #ffffff;
      --line: #d8dee4;
      --text: #1f2328;
      --muted: #636c76;
      --up: #1a7f37;
      --down: #cf222e;
      --warn: #9a6700;
      --accent: #0969da;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    padding: 2.5rem 1.5rem 3rem;
    background: var(--bg);
    color: var(--text);
    font: 16px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
    -webkit-font-smoothing: antialiased;
  }
  .wrap { max-width: 860px; margin: 0 auto; }
  h1 {
    font-size: 1.35rem;
    font-weight: 600;
    letter-spacing: -0.01em;
    margin: 0 0 0.25rem;
  }
  .sub { color: var(--muted); font-size: 0.875rem; margin: 0 0 2rem; }
  .stale { color: var(--warn); font-weight: 600; }
  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(330px, 1fr));
    gap: 1.25rem;
  }
  .card {
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 14px;
    padding: 1.4rem 1.5rem 1.5rem;
  }
  .card header {
    display: flex;
    align-items: center;
    gap: 0.55rem;
    flex-wrap: wrap;
    margin-bottom: 1.1rem;
  }
  .dot {
    width: 9px; height: 9px; border-radius: 50%;
    background: var(--accent); flex: none;
  }
  .card h2 {
    font-size: 0.9rem; font-weight: 600; margin: 0;
    letter-spacing: 0.01em;
  }
  .handle {
    font-size: 0.8rem; color: var(--muted);
    text-decoration: none; margin-left: auto;
  }
  .handle:hover { color: var(--accent); text-decoration: underline; }
  .count {
    font-size: 3.4rem;
    font-weight: 650;
    line-height: 1;
    letter-spacing: -0.03em;
    margin: 0;
    font-variant-numeric: tabular-nums;
  }
  .count-label {
    color: var(--muted);
    font-size: 0.8rem;
    margin: 0.4rem 0 0;
  }
  .spark-wrap { color: var(--accent); margin: 1.1rem 0 0.2rem; min-height: 44px; }
  .spark { display: block; width: 100%; height: 44px; opacity: 0.85; }
  .spark-caption, .spark-empty {
    margin: 0.4rem 0 0;
    font-size: 0.72rem;
    color: var(--muted);
  }
  .spark-empty {
    display: flex;
    align-items: center;
    justify-content: center;
    height: 44px;
    margin: 0;
    border: 1px dashed var(--line);
    border-radius: 8px;
    text-align: center;
    padding: 0 0.75rem;
  }
  dl {
    display: grid;
    grid-template-columns: repeat(3, 1fr);
    gap: 0.9rem 0.75rem;
    margin: 1.2rem 0 0;
    padding-top: 1.1rem;
    border-top: 1px solid var(--line);
  }
  dl div { min-width: 0; }
  dt {
    font-size: 0.72rem;
    text-transform: uppercase;
    letter-spacing: 0.05em;
    color: var(--muted);
    margin-bottom: 0.15rem;
  }
  dd {
    margin: 0;
    font-size: 1rem;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .arrow {
    font-size: 0.7em;
    margin-right: 0.22em;
    vertical-align: 0.08em;
  }
  .up { color: var(--up); }
  .down { color: var(--down); }
  .neutral { color: var(--muted); }
  .note {
    margin: 1.1rem 0 0;
    font-size: 0.8rem;
    line-height: 1.45;
  }
  .warn { color: var(--warn); }
  .total {
    margin: 1.5rem 0 0;
    padding: 1rem 1.25rem;
    background: var(--panel);
    border: 1px solid var(--line);
    border-radius: 14px;
    display: flex;
    align-items: baseline;
    gap: 0.6rem;
    font-size: 0.875rem;
    color: var(--muted);
  }
  .total strong {
    font-size: 1.4rem;
    color: var(--text);
    font-variant-numeric: tabular-nums;
    letter-spacing: -0.02em;
  }
  footer {
    margin-top: 2rem;
    color: var(--muted);
    font-size: 0.78rem;
    line-height: 1.6;
  }
  code {
    font-family: ui-monospace, SFMono-Regular, Consolas, monospace;
    font-size: 0.95em;
    background: var(--bg);
    border: 1px solid var(--line);
    border-radius: 5px;
    padding: 0.1em 0.35em;
  }
</style>
</head>
<body>
  <div class="wrap">
    <h1>FIRST Robotics &mdash; Instagram followers</h1>
    <p class="sub">Last checked <span id="stamp" data-utc="__STAMPISO__">__STAMP__</span> &middot; __POINTS__</p>

    <div class="grid">
__CARDS__
    </div>

    <p class="total"><strong>__COMBINED__</strong> followers gained across both accounts since the starting counts.</p>

    <footer>
      Run <code>Update-Counts.ps1</code> again to refresh this page. Every reading is appended to
      <code>history.csv</code>, which is what draws the trend lines.
    </footer>
  </div>

<script>
(function () {
  var el = document.getElementById('stamp');
  if (!el) { return; }
  var iso = el.getAttribute('data-utc');
  if (!iso) { return; }
  var when = new Date(iso);
  if (isNaN(when.getTime())) { return; }

  var local = when.toLocaleString(undefined, {
    weekday: 'short', day: 'numeric', month: 'short',
    hour: '2-digit', minute: '2-digit'
  });

  var mins = Math.round((Date.now() - when.getTime()) / 60000);
  var ago;
  if (mins < 2)        { ago = 'just now'; }
  else if (mins < 60)  { ago = mins + ' min ago'; }
  else if (mins < 120) { ago = 'an hour ago'; }
  else if (mins < 1440){ ago = Math.round(mins / 60) + ' hours ago'; }
  else if (mins < 2880){ ago = 'yesterday'; }
  else                 { ago = Math.round(mins / 1440) + ' days ago'; }

  el.textContent = local + ' · ' + ago;

  // Updates are every 3 hours, so anything past ~4 is a missed run.
  if (mins > 240) {
    el.className = 'stale';
    el.title = 'Expected an update every 3 hours';
  }
})();
</script>
</body>
</html>
'@

$pointCount = 0
if (Test-Path $historyPath) { $pointCount = (Import-Csv $historyPath | Measure-Object).Count }
$pointsText = "$pointCount readings logged"
if ($pointCount -eq 1) { $pointsText = '1 reading logged' }

# The page is read from several timezones and published from a UTC runner,
# so the timestamp goes in as ISO-8601 UTC and the browser renders it in the
# reader's own timezone. The text below is only the no-JavaScript fallback,
# which is why it says UTC out loud.
$stampUtc = $nowUtc
if ($PageOnly) {
    # The page wasn't refreshed from the API, so date it by the newest reading.
    $stampUtc = $null
    if (Test-Path $historyPath) {
        $newest = Import-Csv $historyPath | Sort-Object timestamp | Select-Object -Last 1
        if ($newest) {
            $stampUtc = [datetime]::SpecifyKind([datetime]$newest.timestamp, [DateTimeKind]::Utc)
        }
    }
}

if ($stampUtc) {
    $stampIso = $stampUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $stampText = $stampUtc.ToString('ddd d MMM yyyy, HH:mm') + ' UTC'
}
else {
    $stampIso = ''
    $stampText = 'never (page rebuilt from empty history)'
}

$html = $pageTemplate
$html = $html.Replace('__CARDS__', $cards)
$html = $html.Replace('__STAMPISO__', $stampIso)
$html = $html.Replace('__STAMP__', $stampText)
$html = $html.Replace('__POINTS__', $pointsText)
$html = $html.Replace('__COMBINED__', $combinedText)

[System.IO.File]::WriteAllText($pagePath, $html, (New-Object System.Text.UTF8Encoding $false))

Write-Host ''
Write-Host "  page written  -> $pagePath" -ForegroundColor Cyan
Write-Host "  history       -> $historyPath" -ForegroundColor DarkGray
Write-Host ''

if (-not $NoOpen) { Start-Process $pagePath }
