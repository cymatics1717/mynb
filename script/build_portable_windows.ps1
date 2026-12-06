[CmdletBinding()]
param(
    [ValidateSet("x64", "arm64", "x86")]
    [string]$Architecture = "x64",
    [ValidateSet("Debug", "Release", "RelWithDebInfo")]
    [string]$BuildType = "Release",
    [string]$QtPrefix = "",
    [string]$Qt6Dir = "",
    [string]$VcpkgRoot = $(if ($env:VCPKG_ROOT) {
            $env:VCPKG_ROOT
        } elseif (Test-Path -LiteralPath "D:\coding\vcpkg") {
            "D:\coding\vcpkg"
        } else {
            ""
        }),
    [string]$BuildDir = "",
    [string]$OutputDir = "",
    [ValidateRange(1, 256)]
    [int]$Jobs = [Environment]::ProcessorCount,
    [switch]$SkipXray
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Fail([string]$Message) {
    throw $Message
}

function Resolve-RequiredCommand([string]$Name) {
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $command) {
        Fail "Missing required command: $Name"
    }
    return $command.Source
}

function Resolve-QtTool([string]$Name, [string]$RelativePath) {
    $qtTool = Join-Path "C:\Qt\Tools" $RelativePath
    if (Test-Path -LiteralPath $qtTool -PathType Leaf) {
        return $qtTool
    }
    return Resolve-RequiredCommand $Name
}

function Invoke-Checked([string]$FilePath, [string[]]$Arguments) {
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        Fail "$FilePath failed with exit code $LASTEXITCODE"
    }
}

function Get-CMakeCacheValue([string]$Cache, [string]$Key) {
    if (-not (Test-Path -LiteralPath $Cache)) {
        return ""
    }
    $pattern = "^" + [Regex]::Escape($Key) + ":[^=]*=(.*)$"
    $line = Select-String -LiteralPath $Cache -Pattern $pattern | Select-Object -First 1
    if (-not $line) {
        return ""
    }
    return $line.Matches[0].Groups[1].Value
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceRoot = (Resolve-Path (Join-Path $scriptDir "..")).Path
if (-not $BuildDir) {
    $BuildDir = Join-Path $sourceRoot "build\Portable_Windows_$Architecture"
}
if (-not $OutputDir) {
    $OutputDir = Join-Path $sourceRoot "deployment"
}
$BuildDir = [IO.Path]::GetFullPath($BuildDir)
$OutputDir = [IO.Path]::GetFullPath($OutputDir)

$cmake = Resolve-QtTool "cmake.exe" "CMake_64\bin\cmake.exe"
$ninja = Resolve-QtTool "ninja.exe" "Ninja\ninja.exe"
$goCommand = Get-Command "go.exe" -ErrorAction SilentlyContinue
if ($goCommand) {
    $go = $goCommand.Source
} elseif (Test-Path -LiteralPath "C:\Program Files\Go\bin\go.exe") {
    $go = "C:\Program Files\Go\bin\go.exe"
} else {
    Fail "Missing required command: go.exe"
}
$python = Resolve-RequiredCommand "python.exe"
$compiler = Resolve-RequiredCommand "cl.exe"
if (-not $compiler) {
    Fail "The MSVC developer environment is not active."
}

$triplet = switch ($Architecture) {
    "x64" { "x64-windows" }
    "arm64" { "arm64-windows" }
    "x86" { "x86-windows" }
}
$goArch = switch ($Architecture) {
    "x64" { "amd64" }
    "arm64" { "arm64" }
    "x86" { "386" }
}

if (-not $VcpkgRoot) {
    Fail "VCPKG_ROOT is not set and D:\coding\vcpkg was not found. Pass -VcpkgRoot C:\path\to\vcpkg."
}
$VcpkgRoot = (Resolve-Path -LiteralPath $VcpkgRoot).Path
$toolchain = Join-Path $VcpkgRoot "scripts\buildsystems\vcpkg.cmake"
if (-not (Test-Path -LiteralPath $toolchain -PathType Leaf)) {
    Fail "vcpkg toolchain not found: $toolchain"
}

$cache = Join-Path $BuildDir "CMakeCache.txt"
if (-not $Qt6Dir) {
    if ($QtPrefix) {
        $candidate = Join-Path $QtPrefix "lib\cmake\Qt6\Qt6Config.cmake"
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $Qt6Dir = Split-Path -Parent $candidate
        }
    } else {
        $cachedPrefix = Get-CMakeCacheValue $cache "CMAKE_PREFIX_PATH"
        $candidate = Join-Path $cachedPrefix "lib\cmake\Qt6\Qt6Config.cmake"
        if ($cachedPrefix -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $QtPrefix = $cachedPrefix
            $Qt6Dir = Split-Path -Parent $candidate
        }
    }
}
if (-not $Qt6Dir) {
    Fail "Qt 6 not found. Pass -QtPrefix C:\Qt\6.x\msvc2022_64 or -Qt6Dir."
}
$Qt6Dir = (Resolve-Path -LiteralPath $Qt6Dir).Path
if (-not (Test-Path -LiteralPath (Join-Path $Qt6Dir "Qt6Config.cmake") -PathType Leaf)) {
    Fail "Qt6Dir does not contain Qt6Config.cmake: $Qt6Dir"
}
if (-not $QtPrefix) {
    $QtPrefix = (Resolve-Path (Join-Path $Qt6Dir "..\..\..")).Path
}
$windeployqt = Join-Path $QtPrefix "bin\windeployqt.exe"
if (-not (Test-Path -LiteralPath $windeployqt -PathType Leaf)) {
    Fail "windeployqt.exe not found: $windeployqt"
}

