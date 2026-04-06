Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

[System.Windows.Forms.MessageBox]::Show(
    'Made by Shaked Uriel Brami',
    'Advanced Ping Monitor',
    'OK',
    'Information'
) | Out-Null

$script:PingResults = New-Object System.Collections.ArrayList
$script:Outages = New-Object System.Collections.ArrayList
$script:IsRunning = $false
$script:CurrentOutage = $null
$script:StartTime = $null
$script:StopTime = $null
$script:LastStatus = $null
$script:OutputFolder = [Environment]::GetFolderPath('Desktop')

function New-ResultObject {
    param(
        [datetime]$Timestamp,
        [string]$Target,
        [bool]$Success,
        [Nullable[int]]$Latency,
        [string]$Status,
        [string]$ErrorMessage
    )

    [PSCustomObject]@{
        Timestamp    = $Timestamp
        Target       = $Target
        Success      = $Success
        LatencyMs    = $Latency
        Status       = $Status
        ErrorMessage = $ErrorMessage
    }
}

function Format-Duration {
    param([TimeSpan]$Span)

    if (-not $Span) { return '0s' }

    $parts = @()
    if ($Span.Days -gt 0) { $parts += "{0}d" -f $Span.Days }
    if ($Span.Hours -gt 0) { $parts += "{0}h" -f $Span.Hours }
    if ($Span.Minutes -gt 0) { $parts += "{0}m" -f $Span.Minutes }
    $parts += "{0}s" -f [math]::Round($Span.Seconds + ($Span.Milliseconds / 1000.0), 0)
    ($parts -join ' ')
}

function Get-LatencyBucket {
    param([Nullable[int]]$Latency)

    if ($null -eq $Latency) { return 'Unreachable' }
    if ($Latency -lt 20) { return '<20 ms' }
    if ($Latency -lt 50) { return '20-49 ms' }
    if ($Latency -lt 100) { return '50-99 ms' }
    if ($Latency -lt 200) { return '100-199 ms' }
    return '200+ ms'
}

function Update-Statistics {
    if ($script:PingResults.Count -eq 0) {
        $lblStatusValue.Text = 'Idle'
        $lblUptimeValue.Text = '0.00%'
        $lblSamplesValue.Text = '0'
        $lblAvgValue.Text = '0 ms'
        $lblMinValue.Text = '0 ms'
        $lblMaxValue.Text = '0 ms'
        $lblDowntimeValue.Text = '0s'
        $lblOutagesValue.Text = '0'
        return
    }

    $total = $script:PingResults.Count
    $success = @($script:PingResults | Where-Object { $_.Success }).Count
    $failed = $total - $success
    $latencies = @($script:PingResults | Where-Object { $_.Success -and $_.LatencyMs -ne $null } | Select-Object -ExpandProperty LatencyMs)

    $uptimePct = if ($total -gt 0) { ($success / $total) * 100 } else { 0 }
    $avg = if ($latencies.Count -gt 0) { [math]::Round((($latencies | Measure-Object -Average).Average), 2) } else { 0 }
    $min = if ($latencies.Count -gt 0) { ($latencies | Measure-Object -Minimum).Minimum } else { 0 }
    $max = if ($latencies.Count -gt 0) { ($latencies | Measure-Object -Maximum).Maximum } else { 0 }

    $totalDowntimeSeconds = 0.0
    foreach ($outage in $script:Outages) {
        $totalDowntimeSeconds += $outage.DurationSeconds
    }
    if ($script:CurrentOutage) {
        $totalDowntimeSeconds += ((Get-Date) - $script:CurrentOutage.Start).TotalSeconds
    }

    $lblStatusValue.Text = if ($failed -gt 0 -and $script:LastStatus -eq 'Timeout') { 'Monitoring (degraded)' } else { 'Monitoring' }
    $lblUptimeValue.Text = ('{0:N2}%' -f $uptimePct)
    $lblSamplesValue.Text = [string]$total
    $lblAvgValue.Text = ('{0} ms' -f $avg)
    $lblMinValue.Text = ('{0} ms' -f $min)
    $lblMaxValue.Text = ('{0} ms' -f $max)
    $lblDowntimeValue.Text = (Format-Duration ([TimeSpan]::FromSeconds($totalDowntimeSeconds)))
    $lblOutagesValue.Text = [string]($script:Outages.Count + $(if ($script:CurrentOutage) { 1 } else { 0 }))
}

