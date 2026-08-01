#requires -version 2
param([switch]$LibraryMode)

$script:ScriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path

function Join-ScanPath {
    param([string]$Base, [string[]]$Segments)
    if ([string]::IsNullOrEmpty($Base)) { return $null }
    $result = $Base
    foreach ($segment in $Segments) {
        $result = [IO.Path]::Combine($result, $segment)
    }
    $result
}

function New-ScanCandidate {
    param($Id, $Name, $Level, $Purpose, $Impact, $Paths)
    New-Object PSObject -Property @{
        Id = $Id
        Name = $Name
        Level = $Level
        Purpose = $Purpose
        Impact = $Impact
        Paths = @($Paths)
    }
}

function Add-ScanError {
    param([Collections.ArrayList]$Errors, [string]$Message)
    if ($null -ne $Errors -and -not [string]::IsNullOrEmpty($Message)) {
        [void]$Errors.Add($Message)
    }
}

function Test-NoReparsePathChain {
    param([string]$Path, [Collections.ArrayList]$Errors)
    if (-not (Test-LocalFixedScanPath $Path)) { return $false }
    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $root = [IO.Path]::GetPathRoot($fullPath)
        $current = $root
        $locations = New-Object Collections.ArrayList
        [void]$locations.Add($root)
        $relative = $fullPath.Substring($root.Length)
        foreach ($segment in @($relative -split '[\\/]')) {
            if ([string]::IsNullOrEmpty($segment)) { continue }
            $current = [IO.Path]::Combine($current, $segment)
            [void]$locations.Add($current)
        }
        foreach ($location in @($locations.ToArray())) {
            try {
                $attributes = [IO.File]::GetAttributes([string]$location)
                if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    Add-ScanError $Errors (([string]$location) + ': 检测到重解析点，已跳过以避免跨目录、跨磁盘或网络访问。')
                    return $false
                }
            }
            catch [IO.FileNotFoundException] { return $true }
            catch [IO.DirectoryNotFoundException] { return $true }
            catch {
                Add-ScanError $Errors (([string]$location) + ': 无法验证路径安全性：' + $_.Exception.Message)
                return $false
            }
        }
        return $true
    }
    catch {
        Add-ScanError $Errors ($Path + ': 无法解析路径：' + $_.Exception.Message)
        return $false
    }
}

function Resolve-LocalScanRoot {
    param([string]$Path, [string]$Label, [Collections.ArrayList]$Errors)
    if ([string]::IsNullOrEmpty($Path)) {
        Add-ScanError $Errors ($Label + ': 环境变量为空，该区域未扫描。')
        return $null
    }
    if (-not (Test-LocalFixedScanPath $Path)) {
        Add-ScanError $Errors ($Label + ': ' + $Path + ' 不是本地固定磁盘路径，已跳过。')
        return $null
    }
    if (-not (Test-NoReparsePathChain $Path $Errors)) { return $null }
    try { return [IO.Path]::GetFullPath($Path) }
    catch {
        Add-ScanError $Errors ($Label + ': 无法解析路径：' + $_.Exception.Message)
        return $null
    }
}

function Get-ChildScanDirectories {
    param([string]$Path, [Collections.ArrayList]$Errors)
    if ([string]::IsNullOrEmpty($Path)) { return @() }
    if (-not (Test-NoReparsePathChain $Path $Errors)) { return @() }
    if (-not [IO.Directory]::Exists($Path)) { return @() }
    try {
        $safe = New-Object Collections.ArrayList
        foreach ($directory in @((New-Object IO.DirectoryInfo($Path)).GetDirectories())) {
            try {
                if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    Add-ScanError $Errors ($directory.FullName + ': 检测到重解析点，候选发现未进入此目录。')
                }
                else {
                    [void]$safe.Add($directory)
                }
            }
            catch {
                Add-ScanError $Errors ($directory.FullName + ': 无法验证目录属性：' + $_.Exception.Message)
            }
        }
        @($safe.ToArray())
    }
    catch {
        Add-ScanError $Errors ($Path + ': 无法枚举子目录：' + $_.Exception.Message)
        @()
    }
}

function Test-ScanDirectory {
    param([string]$Path, [Collections.ArrayList]$Errors)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    if (-not (Test-NoReparsePathChain $Path $Errors)) { return $false }
    if (-not [IO.Directory]::Exists($Path)) { return $false }
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        return (($attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)
    }
    catch {
        return $false
    }
}

function Test-LocalFixedScanPath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    if ($Path.StartsWith('\\') -or $Path.StartsWith('//')) { return $false }
    try {
        $root = [IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrEmpty($root)) { return $false }
        $drive = New-Object IO.DriveInfo($root)
        return ($drive.DriveType -eq [IO.DriveType]::Fixed)
    }
    catch {
        return $false
    }
}

