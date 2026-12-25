param([string]$Moon = "moon", [string]$Python = "python")
$ErrorActionPreference = "Stop"
$oldLog = $env:RUST_LOG
$env:RUST_LOG = "warn"
$oldConsoleEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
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

    function Assert-Case([string]$Name, [string]$Before, [string]$After, [int]$Exit, [string]$Status, [int]$Count = -1, [string[]]$Extra = @(), [int]$AllowedCount = -1, [int]$UnusedCount = -1) {
        $lines = & $exe $Before $After @Extra
        $actual = $LASTEXITCODE
        $report = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
        if ($actual -ne $Exit -or $report.status -ne $Status) {
            throw "$Name expected code $Exit / $Status, got $actual / $($report.status)"
        }
        if ($Count -ge 0 -and $report.difference_count -ne $Count) {
            throw "$Name expected $Count differences, got $($report.difference_count)"
        }
        if ($AllowedCount -ge 0 -and $report.allowed_change_count -ne $AllowedCount) {
            throw "$Name expected $AllowedCount allowed changes, got $($report.allowed_change_count)"
        }
        if ($UnusedCount -ge 0 -and @($report.unused_rules).Count -ne $UnusedCount) {
            throw "$Name expected $UnusedCount unused rules"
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
    Assert-Case "partial allowance preserves other mutations" "examples/orders_before.json" "examples/orders_after.json" 1 "fail" 2 -Extra @("--allow-change","O-101","amount_cents") -AllowedCount 1 -UnusedCount 0
    Assert-Case "three exact value changes allowed" "examples/orders_before.json" "examples/orders_after.json" 0 "pass" 0 -Extra @("--allow-change","O-101","amount_cents","--allow-change","O-102","amount_cents","--allow-change","O-102","customer") -AllowedCount 3 -UnusedCount 0
    Assert-Case "unused allowance is visible" "examples/orders_before.json" "examples/orders_after.json" 1 "fail" 3 -Extra @("--allow-change","nobody","amount_cents") -AllowedCount 0 -UnusedCount 1
    Assert-Case "allowance cannot hide record replacement" "examples/inventory_before.json" "examples/inventory_after.json" 1 "fail" 2 -Extra @("--allow-change","unknown","quantity") -AllowedCount 0 -UnusedCount 1
    Assert-Case "duplicate allowance rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--allow-change","O-101","amount_cents","--allow-change","O-101","amount_cents")
    Assert-Case "incomplete allowance rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--allow-change","O-101")
    $summaryLines = & $exe "examples/orders_before.json" "examples/orders_after.json" "--summary-only" "--allow-change" "O-101" "amount_cents"
    $summaryExit = $LASTEXITCODE
    $summary = ($summaryLines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($summaryExit -ne 1 -or $summary.status -ne "fail" -or $summary.mode -ne "summary" -or $summary.difference_count -ne 2 -or $summary.difference_counts.changed_field -ne 2 -or $summary.allowed_change_count -ne 1 -or $summary.unused_rule_count -ne 0) {
        throw "Summary counts or exit status are incorrect"
    }
    foreach ($name in @("differences","allowed_changes","unused_rules")) {
        if ($summary.PSObject.Properties.Name -contains $name) { throw "Summary contains private detail $name" }
    }
    Write-Output "PASS summary preserves failures and counts without identifiers"
    Assert-Case "summary equal snapshots" "examples/config_before.json" "examples/config_after.json" 0 "pass" 0 -Extra @("--summary-only")
    Assert-Case "duplicate summary flag rejected" "examples/config_before.json" "examples/config_after.json" 2 "error" -Extra @("--summary-only","--summary-only")
    Assert-Case "all exact targets satisfied" "examples/orders_before.json" "examples/orders_after.json" 0 "pass" 0 -Extra @("--expect-values","examples/orders_expected.json") -AllowedCount 3
    Assert-Case "satisfied null and unchanged target" "examples/config_before.json" "examples/config_after.json" 0 "pass" 0 -Extra @("--expect-values","examples/config_expected.json") -AllowedCount 0
    $wrongPolicy = Join-Path $tmp "wrong-target.json"
    [IO.File]::WriteAllText($wrongPolicy, '[{"key":"O-101","fields":{"amount_cents":"12345"}}]')
    Assert-Case "wrong target on changed cell" "examples/orders_before.json" "examples/orders_after.json" 1 "fail" 3 -Extra @("--expect-values",$wrongPolicy) -AllowedCount 0
    $detailLines = & $exe "examples/orders_after.json" "examples/orders_after.json" "--expect-values" $wrongPolicy
    $detailExit = $LASTEXITCODE
    $detail = ($detailLines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($detailExit -ne 1 -or $detail.status -ne "fail" -or $detail.difference_count -ne 0 -or $detail.expectation_failure_count -ne 1 -or $detail.expectation_failures[0].reason -ne "value_mismatch" -or ($detailLines -join "") -match '12345') {
        throw "Wrong target on unchanged cell did not fail privately"
    }
    Write-Output "PASS exact target fails even when snapshots are equal"
    $summaryLines = & $exe "examples/orders_after.json" "examples/orders_after.json" "--summary-only" "--expect-values" $wrongPolicy
    $summaryExit = $LASTEXITCODE
    $summary = ($summaryLines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($summaryExit -ne 1 -or $summary.expectation_count -ne 1 -or $summary.expectation_failure_count -ne 1 -or $summary.PSObject.Properties.Name -contains "expectation_failures" -or ($summaryLines -join "") -match 'O-101|amount_cents|12345') {
        throw "Summary leaks expectation details or misses failure"
    }
    Write-Output "PASS expectation summary preserves failure and omits details"
    Assert-Case "overlapping allowance rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--expect-values","examples/orders_expected.json","--allow-change","O-101","amount_cents")
    Assert-Case "duplicate policy option rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--expect-values","examples/orders_expected.json","--expect-values","examples/orders_expected.json")
    Assert-Case "malformed policy rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--expect-values",$badJson)
    Assert-Case "missing policy rejected" "examples/orders_before.json" "examples/orders_after.json" 2 "error" -Extra @("--expect-values","examples/no_such_file.json")
    $profileLines = & $exe "--validate" "examples/config_after.json" "--min-records" "2"
    $profileExit = $LASTEXITCODE
    $profile = ($profileLines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($profileExit -ne 0 -or $profile.status -ne "pass" -or $profile.mode -ne "validate" -or $profile.record_count -ne 2 -or $profile.field_count -ne 5 -or $profile.distinct_field_count -ne 3 -or $profile.null_count -ne 1 -or $profile.empty_string_count -ne 0 -or $profile.empty_record_count -ne 0 -or $profile.below_minimum -or ($profileLines -join "") -match 'terminal-a|threshold|12\.5') {
        throw "Preflight profile incorrect or leaks data"
    }
    Write-Output "PASS snapshot preflight statistics"
    $emptyFile = Join-Path $tmp "empty.json"
    [IO.File]::WriteAllText($emptyFile, '[]')
    function Assert-Validate([string]$Name,[string]$File,[int]$Exit,[string]$Status,[string[]]$Extra=@()) {
        $lines = & $exe "--validate" $File @Extra
        $actual = $LASTEXITCODE
        $report = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
        if ($actual -ne $Exit -or $report.status -ne $Status) { throw "$Name expected $Exit/$Status; got $actual/$($report.status)" }
        Write-Output "PASS $Name"
    }
    Assert-Validate "valid empty preflight with no floor" $emptyFile 0 "pass"
    Assert-Validate "empty preflight below floor" $emptyFile 1 "fail" -Extra @("--min-records","1")
    Assert-Validate "malformed preflight rejected" $badJson 2 "error"
    Assert-Validate "overflowing minimum rejected" $emptyFile 2 "error" -Extra @("--min-records","2147483648")
    Assert-Validate "maximum minimum accepted" $emptyFile 1 "fail" -Extra @("--min-records","2147483647")
    Assert-Validate "nondecimal minimum rejected" $emptyFile 2 "error" -Extra @("--min-records","1e3")
    Assert-Case "empty snapshots equal without coverage guard" $emptyFile $emptyFile 0 "pass" 0
    Assert-Case "equal empty snapshots fail coverage guard" $emptyFile $emptyFile 1 "fail" 0 -Extra @("--min-records","1")
    Assert-Case "comparison floor satisfied" "examples/config_before.json" "examples/config_after.json" 0 "pass" 0 -Extra @("--min-records","2")
    Assert-Case "duplicate minimum rejected" "examples/config_before.json" "examples/config_after.json" 2 "error" -Extra @("--min-records","1","--min-records","1")
    $floorLines = & $exe "examples/config_before.json" $emptyFile "--min-records" "1" "--summary-only"
    $floorExit = $LASTEXITCODE
    $floor = ($floorLines -join [Environment]::NewLine) | ConvertFrom-Json
    if ($floorExit -ne 1 -or $floor.status -ne "fail" -or $floor.before_below_minimum -or -not $floor.after_below_minimum -or $floor.minimum_records -ne 1 -or $floor.difference_count -ne 2) {
        throw "Summary does not report asymmetric floor"
    }
    Write-Output "PASS coverage summary identifies which export is short"
    function Convert-Snapshot([string]$InputFile,[string]$OutputFile,[string]$KeyColumn) {
        $lines = & $exe "--import-csv" $InputFile $KeyColumn
        if ($LASTEXITCODE -ne 0) { throw "CSV conversion failed" }
        [IO.File]::WriteAllText($OutputFile,($lines -join [Environment]::NewLine),[Text.UTF8Encoding]::new($false))
    }
    $csvBefore = Join-Path $tmp "csv-before.json"
    $csvAfter = Join-Path $tmp "csv-after.json"
    Convert-Snapshot "examples/orders_before.csv" $csvBefore "id"
    Convert-Snapshot "examples/orders_after.csv" $csvAfter "id"
    Assert-Case "CSV before matches native JSON" "examples/orders_before.json" $csvBefore 0 "pass" 0
    Assert-Case "CSV after matches native JSON" "examples/orders_after.json" $csvAfter 0 "pass" 0
    Assert-Case "CSV import end-to-end exact policy" $csvBefore $csvAfter 0 "pass" 0 -Extra @("--expect-values","examples/orders_expected.json") -AllowedCount 3
    $csvBad = Join-Path $tmp "bad.csv"
    [IO.File]::WriteAllText($csvBad,"id,amount`na,1`na,2")
    function Assert-BadCsv([string]$Name,[string]$File,[string]$Key) {
        $lines = & $exe "--import-csv" $File $Key
        $actual = $LASTEXITCODE
        $report = ($lines -join [Environment]::NewLine) | ConvertFrom-Json
        if ($actual -ne 2 -or $report.status -ne "error") { throw "$Name should return error 2" }
        Write-Output "PASS $Name"
    }
    Assert-BadCsv "CSV duplicate key rejected" $csvBad "id"
    Assert-BadCsv "CSV absent key column rejected" "examples/orders_before.csv" "missing"
    Assert-BadCsv "CSV invalid UTF-8 rejected" $badFile "id"
    $csvQuoted = Join-Path $tmp "quoted.csv"
    $unicode = ([string][char]0x4E2D) + ([char]0x6587)
    $csvText = "id,name,note,amount`r`n" + ('a,"{0},x","say ""yes""' -f $unicode) + "`r`nline" + '",9007199254740993'
    [IO.File]::WriteAllText($csvQuoted,$csvText,[Text.UTF8Encoding]::new($true))
    $lines = & $exe "--import-csv" $csvQuoted "id"
    $actual = $LASTEXITCODE
    $rows = @(($lines -join [Environment]::NewLine) | ConvertFrom-Json)
    if ($actual -ne 0 -or $rows.Count -ne 1 -or $rows[0].fields.name -ne "$unicode,x" -or $rows[0].fields.note -cne "say `"yes`"`r`nline" -or $rows[0].fields.amount -cne "9007199254740993") {
        throw "Quoted CSV conversion lost exact text"
    }
    Write-Output "PASS quoted UTF-8 BOM CSV and exact multiline fields"
    Write-Output "All 45 CLI integration cases passed."
    & $Python -I -B .\scripts\test_sqlite.py --moon $exe
    if ($LASTEXITCODE -ne 0) { throw "SQLite migration integration tests failed" }
}
finally {
    Pop-Location
    $env:RUST_LOG = $oldLog
    [Console]::OutputEncoding = $oldConsoleEncoding
}

# The last CLI fixture intentionally returns 2. Report suite success only after all assertions pass.
exit 0