function Add-GridRow {
    param([pscustomobject]$Result)

    $rowIndex = $grid.Rows.Add()
    $row = $grid.Rows[$rowIndex]
    $row.Cells[0].Value = $Result.Timestamp.ToString('yyyy-MM-dd HH:mm:ss')
    $row.Cells[1].Value = $Result.Target
    $row.Cells[2].Value = $Result.Status
    $row.Cells[3].Value = if ($null -ne $Result.LatencyMs) { $Result.LatencyMs } else { '' }
    $row.Cells[4].Value = $Result.ErrorMessage

    if (-not $Result.Success) {
        $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 235, 238)
        $row.DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(183, 28, 28)
    }
    elseif ($Result.LatencyMs -ge 100) {
        $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 248, 225)
    }

    if ($grid.Rows.Count -gt 500) {
        $grid.Rows.RemoveAt(0)
    }
    $grid.FirstDisplayedScrollingRowIndex = $grid.Rows.Count - 1
}

function Start-OutageIfNeeded {
    param([datetime]$Timestamp)

    if (-not $script:CurrentOutage) {
        $script:CurrentOutage = [PSCustomObject]@{
            Start = $Timestamp
        }
    }
}

function Close-OutageIfNeeded {
    param([datetime]$Timestamp)

    if ($script:CurrentOutage) {
        $duration = $Timestamp - $script:CurrentOutage.Start
        [void]$script:Outages.Add([PSCustomObject]@{
            Start           = $script:CurrentOutage.Start
            End             = $Timestamp
            DurationSeconds = [math]::Round($duration.TotalSeconds, 2)
            DurationText    = Format-Duration $duration
        })
        $script:CurrentOutage = $null
    }
}

function Test-Target {
    param([string]$Target)

    $timestamp = Get-Date
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $reply = $ping.Send($Target, 1500)
        if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            Close-OutageIfNeeded -Timestamp $timestamp
            return New-ResultObject -Timestamp $timestamp -Target $Target -Success $true -Latency $reply.RoundtripTime -Status 'Success' -ErrorMessage ''
        }
        else {
            Start-OutageIfNeeded -Timestamp $timestamp
            return New-ResultObject -Timestamp $timestamp -Target $Target -Success $false -Latency $null -Status 'Timeout' -ErrorMessage $reply.Status.ToString()
        }
    }
    catch {
        Start-OutageIfNeeded -Timestamp $timestamp
        return New-ResultObject -Timestamp $timestamp -Target $Target -Success $false -Latency $null -Status 'Error' -ErrorMessage $_.Exception.Message
    }
}

function Release-ComObject {
    param($ComObject)
    if ($null -ne $ComObject) {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($ComObject)
    }
}


function Get-ExcelColumnName {
    param([int]$Number)

    $name = ''
    while ($Number -gt 0) {
        $remainder = ($Number - 1) % 26
        $name = [char](65 + $remainder) + $name
        $Number = [math]::Floor(($Number - 1) / 26)
    }
    return $name
}

function Set-ExcelCellValue {
    param(
        $Worksheet,
        [int]$Row,
        [int]$Column,
        $Value
    )

    $address = '{0}{1}' -f (Get-ExcelColumnName -Number $Column), $Row
    $range = $Worksheet.Range($address)

    if ($null -eq $Value) {
        $range.Value2 = ''
    }
    elseif ($Value -is [datetime]) {
        $range.Value2 = $Value.ToString('yyyy-MM-dd HH:mm:ss')
    }
    elseif ($Value -is [bool]) {
        $range.Value2 = if ($Value) { 'Yes' } else { 'No' }
    }
    elseif ($Value -is [byte] -or
            $Value -is [int16] -or
            $Value -is [int32] -or
            $Value -is [int64] -or
            $Value -is [decimal] -or
            $Value -is [double] -or
            $Value -is [single]) {
        $range.Value2 = [double]$Value
    }
    else {
        $range.Value2 = [string]$Value
    }
}