function Add-ChromiumCachePaths {
    param([Collections.ArrayList]$Target, [string]$Base, [Collections.ArrayList]$Errors, [switch]$RequireFingerprint)
    if (-not (Test-ScanDirectory $Base $Errors)) { return }
    $cache = Join-ScanPath $Base @('Cache')
    $codeCache = Join-ScanPath $Base @('Code Cache')
    $gpuCache = Join-ScanPath $Base @('GPUCache')
    $cacheExists = Test-ScanDirectory $cache $Errors
    $codeCacheExists = Test-ScanDirectory $codeCache $Errors
    $gpuCacheExists = Test-ScanDirectory $gpuCache $Errors
    if ($RequireFingerprint -and
        (-not $cacheExists -or (-not $codeCacheExists -and -not $gpuCacheExists))) {
        return
    }
    foreach ($name in @('Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'ShaderCache')) {
        $path = Join-ScanPath $Base @($name)
        $exists = $false
        if ($name -eq 'Cache') { $exists = $cacheExists }
        elseif ($name -eq 'Code Cache') { $exists = $codeCacheExists }
        elseif ($name -eq 'GPUCache') { $exists = $gpuCacheExists }
        else { $exists = Test-ScanDirectory $path $Errors }
        if ($exists) { [void]$Target.Add($path) }
    }
}

function Get-ChromiumProfileDirectories {
    param([string]$UserDataRoot, [Collections.ArrayList]$Errors)
    $profiles = New-Object Collections.ArrayList
    foreach ($directory in @(Get-ChildScanDirectories $UserDataRoot $Errors)) {
        if ($directory.Name -eq 'Default' -or
            $directory.Name -eq 'Guest Profile' -or
            $directory.Name -match '^Profile [0-9]+$') {
            [void]$profiles.Add($directory.FullName)
        }
    }
    @($profiles.ToArray())
}

function Get-SystemScanPlan {
    param([Version]$OSVersion)
    if ($null -eq $OSVersion) { $OSVersion = [Environment]::OSVersion.Version }
    New-Object PSObject -Property @{
        AnalyzeComponentStore = ($OSVersion -ge [Version]'6.3')
        DeliveryOptimizationApplies = ($OSVersion -ge [Version]'10.0')
    }
}

function Get-WpsInstalledVersions {
    $versions = New-Object Collections.ArrayList
    foreach ($root in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )) {
        try {
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction Stop)) {
                try {
                    $name = [string]$key.GetValue('DisplayName', '')
                    $version = [string]$key.GetValue('DisplayVersion', '')
                    if ($name -match 'WPS Office' -and -not [string]::IsNullOrEmpty($version)) {
                        $normalized = $version.Trim()
                        if (-not @($versions.ToArray() | Where-Object { $_ -eq $normalized }).Count) {
                            [void]$versions.Add($normalized)
                        }
                    }
                }
                catch { }
            }
        }
        catch { }
    }
    @($versions.ToArray())
}

function Get-WpsStaleVersionPaths {
    param([string]$WpsRoot, [string[]]$InstalledVersions)
    $installed = @($InstalledVersions | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
    if ($installed.Count -ne 1 -or -not [IO.Directory]::Exists($WpsRoot)) { return @() }
    $currentName = ([string]$installed[0]).Trim()
    $currentPath = Join-ScanPath $WpsRoot @($currentName)
    if (-not [IO.Directory]::Exists($currentPath)) { return @() }
    $errors = New-Object Collections.ArrayList
    $stale = New-Object Collections.ArrayList
    foreach ($directory in @(Get-ChildScanDirectories $WpsRoot $errors)) {
        if ($directory.Name -ne $currentName -and $directory.Name -match '^[0-9]+(\.[0-9]+){2,}$') {
            [void]$stale.Add($directory.FullName)
        }
    }
    @($stale.ToArray() | Sort-Object)
}

function ConvertTo-UnicodeBase64 {
    param([string]$Text)
    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Text))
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

