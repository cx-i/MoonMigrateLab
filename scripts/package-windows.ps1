param([string]$Moon = "moon", [string]$Python = "python")
$ErrorActionPreference = "Stop"
$oldLog = $env:RUST_LOG
$oldPath = $env:Path
$env:RUST_LOG = "warn"
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    $root = (Get-Location).Path
    $pythonExe = (Get-Command $Python -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    & $pythonExe -I -B -c "import sqlite3,sys; assert sys.version_info >= (3,11) and sqlite3.sqlite_version_info >= (3,37)"
    if ($LASTEXITCODE -ne 0) { throw "SQLite packaging smoke requires Python 3.11+ with SQLite 3.37+" }
    $sha = (git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0 -or $sha -notmatch '^[0-9a-f]{40}$') { throw "Cannot identify revision" }
    # Formatting can touch Windows files without changing normalized Git content.
    # Verify actual tracked content (including the index), not stat-only status.
    git diff --quiet HEAD --
    if ($LASTEXITCODE -ne 0) { throw "Tracked working content differs from source revision" }
    git diff --cached --quiet HEAD --
    if ($LASTEXITCODE -ne 0) { throw "Staged content differs from source revision" }
    $untrackedBuildFiles = @(git ls-files --others --exclude-standard | Where-Object { $_ -match '\.(mbt|mbti)$|(^|/)moon\.(mod|pkg)(\.json)?$' })
    if ($LASTEXITCODE -ne 0) { throw "Cannot verify untracked build inputs" }
    if ($untrackedBuildFiles.Count -gt 0) { throw "Untracked MoonBit build inputs are present" }
    $mod = [IO.File]::ReadAllText((Join-Path $root "moon.mod"))
    $version = [regex]::Match($mod, '(?m)^version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"').Groups[1].Value
    if (-not $version) { throw "Cannot identify version" }
    $name = "MoonMigrateLab-v$version-windows-x64-$($sha.Substring(0,7))"
    $dist = Join-Path $root "_build/dist"
    $zip = Join-Path $dist "$name.zip"
    $sourceZip = Join-Path $dist "MoonMigrateLab-v$version-source-$($sha.Substring(0,7)).zip"
    $demoZip = Join-Path $dist "MoonMigrateLab-v$version-demo-$($sha.Substring(0,7)).zip"
    if ((Test-Path -LiteralPath $zip) -or (Test-Path -LiteralPath $sourceZip) -or (Test-Path -LiteralPath $demoZip)) { throw "Package for this revision already exists" }
    New-Item -ItemType Directory -Force -Path $dist | Out-Null
    $stage = Join-Path $dist ("stage-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path (Join-Path $stage "examples") -Force | Out-Null
    & $Moon build --target native --release cmd/main
    if ($LASTEXITCODE -ne 0) { throw "Release build failed" }
    $binary = Join-Path $root "_build/native/release/build/cmd/main/main.exe"
    if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) { throw "Release executable missing" }
    Copy-Item -LiteralPath $binary -Destination (Join-Path $stage "MoonMigrateLab.exe")
    foreach ($file in @("README.md","README.zh-CN.md","CHANGELOG.md","LICENSE")) { Copy-Item -LiteralPath (Join-Path $root $file) -Destination $stage }
    New-Item -ItemType Directory -Path (Join-Path $stage "docs") -Force | Out-Null
    foreach ($asset in @("demo-overview.png","native-scenarios.png")) {
        Copy-Item -LiteralPath (Join-Path $root "docs/$asset") -Destination (Join-Path $stage "docs")
    }
    $fixtures = @(git ls-files examples)
    if ($LASTEXITCODE -ne 0 -or $fixtures.Count -eq 0) { throw "No tracked examples" }
    foreach ($file in $fixtures) {
        if ($file -notmatch '^examples/[a-zA-Z0-9_-]+\.(json|csv)$') { throw "Unexpected example path" }
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination (Join-Path $stage "examples")
    }
    foreach ($adapter in @("run_sqlite.py","demo_sqlite.py","demo.ps1","Run-Demo.cmd")) {
        Copy-Item -LiteralPath (Join-Path $root "scripts/$adapter") -Destination $stage
    }
    New-Item -ItemType Directory -Path (Join-Path $stage "sqlite_examples") -Force | Out-Null
    $sqlFixtures = @(git ls-files sqlite_examples)
    if ($LASTEXITCODE -ne 0 -or $sqlFixtures.Count -eq 0) { throw "SQLite examples missing" }
    foreach ($file in $sqlFixtures) {
        if ($file -notmatch '^sqlite_examples/[a-zA-Z0-9_-]+\.(json|sql)$') { throw "Unexpected SQLite example path" }
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination (Join-Path $stage "sqlite_examples")
    }
    $versionOutput = (& $Moon version --all) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0) { throw "Cannot read compiler version" }
    [IO.File]::WriteAllLines((Join-Path $stage "BUILD.txt"), @("Source revision: $sha", "Version: $version", $versionOutput))
    $instructions = @(
        'QUICK DEMO: Double-click Run-Demo.cmd (requires installed Python 3.11+ with SQLite 3.37+).',
        'It verifies all three Native CLI scenarios (4 cases) and both SQLite demos, then opens the index. No Windows policy changes.',
        'See README.zh-CN.md for the Chinese user and architecture guide; CHANGELOG.md for version history.',
        'If Python is on PATH, alternatively run: python -I -B .\demo_sqlite.py',
        'For the standalone native CLI, open PowerShell in the extracted folder.',
        '.\MoonMigrateLab.exe .\examples\config_before.json .\examples\config_after.json',
        '.\MoonMigrateLab.exe .\examples\orders_before.json .\examples\orders_after.json --summary-only',
        '.\MoonMigrateLab.exe .\examples\invalid_duplicate.json .\examples\config_after.json',
        'Exit codes: 0 checks pass, 1 checks fail, 2 invalid input.',
        '.\MoonMigrateLab.exe --validate .\examples\config_before.json --min-records 2',
        'Use --expect-values POLICY.json after filenames to assert exact target values.',
        '.\MoonMigrateLab.exe .\examples\orders_before.json .\examples\orders_after.json --expect-values .\examples\orders_expected.json',
        'Use --allow-change KEY FIELD only to permit any value change at a specific pair.',
        'Import CSV in PowerShell 7 (set console encoding to UTF-8 first):',
        '[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)',
        '$data = .\MoonMigrateLab.exe --import-csv .\examples\orders_before.csv id',
        'if ($LASTEXITCODE -eq 0) { $data | Set-Content -Encoding utf8 .\before.json }',
        'Optional SQLite migration and rollback (requires installed Python 3.11+ with SQLite 3.37+):',
        'python -I -B .\run_sqlite.py --moon .\MoonMigrateLab.exe --plan .\sqlite_examples\plan.json --out .\sqlite-demo',
        'Open sqlite-demo/report.html. Choose a new output directory each run.',
        'Expected failure demo: python -I -B .\run_sqlite.py --moon .\MoonMigrateLab.exe --plan .\sqlite_examples\plan_failure.json --out .\sqlite-demo-failure',
        'Windows x64; package smoke-tested on build machine with minimal PATH. Clean-machine runtime prerequisites not independently verified.'
    )
    [IO.File]::WriteAllLines((Join-Path $stage "RUN.txt"), $instructions)
    Compress-Archive -Path (Join-Path $stage "*") -DestinationPath $zip
    $unicode = ([string][char]0x4E2D) + ([char]0x6587)
    $smoke = Join-Path $dist ("release smoke " + $unicode + " " + [guid]::NewGuid().ToString("N"))
    Expand-Archive -LiteralPath $zip -DestinationPath $smoke
    $exe = Join-Path $smoke "MoonMigrateLab.exe"
    $configBefore = Join-Path $smoke "examples/config_before.json"
    $configAfter = Join-Path $smoke "examples/config_after.json"
    $ordersBefore = Join-Path $smoke "examples/orders_before.json"
    $ordersAfter = Join-Path $smoke "examples/orders_after.json"
    $bad = Join-Path $smoke "examples/invalid_duplicate.json"
    $env:Path = "$env:SystemRoot\System32;$env:SystemRoot"
    Push-Location $smoke
    try {
        function Assert-Packaged([string]$Before,[string]$After,[int]$Exit,[string]$Status,[string[]]$Extra=@()) {
            $lines = & $exe $Before $After @Extra
            $actual = $LASTEXITCODE
            $report = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
            if ($actual -ne $Exit -or $report.status -ne $Status) { throw "Packaged CLI expected $Exit/$Status; got $actual/$($report.status)" }
            Write-Output "PASS packaged CLI exit=$actual status=$Status"
        }
        Assert-Packaged $configBefore $configAfter 0 "pass"
        Assert-Packaged $ordersBefore $ordersAfter 1 "fail" -Extra @("--summary-only")
        Assert-Packaged $bad $configAfter 2 "error"
        $profileLines = & $exe "--validate" $configBefore "--min-records" "2"
        $profileExit = $LASTEXITCODE
        $profile = ($profileLines -join [Environment]::NewLine) | ConvertFrom-Json
        if ($profileExit -ne 0 -or $profile.status -ne "pass" -or $profile.record_count -ne 2) { throw "Packaged preflight failed" }
        Write-Output "PASS packaged snapshot preflight"
        $csvLines = & $exe "--import-csv" (Join-Path $smoke "examples/orders_before.csv") "id"
        if ($LASTEXITCODE -ne 0) { throw "Packaged CSV import failed" }
        $converted = Join-Path $smoke "converted.json"
        [IO.File]::WriteAllText($converted,($csvLines -join [Environment]::NewLine),[Text.UTF8Encoding]::new($false))
        Assert-Packaged $ordersBefore $converted 0 "pass"
        Assert-Packaged $configBefore $configAfter 1 "fail" -Extra @("--min-records","3")
        Assert-Packaged $ordersBefore $ordersAfter 0 "pass" -Extra @("--expect-values",(Join-Path $smoke "examples/orders_expected.json"))
        & $pythonExe -I -B (Join-Path $smoke "run_sqlite.py") --moon $exe --plan (Join-Path $smoke "sqlite_examples/plan.json") --out (Join-Path $smoke "sqlite-demo")
        if ($LASTEXITCODE -ne 0) { throw "Packaged SQLite upgrade/rollback smoke failed" }
        $migrationReport = Get-Content -Raw -Encoding UTF8 (Join-Path $smoke "sqlite-demo/report.json") | ConvertFrom-Json
        if ($migrationReport.status -ne "pass" -or @($migrationReport.paths).Count -ne 2 -or -not (Test-Path -LiteralPath (Join-Path $smoke "sqlite-demo/report.html"))) { throw "Packaged SQLite migration report invalid" }
        Write-Output "PASS packaged SQLite migration and rollback on two versions"
        & $pythonExe -I -B (Join-Path $smoke "run_sqlite.py") --moon $exe --plan (Join-Path $smoke "sqlite_examples/plan_failure.json") --out (Join-Path $smoke "sqlite-demo-failure")
        if ($LASTEXITCODE -ne 1) { throw "Packaged SQLite failure demo did not reject customer change" }
        $failedReport = Get-Content -Raw -Encoding UTF8 (Join-Path $smoke "sqlite-demo-failure/report.json") | ConvertFrom-Json
        if ($failedReport.status -ne "fail" -or $failedReport.paths[0].status -ne "fail" -or $failedReport.paths[1].status -ne "pass") { throw "Packaged SQLite failure report invalid" }
        Write-Output "PASS packaged SQLite failure demo detects unintended customer change"
        $oldDemoPython = $env:MOONMIGRATELAB_PYTHON
        try {
            $env:MOONMIGRATELAB_PYTHON = $pythonExe
            $demoLines = & (Join-Path $smoke "Run-Demo.cmd") --no-open
            $demoCode = $LASTEXITCODE
            $demoResult = ($demoLines -join [Environment]::NewLine) | ConvertFrom-Json
            if ($demoCode -ne 0 -or $demoResult.status -ne "pass" -or $demoResult.success_paths -ne 2 -or $demoResult.failure_paths -ne 1 -or $demoResult.snapshot_cases -ne 4 -or $demoResult.scenario_count -ne 3) { throw "Packaged one-click demo failed" }
            $demoIndex = (Resolve-Path -LiteralPath $demoResult.index).Path
            $demoRoot = Split-Path -Parent $demoIndex
            if (-not $demoRoot.StartsWith($smoke + [IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)) { throw "Demo path outside smoke workspace" }
            foreach ($reviewFile in @("BUILD.txt","README.md","README.zh-CN.md","CHANGELOG.md","LICENSE")) {
                Copy-Item -LiteralPath (Join-Path $smoke $reviewFile) -Destination $demoRoot
            }
            New-Item -ItemType Directory -Path (Join-Path $demoRoot "docs") -Force | Out-Null
            foreach ($asset in @("demo-overview.png","native-scenarios.png")) {
                Copy-Item -LiteralPath (Join-Path $smoke "docs/$asset") -Destination (Join-Path $demoRoot "docs")
            }
            Compress-Archive -Path (Join-Path $demoRoot "*") -DestinationPath $demoZip
            Write-Output "PASS packaged one-click demo and independent offline report archive"
        } finally { $env:MOONMIGRATELAB_PYTHON = $oldDemoPython }
    }
    finally { Pop-Location; $env:Path = $oldPath }
    git archive --format=zip --output=$sourceZip HEAD
    if ($LASTEXITCODE -ne 0) { throw "Source archive failed" }
    Get-FileHash -LiteralPath $zip,$sourceZip,$demoZip -Algorithm SHA256 | Format-Table -AutoSize
    Write-Output "Verified packages: $zip; $sourceZip; $demoZip"
}
catch {
    if ($env:GITHUB_ACTIONS -eq "true") {
        $message = $_.Exception.Message.Replace("%","%25").Replace([string][char]13,"%0D").Replace([string][char]10,"%0A")
        Write-Output "::error title=Windows package verification::$message"
    }
    throw
}
finally {
    $env:Path = $oldPath
    $env:RUST_LOG = $oldLog
    Pop-Location
}
exit 0
