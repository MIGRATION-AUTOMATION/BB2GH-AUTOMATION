#!/usr/bin/env pwsh
# ------------------------------------------------------------------------------
# Bitbucket Server -> GitHub Git LFS object migration (CLI, PowerShell 7+)
# gh bbs2gh migrates Git history only; LFS objects stay on Bitbucket. This script
# finds LFS repositories and copies their LFS objects to the migrated GitHub repos.
#
# Detect:  ./3_lfs_migration.ps1 --detect [--csv repos.csv] [--parallel 10]
#   Writes: lfs-repos-<timestamp>.csv, lfs-detection-report-<timestamp>.csv
# Migrate: ./3_lfs_migration.ps1 [--lfs-csv lfs-repos.csv] [--migration-output repo_migration_output-<timestamp>.csv]
#                                [--max-concurrent 2] [--target-api-url https://api.github.com]
#   Writes: lfs-migration-output-<timestamp>.csv, lfs-migration-<project>-<repo>-<timestamp>.txt
#
# CSV columns required: project-key, project-name, repo, github_org, github_repo, gh_repo_visibility
#
# Env:
#   BBS_BASE_URL
#   Auth: BBS_PAT OR (BBS_AUTH_TYPE=Basic with BBS_USERNAME + BBS_PASSWORD)
#   BBS_DISABLE_SSL_VERIFY (optional)
#   GH_PAT or GH_TOKEN (migrate only; falls back to gh auth token)
#   TARGET_API_URL (optional, same as --target-api-url)
# Requires: git and git-lfs for migrate
# ------------------------------------------------------------------------------

$MODE = 'migrate'
$CSV_PATH = 'repos.csv'
$LFS_CSV = 'lfs-repos.csv'
$MIGRATION_OUTPUT = ''
$PARALLEL = '10'
$MAX_CONCURRENT = '2'
$TARGET_API_URL = if ($env:TARGET_API_URL) { $env:TARGET_API_URL } else { 'https://api.github.com' }

$usage = "Usage: $($MyInvocation.MyCommand.Name) --detect [--csv repos.csv] [--parallel N]`n" +
         "       $($MyInvocation.MyCommand.Name) [--lfs-csv lfs-repos.csv] [--migration-output file.csv] [--max-concurrent N] [--target-api-url URL]"

for ($i = 0; $i -lt $args.Count; $i++) {
  switch ($args[$i]) {
    '--detect'           { $MODE = 'detect' }
    '--csv'              { $i++; $CSV_PATH = $args[$i] }
    '--lfs-csv'          { $i++; $LFS_CSV = $args[$i] }
    '--migration-output' { $i++; $MIGRATION_OUTPUT = $args[$i] }
    '--parallel'         { $i++; $PARALLEL = "$($args[$i])" }
    '--max-concurrent'   { $i++; $MAX_CONCURRENT = "$($args[$i])" }
    { $_ -in '--target-api-url', '--github-api-url' } { $i++; $TARGET_API_URL = $args[$i] }
    default { Write-Host $usage; exit 1 }
  }
}

function Write-Info([string]$m)    { Write-Host "[INFO] $m" -ForegroundColor Blue }
function Write-Ok([string]$m)      { Write-Host "[OK] $m" -ForegroundColor Green }
function Write-Warn([string]$m)    { Write-Host "[WARNING] $m" -ForegroundColor Yellow }
function Write-Err([string]$m)     { Write-Host "[ERROR] $m" -ForegroundColor Red }

if ($PSVersionTable.PSVersion.Major -lt 7) { Write-Err "PowerShell 7 or later is required."; exit 1 }
if ($PARALLEL -notmatch '^\d+$' -or [int]$PARALLEL -lt 1) { Write-Err "--parallel must be a positive integer."; exit 1 }
if ($MAX_CONCURRENT -notmatch '^\d+$' -or [int]$MAX_CONCURRENT -lt 1 -or [int]$MAX_CONCURRENT -gt 10) {
  Write-Err "--max-concurrent must be an integer from 1 to 10."; exit 1
}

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

