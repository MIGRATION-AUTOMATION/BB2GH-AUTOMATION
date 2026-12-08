#!/usr/bin/env pwsh
# (Converted from 0_prechecks.sh to PowerShell. Logic preserved.)

$CSV_PATH = "repos.csv"
$OUTPUT_PATH = ""
$PROJECT_KEYS_CSV = ""

# Preserve original behavior: strip quotes from default CSV_PATH before arg parsing
try {
  if (Test-Path -LiteralPath $CSV_PATH) {
    (Get-Content -LiteralPath $CSV_PATH -Raw) -replace '"', '' | Set-Content -LiteralPath $CSV_PATH -NoNewline
  }
} catch { }

# Parse args similar to getopts: -c <csv> -o <output> -p <KEY1,KEY2>
for ($i=0; $i -lt $args.Count; $i++) {
  switch ($args[$i]) {
    '-c' { $i++; if ($i -ge $args.Count) { Write-Error "Usage: $($MyInvocation.MyCommand.Name) [-c repos.csv] [-o output.csv] [-p KEY1,KEY2]"; exit 1 }
           $CSV_PATH = $args[$i] }
    '-o' { $i++; if ($i -ge $args.Count) { Write-Error "Usage: $($MyInvocation.MyCommand.Name) [-c repos.csv] [-o output.csv] [-p KEY1,KEY2]"; exit 1 }
           $OUTPUT_PATH = $args[$i] }
    '-p' { $i++; if ($i -ge $args.Count) { Write-Error "Usage: $($MyInvocation.MyCommand.Name) [-c repos.csv] [-o output.csv] [-p KEY1,KEY2]"; exit 1 }
           $PROJECT_KEYS_CSV = $args[$i] }
    default {
      if ($args[$i] -like '-*') {
        Write-Error "Usage: $($MyInvocation.MyCommand.Name) [-c repos.csv] [-o output.csv] [-p KEY1,KEY2]"
        exit 1
      }
    }
  }
}

if ([string]::IsNullOrEmpty($env:BBS_BASE_URL)) {
  Write-Error "[ERROR] BBS_BASE_URL env var is required."
  exit 1
}
$BASE_URL = $env:BBS_BASE_URL.TrimEnd('/')

$LOG_FILE = "bbs-prechecks-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
function Write-Log {
  param([string]$Message, [string]$Level = 'INFO')
  $color = switch ($Level) { 'OK' {'Green'} 'WARNING' {'Yellow'} 'ERROR' {'Red'} default {'Cyan'} }
  Write-Host "[$Level] $Message" -ForegroundColor $color
  Add-Content -LiteralPath $LOG_FILE -Value "[$Level] $Message"
}

function Get-AuthHeader {
  if (-not [string]::IsNullOrEmpty($env:BBS_PAT)) {
    return @{ Authorization = "Bearer $($env:BBS_PAT)" }
  } elseif (($env:BBS_AUTH_TYPE -eq 'Basic') -and (-not [string]::IsNullOrEmpty($env:BBS_USERNAME)) -and (-not [string]::IsNullOrEmpty($env:BBS_PASSWORD))) {
    $bytes = [Text.Encoding]::UTF8.GetBytes("$($env:BBS_USERNAME):$($env:BBS_PASSWORD)")
    $b64 = [Convert]::ToBase64String($bytes)
    return @{ Authorization = "Basic $b64" }
  } else {
    Write-Error "[ERROR] Provide BBS_PAT or BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD."
    exit 1
  }
}

$script:DisableSslVerify = ($env:BBS_DISABLE_SSL_VERIFY -match '^(?i:y|yes|true|1)$')
$script:RestArgs = @{}
if ($script:DisableSslVerify) {
  $script:RestArgs['SkipCertificateCheck'] = $true
  Write-Log "TLS certificate verification is DISABLED (BBS_DISABLE_SSL_VERIFY set). Proceeding without cert validation." 'WARNING'
}

function Curl-Json([string]$Url) {
  $hdr = Get-AuthHeader
  return Invoke-RestMethod -Headers $hdr -Uri $Url -Method Get @script:RestArgs
}

