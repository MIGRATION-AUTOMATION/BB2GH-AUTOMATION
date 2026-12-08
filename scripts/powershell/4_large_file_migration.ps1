#!/usr/bin/env pwsh
# ------------------------------------------------------------------------------
# Bitbucket Server -> GitHub migration of repositories with large files (CLI, PowerShell 7+)
# gh bbs2gh rejects files >= 400 MiB. This script finds such repositories, converts
# their large files to Git LFS (git lfs migrate import - REWRITES HISTORY, commit SHAs
# change) and pushes them to GitHub directly, without gh bbs2gh.
#
# Detect:    ./4_large_file_migration.ps1 --detect [--csv repos.csv] [--threshold-mb 400] [--prefilter-mb 100] [--parallel 4]
#   Writes: large-file-repos-<timestamp>.csv, large-file-report-<timestamp>.csv,
#           repo-size-report-<timestamp>.csv (git-sizer style metrics per scanned repo)
# List only: ./4_large_file_migration.ps1 --list-only [--csv large-file-repos.csv]
#   Resolves repository names to slugs without scanning. Writes: large-file-repos-<timestamp>.csv
# Migrate:   ./4_large_file_migration.ps1 [--large-csv large-file-repos.csv] [--convert-above-mb 100]
#                                         [--max-concurrent 1] [--target-api-url https://api.github.com]
#   Writes: large-file-migration-output-<timestamp>.csv, large-file-migration-<project>-<repo>-<timestamp>.txt,
#           large-file-sha-map-<project>-<repo>-<timestamp>.csv (old commit SHA,new commit SHA)
#
# CSV columns required: project-key, project-name, repo, github_org, github_repo, gh_repo_visibility
#
# Env:
#   BBS_BASE_URL
#   Auth: BBS_PAT OR (BBS_AUTH_TYPE=Basic with BBS_USERNAME + BBS_PASSWORD)
#   BBS_DISABLE_SSL_VERIFY (optional)
#   GH_PAT or GH_TOKEN (migrate only; falls back to gh auth token)
#   TARGET_API_URL (optional, same as --target-api-url)
# Requires: git (2.31+); git-lfs for migrate
# ------------------------------------------------------------------------------

$MODE = 'migrate'
$CSV_PATH = ''
$LARGE_CSV = 'large-file-repos.csv'
$THRESHOLD_MB = '400'
$PREFILTER_MB = ''
$CONVERT_ABOVE_MB = '100'
$PARALLEL = '4'
$MAX_CONCURRENT = '1'
$TARGET_API_URL = if ($env:TARGET_API_URL) { $env:TARGET_API_URL } else { 'https://api.github.com' }

$usage = "Usage: $($MyInvocation.MyCommand.Name) --detect [--csv repos.csv] [--threshold-mb N] [--prefilter-mb N] [--parallel N]`n" +
         "       $($MyInvocation.MyCommand.Name) --list-only [--csv large-file-repos.csv]`n" +
         "       $($MyInvocation.MyCommand.Name) [--large-csv large-file-repos.csv] [--convert-above-mb N] [--max-concurrent N] [--target-api-url URL]"

for ($i = 0; $i -lt $args.Count; $i++) {
  switch ($args[$i]) {
    '--detect'           { $MODE = 'detect' }
    '--list-only'        { $MODE = 'list' }
    '--csv'              { $i++; $CSV_PATH = $args[$i] }
    '--large-csv'        { $i++; $LARGE_CSV = $args[$i] }
    '--threshold-mb'     { $i++; $THRESHOLD_MB = "$($args[$i])" }
    '--prefilter-mb'     { $i++; $PREFILTER_MB = "$($args[$i])" }
    '--convert-above-mb' { $i++; $CONVERT_ABOVE_MB = "$($args[$i])" }
    '--parallel'         { $i++; $PARALLEL = "$($args[$i])" }
    '--max-concurrent'   { $i++; $MAX_CONCURRENT = "$($args[$i])" }
    { $_ -in '--target-api-url', '--github-api-url' } { $i++; $TARGET_API_URL = $args[$i] }
    default { Write-Host $usage; exit 1 }
  }
}

function Write-Info([string]$m) { Write-Host "[INFO] $m" -ForegroundColor Blue }
function Write-Ok([string]$m)   { Write-Host "[OK] $m" -ForegroundColor Green }
function Write-Warn([string]$m) { Write-Host "[WARNING] $m" -ForegroundColor Yellow }
function Write-Err([string]$m)  { Write-Host "[ERROR] $m" -ForegroundColor Red }

