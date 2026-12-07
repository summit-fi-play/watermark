#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$sourceDir = Join-Path $PSScriptRoot 'source'
$outputDir = Join-Path $PSScriptRoot 'output'
$watermark = Join-Path $PSScriptRoot 'watermark.png'

function Show-Usage {
    @'
Usage: .\watermark.ps1 <positive-job-count> [sw|hw|hwo]
       .\watermark.ps1 setup
       .\watermark.ps1 test [mode ...]
       .\watermark.ps1 fast
       .\watermark.ps1 clean
       .\watermark.ps1 --help

setup   Download the sample to source/output.mp4, or reuse an existing download.
sw      Encode with libx264 (default). Each job processes the same source video.
hw      Use the Windows Media Foundation H.264 hardware encoder.
hwo     Composite and encode on a supported AMD Radeon or NVIDIA GPU.
test    Run 1, 2, and 3 concurrent jobs in software, then in hardware.
        Pass modes to benchmark them in order, e.g. test hw hwo.
fast    Compare sw, hw, and hwo on the first minute at 1, 2, and 3 concurrent
        jobs. Print all nine reports and remove temporary files.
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

function Find-HardwareOverlay {
    try {
        $adapters = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop |
            Where-Object { -not $_.ConfigManagerErrorCode })
    } catch {
        throw "hwo could not query Windows video controllers: $($_.Exception.Message)"
    }
    $radeon = @($adapters | Where-Object { $_.PNPDeviceID -match '^PCI\\VEN_1002&' })
    $nvidia = @($adapters | Where-Object { $_.PNPDeviceID -match '^PCI\\VEN_10DE&' })
    if (-not ($radeon.Count + $nvidia.Count)) {
        throw 'hwo requires an enabled AMD Radeon or NVIDIA PCI graphics adapter.'
    }

    $logo = '[1:v]format=rgba,pad=ceil(iw/2)*2:ceil(ih/2)*2:0:0:color=black@0'
    $errors = @()
    foreach ($api in 'vaapi', 'cuda') {
        if ($api -eq 'vaapi') {
            if (-not $radeon.Count) { continue }
            $remainingRadeons = $radeon.Count
            $filter = "[0:v]format=nv12,hwupload[main];$logo,format=gbrap,premultiply=inplace=1,format=bgra,hwupload[logo];"
            $encoder = @('-c:v', 'h264_vaapi', '-rc_mode', 'CQP', '-global_quality', '18')
        } else {
            if (-not $nvidia.Count) { continue }
            $filter = "[0:v]format=yuv420p,hwupload[main];$logo,format=yuva420p,hwupload[logo];"
            $encoder = @('-c:v', 'h264_nvenc', '-rc', 'constqp', '-qp', '18')
        }
        $overlay = "overlay_$api"
        $filter += "[main][logo]${overlay}=x=W-w-20:y=H-h-20"
        # Walk DXGI ordinals until FFmpeg reports no adapter. CIM uses a different order.
        # CUDA uses its own NVIDIA-only device ordinals.
        for ($index = 0; $api -eq 'vaapi' -or $index -lt $nvidia.Count; $index++) {
            $deviceArgs = @('-init_hw_device', "${api}=gpu:$index", '-filter_hw_device', 'gpu')
            $probeArgs = @('-hide_banner', '-loglevel', 'info', '-nostdin') + $deviceArgs +
                @('-f', 'lavfi', '-i', 'color=s=320x240', '-f', 'lavfi', '-i', 'color=c=white@0.5:s=32x32,format=rgba',
                  '-filter_complex', $filter, '-frames:v', '1') + $encoder + @('-f', 'null', '-')
            # PowerShell 5.1 represents native stderr as errors when it is redirected.
            $ErrorActionPreference = 'Continue'
            $probe = (& $ffmpeg @probeArgs 2>&1 | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
            $code = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
            $detail = ($probe -split '\r?\n' | Select-Object -Last 3) -join ' '
            if ($api -eq 'vaapi') {
                if ($probe -notmatch 'Using device ([0-9a-f]{4}):[0-9a-f]{4} \((.+)\) - LUID') {
                    $errors += "Could not find a working Radeon DXGI adapter for overlay_vaapi + h264_vaapi. Check the Win32 VA-API driver and FFmpeg build. $detail"
                    break
                }
                if ($Matches[1] -ne '1002') { continue }
                $model = $Matches[2]
            } else {
                $model = "NVIDIA CUDA device $index"
                if ($nvidia.Count -eq 1 -and $nvidia[0].Name) { $model = $nvidia[0].Name }
            }
            if ($code -eq 0) {
                return [pscustomobject]@{
                    Label = "GPU: $model ($overlay + $($encoder[1]))"
                    Description = "hwo: $model ($api device $index), $overlay + $($encoder[1])"
                    DeviceArgs = $deviceArgs
                    Filter = $filter
                    Encoder = $encoder
                }
            }
            $errors += "$model failed the $overlay + $($encoder[1]) probe. $detail"
            if ($api -eq 'vaapi') {
                $remainingRadeons--
                if (-not $remainingRadeons) { break }
            }
        }
    }
    throw "No supported hardware overlay pipeline passed its FFmpeg test. $($errors -join ' ')"
}

function Invoke-Encode ([int]$count, [string]$mode, [string]$video, [string]$outputRoot) {
    if ($mode -eq 'hwo' -and $overlayError) { throw $overlayError }
    $directory = Join-Path $outputRoot "concurrency-$count-$mode"
    [void][IO.Directory]::CreateDirectory($directory)
    $filter = '[0:v][1:v]overlay=x=W-w-20:y=H-h-20'
    $deviceArgs = @()
    $encoder = @('-c:v', 'libx264', '-crf', '18')
    if ($mode -eq 'hw') {
        $filter += ',format=nv12'
        $encoder = @('-c:v', 'h264_mf', '-hw_encoding', '1', '-rate_control', 'quality', '-quality', '85')
    } elseif ($mode -eq 'hwo') {
        $deviceArgs = $hardwareOverlay.DeviceArgs
        $filter = $hardwareOverlay.Filter
        $encoder = $hardwareOverlay.Encoder
    }

    $device = if ($mode -eq 'hwo') { $hardwareOverlay.Label } else { Get-DeviceLabel $mode }
    $speeds = [ordered]@{ $device = 'Speed' }
    $memory = [ordered]@{ $device = 'memory (MiB)' }
    $jobs = [Collections.Generic.List[object]]::new()
    $results = [IO.StreamWriter]::new((Join-Path $directory 'results.log'), $false)
    $success = $true
    try {
        if ($mode -eq 'hwo') {
            Write-Host $hardwareOverlay.Description
            $results.WriteLine($hardwareOverlay.Description)
        }
        for ($i = 1; $i -le $count; $i++) {
            $file = Join-Path $directory "watermarked-job$i.mp4"
            $log = Join-Path $directory "encode-job$i.log"
            [IO.File]::WriteAllText($log, '')
            $arguments = $deviceArgs + @('-y', '-nostdin', '-loglevel', 'error', '-progress', $log,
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

function Invoke-Benchmark ([string]$video, [string]$outputRoot, [string[]]$modes) {
    $reports = @()
    $success = $true
    foreach ($mode in $modes) {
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
    $validModes = 'sw', 'hw', 'hwo'
    $count = 0
    if ($command -eq 'fast') {
        if ($args.Count -ne 1) { Show-Usage; exit 2 }
        $modes = $validModes
    } elseif ($command -eq 'test') {
        $modes = if ($args.Count -gt 1) { $args[1..($args.Count - 1)] } else { 'sw', 'hw' }
        foreach ($selected in $modes) {
            if ($selected -notin $validModes) { Show-Usage; exit 2 }
        }
    } else {
        $mode = if ($args.Count -eq 2) { $args[1] } else { 'sw' }
        if ($args.Count -gt 2 -or $command -notmatch '^[1-9][0-9]*$' -or
            -not [int]::TryParse($command, [ref]$count) -or $mode -notin $validModes) {
            Show-Usage; exit 2
        }
    }
    $video = Get-ChildItem -LiteralPath $sourceDir -File -ErrorAction SilentlyContinue |
        Where-Object { -not $_.Name.StartsWith('.') } | Sort-Object Name | Select-Object -First 1
    if (-not $video) { throw 'Place an input video in source/ before running this script.' }
    if (-not [IO.File]::Exists($watermark)) { throw "Watermark image not found: $watermark" }
    $ffmpeg = (Get-Command ffmpeg -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    if (($benchmark -and $modes -contains 'hwo') -or (-not $benchmark -and $mode -eq 'hwo')) {
        $overlayError = $null
        try {
            $hardwareOverlay = Find-HardwareOverlay
        } catch {
            $overlayError = $_.Exception.Message
            if (-not $benchmark) { throw }
        }
    }
    Write-Host "Using source file: $($video.FullName)"
    if ($command -eq 'fast') {
        $temporary = Join-Path $sourceDir ('.watermark-fast.' + [guid]::NewGuid())
        [void][IO.Directory]::CreateDirectory($temporary)
        try {
            $clip = Join-Path $temporary 'clip.mkv'
            & $ffmpeg -nostdin -v error -i $video.FullName -t 60 -map '0:v:0' -map '0:a?' -c copy $clip
            if ($LASTEXITCODE -ne 0) { throw 'FFmpeg could not create the one-minute test clip.' }
            Invoke-Benchmark $clip $temporary $modes
        } finally {
            Remove-OutputEntry (Get-Item -LiteralPath $temporary -Force)
        }
    } elseif ($benchmark) {
        Invoke-Benchmark $video.FullName $outputDir $modes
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