function UrlEncode([string]$Value) {
  return [Uri]::EscapeDataString($Value)
}

$script:SlugCache = @{}

function Resolve-RepoSlug {
  param([string]$ProjectKey, [string]$Value)

  $Value      = "$Value".Trim()
  $ProjectKey = "$ProjectKey".Trim()

  $key = "$ProjectKey/$Value"
  if ($script:SlugCache.ContainsKey($key)) { return $script:SlugCache[$key] }

  $encP = UrlEncode $ProjectKey
  $encV = UrlEncode $Value

  try {
    $null = Curl-Json "$BASE_URL/rest/api/1.0/projects/$encP/repos/$encV"
    $script:SlugCache[$key] = $Value
    return $Value
  } catch { }

  $start = 0
  $found = $null
  while ($true) {
    try {
      $resp = Curl-Json "$BASE_URL/rest/api/1.0/projects/$encP/repos?limit=100&start=$start"
    } catch { break }
    if ($resp.values) {
      $match = $resp.values | Where-Object { $_.name -and $_.name.ToLower() -eq $Value.ToLower() } | Select-Object -First 1
      if ($match) { $found = $match.slug; break }
    }
    if ($resp.isLastPage -eq $true) { break }
    if ($null -eq $resp.nextPageStart -or $resp.nextPageStart -eq '') { break }
    $start = [int]$resp.nextPageStart
  }

  if ($found) {
    Write-Host "[WARNING] '$Value' is a repository NAME, not a slug. Resolved to slug '$found' for $ProjectKey."
    $script:SlugCache[$key] = $found
    return $found
  }

  $script:SlugCache[$key] = $Value
  return $Value
}


function Get-BbsInstallPath {
  if ($env:BITBUCKET_HOME -and (Test-Path -LiteralPath $env:BITBUCKET_HOME -PathType Container)) {
    Write-Log "Bitbucket Server home found via BITBUCKET_HOME: $($env:BITBUCKET_HOME)" 'OK'
    return
  }
  $detected = $null
  try {
    $onWindows = ($IsWindows -eq $true) -or ($env:OS -eq 'Windows_NT')
    if ($onWindows) {
      $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'bitbucket' -and $_.CommandLine -match 'home' }
      foreach ($pr in $procs) {
        if ($pr.CommandLine -match 'bitbucket[._]home=([^\s";]+)') { $detected = $Matches[1]; break }
      }
    } else {
      $line = (& ps -ef 2>$null | Select-String -Pattern 'bitbucket' | Select-String -Pattern 'home' | Select-Object -First 1)
      if ($line) {
        if ("$line" -match 'bitbucket[._]home=([^\s]+)') { $detected = $Matches[1] }
        elseif ("$line" -match '(/[^\s]+/bitbucket[^\s]*)') { $detected = $Matches[1] }
      }
    }
  } catch { }
  if ($detected) {
    $env:BITBUCKET_HOME = $detected
    Write-Log "Bitbucket Server home auto-detected from running process: $detected" 'OK'
    return
  }
  foreach ($p in @('/var/atlassian/application-data/bitbucket','/opt/atlassian/bitbucket','C:\Atlassian\ApplicationData\Bitbucket','C:\Program Files\Atlassian\Bitbucket')) {
    if (Test-Path -LiteralPath $p -PathType Container) {
      $env:BITBUCKET_HOME = $p
      Write-Log "Bitbucket Server found at default location: $p" 'OK'
      return
    }
  }
  $launcher = Get-Command start-bitbucket.sh, start-bitbucket.bat, bitbucket -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($launcher) {
    $bbsHome = Split-Path -Parent (Split-Path -Parent $launcher.Source)
    if (-not $bbsHome) { $bbsHome = Split-Path -Parent $launcher.Source }
    $env:BITBUCKET_HOME = $bbsHome
    Write-Log "Bitbucket Server launcher found on PATH: $($launcher.Source) (home: $bbsHome)" 'OK'
    return
  }
  Write-Log "Bitbucket Server install not found locally (checked BITBUCKET_HOME, running process, default dirs, PATH). Continuing (remote/SSH migration does not require a local install)." 'WARNING'
}
Get-BbsInstallPath