function Invoke-ElevatedSystemAnalysis {
    param([Version]$OSVersion)
    $plan = Get-SystemScanPlan $OSVersion
    $errors = New-Object Collections.ArrayList
    $result = New-Object PSObject -Property @{
        Status = 'Unavailable'; TempBytes = [Int64]0; UpdateBytes = [Int64]0
        WindowsOldBytes = [Int64]0; UpdatePending = $false
        AnalyzeComponentStore = [bool]$plan.AnalyzeComponentStore
        DismExitCode = $null; DismLines = @(); Errors = @()
    }
    $tempRoot = [IO.Path]::GetTempPath()
    if (-not (Test-LocalFixedScanPath $tempRoot) -or -not (Test-NoReparsePathChain $tempRoot $errors)) {
        $result.Errors = @('系统分析结果目录未通过本地固定磁盘和重解析点验证。')
        return $result
    }
    $resultPath = Join-ScanPath $tempRoot @(('DiskButler-SystemAnalyze-' + [Guid]::NewGuid().ToString('N') + '.txt'))
    $escapedResultPath = $resultPath.Replace("'", "''")
    $analyzeDism = if ($plan.AnalyzeComponentStore) { '$true' } else { '$false' }
    $inner = @"
`$ErrorActionPreference='SilentlyContinue'
function MeasureFixedPath([string]`$p) {
    `$total=[Int64]0; `$stack=New-Object Collections.Stack
    if ([IO.Directory]::Exists(`$p)) { `$stack.Push(`$p) }
    while (`$stack.Count -gt 0) {
        `$current=[string]`$stack.Pop()
        try {
            `$info=New-Object IO.DirectoryInfo(`$current)
            if ((`$info.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            foreach (`$file in @(`$info.GetFiles())) {
                try { if ((`$file.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { `$total += [Int64]`$file.Length } } catch { }
            }
            foreach (`$dir in @(`$info.GetDirectories())) {
                try { if ((`$dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { `$stack.Push(`$dir.FullName) } } catch { }
            }
        } catch { }
    }
    return `$total
}
`$pending=(Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
`$systemDir=[Environment]::SystemDirectory
`$windowsDir=[IO.Directory]::GetParent(`$systemDir).FullName
`$lines=New-Object Collections.ArrayList
[void]`$lines.Add(('TEMP_BYTES=' + (MeasureFixedPath ([IO.Path]::Combine(`$windowsDir,'Temp')))))
[void]`$lines.Add(('UPDATE_BYTES=' + (MeasureFixedPath ([IO.Path]::Combine([IO.Path]::Combine(`$windowsDir,'SoftwareDistribution'),'Download')))))
[void]`$lines.Add(('WINDOWS_OLD_BYTES=' + (MeasureFixedPath ([IO.Path]::Combine([IO.Path]::GetPathRoot(`$windowsDir),'Windows.old')))))
[void]`$lines.Add(('UPDATE_PENDING=' + `$(if (`$pending) { '1' } else { '0' })))
[void]`$lines.Add('DISM_BEGIN')
if ($analyzeDism) { `$dismOutput=@(& ([IO.Path]::Combine(`$systemDir,'dism.exe')) /Online /Cleanup-Image /AnalyzeComponentStore 2>&1); `$dismExit=`$LASTEXITCODE; foreach (`$line in `$dismOutput) { [void]`$lines.Add([string]`$line) }; [void]`$lines.Add(('DISM_EXIT=' + `$dismExit)) }
[void]`$lines.Add('DISM_END')
`$stream=New-Object IO.FileStream -ArgumentList @('$escapedResultPath',[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
`$writer=New-Object IO.StreamWriter -ArgumentList @(`$stream,(New-Object Text.UTF8Encoding(`$true)))
try { foreach (`$line in @(`$lines.ToArray())) { `$writer.WriteLine([string]`$line) }; `$writer.Flush() } finally { `$writer.Dispose() }
"@
    try {
        $encoded = ConvertTo-UnicodeBase64 $inner
        $powerShellPath = Join-ScanPath $PSHOME @('powershell.exe')
        $process = Start-Process -Verb RunAs -Wait -PassThru -FilePath $powerShellPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
        if ($process.ExitCode -ne 0) {
            $result.Status = 'Failed'
            $result.Errors = @('管理员只读分析未完成，退出码: ' + $process.ExitCode)
            return $result
        }
        if (-not [IO.File]::Exists($resultPath)) {
            $result.Status = 'Failed'
            $result.Errors = @('管理员只读分析没有生成结果。')
            return $result
        }
        $dism = New-Object Collections.ArrayList
        $insideDism = $false
        $tempMarkerCount = 0
        $updateMarkerCount = 0
        $oldMarkerCount = 0
        $pendingMarkerCount = 0
        foreach ($lineValue in @([IO.File]::ReadAllLines($resultPath, [Text.Encoding]::UTF8))) {
            $line = [string]$lineValue
            if ($line -eq 'DISM_BEGIN') { $insideDism = $true; continue }
            if ($line -eq 'DISM_END') { $insideDism = $false; continue }
            if ($insideDism) { [void]$dism.Add($line); continue }
            if ($line -match '^TEMP_BYTES=([0-9]+)$') { $tempMarkerCount++; $result.TempBytes = [Int64]$matches[1] }
            elseif ($line -match '^UPDATE_BYTES=([0-9]+)$') { $updateMarkerCount++; $result.UpdateBytes = [Int64]$matches[1] }
            elseif ($line -match '^WINDOWS_OLD_BYTES=([0-9]+)$') { $oldMarkerCount++; $result.WindowsOldBytes = [Int64]$matches[1] }
            elseif ($line -match '^UPDATE_PENDING=([01])$') { $pendingMarkerCount++; $result.UpdatePending = ($matches[1] -eq '1') }
        }
        $result.DismLines = @($dism.ToArray())
        $dismExitCount = 0
        foreach ($dismLineValue in @($result.DismLines)) {
            if ([string]$dismLineValue -match '^DISM_EXIT=(-?[0-9]+)$') { $dismExitCount++; $result.DismExitCode = [int]$matches[1] }
        }
        $malformed = $tempMarkerCount -ne 1 -or $updateMarkerCount -ne 1 -or $oldMarkerCount -ne 1 -or $pendingMarkerCount -ne 1 -or ($result.AnalyzeComponentStore -and $dismExitCount -ne 1)
        if ($malformed -or ($result.AnalyzeComponentStore -and ($null -eq $result.DismExitCode -or $result.DismExitCode -ne 0))) {
            $result.Status = 'PartialFailure'
            $result.Errors = @($(if ($malformed) { '管理员分析结果格式不完整或重复。' } else { 'DISM 组件存储分析未成功完成。' }))
        }
        else { $result.Status = 'Completed' }
        return $result
    }
    catch {
        $result.Status = if (Test-UacCancellationException $_.Exception) { 'Cancelled' } else { 'Failed' }
        $result.Errors = @($_.Exception.Message)
        return $result
    }
    finally {
        try { if ([IO.File]::Exists($resultPath)) { [IO.File]::Delete($resultPath) } } catch { }
    }
}

function Test-ExcludedElectronName {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $true }
    $lowerName = $Name.ToLowerInvariant()
    foreach ($exact in @(
        'microsoft', 'google', '360chrome', '360chromex', '360se6', 'code',
        'jianyingpro', 'com.diskbutler.app', 'temp', 'packages', 'tencent',
        'tokenbroker', 'identitycache', 'credentials', '.ssh', '.aws',
        'wechat', 'weixin', 'onedrive', 'baidunetdisk', 'nutstore',
        'documents', 'document', 'desktop', 'pictures', 'photos', 'videos', 'music'
    )) {
        if ($lowerName -eq $exact) { return $true }
    }
    if ($lowerName.StartsWith('dingtalk') -or $lowerName.IndexOf('download') -ge 0) {
        return $true
    }
    return $false
}

function Get-DiskButlerCandidates {
    param($Environment)
    if ($null -eq $Environment) {
        $Environment = New-Object PSObject -Property @{
            LocalAppData = $env:LOCALAPPDATA
            AppData = $env:APPDATA
            UserProfile = $env:USERPROFILE
            SystemRoot = $env:SystemRoot
            SystemDrive = $env:SystemDrive
        }
    }

    $items = New-Object Collections.ArrayList
    $discoveryErrors = New-Object Collections.ArrayList
    $local = Resolve-LocalScanRoot ([string]$Environment.LocalAppData) 'LOCALAPPDATA' $discoveryErrors
    $roaming = Resolve-LocalScanRoot ([string]$Environment.AppData) 'APPDATA' $discoveryErrors
    $profile = Resolve-LocalScanRoot ([string]$Environment.UserProfile) 'USERPROFILE' $discoveryErrors
    $systemRoot = Resolve-LocalScanRoot ([string]$Environment.SystemRoot) 'SystemRoot' $discoveryErrors
    $systemDriveValue = [string]$Environment.SystemDrive
    if ([string]::IsNullOrEmpty($systemDriveValue) -and -not [string]::IsNullOrEmpty($systemRoot)) {
        $systemDriveValue = [IO.Path]::GetPathRoot($systemRoot)
    }
    if ($systemDriveValue -match '^[A-Za-z]:$') { $systemDriveValue += [IO.Path]::DirectorySeparatorChar }
    $systemDrive = Resolve-LocalScanRoot $systemDriveValue 'SystemDrive' $discoveryErrors

    if (-not [string]::IsNullOrEmpty($systemRoot)) {
        [void]$items.Add((New-ScanCandidate 'system-temp' 'Windows 系统临时文件' '可以删除' 'Windows 和系统级程序生成的临时文件。' '只处理 Temp 目录里的临时内容，不要删除 Temp 目录本身；遇到占用或权限拒绝时不要强制处理。' @(
            (Join-ScanPath $systemRoot @('Temp'))
        )))
        [void]$items.Add((New-ScanCandidate 'windows-update-download' 'Windows 更新下载缓存' '推荐检查后删除' 'Windows Update 已下载的更新安装文件。' '必须确认没有等待安装或等待重启的更新；清理后需要时会重新下载。不要手工删除目录本身。' @(
            (Join-ScanPath $systemRoot @('SoftwareDistribution', 'Download'))
        )))
    }

    if (-not [string]::IsNullOrEmpty($systemDrive)) {
        [void]$items.Add((New-ScanCandidate 'windows-old' '以前的 Windows 安装 (Windows.old)' '推荐检查后删除' '升级 Windows 后保留的旧系统文件，用于短期回退。' '删除后不能再回退到以前的 Windows 版本；应通过 Windows 磁盘清理处理，不要手工删除目录。' @(
            (Join-ScanPath $systemDrive @('Windows.old'))
        )))
    }

    if (-not [string]::IsNullOrEmpty($local)) {
        [void]$items.Add((New-ScanCandidate 'temp' '临时文件 (Temp)' '可以删除' '各类程序运行时生成的用户临时文件。' '删除后通常无影响；正在使用的文件会提示占用，遇到时不要强制处理。' @(
            (Join-ScanPath $local @('Temp'))
        )))
        [void]$items.Add((New-ScanCandidate 'npm-cache' 'npm 缓存' '可以删除' 'Node.js 包管理器下载的安装包缓存。' '以后安装依赖时会按需重新下载。' @(
            (Join-ScanPath $local @('npm-cache'))
        )))
        [void]$items.Add((New-ScanCandidate 'pip-cache' 'pip 缓存' '可以删除' 'Python 包管理器下载的安装包缓存。' '以后安装依赖时会按需重新下载。' @(
            (Join-ScanPath $local @('pip', 'cache'))
        )))
        [void]$items.Add((New-ScanCandidate 'uv-cache' 'uv 缓存' '可以删除' 'Python 包管理器 uv 下载的安装包缓存。' '以后安装依赖时会按需重新下载。' @(
            (Join-ScanPath $local @('uv', 'cache'))
        )))
        [void]$items.Add((New-ScanCandidate 'js-pkg-cache' 'Yarn/pnpm 缓存' '可以删除' 'Node.js 包管理器下载或存储的依赖缓存。' '项目重装依赖时需要重新下载。' @(
            (Join-ScanPath $local @('Yarn', 'Cache')),
            (Join-ScanPath $local @('pnpm', 'store')),
            (Join-ScanPath $local @('pnpm-cache'))
        )))

        $updaterPaths = New-Object Collections.ArrayList
        foreach ($directory in @(Get-ChildScanDirectories $local $discoveryErrors)) {
            if ($directory.Name.ToLowerInvariant().EndsWith('-updater')) {
                [void]$updaterPaths.Add($directory.FullName)
            }
        }
        if ($updaterPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'updaters' '软件更新包残留' '推荐检查后删除' '各软件下载的更新安装包（*-updater 目录）。' '若软件正在等待重启完成更新，请先完成更新；否则以后需要时会重新下载。' @($updaterPaths.ToArray())))
        }

        $wpsRoot = Join-ScanPath $local @('Kingsoft', 'WPS Office')
        $wpsOldPaths = @(Get-WpsStaleVersionPaths $wpsRoot @(Get-WpsInstalledVersions))
        if ($wpsOldPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'wps-old-versions' 'WPS 旧版本残留' '推荐检查后删除' 'WPS Office 升级后留下的旧版本程序目录。' '仅在注册表能唯一确认当前版本时列出；删除后旧版本不能再用于回退。' $wpsOldPaths))
        }

        $browserPaths = New-Object Collections.ArrayList
        $browserUserDataRoots = @(
            (Join-ScanPath $local @('Microsoft', 'Edge', 'User Data')),
            (Join-ScanPath $local @('Google', 'Chrome', 'User Data')),
            (Join-ScanPath $local @('360Chrome', 'Chrome', 'User Data')),
            (Join-ScanPath $local @('360ChromeX', 'Chrome', 'User Data')),
            (Join-ScanPath $local @('CentBrowser', 'User Data')),
            (Join-ScanPath $local @('Quark', 'User Data'))
        )
        if (-not [string]::IsNullOrEmpty($roaming)) {
            $browserUserDataRoots += ,(Join-ScanPath $roaming @('360se6', 'User Data'))
        }
        foreach ($userDataRoot in $browserUserDataRoots) {
            foreach ($base in @(Get-ChromiumProfileDirectories $userDataRoot $discoveryErrors)) {
                Add-ChromiumCachePaths $browserPaths $base $discoveryErrors
            }
        }
        if ($browserPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'browser-cache' '浏览器缓存 (Edge/Chrome/360系/夸克等)' '可以删除' '浏览器保存的网页图片和脚本缓存，不包括账号、密码、Cookie 或历史记录。' '常用网页首次打开会稍慢，浏览器会自动重建缓存。' @($browserPaths.ToArray())))
        }

        $jetbrainsPaths = New-Object Collections.ArrayList
        $jetbrainsRoot = Join-ScanPath $local @('JetBrains')
        foreach ($product in @(Get-ChildScanDirectories $jetbrainsRoot $discoveryErrors)) {
            foreach ($name in @('caches', 'index')) {
                $path = Join-ScanPath $product.FullName @($name)
                if (Test-ScanDirectory $path $discoveryErrors) { [void]$jetbrainsPaths.Add($path) }
            }
        }
        if ($jetbrainsPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'jetbrains-cache' 'JetBrains IDE 索引缓存' '推荐检查后删除' 'IDEA、PyCharm 等生成的代码索引，不包括配置和项目。' '打开项目后需要重建索引，期间可能变慢几分钟。' @($jetbrainsPaths.ToArray())))
        }

        [void]$items.Add((New-ScanCandidate 'jianying-cache' '剪映缓存' '推荐检查后删除' '剪映的素材与渲染缓存，不包括草稿和工程文件。' '已下载的云端素材可能需要重新下载，旧项目首次加载会变慢。' @(
            (Join-ScanPath $local @('JianyingPro', 'User Data', 'Cache'))
        )))
        [void]$items.Add((New-ScanCandidate 'playwright-browsers' 'Playwright 测试浏览器内核' '推荐检查后删除' '自动化工具 Playwright 下载的独立浏览器。' '下次运行自动化任务时需要重新下载数百 MB 文件。' @(
            (Join-ScanPath $local @('ms-playwright')),
            (Join-ScanPath $local @('ms-playwright-go')),
            (Join-ScanPath $local @('ms-playwright-mcp'))
        )))

        $dingTalkPaths = New-Object Collections.ArrayList
        foreach ($directory in @(Get-ChildScanDirectories $local $discoveryErrors)) {
            if ($directory.Name.ToLowerInvariant().StartsWith('dingtalk')) {
                foreach ($name in @('Cache', 'Code Cache', 'GPUCache')) {
                    $path = Join-ScanPath $directory.FullName @('Default', $name)
                    if (Test-ScanDirectory $path $discoveryErrors) { [void]$dingTalkPaths.Add($path) }
                }
            }
        }
        if ($dingTalkPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'dingtalk-cache' '钉钉网页缓存' '可以删除' '钉钉内置浏览器的图片和脚本缓存，不包括聊天记录或文件。' '钉钉中的页面首次打开会稍慢。' @($dingTalkPaths.ToArray())))
        }

        [void]$items.Add((New-ScanCandidate 'gpu-cache' '显卡着色器缓存' '可以删除' 'DirectX 和显卡驱动生成的着色器编译缓存。' '游戏或应用首次启动时会重新生成，首次加载可能稍慢。' @(
            (Join-ScanPath $local @('D3DSCache')),
            (Join-ScanPath $local @('NVIDIA', 'DXCache')),
            (Join-ScanPath $local @('NVIDIA', 'GLCache')),
            (Join-ScanPath $local @('AMD', 'DxCache')),
            (Join-ScanPath $local @('AMD', 'DxcCache')),
            (Join-ScanPath $local @('AMD', 'GLCache')),
            (Join-ScanPath $local @('AMD', 'Radeonsoftware', 'cache'))
        )))

        $androidPaths = New-Object Collections.ArrayList
        foreach ($directory in @(Get-ChildScanDirectories (Join-ScanPath $local @('Google')) $discoveryErrors)) {
            if ($directory.Name.ToLowerInvariant().StartsWith('androidstudio')) {
                foreach ($name in @('log', 'tmp')) {
                    $path = Join-ScanPath $directory.FullName @($name)
                    if (Test-ScanDirectory $path $discoveryErrors) { [void]$androidPaths.Add($path) }
                }
            }
        }
        if ($androidPaths.Count -gt 0) {
            [void]$items.Add((New-ScanCandidate 'androidstudio-logs' 'Android Studio 日志与临时文件' '可以删除' 'Android Studio 运行产生的日志和临时文件，不包括项目或 SDK。' '需要时会自动重建。' @($androidPaths.ToArray())))
        }

        [void]$items.Add((New-ScanCandidate 'synology-logs' 'Synology Drive 日志与临时文件' '可以删除' '群晖同步客户端的运行日志和临时文件，不包括同步文件。' '客户端会自动重建。' @(
            (Join-ScanPath $local @('SynologyDrive', 'log')),
            (Join-ScanPath $local @('SynologyDrive', 'temp')),
            (Join-ScanPath $local @('SynologyDrive', 'data', 'tmp'))
        )))
        [void]$items.Add((New-ScanCandidate 'crash-reports' '崩溃转储与错误报告' '可以删除' '程序崩溃时生成的现场快照和 Windows 错误报告。' '不影响程序运行，但正在排查崩溃问题时应保留。' @(
            (Join-ScanPath $local @('CrashDumps')),
            (Join-ScanPath $local @('Microsoft', 'Windows', 'WER'))
        )))
        [void]$items.Add((New-ScanCandidate 'doubao-shadercache' '豆包着色器缓存' '可以删除' '豆包内置网页引擎生成的着色器缓存，不包括对话或账号。' '下次启动时会自动重新生成。' @(
            (Join-ScanPath $local @('Doubao', 'User Data', 'ShaderCache'))
        )))
    }

    if (-not [string]::IsNullOrEmpty($profile)) {
        [void]$items.Add((New-ScanCandidate 'gradle-cache' 'Gradle 构建缓存' '推荐检查后删除' 'Android 和 Java 项目的构建与依赖缓存。' '下次构建时需要重新下载依赖，首次构建会明显变慢。' @(
            (Join-ScanPath $profile @('.gradle', 'caches'))
        )))
        [void]$items.Add((New-ScanCandidate 'nuget-cache' 'NuGet 包缓存' '推荐检查后删除' '.NET 项目下载的依赖包缓存。' '项目重新构建时需要重新下载全部依赖。' @(
            (Join-ScanPath $profile @('.nuget', 'packages'))
        )))
        [void]$items.Add((New-ScanCandidate 'maven-cache' 'Maven 依赖缓存' '推荐检查后删除' 'Java 项目下载的依赖包缓存。' '项目重新构建时需要重新下载全部依赖。' @(
            (Join-ScanPath $profile @('.m2', 'repository'))
        )))
        [void]$items.Add((New-ScanCandidate 'hf-cache' 'Hugging Face AI 模型缓存' '推荐检查后删除' 'AI 工具下载的模型文件缓存。' '再次使用相应模型时需要重新下载较大的文件。' @(
            (Join-ScanPath $profile @('.cache', 'huggingface'))
        )))
    }

    if (-not [string]::IsNullOrEmpty($roaming)) {
        [void]$items.Add((New-ScanCandidate 'idm-dwnldata' 'IDM 未完成下载分块' '推荐检查后删除' 'IDM 暂停或未完成任务的临时分块。' '对应任务会丢失断点进度，需要从头下载；已完成文件不受影响。' @(
            (Join-ScanPath $roaming @('IDM', 'DwnlData'))
        )))
        [void]$items.Add((New-ScanCandidate 'vscode-cache' 'VS Code 缓存' '可以删除' 'VS Code 的界面和代码缓存，不包括设置、插件或项目。' '下次启动时会自动重建，首次打开可能稍慢。' @(
            (Join-ScanPath $roaming @('Code', 'Cache')),
            (Join-ScanPath $roaming @('Code', 'CachedData')),
            (Join-ScanPath $roaming @('Code', 'Code Cache')),
            (Join-ScanPath $roaming @('Code', 'GPUCache'))
        )))
        [void]$items.Add((New-ScanCandidate 'adobe-media-cache' 'Adobe 媒体缓存 (Pr/Ae)' '推荐检查后删除' 'Premiere 和 After Effects 生成的预览与音频缓存，不包括工程或素材。' '打开旧项目时需要重新生成缓存，正在剪辑时不建议处理。' @(
            (Join-ScanPath $roaming @('Adobe', 'Common', 'Media Cache Files')),
            (Join-ScanPath $roaming @('Adobe', 'Common', 'Media Cache'))
        )))
        [void]$items.Add((New-ScanCandidate 'wps-cache' 'WPS 缓存与日志' '可以删除' 'WPS Office 的运行缓存和日志，不包括文档或云同步数据。' 'WPS 会在使用时自动重建。' @(
            (Join-ScanPath $roaming @('kingsoft', 'office6', 'cache')),
            (Join-ScanPath $roaming @('kingsoft', 'office6', 'log')),
            (Join-ScanPath $roaming @('kingsoft', 'PDF', 'Cache')),
            (Join-ScanPath $local @('Kingsoft', 'kupdateUI', 'cache')),
            (Join-ScanPath $local @('Kingsoft', 'wpsoffice', 'cache'))
        )))
    }

    $electronPaths = New-Object Collections.ArrayList
    foreach ($root in @($local, $roaming)) {
        foreach ($top in @(Get-ChildScanDirectories $root $discoveryErrors)) {
            if (Test-ExcludedElectronName $top.Name) { continue }
            Add-ChromiumCachePaths $electronPaths $top.FullName $discoveryErrors -RequireFingerprint
            foreach ($child in @(Get-ChildScanDirectories $top.FullName $discoveryErrors)) {
                if (Test-ExcludedElectronName $child.Name) { continue }
                Add-ChromiumCachePaths $electronPaths $child.FullName $discoveryErrors -RequireFingerprint
            }
        }
    }
    if ($electronPaths.Count -gt 0) {
        [void]$items.Add((New-ScanCandidate 'electron-cache' '网页型应用缓存 (Electron)' '可以删除' '网页内核应用生成的标准 Chromium 缓存，不包括账号、配置或聊天数据。' '应用下次启动时会自动重建，首次打开可能稍慢。' @($electronPaths.ToArray())))
    }

    New-Object PSObject -Property @{
        Candidates = @($items.ToArray())
        Errors = @($discoveryErrors.ToArray())
    }
}

function Measure-ScanPath {
    param([string]$Path)
    $bytes = [Int64]0
    $files = 0
    $errors = New-Object Collections.ArrayList

    if ([string]::IsNullOrEmpty($Path)) {
        [void]$errors.Add('收到空路径，已跳过。')
        return New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @($errors.ToArray()) }
    }
    if (-not (Test-LocalFixedScanPath $Path)) {
        [void]$errors.Add(($Path + ': 不是本地固定磁盘路径，已跳过。'))
        return New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @($errors.ToArray()) }
    }
    if (-not (Test-NoReparsePathChain $Path $errors)) {
        return New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @($errors.ToArray()) }
    }
    if ([IO.File]::Exists($Path)) {
        try {
            $fileInfo = New-Object IO.FileInfo($Path)
            if (($fileInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                $bytes = [Int64]$fileInfo.Length
                $files = 1
            }
        }
        catch {
            [void]$errors.Add(($Path + ': ' + $_.Exception.Message))
        }
        return New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @($errors.ToArray()) }
    }
    if (-not [IO.Directory]::Exists($Path)) {
        return New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @() }
    }

    $stack = New-Object Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $current = [string]$stack.Pop()
        try {
            $currentInfo = New-Object IO.DirectoryInfo($current)
            if (($currentInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            foreach ($file in @($currentInfo.GetFiles())) {
                try {
                    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $bytes += [Int64]$file.Length
                        $files++
                    }
                }
                catch {
                    [void]$errors.Add(($file.FullName + ': ' + $_.Exception.Message))
                }
            }
            foreach ($directory in @($currentInfo.GetDirectories())) {
                try {
                    if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $stack.Push($directory.FullName)
                    }
                }
                catch {
                    [void]$errors.Add(($directory.FullName + ': ' + $_.Exception.Message))
                }
            }
        }
        catch {
            [void]$errors.Add(($current + ': ' + $_.Exception.Message))
        }
    }
    New-Object PSObject -Property @{ Bytes = $bytes; Files = $files; Errors = @($errors.ToArray()) }
}

function Get-DiskButlerScan {
    param($Candidates)
    $results = New-Object Collections.ArrayList
    $errors = New-Object Collections.ArrayList
    $seen = @{}

    foreach ($candidate in @($Candidates)) {
        foreach ($pathValue in @($candidate.Paths)) {
            $path = [string]$pathValue
            if ([string]::IsNullOrEmpty($path)) { continue }
            if (-not (Test-LocalFixedScanPath $path)) {
                [void]$errors.Add(($path + ': 不是本地固定磁盘路径，已跳过以避免网络或可移动设备访问。'))
                continue
            }
            try { $normalized = [IO.Path]::GetFullPath($path) }
            catch {
                [void]$errors.Add(($path + ': ' + $_.Exception.Message))
                continue
            }
            if (-not (Test-NoReparsePathChain $normalized $errors)) { continue }
            if ($seen.ContainsKey($normalized)) { continue }
            $seen[$normalized] = $true
            if (-not [IO.Directory]::Exists($normalized) -and -not [IO.File]::Exists($normalized)) { continue }

            $measurement = Measure-ScanPath $normalized
            foreach ($errorText in @($measurement.Errors)) { [void]$errors.Add($errorText) }
            if ($measurement.Bytes -le 0 -and $measurement.Files -le 0) { continue }
            $sortKey = '{0:D20}|{1}|{2}' -f ([Int64]::MaxValue - [Int64]$measurement.Bytes), $candidate.Name, $normalized
            [void]$results.Add((New-Object PSObject -Property @{
                Id = $candidate.Id
                Name = $candidate.Name
                Level = $candidate.Level
                Purpose = $candidate.Purpose
                Impact = $candidate.Impact
                Path = $normalized
                Bytes = [Int64]$measurement.Bytes
                Files = [int]$measurement.Files
                SortKey = $sortKey
            }))
        }
    }
    $sorted = @($results.ToArray() | Sort-Object -Property SortKey)
    New-Object PSObject -Property @{ Results = $sorted; Errors = @($errors.ToArray()) }
}

function Format-ByteSize {
    param([Int64]$Bytes)
    if ($Bytes -lt 1024) { return ($Bytes.ToString() + ' B') }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -lt 1048576) { return (($Bytes / 1KB).ToString('F2', $culture) + ' KB') }
    if ($Bytes -lt 1073741824) { return (($Bytes / 1MB).ToString('F2', $culture) + ' MB') }
    if ($Bytes -lt 1099511627776) { return (($Bytes / 1GB).ToString('F2', $culture) + ' GB') }
    ($Bytes / 1TB).ToString('F2', $culture) + ' TB'
}

function New-DiskButlerReport {
    param($Results, $Errors, $Context, $SystemAnalysis)
    $builder = New-Object Text.StringBuilder
    [void]$builder.AppendLine('DiskButler Windows 只读空间扫描报告')
    [void]$builder.AppendLine(('生成时间: ' + $Context.GeneratedAt))
    [void]$builder.AppendLine(('系统: ' + $Context.OS))
    [void]$builder.AppendLine(('PowerShell: ' + $Context.PowerShellBitness + '；操作系统: ' + $Context.OSBitness))
    [void]$builder.AppendLine('兼容范围: Windows 7 / 8 / 10 / 11，x86 / x64')
    [void]$builder.AppendLine('本脚本未删除、未修改任何被扫描的文件或文件夹。')
    [void]$builder.AppendLine('普通目录扫描不提权；经用户允许后，管理员步骤只读统计系统目录并运行 DISM 分析。')
    [void]$builder.AppendLine('除新建本报告和临时分析结果外，脚本不写入系统或被扫描目录，也不联网。')
    [void]$builder.AppendLine('以下路径表示可处理内容所在的位置；只处理其中确认无用的内容，不要删除目录本身。')

    $grandBytes = [Int64]0
    $grandFiles = 0
    foreach ($item in @($Results)) {
        $grandBytes += [Int64]$item.Bytes
        $grandFiles += [int]$item.Files
    }

    foreach ($level in @('可以删除', '推荐检查后删除')) {
        [void]$builder.AppendLine('')
        [void]$builder.AppendLine(('========== ' + $level + ' =========='))
        $group = @($Results | Where-Object { $_.Level -eq $level })
        if ($group.Count -eq 0) {
            [void]$builder.AppendLine('未发现符合条件且非空的路径。')
            continue
        }
        $groupBytes = [Int64]0
        $groupFiles = 0
        foreach ($item in $group) {
            $groupBytes += [Int64]$item.Bytes
            $groupFiles += [int]$item.Files
            [void]$builder.AppendLine('')
            [void]$builder.AppendLine(('[{0}] {1}' -f (Format-ByteSize $item.Bytes), $item.Name))
            [void]$builder.AppendLine(('路径: ' + $item.Path))
            [void]$builder.AppendLine(('文件数: ' + $item.Files))
            [void]$builder.AppendLine(('用途: ' + $item.Purpose))
            [void]$builder.AppendLine(('影响: ' + $item.Impact))
        }
        [void]$builder.AppendLine('')
        [void]$builder.AppendLine(($level + '小计: ' + (Format-ByteSize $groupBytes) + '，' + $groupFiles + ' 个文件。'))
    }

    [void]$builder.AppendLine('')
    [void]$builder.AppendLine('========== Windows 系统只读分析 ==========')
    if ($null -eq $SystemAnalysis) {
        [void]$builder.AppendLine('测试或库模式未运行管理员系统分析。')
    }
    elseif ($SystemAnalysis.Status -eq 'Completed') {
        [void]$builder.AppendLine(('Windows Temp: ' + (Format-ByteSize ([Int64]$SystemAnalysis.TempBytes))))
        [void]$builder.AppendLine(('Windows 更新下载缓存: ' + (Format-ByteSize ([Int64]$SystemAnalysis.UpdateBytes))))
        [void]$builder.AppendLine(('Windows.old: ' + (Format-ByteSize ([Int64]$SystemAnalysis.WindowsOldBytes))))
        [void]$builder.AppendLine(('更新等待重启: ' + $(if ($SystemAnalysis.UpdatePending) { '是；不要清理更新缓存。' } else { '否。' })))
        [void]$builder.AppendLine('上述管理员统计仅作交叉参考，不重复加入候选总计。')
        if ($SystemAnalysis.AnalyzeComponentStore) {
            [void]$builder.AppendLine('DISM /AnalyzeComponentStore 输出:')
            foreach ($dismLine in @($SystemAnalysis.DismLines)) { [void]$builder.AppendLine(('  ' + [string]$dismLine)) }
        }
        else {
            [void]$builder.AppendLine('当前 Windows 版本不支持本脚本使用的 DISM 组件存储分析参数，已跳过。')
        }
    }
    elseif ($SystemAnalysis.Status -eq 'PartialFailure') {
        [void]$builder.AppendLine('系统目录大小统计已返回，但 DISM 分析未成功完成。')
        [void]$builder.AppendLine(('Windows Temp: ' + (Format-ByteSize ([Int64]$SystemAnalysis.TempBytes))))
        [void]$builder.AppendLine(('Windows 更新下载缓存: ' + (Format-ByteSize ([Int64]$SystemAnalysis.UpdateBytes))))
        [void]$builder.AppendLine(('Windows.old: ' + (Format-ByteSize ([Int64]$SystemAnalysis.WindowsOldBytes))))
        foreach ($analysisError in @($SystemAnalysis.Errors)) { [void]$builder.AppendLine(('- ' + [string]$analysisError)) }
    }
    elseif ($SystemAnalysis.Status -eq 'Cancelled') {
        [void]$builder.AppendLine('用户取消了 UAC；普通扫描已完成，但受保护系统目录统计可能不完整。')
    }
    else {
        [void]$builder.AppendLine('管理员系统分析未完成；普通扫描结果仍然有效。')
        foreach ($analysisError in @($SystemAnalysis.Errors)) { [void]$builder.AppendLine(('- ' + [string]$analysisError)) }
    }
    $systemPlan = Get-SystemScanPlan ([Environment]::OSVersion.Version)
    if ($systemPlan.DeliveryOptimizationApplies) {
        [void]$builder.AppendLine('Delivery Optimization 缓存请通过 Windows“磁盘清理/存储”界面处理；脚本不猜测其内部目录。')
    }

    [void]$builder.AppendLine('')
    [void]$builder.AppendLine('========== 扫描提示 ==========' )
    [void]$builder.AppendLine(('全部候选总计: ' + (Format-ByteSize $grandBytes) + '，' + $grandFiles + ' 个文件。'))
    [void]$builder.AppendLine('本报告不列出个人下载、文档、桌面、照片、视频、聊天记录、网盘同步目录、浏览器账号数据或登录凭据。')
    [void]$builder.AppendLine('WinSxS、Windows Installer、Windows.old 和 Windows 更新缓存不建议手工删除；请使用清理脚本提供的官方系统入口。')
    if (@($Errors).Count -eq 0) {
        [void]$builder.AppendLine('扫描错误: 无。')
    }
    else {
        [void]$builder.AppendLine('注意: 存在未读取位置，上述总计是不完整的下限。')
        [void]$builder.AppendLine(('扫描错误: ' + @($Errors).Count + ' 项（对应位置未完整计入大小）'))
        foreach ($errorText in @($Errors)) { [void]$builder.AppendLine(('- ' + $errorText)) }
    }
    $builder.ToString()
}

function Get-ScanRuntimeContext {
    $osName = [Environment]::OSVersion.VersionString
    try {
        $wmiOS = Get-WmiObject Win32_OperatingSystem -ErrorAction Stop
        if (-not [string]::IsNullOrEmpty([string]$wmiOS.Caption)) {
            $osName = ([string]$wmiOS.Caption).Trim() + ' ' + [string]$wmiOS.Version
        }
    }
    catch { }
    $processBits = if ([IntPtr]::Size -eq 8) { '64-bit' } else { '32-bit' }
    $is64OS = -not [string]::IsNullOrEmpty($env:PROCESSOR_ARCHITEW6432) -or $env:PROCESSOR_ARCHITECTURE -match '64'
    $osBits = if ($is64OS) { '64-bit' } else { '32-bit' }
    New-Object PSObject -Property @{
        GeneratedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        OS = $osName
        PowerShellBitness = $processBits
        OSBitness = $osBits
    }
}

function Invoke-DiskButlerScan {
    param([string]$OutputDirectory, $Environment)
    Write-Host 'DiskButler 只读空间扫描'
    Write-Host '只统计并列出候选路径，不会删除或清理任何被扫描内容，也不会联网。'
    Write-Host '稍后可能出现一次 UAC；它仅用于受保护系统目录统计和 DISM 只读分析。'
    Write-Host '正在扫描，目录较大时可能需要几分钟...'

    $productionRun = ($null -eq $Environment)
    $discovery = Get-DiskButlerCandidates $Environment
    $scan = Get-DiskButlerScan $discovery.Candidates
    $allErrors = New-Object Collections.ArrayList
    $seenErrors = @{}
    foreach ($errorText in @($discovery.Errors) + @($scan.Errors)) {
        $errorKey = [string]$errorText
        if (-not $seenErrors.ContainsKey($errorKey)) {
            $seenErrors[$errorKey] = $true
            [void]$allErrors.Add($errorKey)
        }
    }
    $context = Get-ScanRuntimeContext
    $systemAnalysis = $null
    if ($productionRun) {
        Write-Host '正在请求系统只读分析授权；取消后仍会生成普通扫描报告...'
        $systemAnalysis = Invoke-ElevatedSystemAnalysis ([Environment]::OSVersion.Version)
    }
    $report = New-DiskButlerReport $scan.Results @($allErrors.ToArray()) $context $systemAnalysis
    Write-Host ''
    Write-Host $report

    $outputErrors = New-Object Collections.ArrayList
    if (-not (Test-LocalFixedScanPath $OutputDirectory) -or
        -not (Test-NoReparsePathChain $OutputDirectory $outputErrors)) {
        Write-Host '无法写入报告: 脚本目录不是经过验证的本地固定磁盘路径。'
        Write-Host '完整结果已显示在窗口中，未尝试改写到其他位置。'
        return 1
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    try {
        $encoding = New-Object Text.UTF8Encoding($true)
        $writtenPath = $null
        for ($attempt = 0; $attempt -lt 100; $attempt++) {
            $suffix = if ($attempt -eq 0) { '' } else { '-' + $attempt }
            $fileName = 'DiskButler-Scan-' + $stamp + $suffix + '.txt'
            $reportPath = Join-ScanPath $OutputDirectory @($fileName)
            $stream = $null
            $writer = $null
            try {
                $stream = New-Object IO.FileStream -ArgumentList @(
                    $reportPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read
                )
                $writer = New-Object IO.StreamWriter -ArgumentList @($stream, $encoding)
                $writer.Write($report)
                $writer.Flush()
                $writtenPath = $reportPath
                break
            }
            catch [IO.IOException] {
                if (-not [IO.File]::Exists($reportPath)) { throw }
            }
            finally {
                if ($null -ne $writer) { $writer.Dispose() }
                elseif ($null -ne $stream) { $stream.Dispose() }
            }
        }
        if ([string]::IsNullOrEmpty($writtenPath)) {
            throw (New-Object IO.IOException('连续 100 个报告文件名均已存在。'))
        }
        Write-Host ('报告已保存: ' + $writtenPath)
        return 0
    }
    catch {
        Write-Host ('无法写入报告: ' + $_.Exception.Message)
        Write-Host '完整结果已显示在窗口中，未尝试改写到其他位置。'
        return 1
    }
}

if (-not $LibraryMode) {
    $scriptExitCode = Invoke-DiskButlerScan $script:ScriptDirectory
    exit $scriptExitCode
}