function Export-ExcelReport {
    param(
        [string]$Target,
        [string]$OutputFolder
    )

    if ($script:PingResults.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('No data available to export.', 'Nothing to Export', 'OK', 'Information') | Out-Null
        return
    }

    $excel = $null
    $workbook = $null
    $summarySheet = $null
    $rawSheet = $null
    $outageSheet = $null
    $chartSheet = $null

    try {
        $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $safeTarget = ($Target -replace '[^a-zA-Z0-9\.-]', '_')
        $reportPath = Join-Path $OutputFolder "Ping_Report_${safeTarget}_$timestamp.xlsx"

        $results = @($script:PingResults)
        $outages = @($script:Outages)

        $monitorStart = $results[0].Timestamp
        $monitorEnd = $results[-1].Timestamp
        $monitorDuration = $monitorEnd - $monitorStart

        if ($script:CurrentOutage) {
            $currentEnd = $script:StopTime
            if (-not $currentEnd) { $currentEnd = Get-Date }
            $currentDuration = $currentEnd - $script:CurrentOutage.Start
            $outages += [PSCustomObject]@{
                Start           = $script:CurrentOutage.Start
                End             = $currentEnd
                DurationSeconds = [math]::Round($currentDuration.TotalSeconds, 2)
                DurationText    = Format-Duration $currentDuration
            }
        }

        $total = $results.Count
        $successful = @($results | Where-Object { $_.Success }).Count
        $failed = $total - $successful
        $latencies = @($results | Where-Object { $_.Success -and $_.LatencyMs -ne $null } | Select-Object -ExpandProperty LatencyMs)

        $uptimePct = if ($total -gt 0) { [math]::Round(($successful / $total) * 100, 2) } else { 0 }
        $downtimePct = [math]::Round(100 - $uptimePct, 2)
        $avgLatency = if ($latencies.Count -gt 0) { [math]::Round((($latencies | Measure-Object -Average).Average), 2) } else { 0 }
        $minLatency = if ($latencies.Count -gt 0) { [double](($latencies | Measure-Object -Minimum).Minimum) } else { 0 }
        $maxLatency = if ($latencies.Count -gt 0) { [double](($latencies | Measure-Object -Maximum).Maximum) } else { 0 }
        $totalDowntimeSeconds = if ($outages.Count -gt 0) { [math]::Round((($outages | Measure-Object -Property DurationSeconds -Sum).Sum), 2) } else { 0 }
        $avgOutage = if ($outages.Count -gt 0) { [math]::Round((($outages | Measure-Object -Property DurationSeconds -Average).Average), 2) } else { 0 }
        $longestOutage = if ($outages.Count -gt 0) { [double](($outages | Measure-Object -Property DurationSeconds -Maximum).Maximum) } else { 0 }

        $bucketOrder = @('<20 ms', '20-49 ms', '50-99 ms', '100-199 ms', '200+ ms', 'Unreachable')
        $bucketCounts = @{}
        foreach ($bucket in $bucketOrder) { $bucketCounts[$bucket] = 0 }
        foreach ($result in $results) {
            $bucketName = Get-LatencyBucket -Latency $result.LatencyMs
            if (-not $bucketCounts.ContainsKey($bucketName)) {
                $bucketCounts[$bucketName] = 0
            }
            $bucketCounts[$bucketName]++
        }

        $excel = New-Object -ComObject Excel.Application
        $excel.Visible = $false
        $excel.DisplayAlerts = $false
        $excel.ScreenUpdating = $false

        $workbook = $excel.Workbooks.Add()
        while ($workbook.Worksheets.Count -gt 1) {
            $workbook.Worksheets.Item($workbook.Worksheets.Count).Delete()
        }

        $summarySheet = $workbook.Worksheets.Item(1)
        $summarySheet.Name = 'Summary'
        $rawSheet = $workbook.Worksheets.Add()
        $rawSheet.Name = 'RawData'
        $outageSheet = $workbook.Worksheets.Add()
        $outageSheet.Name = 'Outages'
        $chartSheet = $workbook.Worksheets.Add()
        $chartSheet.Name = 'Charts'

        $summaryRows = @(
            @('Target IP / Host', $Target),
            @('Monitor Start', $monitorStart.ToString('yyyy-MM-dd HH:mm:ss')),
            @('Monitor End', $monitorEnd.ToString('yyyy-MM-dd HH:mm:ss')),
            @('Run Duration', (Format-Duration $monitorDuration)),
            @('Total Samples', [string]$total),
            @('Successful Replies', [string]$successful),
            @('Failed Replies', [string]$failed),
            @('Availability %', ('{0:N2}' -f $uptimePct)),
            @('Downtime %', ('{0:N2}' -f $downtimePct)),
            @('Average Latency (ms)', ('{0:N2}' -f $avgLatency)),
            @('Minimum Latency (ms)', ('{0:N2}' -f $minLatency)),
            @('Maximum Latency (ms)', ('{0:N2}' -f $maxLatency)),
            @('Outage Count', [string]$outages.Count),
            @('Total Downtime', (Format-Duration ([TimeSpan]::FromSeconds($totalDowntimeSeconds)))),
            @('Average Outage Length (sec)', ('{0:N2}' -f $avgOutage)),
            @('Longest Outage (sec)', ('{0:N2}' -f $longestOutage))
        )

        $summarySheet.Range('A1:F1').Merge() | Out-Null
        $summarySheet.Range('A1').Value2 = 'Advanced Ping Monitoring Report'
        $summarySheet.Range('A1').Font.Size = 20
        $summarySheet.Range('A1').Font.Bold = $true
        $summarySheet.Range('A1').HorizontalAlignment = -4108
        $summarySheet.Range('A1').Interior.Color = 15773696

        $row = 3
        foreach ($pair in $summaryRows) {
            Set-ExcelCellValue -Worksheet $summarySheet -Row $row -Column 1 -Value $pair[0]
            Set-ExcelCellValue -Worksheet $summarySheet -Row $row -Column 2 -Value $pair[1]
            $row++
        }

        $summaryEndRow = $row - 1
        $summarySheet.Range("A3:A$summaryEndRow").Font.Bold = $true
        $summarySheet.Range("A3:B$summaryEndRow").Borders.LineStyle = 1
        $summarySheet.Range("A3:A$summaryEndRow").Interior.Color = 15132390

        Set-ExcelCellValue -Worksheet $summarySheet -Row 3 -Column 4 -Value 'Availability Status'
        Set-ExcelCellValue -Worksheet $summarySheet -Row 3 -Column 5 -Value 'Count'
        Set-ExcelCellValue -Worksheet $summarySheet -Row 4 -Column 4 -Value 'Reachable'
        Set-ExcelCellValue -Worksheet $summarySheet -Row 4 -Column 5 -Value $successful
        Set-ExcelCellValue -Worksheet $summarySheet -Row 5 -Column 4 -Value 'Unreachable'
        Set-ExcelCellValue -Worksheet $summarySheet -Row 5 -Column 5 -Value $failed
        $summarySheet.Range('D3:E5').Borders.LineStyle = 1
        $summarySheet.Range('D3:E3').Font.Bold = $true
        $summarySheet.Range('D3:E3').Interior.Color = 14277081

        Set-ExcelCellValue -Worksheet $summarySheet -Row 8 -Column 4 -Value 'Latency Bucket'
        Set-ExcelCellValue -Worksheet $summarySheet -Row 8 -Column 5 -Value 'Count'
        $bucketRow = 9
        foreach ($bucket in $bucketOrder) {
            Set-ExcelCellValue -Worksheet $summarySheet -Row $bucketRow -Column 4 -Value $bucket
            Set-ExcelCellValue -Worksheet $summarySheet -Row $bucketRow -Column 5 -Value $bucketCounts[$bucket]
            $bucketRow++
        }
        $latencyEndRow = $bucketRow - 1
        $summarySheet.Range("D8:E$latencyEndRow").Borders.LineStyle = 1
        $summarySheet.Range('D8:E8').Font.Bold = $true
        $summarySheet.Range('D8:E8').Interior.Color = 14277081
        $summarySheet.Columns('A:E').AutoFit() | Out-Null

        $rawHeaders = @('Timestamp', 'Target', 'Success', 'LatencyMs', 'Status', 'ErrorMessage', 'LatencyBucket')
        for ($i = 0; $i -lt $rawHeaders.Count; $i++) {
            Set-ExcelCellValue -Worksheet $rawSheet -Row 1 -Column ($i + 1) -Value $rawHeaders[$i]
        }
        $rawSheet.Range('A1:G1').Font.Bold = $true
        $rawSheet.Range('A1:G1').Interior.Color = 14277081

        $row = 2
        foreach ($item in $results) {
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 1 -Value $item.Timestamp.ToString('yyyy-MM-dd HH:mm:ss')
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 2 -Value $item.Target
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 3 -Value $(if ($item.Success) { 'Yes' } else { 'No' })
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 4 -Value $(if ($null -ne $item.LatencyMs) { [double]$item.LatencyMs } else { '' })
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 5 -Value $item.Status
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 6 -Value $item.ErrorMessage
            Set-ExcelCellValue -Worksheet $rawSheet -Row $row -Column 7 -Value (Get-LatencyBucket -Latency $item.LatencyMs)
            $row++
        }
        if ($results.Count -gt 0) {
            $rawSheet.Range("A1:G$($results.Count + 1)").Borders.LineStyle = 1
        }
        $rawSheet.Columns('A:G').AutoFit() | Out-Null

        $outageHeaders = @('Outage Start', 'Outage End', 'Duration Seconds', 'Duration Pretty')
        for ($i = 0; $i -lt $outageHeaders.Count; $i++) {
            Set-ExcelCellValue -Worksheet $outageSheet -Row 1 -Column ($i + 1) -Value $outageHeaders[$i]
        }
        $outageSheet.Range('A1:D1').Font.Bold = $true
        $outageSheet.Range('A1:D1').Interior.Color = 13561798

        $row = 2
        foreach ($outage in $outages) {
            Set-ExcelCellValue -Worksheet $outageSheet -Row $row -Column 1 -Value $outage.Start.ToString('yyyy-MM-dd HH:mm:ss')
            Set-ExcelCellValue -Worksheet $outageSheet -Row $row -Column 2 -Value $outage.End.ToString('yyyy-MM-dd HH:mm:ss')
            Set-ExcelCellValue -Worksheet $outageSheet -Row $row -Column 3 -Value ([double]$outage.DurationSeconds)
            Set-ExcelCellValue -Worksheet $outageSheet -Row $row -Column 4 -Value $outage.DurationText
            $row++
        }
        if ($outages.Count -gt 0) {
            $outageSheet.Range("A1:D$($outages.Count + 1)").Borders.LineStyle = 1
        }
        $outageSheet.Columns('A:D').AutoFit() | Out-Null

        $chartSheet.Range('A1').Value2 = 'Charts generated automatically'
        $chartSheet.Range('A1').Font.Bold = $true

        $chart1 = $chartSheet.ChartObjects().Add(25, 40, 420, 260)
        $chart1.Chart.ChartType = 5
        $chart1.Chart.SetSourceData($summarySheet.Range('D3:E5'))
        $chart1.Chart.HasTitle = $true
        $chart1.Chart.ChartTitle.Text = 'Availability Split'
        $chart1.Chart.HasLegend = $true
        $chart1.Chart.ApplyDataLabels() | Out-Null

        $chart2 = $chartSheet.ChartObjects().Add(470, 40, 420, 260)
        $chart2.Chart.ChartType = 5
        $chart2.Chart.SetSourceData($summarySheet.Range("D8:E$latencyEndRow"))
        $chart2.Chart.HasTitle = $true
        $chart2.Chart.ChartTitle.Text = 'Latency Distribution'
        $chart2.Chart.HasLegend = $true
        $chart2.Chart.ApplyDataLabels() | Out-Null

        $reportPathForSave = [string]$reportPath
        $xlOpenXMLWorkbook = 51
        $workbook.SaveAs($reportPathForSave, $xlOpenXMLWorkbook)
        $workbook.Close($false)
        $excel.Quit()

        [System.Windows.Forms.MessageBox]::Show("Report exported successfully:`n$reportPath", 'Export Complete', 'OK', 'Information') | Out-Null
    }
    catch {
        if ($workbook) { $workbook.Close($false) }
        if ($excel) { $excel.Quit() }
        [System.Windows.Forms.MessageBox]::Show("Failed to export report.`n`n$($_.Exception.Message)`n`nLine: $($_.InvocationInfo.ScriptLineNumber)", 'Export Error', 'OK', 'Error') | Out-Null
    }
    finally {
        Release-ComObject $summarySheet
        Release-ComObject $rawSheet
        Release-ComObject $outageSheet
        Release-ComObject $chartSheet
        Release-ComObject $workbook
        Release-ComObject $excel
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }
}