# Preflight auth test
try {
  $null = Invoke-RestMethod -Headers (Get-AuthHeader) -Uri "$BASE_URL/rest/api/1.0/projects?limit=1" -Method Get @script:RestArgs
} catch {
  $msg = $_.Exception.Message
  if (-not $script:DisableSslVerify -and ($msg -match 'SSL|certificate|trust|SEC_ERROR|self-signed|CERT_')) {
    Write-Log "TLS/SSL certificate validation failed for $BASE_URL`: $msg" 'ERROR'
    Write-Log "If this host uses a self-signed or internal CA certificate intentionally, re-run with BBS_DISABLE_SSL_VERIFY=Y." 'ERROR'
    exit 1
  }
  $code = 0
  if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $code = [int]$_.Exception.Response.StatusCode }
  switch ($code) {
    { $_ -in 401,403 } { Write-Log "Bitbucket auth failed (HTTP $code). Verify BBS_PAT / credentials and permissions." 'ERROR' }
    404               { Write-Log "Bitbucket endpoint not found (HTTP 404). Verify BBS_BASE_URL: $BASE_URL" 'ERROR' }
    0                 { Write-Log "Network/DNS/TLS issue reaching Bitbucket. Verify connectivity to $BASE_URL." 'ERROR' }
    default           { Write-Log "Bitbucket preflight failed (HTTP $code) for $BASE_URL." 'ERROR' }
  }
  exit 1
}

$timestamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
$OUTPUT_CSV = if ([string]::IsNullOrEmpty($OUTPUT_PATH)) { "bbs_pr_validation_output-$timestamp.csv" } else { $OUTPUT_PATH }

$PROJECT_KEYS = @()
if (-not [string]::IsNullOrEmpty($PROJECT_KEYS_CSV)) {
  $PROJECT_KEYS = $PROJECT_KEYS_CSV.Split(',')
}

function Discover-Projects {
  $start = 0
  $results = New-Object System.Collections.Generic.List[string]
  while ($true) {
    $resp = Curl-Json "$BASE_URL/rest/api/1.0/projects?limit=100&start=$start"
    if ($resp.values) {
      foreach ($v in $resp.values) { if ($v.key) { $results.Add([string]$v.key) } }
    }
    if ($resp.isLastPage -eq $true) { break }
    $nextStart = $resp.nextPageStart
    if ($null -eq $nextStart -or $nextStart -eq '') { break }
    $start = [int]$nextStart
  }
  return $results
}

function Discover-Repos-For-Project([string]$projectKey) {
  $start = 0
  $encProjectKey = UrlEncode $projectKey
  while ($true) {
    $resp = Curl-Json "$BASE_URL/rest/api/1.0/projects/$encProjectKey/repos?limit=100&start=$start"
    if ($resp.values) {
      foreach ($r in $resp.values) {
        $pname = $r.project.name
        $slug = $r.slug
        $archived = $r.archived
        "$pname,$slug,$archived"
      }
    }
    if ($resp.isLastPage -eq $true) { break }
    $nextStart = $resp.nextPageStart
    if ($null -eq $nextStart -or $nextStart -eq '') { break }
    $start = [int]$nextStart
  }
}

