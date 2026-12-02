<#
.SYNOPSIS
    Compares two CyberArk disabled accounts CSV reports (previous week vs current week).

.DESCRIPTION
    - Fixed:     account was on the previous report and is NOT on the current one.
    - Not fixed: account was on the previous report and is STILL on the current one.
    - New:       account is on the current report but was not on the previous one.
    Results are summarized overall and per person in the Assign column.

.PARAMETER PreviousReport
    CSV from the previous week.

.PARAMETER CurrentReport
    CSV from the current week.

.PARAMETER KeyColumns
    Column(s) that together uniquely identify an account. Adjust these to match
    your report (e.g. 'UserName','Address','Safe').

.PARAMETER DetailOutputPath
    Optional. If supplied, a CSV with one row per account and its status is written here.

.PARAMETER ExcelOutputPath
    Optional. If supplied, an .xlsx workbook is written with Summary, By Assignee,
    Fixed, Not Fixed and New This Week sheets. Uses the ImportExcel module if it is
    installed; otherwise falls back to Excel itself (COM), which must be installed.

.EXAMPLE
    .\Compare-DisabledAccounts.ps1 -PreviousReport .\week1.csv -CurrentReport .\week2.csv `
        -KeyColumns 'UserName','Address','Safe' -ExcelOutputPath .\DisabledAccounts_Metrics.xlsx
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$PreviousReport,

    [Parameter(Mandatory)][ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$CurrentReport,

    [string[]]$KeyColumns = @('UserName', 'Address'),

    [string]$AssignColumn = 'Assign',
    [string]$NotesColumn  = 'Notes',

    [string]$DetailOutputPath,

    [ValidatePattern('\.xlsx$')]
    [string]$ExcelOutputPath
)

$ErrorActionPreference = 'Stop'

$prev = @(Import-Csv -Path $PreviousReport)
$curr = @(Import-Csv -Path $CurrentReport)

if ($prev.Count -eq 0) { throw "Previous report has no rows." }

# Validate columns exist in both files
foreach ($file in @(@{ Name = 'Previous'; Data = $prev }, @{ Name = 'Current'; Data = $curr })) {
    if ($file.Data.Count -eq 0) { continue }
    $headers = $file.Data[0].PSObject.Properties.Name
    foreach ($col in ($KeyColumns + $AssignColumn)) {
        if ($headers -notcontains $col) {
            throw "$($file.Name) report is missing column '$col'. Columns found: $($headers -join ', ')"
        }
    }
}

function Get-RowKey {
    param($Row, [string[]]$Columns)
    ($Columns | ForEach-Object { "$($Row.$_)".Trim() }) -join '|'
}

# Lookup of everything on the current report
$currKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$currByKey = @{}
foreach ($row in $curr) {
    $k = Get-RowKey $row $KeyColumns
    [void]$currKeys.Add($k)
    $currByKey[$k] = $row
}

$prevKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$detail = foreach ($row in $prev) {
    $k = Get-RowKey $row $KeyColumns
    [void]$prevKeys.Add($k)

    $stillOpen = $currKeys.Contains($k)
    $assigned  = "$($row.$AssignColumn)".Trim()

    # If previous week had no assignee but the current report does, use that
    if (-not $assigned -and $stillOpen) {
        $assigned = "$($currByKey[$k].$AssignColumn)".Trim()
    }
    if (-not $assigned) { $assigned = '(Unassigned)' }

    $notes = if ($stillOpen) { "$($currByKey[$k].$NotesColumn)" } else { "$($row.$NotesColumn)" }

    [pscustomobject]@{
        Key      = $k
        Status   = if ($stillOpen) { 'Not Fixed' } else { 'Fixed' }
        Assigned = $assigned
        Notes    = $notes
    }
}

$fixed    = @($detail | Where-Object Status -eq 'Fixed')
$notFixed = @($detail | Where-Object Status -eq 'Not Fixed')
$newAccounts = @($curr | Where-Object { -not $prevKeys.Contains((Get-RowKey $_ $KeyColumns)) } | ForEach-Object {
    $a = "$($_.$AssignColumn)".Trim()
    [pscustomobject]@{
        Key      = Get-RowKey $_ $KeyColumns
        Assigned = if ($a) { $a } else { '(Unassigned)' }
        Notes    = "$($_.$NotesColumn)"
    }
})
$newCount = $newAccounts.Count

# Per-person breakdown
$byPerson = $detail | Group-Object Assigned | ForEach-Object {
    $f = @($_.Group | Where-Object Status -eq 'Fixed').Count
    $n = @($_.Group | Where-Object Status -eq 'Not Fixed').Count
    [pscustomobject]@{
        Assigned     = $_.Name
        Fixed        = $f
        'Not Fixed'  = $n
        Total        = $f + $n
        'Fix Rate'   = if (($f + $n) -gt 0) { '{0:P0}' -f ($f / ($f + $n)) } else { 'n/a' }
    }
} | Sort-Object Assigned

# Output
Write-Host ""
Write-Host "=== Disabled Accounts Comparison ===" -ForegroundColor Cyan
Write-Host "Previous report: $PreviousReport ($($prev.Count) accounts)"
Write-Host "Current report:  $CurrentReport ($($curr.Count) accounts)"
Write-Host ""
Write-Host "1. Fixed (on previous, not on current): $($fixed.Count)"      -ForegroundColor Green
Write-Host "2. Not fixed (on previous and current): $($notFixed.Count)"   -ForegroundColor Yellow
Write-Host "   New this week (on current only):     $newCount"
Write-Host ""
Write-Host "3. Breakdown by assignee (accounts from previous report):" -ForegroundColor Cyan
$byPerson | Format-Table -AutoSize

if ($DetailOutputPath) {
    $detail | Export-Csv -Path $DetailOutputPath -NoTypeInformation
    Write-Host "Detail written to $DetailOutputPath"
}

function Export-WorkbookCom {
    # Fallback writer: builds the workbook through Excel itself (requires Excel installed)
    param([string]$Path, [hashtable[]]$Sheets)

    $xl = New-Object -ComObject Excel.Application
    $xl.Visible = $false
    $xl.DisplayAlerts = $false
    try {
        $wb = $xl.Workbooks.Add()
        while ($wb.Worksheets.Count -gt 1) { $wb.Worksheets.Item($wb.Worksheets.Count).Delete() }

        $first = $true
        foreach ($s in $Sheets) {
            if ($first) {
                $ws = $wb.Worksheets.Item(1)
                $first = $false
            }
            else {
                $ws = $wb.Worksheets.Add([Type]::Missing, $wb.Worksheets.Item($wb.Worksheets.Count))
            }
            $ws.Name = $s.Name

            $data = @($s.Data)
            if ($data.Count -eq 0) { continue }

            $cols = @($data[0].PSObject.Properties.Name)
            $arr  = New-Object 'object[,]' ($data.Count + 1), $cols.Count
            for ($c = 0; $c -lt $cols.Count; $c++) { $arr[0, $c] = $cols[$c] }
            for ($r = 0; $r -lt $data.Count; $r++) {
                for ($c = 0; $c -lt $cols.Count; $c++) {
                    $arr[($r + 1), $c] = "$($data[$r].($cols[$c]))"
                }
            }

            $ws.Range($ws.Cells(1, 1), $ws.Cells($data.Count + 1, $cols.Count)).Value2 = $arr
            $ws.Rows.Item(1).Font.Bold = $true
            [void]$ws.Columns.AutoFit()
        }

        $wb.Worksheets.Item(1).Activate()
        $wb.SaveAs($Path, 51)   # 51 = xlOpenXMLWorkbook (.xlsx)
        $wb.Close($false)
    }
    finally {
        $xl.Quit()
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($xl)
    }
}

if ($ExcelOutputPath) {
    $xlsxPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ExcelOutputPath)
    if (Test-Path $xlsxPath) { Remove-Item $xlsxPath -Force }

    $summary = @(
        [pscustomobject]@{ Metric = 'Previous report';                        Value = $PreviousReport }
        [pscustomobject]@{ Metric = 'Current report';                         Value = $CurrentReport }
        [pscustomobject]@{ Metric = 'Accounts on previous report';            Value = $prev.Count }
        [pscustomobject]@{ Metric = 'Accounts on current report';             Value = $curr.Count }
        [pscustomobject]@{ Metric = 'Fixed (on previous, not on current)';    Value = $fixed.Count }
        [pscustomobject]@{ Metric = 'Not fixed (on previous and current)';    Value = $notFixed.Count }
        [pscustomobject]@{ Metric = 'New this week (on current only)';        Value = $newCount }
    )

    $sheets = @(
        @{ Name = 'Summary';       Data = $summary }
        @{ Name = 'By Assignee';   Data = @($byPerson) }
        @{ Name = 'Fixed';         Data = @($fixed    | Select-Object Key, Assigned, Notes) }
        @{ Name = 'Not Fixed';     Data = @($notFixed | Select-Object Key, Assigned, Notes) }
        @{ Name = 'New This Week'; Data = @($newAccounts) }
    )

    if (Get-Module -ListAvailable -Name ImportExcel) {
        Import-Module ImportExcel
        foreach ($s in $sheets) {
            if (@($s.Data).Count -eq 0) {
                # Keep the sheet so the workbook layout is always the same
                @([pscustomobject]@{ Info = 'No rows' }) |
                    Export-Excel -Path $xlsxPath -WorksheetName $s.Name -AutoSize -BoldTopRow
            }
            else {
                $s.Data | Export-Excel -Path $xlsxPath -WorksheetName $s.Name `
                    -AutoSize -BoldTopRow -FreezeTopRow -AutoFilter
            }
        }
    }
    else {
        Write-Host "ImportExcel module not found; using Excel COM instead." -ForegroundColor DarkYellow
        Export-WorkbookCom -Path $xlsxPath -Sheets $sheets
    }

    Write-Host "Excel workbook written to $xlsxPath"
}

# Return objects so the results can be piped or reused
[pscustomobject]@{
    Fixed    = $fixed.Count
    NotFixed = $notFixed.Count
    New      = $newCount
    ByPerson = $byPerson
    Detail   = $detail
}