function Stop-Monitoring {
    if (-not $script:IsRunning) { return }

    $script:IsRunning = $false
    $script:StopTime = Get-Date
    $timer.Stop()

    $btnStart.Enabled = $true
    $btnStop.Enabled = $false
    $txtTarget.Enabled = $true
    $numInterval.Enabled = $true
    $btnBrowse.Enabled = $true

    Update-Statistics
    Export-ExcelReport -Target $txtTarget.Text.Trim() -OutputFolder $txtOutput.Text.Trim()
}

# Form
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Advanced Ping Monitor - Made by Shaked Uriel Brami'
$form.Size = New-Object System.Drawing.Size(1180, 760)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 10)
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false

$header = New-Object System.Windows.Forms.Label
$header.Text = 'Advanced Ping Monitor - Made by Shaked Uriel Brami'
$header.Font = New-Object System.Drawing.Font('Segoe UI', 20, [System.Drawing.FontStyle]::Bold)
$header.AutoSize = $true
$header.Location = New-Object System.Drawing.Point(20, 15)
$form.Controls.Add($header)

$subHeader = New-Object System.Windows.Forms.Label
$subHeader.Text = 'Monitor one IP or hostname, stop with one click, and export a polished Excel report with charts.'
$subHeader.AutoSize = $true
$subHeader.ForeColor = [System.Drawing.Color]::DimGray
$subHeader.Location = New-Object System.Drawing.Point(22, 55)
$form.Controls.Add($subHeader)