$goVersion = (& $go env GOVERSION).Trim()
if ($LASTEXITCODE -ne 0 -or $goVersion -ne "go1.27.4") {
    Fail "Go 1.27.4 is required; found: $goVersion"
}
$goBin = Split-Path -Parent $go
$env:PATH = "$goBin;$env:PATH"

Push-Location $sourceRoot
try {
    New-Item -ItemType Directory -Force -Path $BuildDir, $OutputDir | Out-Null
    $srsList = Join-Path $sourceRoot "srslist.json"
    if (-not (Test-Path -LiteralPath $srsList -PathType Leaf)) {
        Invoke-WebRequest `
            -Uri "https://github.com/qr243vbi/ruleset/raw/refs/heads/rule-set/srslist.json" `
            -OutFile $srsList
    }
    $configure = @(
        "-S", $sourceRoot,
        "-B", $BuildDir,
        "-G", "Ninja",
        "-DCMAKE_BUILD_TYPE=$BuildType",
        "-DCMAKE_PREFIX_PATH=$QtPrefix",
        "-DQt6_DIR=$Qt6Dir",
        "-DCMAKE_MAKE_PROGRAM=$ninja",
        "-DCMAKE_TOOLCHAIN_FILE=$toolchain",
        "-DVCPKG_TARGET_TRIPLET=$triplet",
        "-DVCPKG_MANIFEST_MODE=OFF",
        "-DBUILD_GO_PARTS=ON",
        "-DSKIP_UPDATER=ON",
        "-DSKIP_GENERATE_THRIFT_GO=ON",
        "-DGO_MOD_TIDY=OFF",
        "-DGO_MOD_VENDOR=OFF",
        "-DGOOS=windows",
        "-DGOARCH=$goArch"
    )
    Invoke-Checked $cmake $configure
    Invoke-Checked $cmake @("--build", $BuildDir, "--config", $BuildType, "--parallel", $Jobs)

    $gui = Join-Path $BuildDir "nekobox.exe"
    $core = Join-Path $BuildDir "nekobox_core.exe"
    $cronet = Join-Path $BuildDir "libcronet.dll"
    foreach ($binary in @($gui, $core)) {
        if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
            Fail "Build did not produce: $binary"
        }
    }
    if ($goArch -ne "386" -and -not (Test-Path -LiteralPath $cronet -PathType Leaf)) {
        Fail "Build did not produce libcronet.dll for naive outbound."
    }

    $packageName = "nekobox-windows-$Architecture-portable"
    $packageDir = Join-Path $OutputDir $packageName
    if (Test-Path -LiteralPath $packageDir) {
        Remove-Item -LiteralPath $packageDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $packageDir, (Join-Path $packageDir "public") | Out-Null

    Copy-Item -LiteralPath $gui -Destination $packageDir
    Copy-Item -LiteralPath $core -Destination $packageDir
    Copy-Item -LiteralPath (Join-Path $scriptDir "NekoBox-Portable.cmd") -Destination $packageDir
    Get-ChildItem -LiteralPath (Join-Path $sourceRoot "res\public") |
        Copy-Item -Destination (Join-Path $packageDir "public") -Recurse
    Copy-Item -LiteralPath (Join-Path $sourceRoot "res\languages.txt") -Destination (Join-Path $packageDir "public")
    Copy-Item -LiteralPath (Join-Path $sourceRoot "srslist.json") -Destination $packageDir
    Copy-Item -LiteralPath (Join-Path $sourceRoot "res\nekobox.ico") -Destination $packageDir
    Get-ChildItem -LiteralPath $BuildDir -Filter "*.qm" -File -ErrorAction SilentlyContinue |
        Copy-Item -Destination (Join-Path $packageDir "public")

    if ($goArch -ne "386") {
        $moduleDir = & $go -C (Join-Path $sourceRoot "core\server") list -m -f "{{.Dir}}" `
            "github.com/sagernet/cronet-go/lib/windows_$goArch"
        if ($LASTEXITCODE -ne 0 -or -not $moduleDir) {
            Fail "Cannot resolve the pinned Cronet module."
        }
        $pinnedCronet = Join-Path $moduleDir.Trim() "libcronet.dll"
        if ((Get-FileHash $cronet -Algorithm SHA256).Hash -ne
            (Get-FileHash $pinnedCronet -Algorithm SHA256).Hash) {
            Fail "libcronet.dll does not match the version pinned by go.mod."
        }
        Copy-Item -LiteralPath $cronet -Destination $packageDir
    }

    Invoke-Checked $windeployqt @(
        (Join-Path $packageDir "nekobox.exe"),
        "--dir", $packageDir,
        "--no-translations",
        "--no-system-d3d-compiler",
        "--compiler-runtime",
        "--no-opengl-sw"
    )
    $vcpkgBin = Join-Path $VcpkgRoot "installed\$triplet\bin"
    if (Test-Path -LiteralPath $vcpkgBin) {
        Get-ChildItem -LiteralPath $vcpkgBin -Filter "*.dll" -File |
            Copy-Item -Destination $packageDir -Force
    }
    Get-ChildItem -LiteralPath $BuildDir -Filter "*.dll" -File -ErrorAction SilentlyContinue |
        Copy-Item -Destination $packageDir -Force
    Remove-Item -LiteralPath (Join-Path $packageDir "dxcompiler.dll"), `
        (Join-Path $packageDir "dxil.dll") -Force -ErrorAction SilentlyContinue

    if (-not $SkipXray) {
        $xrayRelease = Get-Content -Raw (Join-Path $scriptDir "xray_release.sh")
        $xrayVersion = [Regex]::Match(
            $xrayRelease, 'XRAY_VERSION="([^"]+)"'
        ).Groups[1].Value
        $xrayAsset = switch ($Architecture) {
            "x64" { "Xray-windows-64.zip" }
            "arm64" { "Xray-windows-arm64-v8a.zip" }
            "x86" { "Xray-windows-32.zip" }
        }
        $xrayHash = [Regex]::Match(
            $xrayRelease,
            [Regex]::Escape($xrayAsset) + '\) digest=([0-9a-f]+)'
        ).Groups[1].Value
        if (-not $xrayVersion -or -not $xrayHash) {
            Fail "Cannot read the pinned Xray version or checksum."
        }
        $cacheDir = Join-Path $env:LOCALAPPDATA "NekoBox\build-cache"
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        $archive = Join-Path $cacheDir $xrayAsset
        $archiveHash = if (Test-Path -LiteralPath $archive) {
            (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        } else {
            ""
        }
        if ($archiveHash -ne $xrayHash) {
            $url = "https://github.com/XTLS/Xray-core/releases/download/v$xrayVersion/$xrayAsset"
            Invoke-WebRequest -Uri $url -OutFile $archive
            if ((Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $xrayHash) {
                Fail "Downloaded Xray archive failed checksum verification."
            }
        }
        Expand-Archive -LiteralPath $archive -DestinationPath $packageDir -Force
    }

    $requiredFiles = @(
        "nekobox.exe",
        "nekobox_core.exe",
        "Qt6Core.dll",
        "Qt6Gui.dll",
        "Qt6Widgets.dll",
        "platforms\qwindows.dll",
        "srslist.json",
        "public\languages.txt",
        "NekoBox-Portable.cmd"
    )
    if ($goArch -ne "386") {
        $requiredFiles += "libcronet.dll"
    }
    if (-not $SkipXray) {
        $requiredFiles += "xray.exe"
    }
    foreach ($required in $requiredFiles) {
        $candidate = Join-Path $packageDir $required
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -or
            (Get-Item -LiteralPath $candidate).Length -eq 0) {
            Fail "Portable package is missing or has an empty file: $required"
        }
    }

    if ($goArch -ne "386") {
        $config = Join-Path $env:TEMP ("nekobox-naive-" + [Guid]::NewGuid() + ".json")
        @'
{"log":{"level":"error"},"outbounds":[{"type":"naive","tag":"naive","server":"127.0.0.1","server_port":443,"username":"verify","password":"verify","tls":{"enabled":true}}]}
'@ | Set-Content -LiteralPath $config -Encoding ascii
        try {
            Push-Location $packageDir
            Invoke-Checked (Join-Path $packageDir "nekobox_core.exe") `
                @("sing-box", "check", "-c", $config)
        } finally {
            Pop-Location
            Remove-Item -LiteralPath $config -Force -ErrorAction SilentlyContinue
        }
    }

    $archivePath = Join-Path $OutputDir "$packageName.zip"
    Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    Invoke-Checked $python @((Join-Path $scriptDir "package_portable.py"), $packageDir, $archivePath)
    $sha256 = (Get-FileHash $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    "$sha256  $(Split-Path -Leaf $archivePath)" |
        Set-Content -LiteralPath "$archivePath.sha256" -Encoding ascii

    Write-Host "Portable package: $packageDir"
    Write-Host "Archive: $archivePath"
    Write-Host "Checksum: $archivePath.sha256"
}
finally {
    Pop-Location
}