$ctx = [pscustomobject]@{
  BaseUrl  = $BASE_URL
  BbsAuth  = $BBS_AUTH
  SkipCert = $DISABLE_SSL_VERIFY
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

function ConvertTo-RepoRecord($r) {
  return [ordered]@{
    'project-key'        = $r.ProjectKey
    'project-name'       = $r.ProjectName
    'repo'               = $r.Repo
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

function Invoke-Detect {
  $rows = Read-CsvRows $CSV_PATH
  if ($rows.Count -eq 0) { Write-Err "No repositories found in $CSV_PATH."; exit 1 }
  Test-Preflight
  Write-Info "Checking $($rows.Count) repositories for Git LFS ($PARALLEL in parallel)..."
  $sw = [Diagnostics.Stopwatch]::StartNew()

  $indexed = for ($i = 0; $i -lt $rows.Count; $i++) { [pscustomobject]@{ Index = $i; Row = $rows[$i] } }
  $results = $indexed | ForEach-Object -ThrottleLimit ([int]$PARALLEL) -Parallel {
    $ctx = $using:ctx
    . ([scriptblock]::Create($using:helpersText))
    $row = $_.Row
    $enabled = 'unknown'; $attrs = 'false'; $isLfs = 'false'; $notes = @()
    $slug = Resolve-Slug $row.ProjectKey $row.Repo
    if (-not $slug) {
      $isLfs = 'error'; $notes += 'repository not found in Bitbucket'; $slug = $row.Repo
    } else {
      $encP = [Uri]::EscapeDataString($row.ProjectKey); $encS = [Uri]::EscapeDataString($slug)
      $r = Get-Bbs "$($ctx.BaseUrl)/rest/git-lfs/admin/projects/$encP/repos/$encS/enabled"
      switch ($r.Status) {
        { $_ -in 200, 204 } { $enabled = 'true' }
        404                 { $enabled = 'false' }
        default             { $notes += "LFS setting not readable (HTTP $($r.Status))" }
      }
      $r = Get-Bbs "$($ctx.BaseUrl)/rest/api/1.0/projects/$encP/repos/$encS/raw/.gitattributes"
      if ($r.Status -eq 200) {
        if ($r.Body -match 'filter\s*=\s*lfs') { $attrs = 'true' }
      } elseif ($r.Status -ne 404) {
        $notes += ".gitattributes not readable (HTTP $($r.Status))"
      }
      if ($enabled -eq 'true' -or $attrs -eq 'true') { $isLfs = 'true' }
    }
    [pscustomobject]@{ Index = $_.Index; Row = $row; Slug = $slug; Enabled = $enabled; Attrs = $attrs; IsLfs = $isLfs; Notes = ($notes -join '; ') }
  } | Sort-Object Index

  $lfsCsv = "lfs-repos-$timestamp.csv"
  $report = "lfs-detection-report-$timestamp.csv"
  $lfsRecords = @(); $reportRecords = @(); $lfsCount = 0; $errCount = 0
  foreach ($res in $results) {
    $r = $res.Row
    $reportRecords += [ordered]@{
      'project-key' = $r.ProjectKey; 'repo' = $res.Slug; 'github_org' = $r.GithubOrg; 'github_repo' = $r.GithubRepo
      'lfs_enabled' = $res.Enabled; 'gitattributes_lfs' = $res.Attrs; 'is_lfs_repo' = $res.IsLfs; 'notes' = $res.Notes
    }
    switch ($res.IsLfs) {
      'true' {
        $rec = ConvertTo-RepoRecord $r; $rec['repo'] = $res.Slug; $lfsRecords += $rec; $lfsCount++
        Write-Warn "$($r.ProjectKey)/$($res.Slug): Git LFS repository (LFS enabled: $($res.Enabled), .gitattributes: $($res.Attrs))"
      }
      'error' { $errCount++; Write-Err "$($r.ProjectKey)/$($res.Slug): $($res.Notes)" }
      default {
        $suffix = if ($res.Notes) { " ($($res.Notes))" } else { '' }
        Write-Ok "$($r.ProjectKey)/$($res.Slug): no Git LFS$suffix"
      }
    }
  }
  Write-Csv $lfsCsv ($REQUIRED_COLUMNS -join ',') $lfsRecords
  Write-Csv $report 'project-key,repo,github_org,github_repo,lfs_enabled,gitattributes_lfs,is_lfs_repo,notes' $reportRecords

  Write-Host ""
  Write-Host "[SUMMARY] Checked: $($rows.Count) / LFS repos: $lfsCount / Errors: $errCount / Time: $([int]$sw.Elapsed.TotalSeconds)s"
  Write-Info "LFS repo list: $lfsCsv"
  Write-Info "Detection report: $report"
  if ($errCount -gt 0) { Write-Host "::warning::$errCount repository(ies) could not be checked for Git LFS. See $report." }
  exit 0
}

function Invoke-Migrate {
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Err "git is required."; exit 1 }
  & git lfs version *> $null
  if ($LASTEXITCODE -ne 0) { Write-Err "git-lfs is required (https://git-lfs.com)."; exit 1 }

  $ghHost = (($TARGET_API_URL -replace '^https?://', '') -replace '/.*$', '') -replace '^api\.', ''
  $token = if ($env:GH_PAT) { $env:GH_PAT } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { '' }
  if (-not $token -and (Get-Command gh -ErrorAction SilentlyContinue)) {
    $token = (& gh auth token --hostname $ghHost 2>$null) -join ''
  }
  if (-not $token) { Write-Err "Set GH_PAT (or GH_TOKEN, or run gh auth login)."; exit 1 }
  $ghAuth = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))

  $rows = Read-CsvRows $LFS_CSV
  $outCsv = "lfs-migration-output-$timestamp.csv"
  $outHeader = (($REQUIRED_COLUMNS + @('LFS_Status', 'LFS_Objects', 'Log_File')) -join ',')
  if ($rows.Count -eq 0) {
    Write-Csv $outCsv $outHeader @()
    Write-Warn "$LFS_CSV lists no repositories. Run with --detect first, or add rows to it."
    Write-Info "Wrote $outCsv"
    exit 0
  }

  $migStatus = @{}
  if ($MIGRATION_OUTPUT) {
    if (-not (Test-Path -LiteralPath $MIGRATION_OUTPUT)) { Write-Err "Migration output not found: $MIGRATION_OUTPUT"; exit 1 }
    foreach ($m in @(Import-Csv -LiteralPath $MIGRATION_OUTPUT)) {
      $migStatus["$($m.github_org)/$($m.github_repo)"] = "$($m.Migration_Status)"
    }
  }

  $gitCfg = @(
    @("http.$BASE_URL/.extraHeader", "Authorization: $BBS_AUTH"),
    @("http.https://$ghHost/.extraHeader", "Authorization: $ghAuth"),
    @('lfs.locksverify', 'false')
  )
  if ($DISABLE_SSL_VERIFY) { $gitCfg += , @("http.$BASE_URL/.sslVerify", 'false') }
  for ($k = 0; $k -lt $gitCfg.Count; $k++) {
    Set-Item -Path "Env:GIT_CONFIG_KEY_$k" -Value $gitCfg[$k][0]
    Set-Item -Path "Env:GIT_CONFIG_VALUE_$k" -Value $gitCfg[$k][1]
  }
  $env:GIT_CONFIG_COUNT = "$($gitCfg.Count)"
  $env:GIT_TERMINAL_PROMPT = '0'

  Test-Preflight

  $items = @()
  for ($i = 0; $i -lt $rows.Count; $i++) {
    $r = $rows[$i]
    $safe = ("$($r.ProjectKey)-$($r.Repo)" -replace '[^A-Za-z0-9._-]', '_')
    $item = [pscustomobject]@{ Index = $i; Row = $r; Log = "lfs-migration-$safe-$timestamp.txt"; Skip = '' }
    if ($MIGRATION_OUTPUT) {
      $st = $migStatus["$($r.GithubOrg)/$($r.GithubRepo)"]
      if ($st -ne 'Success') {
        $item.Skip = 'Skipped - Not Migrated'
        $shown = if ($st) { $st } else { 'not in migration output' }
        Write-Warn "Skipping $($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo): migration status is '$shown'."
      }
    }
    $items += $item
  }

  $todo = @($items | Where-Object { -not $_.Skip })
  Write-Info "Copying LFS objects for $($todo.Count) repositories ($MAX_CONCURRENT in parallel) to $ghHost..."
  $workRoot = Join-Path ([IO.Path]::GetTempPath()) "bbs2gh-lfs-$timestamp-$PID"
  New-Item -ItemType Directory -Path $workRoot -Force | Out-Null

  $results = @{}
  if ($todo.Count -gt 0) {
    $todo | ForEach-Object -ThrottleLimit ([int]$MAX_CONCURRENT) -Parallel {
      $ctx = $using:ctx
      . ([scriptblock]::Create($using:helpersText))
      $r = $_.Row; $log = $_.Log; $idx = $_.Index; $ghHost = $using:ghHost
      function Log([string]$m) { Add-Content -LiteralPath $log -Value "[$(Get-Date)] $m" }
      function Done([string]$status, [string]$objects) { [pscustomobject]@{ Index = $idx; Status = $status; Objects = $objects } }

      Log "[START] LFS objects: $($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo)"
      $slug = Resolve-Slug $r.ProjectKey $r.Repo
      if (-not $slug) {
        Log "[ERROR] No repository in $($r.ProjectKey) matches the name or slug $($r.Repo)"
        return (Done 'Failure' '0')
      }
      $work = Join-Path $using:workRoot "repo-$($_.Index)"
      $mir = Join-Path $work 'repo.git'
      try {
        $src = "$($ctx.BaseUrl)/scm/$([Uri]::EscapeDataString($r.ProjectKey))/$([Uri]::EscapeDataString($slug)).git"
        Log "[STEP] Cloning mirror from Bitbucket"
        & git clone --mirror --quiet $src $mir *>> $log
        if ($LASTEXITCODE -ne 0) { Log "[FAILED] Could not clone $($r.ProjectKey)/$slug from Bitbucket"; return (Done 'Failure' '0') }

        Log "[STEP] Fetching all LFS objects from Bitbucket"
        & git -C $mir lfs fetch --all origin *>> $log
        if ($LASTEXITCODE -ne 0) { Log "[FAILED] git lfs fetch --all failed (objects missing on Bitbucket or access denied)"; return (Done 'Failure' '0') }

        $objDir = Join-Path $mir 'lfs/objects'
        $objects = if (Test-Path $objDir) { @(Get-ChildItem -LiteralPath $objDir -Recurse -File).Count } else { 0 }
        Log "[INFO] LFS objects fetched: $objects"
        if ($objects -eq 0) { Log "[SUCCESS] No LFS objects to copy"; return (Done 'Success' '0') }

        Log "[STEP] Pushing LFS objects to $ghHost/$($r.GithubOrg)/$($r.GithubRepo)"
        & git -C $mir remote add github "https://$ghHost/$($r.GithubOrg)/$($r.GithubRepo).git" *>> $log
        & git -C $mir lfs push --all github *>> $log
        if ($LASTEXITCODE -ne 0) {
          Log "[FAILED] git lfs push --all failed (check the GitHub repo exists and GH_PAT can write to it)"
          return (Done 'Failure' "$objects")
        }
        Log "[SUCCESS] Copied $objects LFS object(s): $($r.ProjectKey)/$slug -> $($r.GithubOrg)/$($r.GithubRepo)"
        return (Done 'Success' "$objects")
      } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
      }
    } | ForEach-Object { $results[$_.Index] = $_ }
  }
  Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue

  $records = @(); $ok = 0; $failed = 0; $skipped = 0
  foreach ($item in $items) {
    $r = $item.Row
    $rec = ConvertTo-RepoRecord $r
    if ($item.Skip) {
      $skipped++
      $rec['LFS_Status'] = $item.Skip; $rec['LFS_Objects'] = ''; $rec['Log_File'] = ''
    } else {
      $res = $results[$item.Index]
      $status = if ($res) { $res.Status } else { 'Failure' }
      $objects = if ($res) { $res.Objects } else { '0' }
      if ($status -eq 'Success') {
        $ok++; Write-Ok "$($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo): $objects LFS object(s)"
      } else {
        $failed++; Write-Err "$($r.ProjectKey)/$($r.Repo) -> $($r.GithubOrg)/$($r.GithubRepo): failed (see $($item.Log))"
      }
      $rec['LFS_Status'] = $status; $rec['LFS_Objects'] = $objects; $rec['Log_File'] = $item.Log
    }
    $records += $rec
  }
  Write-Csv $outCsv $outHeader $records

  Write-Host ""
  Write-Host "[SUMMARY] LFS repos: $($rows.Count) / Copied: $ok / Failed: $failed / Skipped (not migrated): $skipped"
  Write-Info "Wrote LFS migration results: $outCsv"
  if ($failed -gt 0) {
    Write-Host "::error::Git LFS migration failed for $failed repository(ies)."
    exit 1
  }
  exit 0
}

if ($MODE -eq 'detect') { Invoke-Detect } else { Invoke-Migrate }