$groupConfig = New-Object System.Windows.Forms.GroupBox
$groupConfig.Text = 'Configuration'
$groupConfig.Location = New-Object System.Drawing.Point(20, 90)
$groupConfig.Size = New-Object System.Drawing.Size(1130, 110)
$form.Controls.Add($groupConfig)

$lblTarget = New-Object System.Windows.Forms.Label
$lblTarget.Text = 'Target IP / Host'
$lblTarget.Location = New-Object System.Drawing.Point(20, 32)
$lblTarget.AutoSize = $true
$groupConfig.Controls.Add($lblTarget)

$txtTarget = New-Object System.Windows.Forms.TextBox
$txtTarget.Location = New-Object System.Drawing.Point(20, 55)
$txtTarget.Size = New-Object System.Drawing.Size(240, 30)
$txtTarget.Text = '8.8.8.8'
$groupConfig.Controls.Add($txtTarget)

$lblInterval = New-Object System.Windows.Forms.Label
$lblInterval.Text = 'Interval (seconds)'
$lblInterval.Location = New-Object System.Drawing.Point(285, 32)
$lblInterval.AutoSize = $true
$groupConfig.Controls.Add($lblInterval)

$numInterval = New-Object System.Windows.Forms.NumericUpDown
$numInterval.Location = New-Object System.Drawing.Point(285, 55)
$numInterval.Size = New-Object System.Drawing.Size(120, 30)
$numInterval.Minimum = 1
$numInterval.Maximum = 3600
$numInterval.Value = 2
$groupConfig.Controls.Add($numInterval)

