param(
    [string]$Org = "gh2adomigration",
    [string]$CsvFile = "manlist.csv",
    [string]$GitHubToken = $env:GH_PAT
)

if (-not $GitHubToken) {
    throw "GITHUB_TOKEN environment variable not set"
}

# Step 1: Generate mannequin CSV
Write-Host "Generating mannequin CSV..."
gh ado2gh generate-mannequin-csv --github-org $Org --output $CsvFile

if (!(Test-Path $CsvFile)) {
    throw "CSV generation failed"
}

# Step 2: Get all GitHub org members and their emails
Write-Host "Fetching GitHub organization members..."
$headers = @{
    "Authorization" = "token $GitHubToken"
    "Accept"       = "application/vnd.github.v3+json"
}

$members = @{}
$page = 1
do {
    $response = Invoke-RestMethod -Uri "https://api.github.com/orgs/$Org/members?per_page=100&page=$page" `
        -Headers $headers -ErrorAction Stop
    
    foreach ($member in $response) {
        $userDetail = Invoke-RestMethod -Uri "https://api.github.com/users/$($member.login)" `
            -Headers $headers -ErrorAction Stop
        $members[$member.login] = @{
            email = $userDetail.email
            name  = $userDetail.name
            id    = $member.id
        }
    }
    $page++
} while ($response.Count -eq 100)

Write-Host "Found $($members.Count) members in $Org"

# Step 3: Load mannequin CSV and match handles
$rows = Import-Csv $CsvFile

foreach ($row in $rows) {
    if (-not $row.'target-user' -or $row.'target-user' -eq '') {
        $mannequinUser = $row.'mannequin-user'
        Write-Host "`nProcessing: $mannequinUser"
        
        # Strategy 1: Direct username match (mannequin-user might already be a GitHub handle)
        $match = $members.Keys | Where-Object { $_ -eq $mannequinUser }
        
        # Strategy 2: Case-insensitive match
        if (-not $match) {
            $match = $members.Keys | Where-Object { $_ -ieq $mannequinUser }
        }
        
        # Strategy 3: Match by removing dots/underscores/spaces
        if (-not $match) {
            $normalized = $mannequinUser -replace '[._\s]', ''
            $match = $members.Keys | Where-Object { 
                ($_ -replace '[._\s]', '') -ieq $normalized 
            }
        }
        
        # Strategy 4: Partial name match
        if (-not $match) {
            $namePattern = $mannequinUser -replace '[._\s]', ' '
            $match = $members.Keys | Where-Object {
                $memberName = $members[$_].name
                $memberName -and $memberName -like "*$namePattern*"
            }
        }
        
        if ($match) {
            $selectedUser = $match[0]  # If multiple matches, take first
            Write-Host "  ✓ Auto-matched to: $selectedUser"
            $row.'target-user' = $selectedUser
        } else {
            Write-Host "  ✗ No automatic match found"
            Write-Host "  Available members:"
            $members.Keys | Sort-Object | ForEach-Object { Write-Host "    - $_" }
            
            $ghUser = Read-Host "  Enter GitHub handle manually (or leave blank to skip)"
            $row.'target-user' = $ghUser
        }
    }
}

# Step 4: Save updated CSV
$header = "mannequin-user,mannequin-id,target-user"
$lines = @($header)

foreach ($row in $rows) {
    $lines += "$($row.'mannequin-user'),$($row.'mannequin-id'),$($row.'target-user')"
}

$lines | Out-File -FilePath $CsvFile -Encoding utf8NoBOM
Write-Host "`nCSV updated at $CsvFile"

# Step 5: Run reclaim
Write-Host "Running reclaim-mannequin..."
gh ado2gh reclaim-mannequin --github-org $Org --csv $CsvFile