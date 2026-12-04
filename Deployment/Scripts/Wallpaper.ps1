# Windows PowerShell 5.1 needs an explicit Task bridge for WinRT async operations.
function Wait-ExRadWindowsRuntimeOperation {
    param(
        [Parameter(Mandatory = $true)]$Operation,
        [Parameter(Mandatory = $true)][type]$ResultType
    )

    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() |
        Where-Object {
            $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and
            $_.GetGenericArguments().Count -eq 1 -and
            $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
    if ($null -eq $asTask) {
        throw 'Windows Runtime async support is unavailable.'
    }
    $task = $asTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    if (-not $task.Wait(30000)) {
        throw 'Windows timed out while configuring the lock screen.'
    }
    return $task.GetAwaiter().GetResult()
}

function Test-ExRadCurrentUserLockScreen {
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $lockScreen = [Windows.System.UserProfile.LockScreen, Windows.System.UserProfile, ContentType = WindowsRuntime]
        $imageStream = $lockScreen::GetImageStream()
        try {
            $stream = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($imageStream)
            try {
                $currentHash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
                $expectedHash = (Get-FileHash -LiteralPath $WallpaperDestination -Algorithm SHA256).Hash
                return $currentHash -eq $expectedHash
            }
            finally { $stream.Dispose() }
        }
        finally { $imageStream.Dispose() }
    }
    catch { return $false }
}

function Set-ExRadCurrentUserLockScreen {
    if (Test-ExRadCurrentUserLockScreen) {
        return
    }

    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $storageFile = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    $personalization = [Windows.System.UserProfile.UserProfilePersonalizationSettings, Windows.System.UserProfile, ContentType = WindowsRuntime]
    if (-not $personalization::IsSupported()) {
        throw 'Windows does not support setting the lock screen for this user. Run deployment in the intended user session.'
    }

    # Use a fixed picture instead of the current user's rotating Spotlight image.
    $contentDeliveryPath = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    New-Item -Path $contentDeliveryPath -Force | Out-Null
    foreach ($name in @('RotatingLockScreenEnabled', 'RotatingLockScreenOverlayEnabled')) {
        New-ItemProperty -LiteralPath $contentDeliveryPath -Name $name `
            -Value 0 -PropertyType DWord -Force | Out-Null
    }

    # Windows rejects repeated personalization updates using the same filename.
    $lockScreenPath = Join-Path (Split-Path -Parent $WallpaperDestination) `
        ('ExRad-LockScreen-{0}.png' -f [guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath $WallpaperDestination -Destination $lockScreenPath -Force
    $file = Wait-ExRadWindowsRuntimeOperation `
        -Operation ($storageFile::GetFileFromPathAsync($lockScreenPath)) -ResultType $storageFile
    $settings = $personalization::Current
    $applied = Wait-ExRadWindowsRuntimeOperation `
        -Operation ($settings.TrySetLockScreenImageAsync($file)) -ResultType ([bool])
    if (-not $applied) {
        throw 'Windows rejected the lock screen image. Check for conflicting organization personalization policies.'
    }
}

function Test-ExRadWallpaperConfigured {
    if (-not (Test-Path -LiteralPath $WallpaperSource) -or
        -not (Test-Path -LiteralPath $WallpaperDestination)) {
        return $false
    }

    try {
        $sourceHash = (Get-FileHash -LiteralPath $WallpaperSource -Algorithm SHA256).Hash
        $destinationHash = (Get-FileHash -LiteralPath $WallpaperDestination -Algorithm SHA256).Hash
        $desktopWallpaper = (Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' `
            -Name 'Wallpaper' -ErrorAction Stop).Wallpaper
        $lockScreenWallpaper = (Get-ItemProperty -LiteralPath $WindowsPersonalizationPolicyPath `
            -Name 'LockScreenImage' -ErrorAction Stop).LockScreenImage
        return $sourceHash -eq $destinationHash -and
            $desktopWallpaper -eq $WallpaperDestination -and
            $lockScreenWallpaper -eq $WallpaperDestination -and
            (Test-ExRadCurrentUserLockScreen)
    }
    catch { return $false }
}

function Set-DesktopWallpaperRegistry {
    param([Parameter(Mandatory = $true)][string]$RegistryPath)

    if (-not (Test-Path -LiteralPath $RegistryPath)) {
        New-Item -Path $RegistryPath -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $RegistryPath -Name 'Wallpaper' `
        -Value $WallpaperDestination -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $RegistryPath -Name 'WallpaperStyle' `
        -Value '10' -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $RegistryPath -Name 'TileWallpaper' `
        -Value '0' -PropertyType String -Force | Out-Null
}

function Set-ExRadWallpaper {
    if (-not (Test-Path -LiteralPath $WallpaperSource)) {
        throw 'The ExRad wallpaper image was not found in the Branding folder.'
    }

    $brandingFolder = Split-Path -Parent $WallpaperDestination
    New-Item -ItemType Directory -Path $brandingFolder -Force | Out-Null
    Copy-Item -LiteralPath $WallpaperSource -Destination $WallpaperDestination -Force
    Set-DesktopWallpaperRegistry -RegistryPath 'HKCU:\Control Panel\Desktop'

    if (-not ('ExRadWallpaper.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
namespace ExRadWallpaper {
    using System.Runtime.InteropServices;
    public static class NativeMethods {
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool SystemParametersInfo(
            int action, int parameter, string value, int flags);
    }
}
'@
    }
    $wallpaperApplied = [ExRadWallpaper.NativeMethods]::SystemParametersInfo(
        20, 0, $WallpaperDestination, 3
    )
    if (-not $wallpaperApplied) {
        throw "Windows could not refresh the current desktop wallpaper (Win32 error $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))."
    }

    Set-ExRadCurrentUserLockScreen

    if (-not (Test-Path -LiteralPath $WindowsPersonalizationPolicyPath)) {
        New-Item -Path $WindowsPersonalizationPolicyPath -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $WindowsPersonalizationPolicyPath -Name 'LockScreenImage' `
        -Value $WallpaperDestination -PropertyType String -Force | Out-Null

    $defaultUserHive = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
    $defaultUserHiveName = 'ExRadDeploymentDefaultUser'
    if (Test-Path -LiteralPath $defaultUserHive) {
        & reg.exe load "HKU\$defaultUserHiveName" $defaultUserHive | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw 'Windows could not load the default user profile to set its wallpaper.'
        }
        try {
            Set-DesktopWallpaperRegistry -RegistryPath `
                "Registry::HKEY_USERS\$defaultUserHiveName\Control Panel\Desktop"
        }
        finally {
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
            & reg.exe unload "HKU\$defaultUserHiveName" | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw 'The default user registry profile could not be unloaded.'
            }
        }
    }

    if (-not (Test-ExRadWallpaperConfigured)) {
        throw 'The wallpaper settings could not be verified after they were applied.'
    }
}