$lblOutput = New-Object System.Windows.Forms.Label
$lblOutput.Text = 'Report Folder'
$lblOutput.Location = New-Object System.Drawing.Point(430, 32)
$lblOutput.AutoSize = $true
$groupConfig.Controls.Add($lblOutput)

$txtOutput = New-Object System.Windows.Forms.TextBox
$txtOutput.Location = New-Object System.Drawing.Point(430, 55)
$txtOutput.Size = New-Object System.Drawing.Size(450, 30)
$txtOutput.Text = $script:OutputFolder
$groupConfig.Controls.Add($txtOutput)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = 'Browse'
$btnBrowse.Location = New-Object System.Drawing.Point(895, 53)
$btnBrowse.Size = New-Object System.Drawing.Size(90, 34)
$groupConfig.Controls.Add($btnBrowse)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = 'Start Monitoring'
$btnStart.Location = New-Object System.Drawing.Point(1000, 30)
$btnStart.Size = New-Object System.Drawing.Size(110, 28)
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(46, 125, 50)
$btnStart.ForeColor = [System.Drawing.Color]::White
$btnStart.FlatStyle = 'Flat'
$groupConfig.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = 'Stop + Export'
$btnStop.Location = New-Object System.Drawing.Point(1000, 60)
$btnStop.Size = New-Object System.Drawing.Size(110, 28)
$btnStop.BackColor = [System.Drawing.Color]::FromArgb(198, 40, 40)
$btnStop.ForeColor = [System.Drawing.Color]::White
$btnStop.FlatStyle = 'Flat'
$btnStop.Enabled = $false
$groupConfig.Controls.Add($btnStop)