# Returns every OPEN pull request of a repo as a flat record (title, state, branches, author,
# approvals, dates, URL), or the string "ERROR" if any page fails.
function Get-Open-Prs([string]$projectKey, [string]$repoSlug) {
  $start = 0
  $prs = [System.Collections.Generic.List[object]]::new()
  $encProjectKey = UrlEncode $projectKey
  $encRepoSlug = UrlEncode $repoSlug
  $fmt = { param($ms) if ($null -eq $ms) { '' } else { [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$ms).UtcDateTime.ToString('yyyy-MM-dd HH:mm') + ' UTC' } }
  while ($true) {
    try {
      $resp = Curl-Json "$BASE_URL/rest/api/1.0/projects/$encProjectKey/repos/$encRepoSlug/pull-requests?state=OPEN&limit=100&start=$start"
    } catch {
      Write-Host "[ERROR] $projectKey/${repoSlug}: pull-requests API call failed: $($_.Exception.Message)"
      return "ERROR"
    }
    if ($null -eq $resp -or $null -eq $resp.PSObject.Properties['values']) { return "ERROR" }
    foreach ($p in @($resp.values)) {
      if ($null -eq $p) { continue }
      $reviewers = @($p.reviewers | Where-Object { $_ })
      $url = if ($p.links.self) { @($p.links.self)[0].href } else { "$BASE_URL/projects/$projectKey/repos/$repoSlug/pull-requests/$($p.id)" }
      $prs.Add([pscustomobject]@{
        project_key   = $projectKey
        repo_slug     = $repoSlug
        pr_id         = $p.id
        title         = "$($p.title)"
        state         = "$(if ($p.state) { $p.state } else { 'OPEN' })$(if ($p.draft -eq $true) { ' (draft)' })"
        source_branch = "$(if ($p.fromRef.displayId) { $p.fromRef.displayId } else { $p.fromRef.id })"
        target_branch = "$(if ($p.toRef.displayId) { $p.toRef.displayId } else { $p.toRef.id })"
        author        = "$(if ($p.author.user.displayName) { $p.author.user.displayName } else { $p.author.user.name })"
        approvals     = "$(@($reviewers | Where-Object { $_.approved -eq $true }).Count)/$($reviewers.Count)"
        created       = (& $fmt $p.createdDate)
        updated       = (& $fmt $p.updatedDate)
        url           = $url
      })
    }
    if ($resp.isLastPage -eq $true) { break }
    $nextStart = $resp.nextPageStart
    if ($null -eq $nextStart -or $nextStart -eq '') { break }
    $start = [int]$nextStart
  }
  return ,$prs
}