if ($PSVersionTable.PSVersion.Major -lt 7) { Write-Err "PowerShell 7 or later is required."; exit 1 }
if (-not $PREFILTER_MB -and $THRESHOLD_MB -match '^\d+$') { $PREFILTER_MB = "$([int]([int]$THRESHOLD_MB / 4))" }
foreach ($n in 'THRESHOLD_MB', 'PREFILTER_MB', 'CONVERT_ABOVE_MB', 'PARALLEL', 'MAX_CONCURRENT') {
  if ((Get-Variable $n -ValueOnly) -notmatch '^\d+$') { Write-Err "$n must be a non-negative integer (got '$(Get-Variable $n -ValueOnly)')."; exit 1 }
}
if ([int]$THRESHOLD_MB -lt 1) { Write-Err "--threshold-mb must be at least 1."; exit 1 }
if ([int]$CONVERT_ABOVE_MB -lt 1 -or [int]$CONVERT_ABOVE_MB -gt 100) { Write-Err "--convert-above-mb must be from 1 to 100 (GitHub rejects files over 100 MB)."; exit 1 }
if ([int]$PARALLEL -lt 1) { Write-Err "--parallel must be at least 1."; exit 1 }
if ([int]$MAX_CONCURRENT -lt 1 -or [int]$MAX_CONCURRENT -gt 10) { Write-Err "--max-concurrent must be an integer from 1 to 10."; exit 1 }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Err "git is required."; exit 1 }

if ([string]::IsNullOrEmpty($env:BBS_BASE_URL)) { Write-Err "BBS_BASE_URL env var is required."; exit 1 }
$BASE_URL = $env:BBS_BASE_URL.TrimEnd('/')

if (-not [string]::IsNullOrEmpty($env:BBS_PAT)) {
  $BBS_AUTH = "Bearer $($env:BBS_PAT)"
} elseif ($env:BBS_AUTH_TYPE -eq 'Basic' -and $env:BBS_USERNAME -and $env:BBS_PASSWORD) {
  $BBS_AUTH = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:BBS_USERNAME):$($env:BBS_PASSWORD)"))
} else {
  Write-Err "Provide BBS_PAT or BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD."; exit 1
}

$DISABLE_SSL_VERIFY = ($env:BBS_DISABLE_SSL_VERIFY -match '^(?i:y|yes|true|1)$')
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$REQUIRED_COLUMNS = @('project-key', 'project-name', 'repo', 'github_org', 'github_repo', 'gh_repo_visibility')
$workRoot = Join-Path ([IO.Path]::GetTempPath()) "bbs2gh-large-$timestamp-$PID"
New-Item -ItemType Directory -Path $workRoot -Force | Out-Null

$ctx = [pscustomobject]@{
  BaseUrl        = $BASE_URL
  BbsAuth        = $BBS_AUTH
  SkipCert       = $DISABLE_SSL_VERIFY
  ThresholdMb    = [int]$THRESHOLD_MB
  PrefilterMb    = [int]$PREFILTER_MB
  ConvertAboveMb = [int]$CONVERT_ABOVE_MB
  ApiUrl         = $TARGET_API_URL.TrimEnd('/')
  GhHost         = ''
  GhToken        = ''
  WorkRoot       = $workRoot
}

