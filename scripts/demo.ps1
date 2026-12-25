param(
    [string]$Python = "",
    [string]$Moon = "",
    [string]$Output = "",
    [switch]$Open
)
$ErrorActionPreference = "Stop"
$oldEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try {
    $candidates = @()
    if ($Python) {
        $candidates = @(Get-Command $Python -CommandType Application -ErrorAction Stop | Select-Object -First 1 | ForEach-Object Source)
    } else {
        $candidates += @(Get-Command python,python3 -CommandType Application -All -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notmatch '\\WindowsApps\\' } | ForEach-Object Source)
        $localPrograms = Join-Path $env:LOCALAPPDATA "Programs\\Python"
        if (Test-Path -LiteralPath $localPrograms -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $localPrograms -Directory -Filter 'Python*' | ForEach-Object {
                $candidate = Join-Path $_.FullName 'python.exe'
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidate }
            })
        }
    }
    $pythonExe = $null
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        & $candidate -I -B -c "import sqlite3,sys; assert sys.version_info >= (3,11) and sqlite3.sqlite_version_info >= (3,37)" 2>$null
        if ($LASTEXITCODE -eq 0) { $pythonExe = $candidate; break }
    }
    if (-not $pythonExe) { throw 'Python 3.11+ with SQLite 3.37+ not found. Specify -Python with your installed interpreter path.' }
    $demo = Join-Path $PSScriptRoot 'demo_sqlite.py'
    $demoArgs = @()
    if ($Moon) { $demoArgs += @('--moon',$Moon) }
    if ($Output) { $demoArgs += @('--out',$Output) }
    $lines = & $pythonExe -I -B $demo @demoArgs
    $code = $LASTEXITCODE
    $result = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($code -ne 0 -or $result.status -ne 'pass') { throw "Demo failed: $($result.message)" }
    Write-Output "DEMO VERIFIED: success case passed; intentional failure detected precisely."
    Write-Output "Open: $($result.index)"
    if ($Open) { Start-Process -FilePath $result.index }
}
finally {
    [Console]::OutputEncoding = $oldEncoding
}
exit 0
