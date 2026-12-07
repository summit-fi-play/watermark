#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$sourceDir = Join-Path $PSScriptRoot 'source'
$outputDir = Join-Path $PSScriptRoot 'output'
$watermark = Join-Path $PSScriptRoot 'watermark.png'

function Show-Usage {
    @'
Usage: .\watermark.ps1 <positive-job-count> [sw|hw]
       .\watermark.ps1 setup
       .\watermark.ps1 test
       .\watermark.ps1 fast
       .\watermark.ps1 clean
       .\watermark.ps1 --help

setup   Download the sample to source/output.mp4, or reuse an existing download.
sw      Encode with libx264 (default). Each job processes the same source video.
hw      Use the Windows Media Foundation H.264 hardware encoder.
test    Run 1, 2, and 3 concurrent jobs in software, then in hardware.
fast    Run the same benchmark on the first minute and remove temporary files.
clean   Delete the contents of output/ except .gitkeep.
'@
}

function Install-Sample {
    [void][IO.Directory]::CreateDirectory($sourceDir)
    $destination = Join-Path $sourceDir 'output.mp4'
    if ([IO.File]::Exists($destination) -and (Get-Item -LiteralPath $destination).Length -gt 0) {
        Write-Host "Already downloaded: $destination"
        return
    }
    if ([IO.Directory]::Exists($destination)) { throw "Expected a video file at $destination." }

    $url = 'https://dev.cdn.thesumm.it/assets/video/3c2bf9dc-85d3-566a-9016-e297c5747154/mp4/output.mp4'
    $download = Join-Path $sourceDir ('.download.' + [guid]::NewGuid())
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $download
        if ((Get-Item -LiteralPath $download -Force).Length -eq 0) { throw 'The downloaded video is empty.' }
        Move-Item -LiteralPath $download -Destination $destination -Force
        Write-Host "Downloaded $destination"
    } finally {
        [IO.File]::Delete($download)
    }
}

function Remove-OutputEntry ($entry) {
    if ($entry.PSIsContainer) {
        # A Windows junction can point outside the repository. Delete the link itself.
        if (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            foreach ($child in Get-ChildItem -LiteralPath $entry.FullName -Force) {
                Remove-OutputEntry $child
            }
        }
        [IO.Directory]::Delete($entry.FullName)
    } else {
        Remove-Item -LiteralPath $entry.FullName -Force
    }
}

function Clear-Output {
    if (-not (Test-Path -LiteralPath $outputDir)) { return }
    $directory = Get-Item -LiteralPath $outputDir -Force
    if (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Cannot clean $outputDir because it is not a regular directory."
    }
    foreach ($entry in Get-ChildItem -LiteralPath $outputDir -Force) {
        if ($entry.Name -ne '.gitkeep') { Remove-OutputEntry $entry }
    }
}

function Get-DeviceLabel ([string]$mode) {
    if ($mode -eq 'sw') {
        $label = 'CPU'
        $class = 'Win32_Processor'
    } else {
        $label = 'GPU (detected)'
        $class = 'Win32_VideoController'
    }
    try {
        $names = (Get-CimInstance -ClassName $class).Name -join ', '
    } catch {
        $names = ''
    }
    if (-not $names) { $names = 'unknown' }
    return ('{0}: {1}' -f $label, $names)
}

