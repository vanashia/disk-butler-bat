#requires -version 2
param([switch]$LibraryMode)

$cleanerLibraryMode = [bool]$LibraryMode
$script:CleanerDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path
$scanScript = Join-Path $script:CleanerDirectory 'DiskButler-Scan.ps1'
if (-not [IO.File]::Exists($scanScript)) { throw ('缺少扫描器: ' + $scanScript) }
. $scanScript -LibraryMode

function Add-CleanLogLine {
    param($Lines, [string]$Text)
    if ($null -eq $Lines) { return }
    if ($null -ne $Lines.Writer) {
        $Lines.Writer.WriteLine($Text)
        $Lines.Writer.Flush()
    }
    elseif ($Lines -is [Collections.ArrayList]) { [void]$Lines.Add($Text) }
}

function Test-CleanCandidateRoot {
    param([string]$Path, [string[]]$AllowedPaths, $Environment, [Collections.ArrayList]$Errors)
    if ([string]::IsNullOrEmpty($Path) -or -not (Test-LocalFixedScanPath $Path)) {
        Add-ScanError $Errors ($Path + ': 不是本地固定磁盘路径，拒绝清理。')
        return $false
    }
    try { $normalized = [IO.Path]::GetFullPath($Path) }
    catch {
        Add-ScanError $Errors ($Path + ': 无法解析完整路径，拒绝清理。')
        return $false
    }
    if (-not (Test-NoReparsePathChain $normalized $Errors)) { return $false }
    $driveRoot = [IO.Path]::GetPathRoot($normalized)
    if ([string]::Equals($normalized.TrimEnd('\', '/'), $driveRoot.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        Add-ScanError $Errors ($normalized + ': 不能清理磁盘根目录。')
        return $false
    }
    $allowed = $false
    foreach ($allowedPath in @($AllowedPaths)) {
        try {
            if ([string]::Equals($normalized, [IO.Path]::GetFullPath([string]$allowedPath), [StringComparison]::OrdinalIgnoreCase)) {
                $allowed = $true
                break
            }
        }
        catch {
            Add-ScanError $Errors (([string]$allowedPath) + ': 白名单路径无法解析。')
        }
    }
    if (-not $allowed) {
        Add-ScanError $Errors ($normalized + ': 当前路径不在当场重建的清理白名单中。')
        return $false
    }
    if ($null -ne $Environment) {
        foreach ($rootValue in @($Environment.LocalAppData, $Environment.AppData, $Environment.UserProfile, $Environment.SystemRoot, $Environment.SystemDrive)) {
            if ([string]::IsNullOrEmpty([string]$rootValue)) { continue }
            try {
                $protectedRoot = [IO.Path]::GetFullPath([string]$rootValue)
                if ([string]::Equals($normalized.TrimEnd('\', '/'), $protectedRoot.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
                    Add-ScanError $Errors ($normalized + ': 不能清理环境根目录。')
                    return $false
                }
            }
            catch { }
        }
    }
    return $true
}

function Remove-CandidateContents {
    param([string]$Root)
    $errors = New-Object Collections.ArrayList
    $deletedBytes = [Int64]0
    $deletedFiles = 0
    $skipped = 0
    $directories = New-Object Collections.ArrayList
    if (-not [IO.Directory]::Exists($Root)) {
        return New-Object PSObject -Property @{ DeletedBytes = $deletedBytes; DeletedFiles = $deletedFiles; Skipped = $skipped; Errors = @() }
    }
    if (-not (Test-NoReparsePathChain $Root $errors)) {
        return New-Object PSObject -Property @{ DeletedBytes = $deletedBytes; DeletedFiles = $deletedFiles; Skipped = 1; Errors = @($errors.ToArray()) }
    }
    $stack = New-Object Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $current = [string]$stack.Pop()
        try {
            $currentInfo = New-Object IO.DirectoryInfo($current)
            if (($currentInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                $skipped++
                Add-ScanError $errors ($current + ': 检测到重解析点，已保留。')
                continue
            }
            foreach ($file in @($currentInfo.GetFiles())) {
                try {
                    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $skipped++
                        Add-ScanError $errors ($file.FullName + ': 重解析文件已保留。')
                        continue
                    }
                    $length = [Int64]$file.Length
                    $file.Delete()
                    $deletedBytes += $length
                    $deletedFiles++
                }
                catch {
                    $skipped++
                    Add-ScanError $errors ($file.FullName + ': 删除失败，已跳过：' + $_.Exception.Message)
                }
            }
            foreach ($directory in @($currentInfo.GetDirectories())) {
                try {
                    if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $skipped++
                        Add-ScanError $errors ($directory.FullName + ': 重解析目录已保留。')
                    }
                    else {
                        [void]$directories.Add($directory.FullName)
                        $stack.Push($directory.FullName)
                    }
                }
                catch {
                    $skipped++
                    Add-ScanError $errors ($directory.FullName + ': 无法验证目录，已跳过：' + $_.Exception.Message)
                }
            }
        }
        catch {
            $skipped++
            Add-ScanError $errors ($current + ': 无法读取，已跳过：' + $_.Exception.Message)
        }
    }
    for ($index = $directories.Count - 1; $index -ge 0; $index--) {
        $directoryPath = [string]$directories[$index]
        try {
            if ([IO.Directory]::Exists($directoryPath) -and
                ([IO.File]::GetAttributes($directoryPath) -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                (New-Object IO.DirectoryInfo($directoryPath)).Delete($false)
            }
        }
        catch {
            $skipped++
            Add-ScanError $errors ($directoryPath + ': 无法删除空子目录，已保留：' + $_.Exception.Message)
        }
    }
    New-Object PSObject -Property @{
        DeletedBytes = $deletedBytes; DeletedFiles = $deletedFiles
        Skipped = $skipped; Errors = @($errors.ToArray())
    }
}

function Open-DiskButlerCleanLog {
    param([string]$OutputDirectory)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $encoding = New-Object Text.UTF8Encoding($true)
    for ($attempt = 0; $attempt -lt 100; $attempt++) {
        $suffix = if ($attempt -eq 0) { '' } else { '-' + $attempt }
        $path = Join-ScanPath $OutputDirectory @(('DiskButler-Clean-' + $stamp + $suffix + '.txt'))
        $stream = $null
        $writer = $null
        $keepOpen = $false
        try {
            $stream = New-Object IO.FileStream -ArgumentList @($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            $writer = New-Object IO.StreamWriter -ArgumentList @($stream, $encoding)
            $audit = New-Object PSObject -Property @{ Path = $path; Stream = $stream; Writer = $writer }
            $keepOpen = $true
            return $audit
        }
        catch [IO.IOException] {
            if (-not [IO.File]::Exists($path)) { throw }
        }
        finally {
            if (-not $keepOpen) {
                if ($null -ne $writer) { $writer.Dispose() }
                elseif ($null -ne $stream) { $stream.Dispose() }
            }
        }
    }
    throw (New-Object IO.IOException('连续 100 个清理日志文件名均已存在。'))
}

function New-SystemCleanEncodedCommand {
    param($Selection, [Version]$OSVersion, [string]$ResultPath)
    $escapedResult = $ResultPath.Replace("'", "''")
    $cleanTemp = if ($Selection.CleanTemp) { '$true' } else { '$false' }
    $cleanUpdate = if ($Selection.CleanUpdateDownload) { '$true' } else { '$false' }
    $cleanComponents = if ($Selection.StartComponentCleanup -and $OSVersion -ge [Version]'6.3') { '$true' } else { '$false' }
    $openDiskCleanup = if ($Selection.OpenDiskCleanup) { '$true' } else { '$false' }
    $inner = @"
`$ErrorActionPreference='SilentlyContinue'
`$out=New-Object Collections.ArrayList
`$systemDir=[Environment]::SystemDirectory
`$pending=(Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($cleanTemp) { [void]`$out.Add('SYSTEM_TEMP=DELEGATED_TO_CLEANMGR') }
if ($cleanUpdate) {
    if (`$pending) { [void]`$out.Add('UPDATE_CACHE=SKIPPED_PENDING') }
    else { [void]`$out.Add('UPDATE_CACHE=DELEGATED_TO_CLEANMGR') }
}
if ($cleanComponents) { `$dismExit=-1; `$dism=@(); try { `$dism=@(& ([IO.Path]::Combine(`$systemDir,'dism.exe')) /Online /Cleanup-Image /StartComponentCleanup 2>&1); if (`$null -ne `$LASTEXITCODE) { `$dismExit=[int]`$LASTEXITCODE } } catch { `$dism=@(`$_.Exception.Message) }; [void]`$out.Add(('COMPONENT_CLEANUP_EXIT=' + `$dismExit)); foreach (`$line in @(`$dism)) { [void]`$out.Add(('DISM:' + [string]`$line)) } }
if ($openDiskCleanup -or $cleanTemp -or ($cleanUpdate -and -not `$pending)) { try { Start-Process -FilePath ([IO.Path]::Combine(`$systemDir,'cleanmgr.exe')); [void]`$out.Add('DISK_CLEANUP=OPENED') } catch { [void]`$out.Add(('DISK_CLEANUP=FAILED:' + `$_.Exception.Message)) } }
`$stream=New-Object IO.FileStream -ArgumentList @('$escapedResult',[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
`$writer=New-Object IO.StreamWriter -ArgumentList @(`$stream,(New-Object Text.UTF8Encoding(`$true)))
try { foreach (`$line in @(`$out.ToArray())) { `$writer.WriteLine([string]`$line) }; `$writer.Flush() } finally { `$writer.Dispose() }
"@
    ConvertTo-UnicodeBase64 $inner
}

function Test-UacCancellationException {
    param($Exception)
    $current = $Exception
    while ($null -ne $current) {
        try { if ([int]$current.NativeErrorCode -eq 1223) { return $true } } catch { }
        try { if (([int64]$current.HResult -band 65535) -eq 1223) { return $true } } catch { }
        $current = $current.InnerException
    }
    return $false
}

function Get-SystemCleanResultStatus {
    param($Selection, [Version]$OSVersion, [string[]]$Lines)
    $partialFailure = @($Lines | Where-Object { $_ -match 'FAILED:' -or $_ -match '_EXIT=(-?[1-9][0-9]*)$' }).Count -gt 0
    $expectedMarkers = 0
    if ($Selection.CleanTemp) { $expectedMarkers++ }
    if ($Selection.CleanUpdateDownload) { $expectedMarkers++ }
    if ($Selection.StartComponentCleanup -and $OSVersion -ge [Version]'6.3') { $expectedMarkers++ }
    $updateWasSkipped = @($Lines | Where-Object { $_ -eq 'UPDATE_CACHE=SKIPPED_PENDING' }).Count -gt 0
    if ($Selection.OpenDiskCleanup -or $Selection.CleanTemp -or ($Selection.CleanUpdateDownload -and -not $updateWasSkipped)) { $expectedMarkers++ }
    $actualMarkers = @($Lines | Where-Object { $_ -match '^(SYSTEM_TEMP=DELEGATED_TO_CLEANMGR|UPDATE_CACHE=(DELEGATED_TO_CLEANMGR|SKIPPED_PENDING)|COMPONENT_CLEANUP_EXIT=-?[0-9]+|DISK_CLEANUP=(OPENED|FAILED:.*))$' }).Count
    if ($actualMarkers -ne $expectedMarkers) { $partialFailure = $true }
    if ($partialFailure) { return 'PartialFailure' }
    return 'Completed'
}

function Invoke-SystemCleanSelection {
    param($Selection, [Version]$OSVersion)
    $nothingSelected = -not $Selection.CleanTemp -and -not $Selection.CleanUpdateDownload -and -not $Selection.StartComponentCleanup -and -not $Selection.OpenDiskCleanup
    if ($nothingSelected) { return New-Object PSObject -Property @{ Status = 'Skipped'; Lines = @(); Errors = @() } }
    $validationErrors = New-Object Collections.ArrayList
    $tempRoot = [IO.Path]::GetTempPath()
    if (-not (Test-LocalFixedScanPath $tempRoot) -or -not (Test-NoReparsePathChain $tempRoot $validationErrors)) {
        return New-Object PSObject -Property @{ Status = 'Failed'; Lines = @(); Errors = @('系统清理结果目录未通过安全验证。') }
    }
    $resultPath = Join-ScanPath $tempRoot @(('DiskButler-SystemClean-' + [Guid]::NewGuid().ToString('N') + '.txt'))
    try {
        $encoded = New-SystemCleanEncodedCommand $Selection $OSVersion $resultPath
        $powerShellPath = Join-ScanPath $PSHOME @('powershell.exe')
        $process = Start-Process -Verb RunAs -Wait -PassThru -FilePath $powerShellPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
        if ($process.ExitCode -ne 0) {
            return New-Object PSObject -Property @{ Status = 'Failed'; Lines = @(); Errors = @(('系统清理退出码: ' + $process.ExitCode)) }
        }
        if (-not [IO.File]::Exists($resultPath)) {
            return New-Object PSObject -Property @{ Status = 'Failed'; Lines = @(); Errors = @('管理员进程没有生成清理结果。') }
        }
        $lines = @([IO.File]::ReadAllLines($resultPath, [Text.Encoding]::UTF8))
        $status = Get-SystemCleanResultStatus $Selection $OSVersion $lines
        return New-Object PSObject -Property @{ Status = $status; Lines = $lines; Errors = @() }
    }
    catch {
        $status = if (Test-UacCancellationException $_.Exception) { 'Cancelled' } else { 'Failed' }
        return New-Object PSObject -Property @{ Status = $status; Lines = @(); Errors = @($_.Exception.Message) }
    }
    finally {
        try { if ([IO.File]::Exists($resultPath)) { [IO.File]::Delete($resultPath) } } catch { }
    }
}

function Select-DiskButlerCleanMode {
    param($Results, [string[]]$SystemIds, [scriptblock]$ReadMode, [bool]$ProductionRun)
    $safeBytes = [Int64]0
    $safeFiles = 0
    $safeCount = 0
    foreach ($item in @($Results)) {
        if ($item.Level -eq '可以删除' -and -not ($SystemIds -contains $item.Id)) {
            $safeBytes += [Int64]$item.Bytes
            $safeFiles += [int]$item.Files
            $safeCount++
        }
    }

    Write-Host ''
    Write-Host ('可以删除的普通缓存：' + $safeCount + ' 项，约 ' + (Format-ByteSize $safeBytes) + '，' + $safeFiles + ' 个文件。')
    Write-Host '[A] 一键确认这些安全项'
    Write-Host '[I] 保持逐项询问'
    Write-Host '[Q] 退出'
    if ($null -ne $ReadMode) { $answer = & $ReadMode }
    elseif ($ProductionRun) { $answer = Read-Host '请选择（默认 I）' }
    else { $answer = '' }

    $decision = ([string]$answer).Trim().ToUpperInvariant()
    if ($decision -eq 'A') { return 'BatchSafe' }
    if ($decision -eq 'Q') { return 'Quit' }
    return 'Interactive'
}

function Invoke-DiskButlerClean {
    param([string]$OutputDirectory, $Environment, [scriptblock]$ReadChoice, [scriptblock]$ReadMode)
    Write-Host 'DiskButler 逐项清理'
    Write-Host '警告：确认删除的内容将被永久删除，不进入回收站。默认选择是跳过。'
    Write-Host '建议先关闭浏览器、开发工具及其他相关软件。'

    $outputErrors = New-Object Collections.ArrayList
    if (-not [IO.Directory]::Exists($OutputDirectory) -or
        -not (Test-LocalFixedScanPath $OutputDirectory) -or
        -not (Test-NoReparsePathChain $OutputDirectory $outputErrors)) {
        Write-Host '拒绝开始清理：日志目录未通过本地固定磁盘和重解析点验证。'
        return 1
    }

    try { $logs = Open-DiskButlerCleanLog $OutputDirectory }
    catch {
        Write-Host ('拒绝开始清理：无法预先创建审计日志：' + $_.Exception.Message)
        return 1
    }
    try {
    Add-CleanLogLine $logs 'DiskButler 逐项清理日志'
    Add-CleanLogLine $logs ('生成时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    Add-CleanLogLine $logs '警告：本次确认清理的内容为永久删除，不进入回收站。'

    $productionRun = ($null -eq $Environment)
    $discovery = Get-DiskButlerCandidates $Environment
    $scan = Get-DiskButlerScan $discovery.Candidates
    $allowedPaths = @($discovery.Candidates | ForEach-Object { $_.Paths })
    foreach ($errorText in @($discovery.Errors) + @($scan.Errors)) { Add-CleanLogLine $logs ('扫描提示: ' + [string]$errorText) }
    $systemIds = @('system-temp', 'windows-update-download', 'windows-old')
    $mode = Select-DiskButlerCleanMode $scan.Results $systemIds $ReadMode $productionRun
    if ($mode -eq 'BatchSafe') { Add-CleanLogLine $logs '启动模式: 一键安全模式' }
    elseif ($mode -eq 'Quit') { Add-CleanLogLine $logs '启动模式: 退出' }
    else { Add-CleanLogLine $logs '启动模式: 逐项询问' }
    if ($mode -eq 'Quit') {
        Add-CleanLogLine $logs '结束: 用户在模式选择时选择 Q，未执行清理。'
        Write-Host ('清理日志已保存: ' + $logs.Path)
        return 0
    }

    $quitRequested = $false
    foreach ($item in @($scan.Results)) {
        if ($systemIds -contains $item.Id) {
            Add-CleanLogLine $logs ('系统项稍后处理: ' + $item.Name + ' | ' + $item.Path)
            continue
        }
        Write-Host ''
        Write-Host ('[' + $item.Level + '] ' + $item.Name)
        Write-Host ('路径: ' + $item.Path)
        Write-Host ('大小: ' + (Format-ByteSize ([Int64]$item.Bytes)) + '；文件数: ' + $item.Files)
        Write-Host ('影响: ' + $item.Impact)
        $batchConfirmed = $mode -eq 'BatchSafe' -and $item.Level -eq '可以删除' -and -not ($systemIds -contains $item.Id)
        if ($batchConfirmed) {
            $rawDecision = 'A'
            $decision = 'Y'
            Add-CleanLogLine $logs ('确认来源: 一键安全模式 | ' + $item.Path)
        }
        else {
            if ($null -eq $ReadChoice) { $answer = Read-Host '[Y] 删除 / [N] 跳过 / [Q] 结束（默认 N）' }
            else { $answer = & $ReadChoice $item }
            $rawDecision = [string]$answer
            $decision = $rawDecision.Trim().ToUpperInvariant()
            $validChoices = @('Y', 'N', 'Q')
            if (-not ($validChoices -contains $decision)) { $decision = 'N' }
        }
        if ($decision -eq 'Q') {
            Add-CleanLogLine $logs ('结束: 用户在 ' + $item.Path + ' 选择 Q。')
            $quitRequested = $true
            break
        }
        if ($decision -ne 'Y') {
            Add-CleanLogLine $logs ('跳过: ' + $item.Path + ' | 原始输入=' + $(if ([string]::IsNullOrEmpty($rawDecision)) { '(空)' } else { $rawDecision }))
            continue
        }
        $validationErrors = New-Object Collections.ArrayList
        if (-not (Test-CleanCandidateRoot $item.Path $allowedPaths $Environment $validationErrors)) {
            Add-CleanLogLine $logs ('拒绝: ' + $item.Path)
            foreach ($validationError in @($validationErrors.ToArray())) { Add-CleanLogLine $logs ('  ' + $validationError) }
            continue
        }
        Add-CleanLogLine $logs ('已确认: ' + $item.Path)
        Add-CleanLogLine $logs ('  清理前: ' + (Format-ByteSize ([Int64]$item.Bytes)) + '，' + $item.Files + ' 个文件。')
        $cleaned = Remove-CandidateContents $item.Path
        Add-CleanLogLine $logs ('  已删除: ' + (Format-ByteSize ([Int64]$cleaned.DeletedBytes)) + '，' + $cleaned.DeletedFiles + ' 个文件；跳过 ' + $cleaned.Skipped + ' 项。')
        foreach ($cleanError in @($cleaned.Errors)) { Add-CleanLogLine $logs ('  错误: ' + [string]$cleanError) }
        $remaining = Measure-ScanPath $item.Path
        Add-CleanLogLine $logs ('  清理后剩余: ' + (Format-ByteSize ([Int64]$remaining.Bytes)) + '，' + $remaining.Files + ' 个文件。')
        foreach ($remainingError in @($remaining.Errors)) { Add-CleanLogLine $logs ('  复测提示: ' + [string]$remainingError) }
    }

    if ($productionRun -and -not $quitRequested) {
        $osVersion = [Environment]::OSVersion.Version
        $plan = Get-SystemScanPlan $osVersion
        $selection = New-Object PSObject -Property @{
            CleanTemp = $false; CleanUpdateDownload = $false
            StartComponentCleanup = $false; OpenDiskCleanup = $false
        }
        $systemQuestions = New-Object Collections.ArrayList
        [void]$systemQuestions.Add((New-Object PSObject -Property @{ Property = 'CleanTemp'; Name = 'Windows 系统临时文件'; Impact = '选择后打开 Windows 官方磁盘清理界面，由你二次勾选。' }))
        [void]$systemQuestions.Add((New-Object PSObject -Property @{ Property = 'CleanUpdateDownload'; Name = 'Windows 更新下载缓存'; Impact = '选择后打开官方磁盘清理；若有等待重启更新，脚本会明确警告跳过此项。' }))
        if ($plan.AnalyzeComponentStore) { [void]$systemQuestions.Add((New-Object PSObject -Property @{ Property = 'StartComponentCleanup'; Name = 'WinSxS 官方组件清理'; Impact = '运行 DISM /StartComponentCleanup，不直接删除 WinSxS 文件。' })) }
        $trustedWindowsRoot = [IO.Directory]::GetParent([Environment]::SystemDirectory).FullName
        if ([IO.Directory]::Exists((Join-ScanPath ([IO.Path]::GetPathRoot($trustedWindowsRoot)) @('Windows.old'))) -or $plan.DeliveryOptimizationApplies) {
            [void]$systemQuestions.Add((New-Object PSObject -Property @{ Property = 'OpenDiskCleanup'; Name = 'Windows.old / Delivery Optimization'; Impact = '只打开 Windows 官方磁盘清理界面，由你在界面中二次选择。' }))
        }
        $systemQuit = $false
        foreach ($question in @($systemQuestions.ToArray())) {
            Write-Host ''
            Write-Host ('[系统管理员项] ' + $question.Name)
            Write-Host ('影响: ' + $question.Impact)
            $answer = Read-Host '[Y] 选择 / [N] 跳过 / [Q] 结束（默认 N）'
            $decision = ([string]$answer).Trim().ToUpperInvariant()
            if ($decision -eq 'Q') { Add-CleanLogLine $logs ('系统项结束: ' + $question.Name); $systemQuit = $true; break }
            if ($decision -eq 'Y') {
                if ($question.Property -eq 'CleanTemp') { $selection.CleanTemp = $true }
                elseif ($question.Property -eq 'CleanUpdateDownload') { $selection.CleanUpdateDownload = $true }
                elseif ($question.Property -eq 'StartComponentCleanup') { $selection.StartComponentCleanup = $true }
                elseif ($question.Property -eq 'OpenDiskCleanup') { $selection.OpenDiskCleanup = $true }
                Add-CleanLogLine $logs ('系统项已选择: ' + $question.Name)
            }
            else { Add-CleanLogLine $logs ('系统项跳过: ' + $question.Name) }
        }
        if ($systemQuit) {
            $systemResult = New-Object PSObject -Property @{ Status = 'CancelledBeforeUac'; Lines = @(); Errors = @() }
        }
        else { $systemResult = Invoke-SystemCleanSelection $selection $osVersion }
        Add-CleanLogLine $logs ('系统清理状态: ' + $systemResult.Status)
        foreach ($systemLine in @($systemResult.Lines)) { Add-CleanLogLine $logs ('  ' + [string]$systemLine) }
        foreach ($systemError in @($systemResult.Errors)) { Add-CleanLogLine $logs ('  错误: ' + [string]$systemError) }
    }

        $logs.Writer.Flush()
        Write-Host ('清理日志已保存: ' + $logs.Path)
        return 0
    }
    catch {
        Write-Host ('无法写入清理日志: ' + $_.Exception.Message)
        return 1
    }
    finally {
        if ($null -ne $logs.Writer) {
            try { $logs.Writer.Dispose() }
            catch { try { if ($null -ne $logs.Stream) { $logs.Stream.Dispose() } } catch { } }
        }
        elseif ($null -ne $logs.Stream) { try { $logs.Stream.Dispose() } catch { } }
    }
}

if (-not $cleanerLibraryMode) {
    $exitCode = Invoke-DiskButlerClean $script:CleanerDirectory
    exit $exitCode
}