$script:LargeFileReport = "large_files_report-$timestamp.csv"
$script:LargeFileReposCsv = "large_file_repos-$timestamp.csv"
$script:LargeFileThresholdMb = if ($env:LARGE_FILE_THRESHOLD_MB) { [int]$env:LARGE_FILE_THRESHOLD_MB } else { 400 }
$script:LargeFileRepos = @{}
function Invoke-LargeFileScan {
  if ($env:RUN_LARGE_FILE_SCAN -match '^(?i:n|no|0|false)$') { Write-Log "Large-file scan disabled (RUN_LARGE_FILE_SCAN)." 'INFO'; return }
  $thresholdMb = if ($env:LARGE_FILE_THRESHOLD_MB) { [int]$env:LARGE_FILE_THRESHOLD_MB } else { 400 }
  $thresholdBytes = [int64]$thresholdMb * 1024 * 1024
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Log "git not found - skipping large-file (>=${thresholdMb}MB) scan." 'WARNING'
    return
  }
  "project_key,repo_slug,file_path,size_bytes,size_mb" | Set-Content -LiteralPath $script:LargeFileReport
  $authHeader = (Get-AuthHeader).Authorization
  $tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("bbs-lfs-" + [System.IO.Path]::GetRandomFileName())
  New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
  $flagged = 0; $scanned = 0
  foreach ($line in (Get-Content -LiteralPath $rows_tmp)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $parts = $line.Split(',')
    $projKey = $parts[0]
    $repoSlug = if ($parts.Count -ge 3) { $parts[2] } else { '' }
    if ([string]::IsNullOrEmpty($projKey) -or [string]::IsNullOrEmpty($repoSlug)) { continue }
    $scanned++
    $mir = Join-Path $tmpRoot "${projKey}_${repoSlug}.git"
    $encProjKey = UrlEncode $projKey
    $encRepoSlug = UrlEncode $repoSlug
    $gitArgs = @('-c', "http.extraHeader=Authorization: $authHeader")
    if ($script:DisableSslVerify) { $gitArgs += @('-c', 'http.sslVerify=false') }
    & git @gitArgs clone --mirror --quiet "$BASE_URL/scm/$encProjKey/$encRepoSlug.git" $mir 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Log "Could not clone $projKey/$repoSlug for large-file scan (skipping)." 'WARNING'; continue }
    $objects = & git -C $mir rev-list --objects --all 2>$null
    if ($objects) {
      $batch = $objects | & git -C $mir cat-file --batch-check='%(objecttype) %(objectname) %(objectsize) %(rest)' 2>$null
      foreach ($b in $batch) {
        $f = $b -split '\s+', 4
        if ($f.Count -lt 4) { continue }
        if ($f[0] -ne 'blob') { continue }
        $size = [int64]$f[2]
        if ($size -lt $thresholdBytes) { continue }
        $mb = [int]($size / 1MB)
        $path = $f[3]
        "$projKey,$repoSlug,`"$path`",$size,$mb" | Add-Content -LiteralPath $script:LargeFileReport
        Write-Log "Large file in $projKey/${repoSlug}: $path ($mb MB)" 'WARNING'
        $flagged++
        $rkey = "$projKey/$repoSlug"
        if (-not $script:LargeFileRepos.ContainsKey($rkey)) {
          $script:LargeFileRepos[$rkey] = @{ Count = 0; MaxMb = 0 }
        }
        $script:LargeFileRepos[$rkey].Count++
        if ($mb -gt $script:LargeFileRepos[$rkey].MaxMb) { $script:LargeFileRepos[$rkey].MaxMb = $mb }
      }
    }
    Remove-Item -Recurse -Force -LiteralPath $mir -ErrorAction SilentlyContinue
  }
  Remove-Item -Recurse -Force -LiteralPath $tmpRoot -ErrorAction SilentlyContinue
  "project_key,repo_slug,large_file_count,largest_file_mb" | Set-Content -LiteralPath $script:LargeFileReposCsv
  foreach ($k in $script:LargeFileRepos.Keys) {
    $pk = $k.Substring(0, $k.IndexOf('/'))
    $rs = $k.Substring($k.IndexOf('/') + 1)
    "$pk,$rs,$($script:LargeFileRepos[$k].Count),$($script:LargeFileRepos[$k].MaxMb)" | Add-Content -LiteralPath $script:LargeFileReposCsv
  }
  if ($flagged -gt 0) {
    Write-Log "Large-file scan: $flagged file(s) >= ${thresholdMb}MB in $($script:LargeFileRepos.Count) repo(s) across $scanned scanned. Use Git LFS for these before migrating. Report: $script:LargeFileReport" 'WARNING'
    Write-Log "Repos with large files will be marked not-ready and skipped by migration. Skip-list: $script:LargeFileReposCsv" 'WARNING'
  } else {
    Write-Log "Large-file scan: no files >= ${thresholdMb}MB found across $scanned repo(s)." 'OK'
  }
}

Write-Host ""
Write-Host " Bitbucket Pipeline Readiness Check (Open PRs only) "
Write-Host "===================================================="

$rows_tmp = [System.IO.Path]::GetTempFileName()

if ((Test-Path -LiteralPath $CSV_PATH) -and ((Get-Item -LiteralPath $CSV_PATH).Length -gt 0)) {
  $header = (Get-Content -LiteralPath $CSV_PATH -TotalCount 1)
  if (($header -match 'project-key') -and ($header -match ',repo')) {
    # Keep project-key,project-name,repo; is_archived is unknown for CSV rows (column 4 is github_org)
    Get-Content -LiteralPath $CSV_PATH | Select-Object -Skip 1 | ForEach-Object {
      $c = $_.Split(','); "$($c[0]),$(if ($c.Count -ge 2) { $c[1] }),$(if ($c.Count -ge 3) { $c[2] }),"
    } | Set-Content -LiteralPath $rows_tmp
  } else {
    Write-Host "[ERROR] CSV missing minimum columns: project-key,repo"
    Write-Host "[INFO] Falling back to auto-discovery."
  }
}

if (-not (Test-Path -LiteralPath $rows_tmp) -or ((Get-Item -LiteralPath $rows_tmp).Length -eq 0)) {
  Write-Host "[INFO] Auto-discovering projects & repos..."
  $projects = Discover-Projects
  foreach ($pk in $projects) {
    if ($PROJECT_KEYS.Count -gt 0) {
      $match = $false
      foreach ($filter in $PROJECT_KEYS) { if ($pk -eq $filter) { $match = $true } }
      if ($match -eq $false) { continue }
    }

    $lines = Discover-Repos-For-Project $pk
    foreach ($ln in $lines) {
      $parts = $ln.Split(',')
      $pname = $parts[0]
      $rslug = $parts[1]
      $archived = if ($parts.Count -ge 3) { $parts[2] } else { '' }
      "$pk,$pname,$rslug,$archived" | Add-Content -LiteralPath $rows_tmp
    }
  }
}

Invoke-LargeFileScan

$ready_tmp = [System.IO.Path]::GetTempFileName()
$results_tmp = [System.IO.Path]::GetTempFileName()
"project_key,project_name,repo_slug,is_archived,open_pr_count,warnings,ready_to_migrate,has_large_files,open_prs_url" | Set-Content -LiteralPath $results_tmp

# Open-PR details (one row per PR), written next to the main output CSV
$outDir = Split-Path -Parent $OUTPUT_CSV
if ([string]::IsNullOrEmpty($outDir)) { $outDir = '.' }
$PR_DETAILS_CSV = Join-Path $outDir "bbs_open_prs-$timestamp.csv"
$PR_DETAILS_MD = Join-Path $outDir "bbs_open_prs-$timestamp.md"
$allPrs = [System.Collections.Generic.List[object]]::new()

$total_open_prs = 0
$prCheckFailed = $false
foreach ($line in (Get-Content -LiteralPath $rows_tmp)) {
  if ([string]::IsNullOrWhiteSpace($line)) { continue }
  $parts = $line.Split(',')
  $projKey = $parts[0]
  $projName = if ($parts.Count -ge 2) { $parts[1] } else { '' }
  $repoSlug = if ($parts.Count -ge 3) { $parts[2] } else { '' }
  $isArchived = if ($parts.Count -ge 4) { $parts[3] } else { '' }

  $repoSlug = Resolve-RepoSlug -ProjectKey $projKey -Value $repoSlug
  $prListUrl = "$BASE_URL/projects/$(UrlEncode $projKey)/repos/$(UrlEncode $repoSlug)/pull-requests"
  $prResult = Get-Open-Prs $projKey $repoSlug
  if ($prResult -is [string] -and $prResult -eq "ERROR") {
    $prCheckFailed = $true
    Write-Host "[ERROR] $projKey/${repoSlug}: failed to query open PRs (API error)"
    "$projKey,$projName,$repoSlug,$(if([string]::IsNullOrEmpty($isArchived)){'false'}else{$isArchived}),ERROR,API_FAILURE,false,false,$prListUrl" | Add-Content -LiteralPath $results_tmp
    continue
  }
  $openPrs = $prResult.Count
  $total_open_prs += $openPrs

  $warns = ""
  if ($openPrs -gt 0) {
    $warns = "OPEN_PRS"
    Write-Host "[INFO] $projKey/$repoSlug PRs(Open): $openPrs - informational only, repo is still migrated (PRs are not migrated)"
    foreach ($p in $prResult) {
      Write-Host "       #$($p.pr_id) [$($p.state)] $($p.title)"
      Write-Host "          $($p.source_branch) -> $($p.target_branch) | author: $($p.author) | approvals: $($p.approvals) | updated: $($p.updated)"
      Write-Host "          $($p.url)"
      $allPrs.Add($p)
    }
  } else {
    Write-Host "[OK] $projKey/$repoSlug PRs(Open): $openPrs"
  }

  $hasLarge = $false
  if ($script:LargeFileRepos.ContainsKey("$projKey/$repoSlug")) {
    $hasLarge = $true
    $warns = if ([string]::IsNullOrEmpty($warns)) { "LARGE_FILES" } else { "$warns|LARGE_FILES" }
    Write-Host "[WARNING] $projKey/$repoSlug has $($script:LargeFileRepos["$projKey/$repoSlug"].Count) file(s) >= $($script:LargeFileThresholdMb)MB - excluded from migration (convert to Git LFS, or override with MIGRATE_LARGE_FILE_REPOS=true)"
  }

  $ready = $true
  if ($hasLarge) { $ready = $false }
  if ($ready) { "$projKey/$repoSlug" | Add-Content -LiteralPath $ready_tmp }

  "$projKey,$projName,$repoSlug,$(if([string]::IsNullOrEmpty($isArchived)){'false'}else{$isArchived}),$openPrs,$warns,$ready,$hasLarge,$prListUrl" | Add-Content -LiteralPath $results_tmp
}

Move-Item -Force -LiteralPath $results_tmp -Destination $OUTPUT_CSV
Write-Host "[INFO] Wrote precheck CSV: $OUTPUT_CSV"
if ($allPrs.Count -gt 0) {
  $allPrs | Export-Csv -LiteralPath $PR_DETAILS_CSV -NoTypeInformation -Encoding utf8
  $md = [System.Collections.Generic.List[string]]::new()
  $md.Add('| Repo | PR | Title | State | Source → Target | Author | Approvals | Updated |')
  $md.Add('|-|-|-|-|-|-|-|-|')
  foreach ($p in $allPrs) {
    $t = ($p.title -replace '[\r\n]+', ' ') -replace '\|', '\|'
    $md.Add("| ``$($p.project_key)/$($p.repo_slug)`` | [#$($p.pr_id)]($($p.url)) | $t | $($p.state) | ``$($p.source_branch)`` → ``$($p.target_branch)`` | $($p.author) | $($p.approvals) | $($p.updated) |")
  }
  $md | Set-Content -LiteralPath $PR_DETAILS_MD -Encoding utf8
  Write-Host "[INFO] Wrote open-PR details: $PR_DETAILS_CSV (and $PR_DETAILS_MD)"
}

if ((Test-Path -LiteralPath $ready_tmp) -and ((Get-Item -LiteralPath $ready_tmp).Length -gt 0)) {
  Write-Host ""
  Write-Host "[READY] Repos ready to migrate (open PRs do not block; large-file repos excluded)✅:"
  foreach ($r in (Get-Content -LiteralPath $ready_tmp)) {
    if (-not [string]::IsNullOrWhiteSpace($r)) { Write-Host " - $r" }
  }
} else {
  Write-Host ""
  Write-Host "[READY] No repos are currently ready to migrate."
}

if ($script:LargeFileRepos.Count -gt 0) {
  Write-Host ""
  Write-Host "[DEFERRED] Repos with file(s) >= $($script:LargeFileThresholdMb)MB - excluded from this migration:"
  foreach ($k in $script:LargeFileRepos.Keys) {
    Write-Host " - $k ($($script:LargeFileRepos[$k].Count) file(s), largest $($script:LargeFileRepos[$k].MaxMb) MB)"
  }
  Write-Host "[DEFERRED] Skip-list CSV: $script:LargeFileReposCsv"
  Write-Host "[DEFERRED] Per-file detail: $script:LargeFileReport"
  Write-Host "[DEFERRED] Convert these repos to Git LFS, then migrate them with MIGRATE_LARGE_FILE_REPOS=true."
}

$total_repos = (Get-Content -LiteralPath $rows_tmp).Count
Write-Host ""
Write-Host "[SUMMARY] Total repos: $total_repos"
Write-Host "Open PRs total: $total_open_prs (informational - does not block migration)"
Write-Host "Repos with large files (deferred): $($script:LargeFileRepos.Count)"
Write-Host "======================Completed============================="

if ($prCheckFailed) {
  Write-Host "`nSome validation checks could not be completed due to API failures. Review the errors above before proceeding.`n" -ForegroundColor Red
  exit 1
} elseif ($script:LargeFileRepos.Count -gt 0) {
  Write-Host "`n$($script:LargeFileRepos.Count) repo(s) contain large files and will be skipped by migration. All other repos are ready to migrate.`n" -ForegroundColor Yellow
} else {
  Write-Host "`nAll repos are ready to migrate.`n" -ForegroundColor Green
}