function Invoke-Encode ([int]$count, [string]$mode, [string]$video, [string]$outputRoot) {
    $directory = Join-Path $outputRoot "concurrency-$count-$mode"
    [void][IO.Directory]::CreateDirectory($directory)
    $filter = '[0:v][1:v]overlay=x=W-w-20:y=H-h-20'
    $encoder = @('-c:v', 'libx264', '-crf', '18')
    if ($mode -eq 'hw') {
        $filter += ',format=nv12'
        $encoder = @('-c:v', 'h264_mf', '-hw_encoding', '1', '-rate_control', 'quality', '-quality', '85')
    }

    $device = Get-DeviceLabel $mode
    $speeds = [ordered]@{ $device = 'Speed' }
    $memory = [ordered]@{ $device = 'memory (MiB)' }
    $jobs = [Collections.Generic.List[object]]::new()
    $results = [IO.StreamWriter]::new((Join-Path $directory 'results.log'), $false)
    $success = $true
    try {
        for ($i = 1; $i -le $count; $i++) {
            $file = Join-Path $directory "watermarked-job$i.mp4"
            $log = Join-Path $directory "encode-job$i.log"
            [IO.File]::WriteAllText($log, '')
            $arguments = @('-y', '-nostdin', '-loglevel', 'error', '-progress', $log,
                '-i', $video, '-i', $watermark, '-filter_complex', $filter) + $encoder + @('-c:a', 'copy', $file)
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = $ffmpeg
            $start.UseShellExecute = $false
            # .NET Framework (PowerShell 5.1) needs a command line. Windows file names
            # cannot contain double quotes, and every path here ends in a file name.
            $start.Arguments = ($arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
            Write-Host "Starting $file (progress in $log)"
            $jobs.Add([pscustomobject]@{
                Process = [Diagnostics.Process]::Start($start)
                File = $file
                Log = $log
                PeakBytes = 0L
            })
        }

        do {
            $running = $false
            foreach ($job in $jobs) {
                $process = $job.Process
                if ($process.HasExited) { continue }
                $running = $true
                try {
                    $process.Refresh()
                    $job.PeakBytes = [Math]::Max($job.PeakBytes, [long]$process.PeakWorkingSet64)
                } catch {
                    if (-not $process.HasExited) { throw }
                }
            }
            if ($running) { Start-Sleep -Milliseconds 100 }
        } while ($running)

        for ($i = 0; $i -lt $jobs.Count; $i++) {
            $job = $jobs[$i]
            $number = $i + 1
            $lastSpeed = Select-String -LiteralPath $job.Log -Pattern '^speed=\s*(\S+)' | Select-Object -Last 1
            $speed = if ($lastSpeed) { $lastSpeed.Matches[0].Groups[1].Value } else { 'N/A' }
            $mib = if ($job.PeakBytes) { ($job.PeakBytes / 1MB).ToString('F1', [cultureinfo]::InvariantCulture) } else { 'N/A' }
            [IO.File]::WriteAllText((Join-Path $directory "memory-job$number.log"), $mib)
            $code = $job.Process.ExitCode
            if ($code -ne 0) { $success = $false }
            $results.WriteLine("file=$($job.File) exit_code=$code speed=$speed peak_rss_mib=$mib")
            $speeds["Job $number"] = $speed
            $memory["Job $number"] = $mib
        }
        $rows = @([pscustomobject]$speeds, [pscustomobject]$memory)
        $table = ($rows | Format-Table -Property * -AutoSize | Out-String -Width 32767).Trim()
        $results.WriteLine($table)
        return [pscustomobject]@{ Table = $table; Success = $success }
    } finally {
        $results.Dispose()
        foreach ($job in $jobs) {
            try {
                if (-not $job.Process.HasExited) { $job.Process.Kill() }
                $job.Process.WaitForExit()
            } catch [InvalidOperationException] {
                # The process may have exited between HasExited and Kill.
            } finally {
                $job.Process.Dispose()
            }
        }
    }
}

function Invoke-Benchmark ([string]$video, [string]$outputRoot) {
    $reports = @()
    $success = $true
    foreach ($mode in 'sw', 'hw') {
        foreach ($count in 1, 2, 3) {
            $title = "$mode encoding, concurrency $count"
            Write-Host "Running $title"
            try {
                $result = Invoke-Encode $count $mode $video $outputRoot
                $table = $result.Table
                $passed = $result.Success
            } catch {
                $table = $_.Exception.Message
                $passed = $false
            }
            if (-not $passed) {
                $title += ' (failed)'
                $success = $false
            }
            $report = $title + [Environment]::NewLine + $table
            $reports += $report
            $report
        }
    }
    'All test results'
    $reports
    if (-not $success) { throw 'One or more benchmark configurations failed.' }
}

try {
    $command = [string]$args[0]
    if ($args.Count -eq 1) {
        switch ($command) {
            { $_ -in '--help', '-h' } { Show-Usage; exit 0 }
            'setup' { Install-Sample; exit 0 }
            'clean' { Clear-Output; exit 0 }
        }
    }
    $benchmark = $command -in 'test', 'fast'
    $count = 0
    $mode = if ($args.Count -eq 2) { $args[1] } else { 'sw' }
    if ($benchmark) {
        if ($args.Count -ne 1) { Show-Usage; exit 2 }
    } elseif ($args.Count -gt 2 -or $command -notmatch '^[1-9][0-9]*$' -or
        -not [int]::TryParse($command, [ref]$count) -or $mode -notin 'sw', 'hw') {
        Show-Usage; exit 2
    }
    $video = Get-ChildItem -LiteralPath $sourceDir -File -ErrorAction SilentlyContinue |
        Where-Object { -not $_.Name.StartsWith('.') } | Sort-Object Name | Select-Object -First 1
    if (-not $video) { throw 'Place an input video in source/ before running this script.' }
    if (-not [IO.File]::Exists($watermark)) { throw "Watermark image not found: $watermark" }
    $ffmpeg = (Get-Command ffmpeg -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    Write-Host "Using source file: $($video.FullName)"
    if ($command -eq 'fast') {
        $temporary = Join-Path $sourceDir ('.watermark-fast.' + [guid]::NewGuid())
        [void][IO.Directory]::CreateDirectory($temporary)
        try {
            $clip = Join-Path $temporary 'clip.mkv'
            & $ffmpeg -nostdin -v error -i $video.FullName -t 60 -map '0:v:0' -map '0:a?' -c copy $clip
            if ($LASTEXITCODE -ne 0) { throw 'FFmpeg could not create the one-minute test clip.' }
            Invoke-Benchmark $clip $temporary
        } finally {
            Remove-OutputEntry (Get-Item -LiteralPath $temporary -Force)
        }
    } elseif ($benchmark) {
        Invoke-Benchmark $video.FullName $outputDir
    } else {
        $result = Invoke-Encode $count $mode $video.FullName $outputDir
        $result.Table
        if (-not $result.Success) { exit 1 }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