$groupStats = New-Object System.Windows.Forms.GroupBox
$groupStats.Text = 'Live Statistics'
$groupStats.Location = New-Object System.Drawing.Point(20, 215)
$groupStats.Size = New-Object System.Drawing.Size(1130, 120)
$form.Controls.Add($groupStats)

# Predeclare label references before using [ref] to avoid runtime errors
$lblStatusValue = $null
$lblUptimeValue = $null
$lblSamplesValue = $null
$lblAvgValue = $null
$lblMinValue = $null
$lblMaxValue = $null
$lblDowntimeValue = $null
$lblOutagesValue = $null

function Add-StatLabel {
    param(
        [string]$Title,
        [int]$X,
        [ref]$ValueLabelRef
    )

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $Title
    $titleLabel.Location = New-Object System.Drawing.Point($X, 28)
    $titleLabel.AutoSize = $true
    $titleLabel.ForeColor = [System.Drawing.Color]::DimGray
    $groupStats.Controls.Add($titleLabel)

    $valueLabel = New-Object System.Windows.Forms.Label
    $valueLabel.Text = '-'
    $valueLabel.Location = New-Object System.Drawing.Point($X, 58)
    $valueLabel.AutoSize = $true
    $valueLabel.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $groupStats.Controls.Add($valueLabel)

    $ValueLabelRef.Value = $valueLabel
}

Add-StatLabel -Title 'Status' -X 20 -ValueLabelRef ([ref]$lblStatusValue)
Add-StatLabel -Title 'Availability' -X 170 -ValueLabelRef ([ref]$lblUptimeValue)
Add-StatLabel -Title 'Samples' -X 320 -ValueLabelRef ([ref]$lblSamplesValue)
Add-StatLabel -Title 'Average Ping' -X 450 -ValueLabelRef ([ref]$lblAvgValue)
Add-StatLabel -Title 'Minimum' -X 620 -ValueLabelRef ([ref]$lblMinValue)
Add-StatLabel -Title 'Maximum' -X 760 -ValueLabelRef ([ref]$lblMaxValue)
Add-StatLabel -Title 'Downtime' -X 900 -ValueLabelRef ([ref]$lblDowntimeValue)
Add-StatLabel -Title 'Outages' -X 1030 -ValueLabelRef ([ref]$lblOutagesValue)