$helpersText = {
  function Get-Bbs([string]$Url) {
    $p = @{ Uri = $Url; Method = 'Get'; Headers = @{ Authorization = $ctx.BbsAuth }; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
    if ($ctx.SkipCert) { $p.SkipCertificateCheck = $true }
    try {
      $r = Invoke-WebRequest @p
      $body = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
      return [pscustomobject]@{ Status = [int]$r.StatusCode; Body = $body }
    } catch {
      return [pscustomobject]@{ Status = 0; Body = "$_" }
    }
  }

  function Invoke-Gh([string]$Method, [string]$Path, $Data) {
    $p = @{ Uri = "$($ctx.ApiUrl)$Path"; Method = $Method; SkipHttpErrorCheck = $true; ErrorAction = 'Stop'
            Headers = @{ Authorization = "Bearer $($ctx.GhToken)"; Accept = 'application/vnd.github+json' } }
    if ($null -ne $Data) { $p.Body = ($Data | ConvertTo-Json -Compress); $p.ContentType = 'application/json' }
    try {
      $r = Invoke-WebRequest @p
      return [pscustomobject]@{ Status = [int]$r.StatusCode; Body = [string]$r.Content }
    } catch {
      return [pscustomobject]@{ Status = 0; Body = "$_" }
    }
  }

  function Resolve-Slug([string]$ProjectKey, [string]$Value) {
    $encP = [Uri]::EscapeDataString($ProjectKey)
    $r = Get-Bbs "$($ctx.BaseUrl)/rest/api/1.0/projects/$encP/repos/$([Uri]::EscapeDataString($Value))"
    if ($r.Status -eq 200) {
      $slug = ($r.Body | ConvertFrom-Json).slug
      if ($slug) { return $slug }
    }
    $start = 0
    while ($true) {
      $r = Get-Bbs "$($ctx.BaseUrl)/rest/api/1.0/projects/$encP/repos?limit=100&start=$start"
      if ($r.Status -ne 200) { break }
      $page = $r.Body | ConvertFrom-Json
      $hit = $page.values | Where-Object { "$($_.name)".ToLowerInvariant() -eq $Value.ToLowerInvariant() } | Select-Object -First 1
      if ($hit) { return $hit.slug }
      if ($page.isLastPage -or $null -eq $page.nextPageStart) { break }
      $start = $page.nextPageStart
    }
    return ''
  }

  function Get-RepoUrl([string]$ProjectKey, [string]$Slug) {
    return "$($ctx.BaseUrl)/scm/$([Uri]::EscapeDataString($ProjectKey))/$([Uri]::EscapeDataString($Slug)).git"
  }
}.ToString()

. ([scriptblock]::Create($helpersText))

function Read-CsvRows([string]$File) {
  if (-not (Test-Path -LiteralPath $File)) { Write-Err "CSV not found: $File"; exit 1 }
  $header = (Get-Content -LiteralPath $File -TotalCount 1) -replace "^$([char]0xFEFF)", ''
  $cols = @("$header".Split(',') | ForEach-Object { $_.Trim().Trim('"') })
  foreach ($c in $REQUIRED_COLUMNS) {
    if ($cols -notcontains $c) { Write-Err "CSV $File is missing required column '$c'."; exit 1 }
  }
  $rows = @()
  foreach ($r in @(Import-Csv -LiteralPath $File)) {
    $row = [pscustomobject]@{
      ProjectKey  = "$($r.'project-key')".Trim()
      ProjectName = "$($r.'project-name')".Trim()
      Repo        = "$($r.repo)".Trim()
      GithubOrg   = "$($r.github_org)".Trim()
      GithubRepo  = "$($r.github_repo)".Trim()
      Visibility  = "$($r.gh_repo_visibility)".Trim()
    }
    if (($row.PSObject.Properties.Value -join '') -ne '') { $rows += $row }
  }
  return ,$rows
}

function ConvertTo-RepoRecord($r, [string]$Repo) {
  return [ordered]@{
    'project-key'        = $r.ProjectKey
    'project-name'       = $r.ProjectName
    'repo'               = $(if ($Repo) { $Repo } else { $r.Repo })
    'github_org'         = $r.GithubOrg
    'github_repo'        = $r.GithubRepo
    'gh_repo_visibility' = $r.Visibility
  }
}

function Write-Csv([string]$Path, [string]$Header, $Records) {
  $Header | Set-Content -LiteralPath $Path
  if (@($Records).Count -gt 0) {
    @($Records) | ForEach-Object { [pscustomobject]$_ } |
      ConvertTo-Csv -UseQuotes AsNeeded | Select-Object -Skip 1 | Add-Content -LiteralPath $Path
  }
}

function Test-Preflight {
  $r = Get-Bbs "$BASE_URL/rest/api/1.0/projects?limit=1"
  if ($r.Status -ne 200) {
    switch ($r.Status) {
      { $_ -in 401, 403 } { Write-Err "Bitbucket auth failed (HTTP $($r.Status)). Verify BBS_PAT / credentials and permissions." }
      0                   { Write-Err "Could not reach $BASE_URL (network, DNS or TLS). Set BBS_DISABLE_SSL_VERIFY=true for self-signed certificates." }
      default             { Write-Err "Bitbucket preflight failed (HTTP $($r.Status)) for $BASE_URL." }
    }
    exit 1
  }
}

function Set-GitConfigEnv([string]$GhAuth) {
  $cfg = @(
    @("http.$BASE_URL/.extraHeader", "Authorization: $BBS_AUTH"),
    @('lfs.locksverify', 'false')
  )
  if ($DISABLE_SSL_VERIFY) { $cfg += , @("http.$BASE_URL/.sslVerify", 'false') }
  if ($GhAuth) { $cfg += , @("http.https://$($ctx.GhHost)/.extraHeader", "Authorization: $GhAuth") }
  for ($k = 0; $k -lt $cfg.Count; $k++) {
    Set-Item -Path "Env:GIT_CONFIG_KEY_$k" -Value $cfg[$k][0]
    Set-Item -Path "Env:GIT_CONFIG_VALUE_$k" -Value $cfg[$k][1]
  }
  $env:GIT_CONFIG_COUNT = "$($cfg.Count)"
  $env:GIT_TERMINAL_PROMPT = '0'
}

function New-ReportRecord($Base, [string]$Has, [string]$Path, [string]$Size, [string]$Notes) {
  $rec = [ordered]@{}
  foreach ($k in $Base.Keys) { $rec[$k] = $Base[$k] }
  $rec['has_large_files'] = $Has; $rec['file_path'] = $Path; $rec['file_size_mb'] = $Size; $rec['notes'] = $Notes
  return $rec
}

function Get-IndexedRows($Rows) {
  for ($i = 0; $i -lt $Rows.Count; $i++) { [pscustomobject]@{ Index = $i; Row = $Rows[$i] } }
}

function Invoke-List {
  $file = if ($CSV_PATH) { $CSV_PATH } else { 'large-file-repos.csv' }
  $rows = Read-CsvRows $file
  if ($rows.Count -eq 0) { Write-Err "No repositories found in $file."; exit 1 }
  Test-Preflight
  $results = Get-IndexedRows $rows | ForEach-Object -ThrottleLimit ([int]$PARALLEL) -Parallel {
    $ctx = $using:ctx
    . ([scriptblock]::Create($using:helpersText))
    [pscustomobject]@{ Index = $_.Index; Slug = (Resolve-Slug $_.Row.ProjectKey $_.Row.Repo) }
  } | Sort-Object Index
  $out = "large-file-repos-$timestamp.csv"; $records = @(); $missing = 0
  foreach ($res in $results) {
    $r = $rows[$res.Index]
    $slug = $res.Slug
    if (-not $slug) { Write-Err "$($r.ProjectKey)/$($r.Repo): repository not found in Bitbucket - kept as written"; $slug = $r.Repo; $missing++ }
    $records += ConvertTo-RepoRecord $r $slug
  }
  Write-Csv $out ($REQUIRED_COLUMNS -join ',') $records
  Write-Info "Large-file repo list: $out ($($rows.Count) repo(s), $missing not found)"
  exit 0
}

function Invoke-Detect {
  $file = if ($CSV_PATH) { $CSV_PATH } else { 'repos.csv' }
  $rows = Read-CsvRows $file
  if ($rows.Count -eq 0) { Write-Err "No repositories found in $file."; exit 1 }
  Test-Preflight
  Set-GitConfigEnv ''
  $env:GIT_NO_LAZY_FETCH = '1'
  Write-Info "Scanning $($rows.Count) repositories for files >= $THRESHOLD_MB MB ($PARALLEL in parallel; repos under $PREFILTER_MB MB are not cloned)..."
  $sw = [Diagnostics.Stopwatch]::StartNew()

  $results = Get-IndexedRows $rows | ForEach-Object -ThrottleLimit ([int]$PARALLEL) -Parallel {
    $ctx = $using:ctx
    . ([scriptblock]::Create($using:helpersText))
    $row = $_.Row
    $res = [pscustomobject]@{ Index = $_.Index; Slug = $row.Repo; SizeMb = ''; Result = 'false'; Files = @(); Note = ''; Metrics = $null }
    $slug = Resolve-Slug $row.ProjectKey $row.Repo
    if (-not $slug) { $res.Result = 'error'; $res.Note = 'repository not found in Bitbucket'; return $res }
    $res.Slug = $slug
    $encP = [Uri]::EscapeDataString($row.ProjectKey); $encS = [Uri]::EscapeDataString($slug)
    $r = Get-Bbs "$($ctx.BaseUrl)/projects/$encP/repos/$encS/sizes"
    if ($r.Status -eq 200) {
      $bytes = ($r.Body | ConvertFrom-Json).repository
      if ("$bytes" -match '^\d+$') { $res.SizeMb = [int][Math]::Floor([double]$bytes / 1MB) }
    }
    if ("$($res.SizeMb)" -ne '' -and $ctx.PrefilterMb -gt 0 -and [int]$res.SizeMb -lt $ctx.PrefilterMb) {
      $res.Note = "repository size $($res.SizeMb) MB is below the $($ctx.PrefilterMb) MB pre-filter - not cloned"
      return $res
    }
    $work = Join-Path $ctx.WorkRoot "scan-$($_.Index)"
    $bare = Join-Path $work 'repo.git'
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
      $err = Join-Path $work 'err'
      & git clone --bare --quiet "--filter=blob:limit=$($ctx.ThresholdMb)m" (Get-RepoUrl $row.ProjectKey $slug) $bare 2> $err
      if ($LASTEXITCODE -ne 0) {
        $res.Result = 'error'
        $res.Note = "clone failed: $(@(Get-Content $err | Where-Object { $_ -notmatch '^warning:' })[-1])"
        return $res
      }
      $thr = [long]$ctx.ThresholdMb * 1MB
      $large = @{}; $bsize = @{}; $pathOf = @{}
      $missing = 0; $trees = 0; $maxLen = 0; $maxDepth = 0
      $present = New-Object System.Collections.Generic.List[string]
      foreach ($l in @(& git -C $bare rev-list --objects --all --missing=print 2>$null)) {
        if ($l.StartsWith('?')) { $large[$l.Substring(1).Trim()] = $null; $missing++; continue }
        $sp = $l.IndexOf(' ')
        if ($sp -lt 0) { $present.Add($l); continue }
        $oid = $l.Substring(0, $sp); $path = $l.Substring($sp + 1)
        $present.Add($oid)
        if ($path) {
          if (-not $pathOf.ContainsKey($oid)) { $pathOf[$oid] = $path }
          if ($path.Length -gt $maxLen) { $maxLen = $path.Length }
          $depth = $path.Split('/').Count; if ($depth -gt $maxDepth) { $maxDepth = $depth }
        }
      }
      $total = [long]0; $over100 = 0
      if ($present.Count -gt 0) {
        foreach ($l in @($present | & git -C $bare cat-file '--batch-check=%(objecttype) %(objectname) %(objectsize)' 2>$null)) {
          $p = $l.Split(' ')
          if ($p[0] -eq 'blob') {
            $size = [long]$p[2]; $bsize[$p[1]] = $size; $total += $size
            if ($size -gt 100MB) { $over100++ }
            if ($size -ge $thr) { $large[$p[1]] = $size }
          } elseif ($p[0] -eq 'tree') { $trees++ }
        }
      }

      $seen = @{}; $files = @()
      $maxCommit = [long]0; $maxCommitId = ''; $maxCommitGe = $false
      $cur = ''; $csum = [long]0; $cge = $false
      foreach ($l in @(& git -C $bare log --all --no-renames --raw --no-abbrev '--format=C %H' 2>$null)) {
        if ($l.StartsWith('C ')) {
          if ($cur -and $csum -gt $maxCommit) { $maxCommit = $csum; $maxCommitId = $cur; $maxCommitGe = $cge }
          $cur = $l.Substring(2); $csum = [long]0; $cge = $false
          continue
        }
        if (-not $l.StartsWith(':')) { continue }
        $tab = $l.IndexOf("`t")
        $meta = $l.Substring(0, $tab).Split(' ')
        $oid = $meta[3]; $path = $l.Substring($tab + 1)
        if (-not $pathOf.ContainsKey($oid)) { $pathOf[$oid] = $path }
        if ($path.Length -gt $maxLen) { $maxLen = $path.Length }
        $depth = $path.Split('/').Count; if ($depth -gt $maxDepth) { $maxDepth = $depth }
        if ($meta[4] -match '^[AMT]') {
          if ($bsize.ContainsKey($oid)) { $csum += $bsize[$oid] }
          elseif ($large.ContainsKey($oid) -and $null -eq $large[$oid]) { $csum += $thr; $cge = $true }
        }
        if ($large.ContainsKey($oid) -and -not $seen.ContainsKey($oid)) {
          $seen[$oid] = $true
          $size = if ($null -eq $large[$oid]) { ">=$($ctx.ThresholdMb)" } else { "$([long][Math]::Floor($large[$oid] / 1MB))" }
          $files += [pscustomobject]@{ Path = $path; Size = $size }
        }
      }
      if ($cur -and $csum -gt $maxCommit) { $maxCommit = $csum; $maxCommitId = $cur; $maxCommitGe = $cge }
      foreach ($oid in $large.Keys) {
        if (-not $seen.ContainsKey($oid)) {
          $size = if ($null -eq $large[$oid]) { ">=$($ctx.ThresholdMb)" } else { "$([long][Math]::Floor($large[$oid] / 1MB))" }
          $files += [pscustomobject]@{ Path = "(path not found: $oid)"; Size = $size }
        }
      }

      $depthMax = 0
      foreach ($ref in @(& git -C $bare for-each-ref '--format=%(refname)' refs/heads refs/tags 2>$null)) {
        $d = [int]((& git -C $bare rev-list --count $ref 2>$null) -join '')
        if ($d -gt $depthMax) { $depthMax = $d }
      }
      $packKib = 0
      foreach ($l in @(& git -C $bare count-objects -v 2>$null)) { if ($l -match '^size-pack:\s+(\d+)') { $packKib = [long]$Matches[1] } }
      $maxBlob = [long]0; $maxBlobId = ''
      foreach ($k in $bsize.Keys) { if ($bsize[$k] -gt $maxBlob) { $maxBlob = $bsize[$k]; $maxBlobId = $k } }
      $overThr = @($large.Keys).Count
      if ($missing -gt 0) {
        $largestId = @($large.Keys | Where-Object { $null -eq $large[$_] })[0]
        $largest = ">=$($ctx.ThresholdMb)"
        $totalOut = ">=" + (([double]$total + $missing * $thr) / 1MB).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
        if ($thr -ge 100MB) { $over100 += $missing }
      } else {
        $largestId = $maxBlobId
        $largest = ([double]$maxBlob / 1MB).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
        $totalOut = ([double]$total / 1MB).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
      }
      $inv = [Globalization.CultureInfo]::InvariantCulture
      $res.Metrics = [pscustomobject]@{
        CloneMb = ([double]$packKib * 1KB / 1MB).ToString('0.00', $inv)
        Commits = "$((& git -C $bare rev-list --all --count 2>$null) -join '')"
        Depth = "$depthMax"
        Branches = "$(@(& git -C $bare for-each-ref refs/heads 2>$null).Count)"
        Tags = "$(@(& git -C $bare for-each-ref refs/tags 2>$null).Count)"
        Trees = "$trees"
        Files = "$($bsize.Count + $missing)"
        FilesMb = $totalOut
        LargestMb = $largest
        LargestPath = $(if ($largestId -and $pathOf.ContainsKey($largestId)) { $pathOf[$largestId] } else { "$largestId" })
        Over100 = $over100
        OverThr = $overThr
        CommitMb = "$(if ($maxCommitGe) { '>=' })" + ([double]$maxCommit / 1MB).ToString('0.00', $inv)
        CommitId = $maxCommitId
        PathDepth = "$maxDepth"
        PathLength = "$maxLen"
      }

      if ($large.Count -eq 0) { $res.Note = "no files >= $($ctx.ThresholdMb) MB"; return $res }
      $res.Result = 'true'
      $res.Note = "$($large.Count) file(s) >= $($ctx.ThresholdMb) MB"
      $res.Files = $files
      return $res
    } finally {
      Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
  } | Sort-Object Index

  $list = "large-file-repos-$timestamp.csv"; $report = "large-file-report-$timestamp.csv"; $sizes = "repo-size-report-$timestamp.csv"
  $listRecords = @(); $reportRecords = @(); $sizeRecords = @(); $found = 0; $errors = 0
  foreach ($res in $results) {
    $r = $rows[$res.Index]
    $m = $res.Metrics
    $warnings = @()
    if ($m) {
      if ($m.OverThr -gt 0) { $warnings += "$($m.OverThr) file(s) >= $THRESHOLD_MB MB (gh bbs2gh rejects files >= 400 MiB)" }
      if ($m.Over100 -gt 0) { $warnings += "$($m.Over100) file(s) > 100 MB (GitHub rejects pushes of files over 100 MB)" }
      if ([double]::Parse(($m.CommitMb -replace '^>=', ''), [Globalization.CultureInfo]::InvariantCulture) -ge 2048) { $warnings += "a commit adds $($m.CommitMb) MB (GitHub limit 2 GB per commit)" }
      if ([double]::Parse(($m.FilesMb -replace '^>=', ''), [Globalization.CultureInfo]::InvariantCulture) -ge 40960 -or ("$($res.SizeMb)" -ne '' -and [long]$res.SizeMb -ge 40960)) { $warnings += "repository is about 40 GB or more (GitHub Enterprise Importer archive limit ~40 GiB)" }
    }
    $sizeRecords += [ordered]@{
      'project-key' = $r.ProjectKey; 'repo' = $res.Slug; 'github_org' = $r.GithubOrg; 'github_repo' = $r.GithubRepo
      'bitbucket_size_mb' = "$($res.SizeMb)"; 'clone_size_mb' = "$($m.CloneMb)"; 'commits' = "$($m.Commits)"; 'max_history_depth' = "$($m.Depth)"
      'branches' = "$($m.Branches)"; 'tags' = "$($m.Tags)"; 'trees' = "$($m.Trees)"; 'files' = "$($m.Files)"; 'files_total_mb' = "$($m.FilesMb)"
      'largest_file_mb' = "$($m.LargestMb)"; 'largest_file_path' = "$($m.LargestPath)"; 'files_over_100mb' = "$($m.Over100)"; 'files_over_threshold' = "$($m.OverThr)"
      'largest_commit_mb' = "$($m.CommitMb)"; 'largest_commit' = "$($m.CommitId)"; 'max_path_depth' = "$($m.PathDepth)"; 'max_path_length' = "$($m.PathLength)"
      'warnings' = ($warnings -join '; '); 'notes' = $(if ($m) { '' } else { $res.Note })
    }
    if ($warnings.Count -gt 0 -and $res.Result -ne 'true') { Write-Warn "$($r.ProjectKey)/$($res.Slug): $($warnings -join '; ')" }
    $base = [ordered]@{ 'project-key' = $r.ProjectKey; 'repo' = $res.Slug; 'github_org' = $r.GithubOrg; 'github_repo' = $r.GithubRepo; 'repo_size_mb' = "$($res.SizeMb)" }
    switch ($res.Result) {
      'true' {
        $found++
        $listRecords += ConvertTo-RepoRecord $r $res.Slug
        Write-Warn "$($r.ProjectKey)/$($res.Slug): $($res.Note)"
        foreach ($f in $res.Files) {
          $reportRecords += New-ReportRecord $base 'true' $f.Path $f.Size ''
          Write-Warn "  $($f.Path) ($($f.Size) MB)"
        }
      }
      'error' {
        $errors++
        $reportRecords += New-ReportRecord $base 'error' '' '' $res.Note
        Write-Err "$($r.ProjectKey)/$($res.Slug): $($res.Note)"
      }
      default {
        $reportRecords += New-ReportRecord $base 'false' '' '' $res.Note
        Write-Ok "$($r.ProjectKey)/$($res.Slug): $($res.Note)"
      }
    }
  }
  Write-Csv $list ($REQUIRED_COLUMNS -join ',') $listRecords
  Write-Csv $report 'project-key,repo,github_org,github_repo,repo_size_mb,has_large_files,file_path,file_size_mb,notes' $reportRecords
  Write-Csv $sizes 'project-key,repo,github_org,github_repo,bitbucket_size_mb,clone_size_mb,commits,max_history_depth,branches,tags,trees,files,files_total_mb,largest_file_mb,largest_file_path,files_over_100mb,files_over_threshold,largest_commit_mb,largest_commit,max_path_depth,max_path_length,warnings,notes' $sizeRecords

  Write-Host ""
  Write-Host "[SUMMARY] Checked: $($rows.Count) / Repos with large files: $found / Errors: $errors / Time: $([int]$sw.Elapsed.TotalSeconds)s"
  Write-Info "Large-file repo list: $list"
  Write-Info "Large-file report: $report"
  Write-Info "Repository size report: $sizes"
  if ($errors -gt 0) { Write-Host "::warning::$errors repository(ies) could not be scanned for large files. See $report." }
  exit 0
}

function Invoke-Migrate {
  & git lfs version *> $null
  if ($LASTEXITCODE -ne 0) { Write-Err "git-lfs is required (https://git-lfs.com)."; exit 1 }
  $ctx.GhHost = (($TARGET_API_URL -replace '^https?://', '') -replace '/.*$', '') -replace '^api\.', ''
  $token = if ($env:GH_PAT) { $env:GH_PAT } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { '' }
  if (-not $token -and (Get-Command gh -ErrorAction SilentlyContinue)) {
    $token = (& gh auth token --hostname $ctx.GhHost 2>$null) -join ''
  }
  if (-not $token) { Write-Err "Set GH_PAT (or GH_TOKEN, or run gh auth login)."; exit 1 }
  $ctx.GhToken = $token
  $ghAuth = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))

  $rows = Read-CsvRows $LARGE_CSV
  $outCsv = "large-file-migration-output-$timestamp.csv"
  $outHeader = (($REQUIRED_COLUMNS + @('Migration_Status', 'LFS_Objects', 'SHA_Map', 'Log_File')) -join ',')
  if ($rows.Count -eq 0) {
    Write-Csv $outCsv $outHeader @()
    Write-Warn "$LARGE_CSV lists no repositories. Run with --detect first, or add rows to it."
    Write-Info "Wrote $outCsv"
    exit 0
  }

  Set-GitConfigEnv $ghAuth
  Test-Preflight

  $items = for ($i = 0; $i -lt $rows.Count; $i++) {
    $r = $rows[$i]
    $safe = ("$($r.ProjectKey)-$($r.Repo)" -replace '[^A-Za-z0-9._-]', '_')
    [pscustomobject]@{ Index = $i; Row = $r; Log = (Join-Path $PWD "large-file-migration-$safe-$timestamp.txt"); Map = "large-file-sha-map-$safe-$timestamp.csv"; Cwd = "$PWD" }
  }

  Write-Warn "Converting files above $CONVERT_ABOVE_MB MB to Git LFS rewrites history: commit SHAs in GitHub will differ from Bitbucket."
  Write-Info "Migrating $($rows.Count) large-file repositories ($MAX_CONCURRENT in parallel) to $($ctx.GhHost)..."

  $results = @{}
  $items | ForEach-Object -ThrottleLimit ([int]$MAX_CONCURRENT) -Parallel {
    $ctx = $using:ctx
    . ([scriptblock]::Create($using:helpersText))
    $r = $_.Row; $log = $_.Log; $idx = $_.Index; $mapName = $_.Map; $mapPath = Join-Path $_.Cwd $_.Map
    $objects = 0
    function Log([string]$m) { Add-Content -LiteralPath $log -Value "[$(Get-Date)] $m" }
    function Done([string]$status, [string]$map) { [pscustomobject]@{ Index = $idx; Status = $status; Objects = "$objects"; Map = $map } }
    function Fail([string]$m) { Log "[FAILED] $m"; return (Done 'Failure' '') }

    Log "[START] Large-file migration: $($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo) ($(if ($r.Visibility) { $r.Visibility } else { 'private' }))"
    $slug = Resolve-Slug $r.ProjectKey $r.Repo
    if (-not $slug) { return (Fail "No repository in $($r.ProjectKey) matches the name or slug $($r.Repo)") }
    $encP = [Uri]::EscapeDataString($r.ProjectKey); $encS = [Uri]::EscapeDataString($slug)
    $defaultBranch = ''
    $d = Get-Bbs "$($ctx.BaseUrl)/rest/api/1.0/projects/$encP/repos/$encS/default-branch"
    if ($d.Status -ne 200) { $d = Get-Bbs "$($ctx.BaseUrl)/rest/api/1.0/projects/$encP/repos/$encS/branches/default" }
    if ($d.Status -eq 200) { $defaultBranch = "$(($d.Body | ConvertFrom-Json).displayId)" }

    $work = Join-Path $ctx.WorkRoot "repo-$idx"
    $bare = Join-Path $work 'repo.git'
    try {
      Log "[STEP] Cloning from Bitbucket (branches and tags)"
      & git clone --bare --quiet (Get-RepoUrl $r.ProjectKey $slug) $bare *>> $log
      if ($LASTEXITCODE -ne 0) { return (Fail "Could not clone $($r.ProjectKey)/$slug from Bitbucket") }

      Log "[STEP] Fetching existing LFS objects from Bitbucket (if any)"
      & git -C $bare lfs fetch --all origin *>> $log
      if ($LASTEXITCODE -ne 0) { return (Fail "git lfs fetch --all failed (existing LFS objects missing on Bitbucket or access denied)") }

      Log "[STEP] Converting files above $($ctx.ConvertAboveMb) MB to Git LFS (history is rewritten)"
      & git -C $bare lfs migrate import --everything "--above=$($ctx.ConvertAboveMb)MB" --yes "--object-map=$mapPath" *>> $log
      if ($LASTEXITCODE -ne 0) { return (Fail "git lfs migrate import failed") }
      if (-not (Test-Path -LiteralPath $mapPath)) { New-Item -ItemType File -Path $mapPath | Out-Null }
      $objDir = Join-Path $bare 'lfs/objects'
      $lfsFiles = if (Test-Path $objDir) { @(Get-ChildItem -LiteralPath $objDir -Recurse -File) } else { @() }
      $objects = $lfsFiles.Count
      Log "[INFO] LFS objects: $objects / rewritten commits: $(@(Get-Content -LiteralPath $mapPath).Count) (map: $mapName)"
      if (@($lfsFiles | Where-Object { $_.Length -gt 2GB }).Count -gt 0) {
        Log "[WARNING] Some LFS objects exceed 2 GB. GitHub rejects LFS files above its plan limit (2-5 GB)."
      }

      Log "[STEP] Creating GitHub repository $($r.GithubOrg)/$($r.GithubRepo)"
      $vis = if ($r.Visibility) { $r.Visibility } else { 'private' }
      $orgEnc = [Uri]::EscapeDataString($r.GithubOrg); $repoEnc = [Uri]::EscapeDataString($r.GithubRepo)
      $c = Invoke-Gh 'POST' "/orgs/$orgEnc/repos" @{ name = $r.GithubRepo; visibility = $vis; auto_init = $false }
      if ($c.Status -eq 201) {
        Log "[INFO] Repository created"
      } elseif ($c.Status -eq 422) {
        $g = Invoke-Gh 'GET' "/repos/$orgEnc/$repoEnc" $null
        if ($g.Status -ne 200) { return (Fail "Could not create $($r.GithubOrg)/$($r.GithubRepo): $($c.Body)") }
        Log "[WARNING] Repository already exists - pushing into it (non-force; diverging history will be rejected)"
      } else {
        return (Fail "Could not create $($r.GithubOrg)/$($r.GithubRepo) (HTTP $($c.Status)): $($c.Body)")
      }

      & git -C $bare remote add github "https://$($ctx.GhHost)/$($r.GithubOrg)/$($r.GithubRepo).git" *>> $log
      Log "[STEP] Pushing LFS objects"
      & git -C $bare lfs push --all github *>> $log
      if ($LASTEXITCODE -ne 0) { return (Fail "git lfs push --all failed (LFS file above the GitHub plan limit, or GH_PAT cannot write)") }
      Log "[STEP] Pushing branches and tags"
      & git -C $bare push github 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*' *>> $log
      if ($LASTEXITCODE -ne 0) { return (Fail "git push failed (history diverges from an existing GitHub repo, or the push exceeds GitHub's 2 GB push limit)") }

      if ($defaultBranch) {
        & git -C $bare show-ref --verify --quiet "refs/heads/$defaultBranch"
        if ($LASTEXITCODE -eq 0) {
          $u = Invoke-Gh 'PATCH' "/repos/$orgEnc/$repoEnc" @{ default_branch = $defaultBranch }
          if ($u.Status -eq 200) { Log "[INFO] Default branch set to $defaultBranch" }
          else { Log "[WARNING] Could not set default branch to $defaultBranch (HTTP $($u.Status))" }
        }
      }

      Log "[SUCCESS] Migrated with $objects LFS object(s): $($r.ProjectKey)/$slug -> $($r.GithubOrg)/$($r.GithubRepo)"
      return (Done 'Success' $mapName)
    } finally {
      Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
  } | ForEach-Object { $results[$_.Index] = $_ }

  $records = @(); $ok = 0; $failed = 0
  foreach ($item in $items) {
    $r = $item.Row
    $res = $results[$item.Index]
    $status = if ($res) { $res.Status } else { 'Failure' }
    $objects = if ($res) { $res.Objects } else { '0' }
    $map = if ($res) { $res.Map } else { '' }
    $logName = Split-Path -Leaf $item.Log
    if ($status -eq 'Success') {
      $ok++; Write-Ok "$($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo): migrated, $objects LFS object(s)"
    } else {
      $failed++; Write-Err "$($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo): failed (see $logName)"
    }
    $rec = ConvertTo-RepoRecord $r ''
    $rec['Migration_Status'] = $status; $rec['LFS_Objects'] = $objects; $rec['SHA_Map'] = $map; $rec['Log_File'] = $logName
    $records += $rec
  }
  Write-Csv $outCsv $outHeader $records

  Write-Host ""
  Write-Host "[SUMMARY] Large-file repos: $($rows.Count) / Migrated: $ok / Failed: $failed"
  Write-Info "Wrote large-file migration results: $outCsv"
  if ($failed -gt 0) {
    Write-Host "::error::Large-file migration failed for $failed repository(ies)."
    exit 1
  }
  exit 0
}

try {
  switch ($MODE) {
    'detect' { Invoke-Detect }
    'list'   { Invoke-List }
    default  { Invoke-Migrate }
  }
} finally {
  Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
}
