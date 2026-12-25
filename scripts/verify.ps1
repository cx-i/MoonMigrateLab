param([string]$Moon = "moon")
$ErrorActionPreference = "Stop"
$oldLog = $env:RUST_LOG
$env:RUST_LOG = "warn"
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    & $Moon check --target native --deny-warn
    if ($LASTEXITCODE -ne 0) { throw "Native check failed" }
    & $Moon check --target wasm --deny-warn
    if ($LASTEXITCODE -ne 0) { throw "Wasm check failed" }
    & $Moon test --target native
    if ($LASTEXITCODE -ne 0) { throw "Native tests failed" }
    & $Moon test --target wasm
    if ($LASTEXITCODE -ne 0) { throw "Wasm tests failed" }
    & $Moon build --target native cmd/main
    if ($LASTEXITCODE -ne 0) { throw "Native build failed" }
    $exe = Join-Path (Get-Location).Path "_build/native/debug/build/cmd/main/main.exe"
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Windows native executable is missing" }

    function Assert-Case([string]$Name, [string]$Before, [string]$After, [int]$Exit, [string]$Status, [int]$Count = -1) {
        $lines = & $exe $Before $After
        $actual = $LASTEXITCODE
        $report = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
        if ($actual -ne $Exit -or $report.status -ne $Status) {
            throw "$Name expected code $Exit / $Status, got $actual / $($report.status)"
        }
        if ($Count -ge 0 -and $report.difference_count -ne $Count) {
            throw "$Name expected $Count differences, got $($report.difference_count)"
        }
        Write-Output "PASS $Name (exit=$actual, status=$Status)"
    }

    Assert-Case "configuration reorder" "examples/config_before.json" "examples/config_after.json" 0 "pass" 0
    Assert-Case "order mutations" "examples/orders_before.json" "examples/orders_after.json" 1 "fail" 3
    Assert-Case "inventory replacement" "examples/inventory_before.json" "examples/inventory_after.json" 1 "fail" 2
    Assert-Case "duplicate key rejected" "examples/orders_before.json" "examples/invalid_duplicate.json" 2 "error"
    Assert-Case "missing file rejected" "examples/orders_before.json" "examples/no_such_file.json" 2 "error"

    $tmp = Join-Path (Get-Location).Path "_build/verification-inputs"
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $bomFile = Join-Path $tmp "config-with-bom.json"
    $badFile = Join-Path $tmp "invalid-utf8.json"
    $badJson = Join-Path $tmp "invalid-json.json"
    $config = [IO.File]::ReadAllText((Join-Path (Get-Location).Path "examples/config_after.json"))
    [IO.File]::WriteAllText($bomFile, $config, (New-Object System.Text.UTF8Encoding($true)))
    [IO.File]::WriteAllBytes($badFile, [byte[]](0xff,0xfe,0x5b))
    [IO.File]::WriteAllText($badJson, '[{"key":"x","fields":{"a":"1","a":"2"}}]')
    Assert-Case "UTF-8 BOM accepted" "examples/config_before.json" $bomFile 0 "pass" 0
    Assert-Case "invalid UTF-8 rejected" "examples/config_before.json" $badFile 2 "error"
    Assert-Case "duplicate JSON field rejected" "examples/config_before.json" $badJson 2 "error"
    Write-Output "All 8 CLI integration cases passed."
}
finally {
    Pop-Location
    $env:RUST_LOG = $oldLog
}

# The last CLI fixture intentionally returns 2. Report suite success only after all assertions pass.
exit 0