$groupLog = New-Object System.Windows.Forms.GroupBox
$groupLog.Text = 'Live Probe Log'
$groupLog.Location = New-Object System.Drawing.Point(20, 350)
$groupLog.Size = New-Object System.Drawing.Size(1130, 340)
$form.Controls.Add($groupLog)

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Location = New-Object System.Drawing.Point(15, 28)
$grid.Size = New-Object System.Drawing.Size(1100, 295)
$grid.BackgroundColor = [System.Drawing.Color]::White
$grid.AllowUserToAddRows = $false
$grid.ReadOnly = $true
$grid.RowHeadersVisible = $false
$grid.AutoSizeColumnsMode = 'Fill'
$grid.SelectionMode = 'FullRowSelect'
$grid.MultiSelect = $false
$grid.EnableHeadersVisualStyles = $false
$grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(33, 150, 243)
$grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::White
$grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
[void]$grid.Columns.Add('Timestamp', 'Timestamp')
[void]$grid.Columns.Add('Target', 'Target')
[void]$grid.Columns.Add('Status', 'Status')
[void]$grid.Columns.Add('LatencyMs', 'Latency (ms)')
[void]$grid.Columns.Add('ErrorMessage', 'Details')
$groupLog.Controls.Add($grid)

$footer = New-Object System.Windows.Forms.Label
$footer.Text = 'Tip: stop the monitor with the red button to automatically export the Excel workbook.'
$footer.AutoSize = $true
$footer.ForeColor = [System.Drawing.Color]::DimGray
$footer.Location = New-Object System.Drawing.Point(20, 700)
$form.Controls.Add($footer)

$folderDialog = New-Object System.Windows.Forms.FolderBrowserDialog
$folderDialog.Description = 'Select a folder for the Excel report'
$folderDialog.ShowNewFolderButton = $true

$timer = New-Object System.Windows.Forms.Timer

$btnBrowse.Add_Click({
    if ($folderDialog.ShowDialog() -eq 'OK') {
        $txtOutput.Text = $folderDialog.SelectedPath
    }
})

$btnStart.Add_Click({
    $target = $txtTarget.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.Forms.MessageBox]::Show('Please enter a valid IP address or hostname.', 'Validation', 'OK', 'Warning') | Out-Null
        return
    }

    if (-not (Test-Path -LiteralPath $txtOutput.Text.Trim())) {
        [System.Windows.Forms.MessageBox]::Show('The selected report folder does not exist.', 'Validation', 'OK', 'Warning') | Out-Null
        return
    }

    $script:PingResults = New-Object System.Collections.ArrayList
    $script:Outages = New-Object System.Collections.ArrayList
    $script:IsRunning = $true
    $script:CurrentOutage = $null
    $script:LastStatus = $null
    $script:StartTime = Get-Date
    $script:StopTime = $null
    $grid.Rows.Clear()

    $btnStart.Enabled = $false
    $btnStop.Enabled = $true
    $txtTarget.Enabled = $false
    $numInterval.Enabled = $false
    $btnBrowse.Enabled = $false

    $timer.Interval = [int]($numInterval.Value * 1000)
    $timer.Start()

    $result = Test-Target -Target $target
    $script:LastStatus = $result.Status
    [void]$script:PingResults.Add($result)
    Add-GridRow -Result $result
    Update-Statistics
})

$btnStop.Add_Click({
    Stop-Monitoring
})

$timer.Add_Tick({
    if (-not $script:IsRunning) { return }

    $target = $txtTarget.Text.Trim()
    $result = Test-Target -Target $target
    $script:LastStatus = $result.Status
    [void]$script:PingResults.Add($result)
    Add-GridRow -Result $result
    Update-Statistics
})

$form.Add_FormClosing({
    if ($script:IsRunning) {
        $dialog = [System.Windows.Forms.MessageBox]::Show('Monitoring is still running. Stop monitoring and export the report before closing?', 'Confirm Exit', 'YesNoCancel', 'Question')
        switch ($dialog) {
            'Yes' {
                Stop-Monitoring
            }
            'No' {
                $timer.Stop()
                $script:IsRunning = $false
            }
            'Cancel' {
                $_.Cancel = $true
            }
        }
    }
})

Update-Statistics
[void]$form.ShowDialog()
