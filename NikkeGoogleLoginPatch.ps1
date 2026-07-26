[CmdletBinding()]
param(
    [ValidateSet('Install', 'Repair', 'Uninstall', 'Status')]
    [string]$Action = 'Install',

    [ValidateSet('BrowserAssist', 'CredentialResearch')]
    [string]$Mode = 'BrowserAssist',

    [string]$LauncherRoot = '',

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Keep Windows PowerShell 5.1 and cmd.exe on the same encoding when the
# installer is started by double-clicking a batch file.
try {
    $script:Utf8ConsoleEncoding = New-Object Text.UTF8Encoding($false)
    [Console]::InputEncoding = $script:Utf8ConsoleEncoding
    [Console]::OutputEncoding = $script:Utf8ConsoleEncoding
    $OutputEncoding = $script:Utf8ConsoleEncoding
}
catch {
    # Console encoding is cosmetic; patching can continue if a host rejects it.
}

$ScriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($LauncherRoot)) {
    $launcherCandidates = @(
        $ScriptDirectory,
        (Split-Path -Parent $ScriptDirectory)
    )
    $detectedLauncherRoot = $launcherCandidates |
        Where-Object {
            (Test-Path -LiteralPath (Join-Path $_ 'nikke_launcher_google.exe') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $_ 'data\client_ui.vfs') -PathType Leaf)
        } |
        Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($detectedLauncherRoot)) {
        throw @'
Could not locate the NIKKE Google launcher.
Place this repository directly inside the launcher directory, copy its files
next to nikke_launcher_google.exe, or pass -LauncherRoot with the full path.
'@
    }
    $LauncherRoot = $detectedLauncherRoot
}
else {
    if (-not (Test-Path -LiteralPath $LauncherRoot -PathType Container)) {
        throw "Launcher root does not exist: $LauncherRoot"
    }
    $LauncherRoot = (Resolve-Path -LiteralPath $LauncherRoot).Path
}

$VfsPath = Join-Path $LauncherRoot 'data\client_ui.vfs'
$OverridePath = Join-Path $LauncherRoot 'data\client_ui\web\assets\login--index.js'
$PatchStateDirectory = Join-Path $LauncherRoot 'patches\nikke-google-auto-login'
$PatchStatePath = Join-Path $PatchStateDirectory 'state.json'

$PatchFragments = @(
    [pscustomobject]@{
        Name = 'start the official Google browser flow when the Google launcher opens'
        Original = 'case B.Google:g(r.GooglePCQuery);break;'
        Patched = 'case B.Google:H();break;'
    }
)

$OriginalFragment = $PatchFragments[0].Original
$PatchedFragment = $PatchFragments[0].Patched

function Write-Section {
    param([string]$Message)
    Write-Host "`n== $Message ==" -ForegroundColor Cyan
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-BytesSha256 {
    param([Parameter(Mandatory)][byte[]]$Bytes)

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Expand-ZlibPayload {
    param(
        [Parameter(Mandatory)][byte[]]$ArchiveBytes,
        [Parameter(Mandatory)][int64]$PayloadOffset,
        [Parameter(Mandatory)][int]$PayloadLength
    )

    # Windows PowerShell 5.1's DeflateStream expects raw DEFLATE. The VFS
    # records use zlib framing, so omit the two-byte header and Adler-32 tail.
    if ($PayloadLength -le 6) {
        throw "Invalid zlib payload length: $PayloadLength"
    }

    $rawLength = $PayloadLength - 6
    $rawDeflate = New-Object byte[] $rawLength
    [Array]::Copy($ArchiveBytes, $PayloadOffset + 2, $rawDeflate, 0, $rawLength)

    $input = New-Object IO.MemoryStream(,$rawDeflate)
    $output = New-Object IO.MemoryStream
    $deflate = $null
    try {
        $deflate = New-Object IO.Compression.DeflateStream(
            $input,
            [IO.Compression.CompressionMode]::Decompress
        )
        $deflate.CopyTo($output)
        return $output.ToArray()
    }
    finally {
        if ($null -ne $deflate) {
            $deflate.Dispose()
        }
        $input.Dispose()
        $output.Dispose()
    }
}

function Compress-ZlibPayload {
    param([Parameter(Mandatory)][byte[]]$Bytes)

    $output = New-Object IO.MemoryStream
    $deflate = $null
    try {
        # VFS records use zlib framing. DeflateStream on Windows PowerShell 5.1
        # writes raw DEFLATE, so add the zlib header and Adler-32 checksum.
        $output.WriteByte(0x78)
        $output.WriteByte(0x9c)
        $deflate = New-Object IO.Compression.DeflateStream(
            $output,
            [IO.Compression.CompressionLevel]::Optimal,
            $true
        )
        $deflate.Write($Bytes, 0, $Bytes.Length)
        $deflate.Dispose()
        $deflate = $null

        [uint64]$a = 1
        [uint64]$b = 0
        foreach ($value in $Bytes) {
            $a = ($a + $value) % 65521
            $b = ($b + $a) % 65521
        }
        [uint64]$checksum = (($b -shl 16) -bor $a)
        $output.WriteByte([byte](($checksum -shr 24) -band 0xff))
        $output.WriteByte([byte](($checksum -shr 16) -band 0xff))
        $output.WriteByte([byte](($checksum -shr 8) -band 0xff))
        $output.WriteByte([byte]($checksum -band 0xff))
        return $output.ToArray()
    }
    finally {
        if ($null -ne $deflate) {
            $deflate.Dispose()
        }
        $output.Dispose()
    }
}

function Write-PatchedVfs {
    param(
        [Parameter(Mandatory)][int64]$RecordOffset,
        [Parameter(Mandatory)][byte[]]$PatchedModuleBytes
    )

    $archive = [IO.File]::ReadAllBytes($VfsPath)
    $clusterSize = [BitConverter]::ToUInt32($archive, 0x08)
    $clusterCount = [BitConverter]::ToUInt32($archive, [int]$RecordOffset + 4)
    $recordSize = [int64]$clusterCount * [int64]$clusterSize
    $payloadCapacity = $recordSize - 20
    $compressed = Compress-ZlibPayload $PatchedModuleBytes
    if ($compressed.Length -gt $payloadCapacity) {
        throw "Patched login module does not fit its VFS record ($($compressed.Length) > $payloadCapacity bytes)."
    }

    [Array]::Clear($archive, [int]$RecordOffset + 16, [int]$recordSize - 16)
    $lengthBytes = [BitConverter]::GetBytes([uint32]$compressed.Length)
    [Array]::Copy($lengthBytes, 0, $archive, [int]$RecordOffset + 16, 4)
    [Array]::Copy($compressed, 0, $archive, [int]$RecordOffset + 20, $compressed.Length)

    $temporaryPath = "$VfsPath.patching-$PID.tmp"
    try {
        [IO.File]::WriteAllBytes($temporaryPath, $archive)
        Move-Item -LiteralPath $temporaryPath -Destination $VfsPath -Force
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }

    return [pscustomobject]@{
        CompressedLength = $compressed.Length
        PayloadCapacity = $payloadCapacity
    }
}

function Get-OfficialLoginModule {
    if (-not (Test-Path -LiteralPath $VfsPath -PathType Leaf)) {
        throw "Official UI archive not found: $VfsPath"
    }

    $archive = [IO.File]::ReadAllBytes($VfsPath)
    if ($archive.Length -lt 0x1000) {
        throw 'Official UI archive is too small.'
    }

    $magic = [Text.Encoding]::ASCII.GetString($archive, 0, 4)
    if ($magic -ne 'vfs ') {
        throw "Unsupported UI archive signature: '$magic'"
    }

    $clusterSize = [BitConverter]::ToUInt32($archive, 0x08)
    $dataStart = [BitConverter]::ToUInt32($archive, 0x10)
    $dataEnd = [BitConverter]::ToUInt64($archive, 0x20)
    if ($clusterSize -le 0 -or $dataStart -lt 0x40 -or $dataEnd -gt $archive.Length) {
        throw 'The VFS header contains invalid data boundaries.'
    }

    $utf8 = New-Object Text.UTF8Encoding($false, $true)

    # The supported launcher build stores login--index.js at this record.
    # Checking it directly keeps installation fast on Windows PowerShell 5.1.
    $knownLoginRecordOffsets = @([int64]0x650600, [int64]0x64ee00)
    foreach ($candidateOffset in $knownLoginRecordOffsets) {
        if ($candidateOffset + 20 -gt $dataEnd) {
            continue
        }
        if ([Text.Encoding]::ASCII.GetString($archive, [int]$candidateOffset, 4) -ne 'data') {
            continue
        }

        $candidateLength = [BitConverter]::ToUInt32($archive, [int]$candidateOffset + 16)
        try {
            $candidateBytes = Expand-ZlibPayload `
                -ArchiveBytes $archive `
                -PayloadOffset ($candidateOffset + 20) `
                -PayloadLength $candidateLength
            $candidateText = $utf8.GetString($candidateBytes)
            $isLoginModule = $candidateText.Contains('__name:"login"') -and
                $candidateText.Contains('GooglePCQuery') -and
                $candidateText.Contains('login_with_third_channel')
            if ($isLoginModule) {
                return [pscustomobject]@{
                    Text = $candidateText
                    Bytes = $candidateBytes
                    RecordOffset = $candidateOffset
                    Sha256 = Get-BytesSha256 $candidateBytes
                }
            }
        }
        catch {
            # Fall through to the bounded compatibility scan below.
        }
    }

    $offset = [int64]$dataStart
    while ($offset -lt $dataEnd) {
        if ($offset + 20 -gt $archive.Length) {
            break
        }

        $recordMagic = [Text.Encoding]::ASCII.GetString($archive, [int]$offset, 4)
        if ($recordMagic -ne 'data') {
            throw ('Unexpected VFS record at 0x{0:x}: {1}' -f $offset, $recordMagic)
        }

        $clusterCount = [BitConverter]::ToUInt32($archive, [int]$offset + 4)
        $compressedLength = [BitConverter]::ToUInt32($archive, [int]$offset + 16)
        if ($clusterCount -le 0) {
            throw ('Invalid VFS cluster count at 0x{0:x}' -f $offset)
        }

        if (
            $compressedLength -gt 6 -and
            $compressedLength -le 524288 -and
            $offset + 20 + $compressedLength -le $archive.Length
        ) {
            try {
                $expanded = Expand-ZlibPayload `
                    -ArchiveBytes $archive `
                    -PayloadOffset ($offset + 20) `
                    -PayloadLength $compressedLength

                # All currently supported JS modules begin with "import".
                # Avoid decoding binary resources (PNG/WebP/font data) as UTF-8.
                if (
                    $expanded.Length -lt 6 -or
                    [Text.Encoding]::ASCII.GetString($expanded, 0, 6) -ne 'import'
                ) {
                    $offset += [int64]$clusterCount * [int64]$clusterSize
                    continue
                }

                $text = $utf8.GetString($expanded)
                $isLoginModule = $text.Contains('__name:"login"') -and
                    $text.Contains('GooglePCQuery') -and
                    $text.Contains('login_with_third_channel')
                if ($isLoginModule) {
                    return [pscustomobject]@{
                        Text = $text
                        Bytes = $expanded
                        RecordOffset = $offset
                        Sha256 = Get-BytesSha256 $expanded
                    }
                }
            }
            catch [Text.DecoderFallbackException] {
                # Binary resource; keep scanning.
            }
            catch [IO.InvalidDataException] {
                # Some VFS records are stored without zlib compression.
            }
        }

        $offset += [int64]$clusterCount * [int64]$clusterSize
    }

    throw 'Could not find the supported official login module in client_ui.vfs.'
}

function Read-PatchState {
    if (-not (Test-Path -LiteralPath $PatchStatePath -PathType Leaf)) {
        return $null
    }
    return Get-Content -LiteralPath $PatchStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-StateValue {
    param(
        [AllowNull()][object]$State,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $State) {
        return $null
    }
    $property = $State.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Show-Status {
    Write-Section 'NIKKE Google BrowserAssist patch status'

    $state = Read-PatchState
    if ($null -eq $state) {
        Write-Host 'Not installed (no patch state file was found).' -ForegroundColor Yellow
        return
    }
    $patchMode = [string](Get-StateValue $state 'patchMode')
    if ($patchMode -eq 'vfs-record') {
        $actualHash = Get-FileSha256 $VfsPath
        if ($actualHash -eq [string]$state.patchedVfsSha256) {
            Write-Host 'Installed. The VFS login module passed its integrity check.' -ForegroundColor Green
        }
        elseif ($actualHash -eq [string]$state.originalVfsSha256) {
            Write-Host 'The official VFS is present but BrowserAssist is not applied.' -ForegroundColor Yellow
            Write-Host 'Exit the launcher and run Repair-Browser-Assist-Patch.cmd.'
        }
        else {
            Write-Host 'A launcher update or another VFS change was detected.' -ForegroundColor Yellow
            Write-Host 'Do not restore the old backup over the new launcher build.'
            Write-Host 'Exit the launcher and run Repair-Browser-Assist-Patch.cmd.'
            Write-Host "Recorded SHA-256: $($state.patchedVfsSha256)"
            Write-Host "Actual SHA-256:   $actualHash"
        }
    }
    else {
        if (-not (Test-Path -LiteralPath $OverridePath -PathType Leaf)) {
            Write-Host 'Invalid state: the legacy loose-file override is missing.' -ForegroundColor Red
            return
        }
        $actualHash = Get-FileSha256 $OverridePath
        if ($actualHash -eq [string]$state.patchedSha256) {
            Write-Host 'A legacy loose-file override is installed. Reinstall to migrate to the VFS patch.' -ForegroundColor Yellow
        }
        else {
            Write-Host 'Invalid state: another program modified the legacy override.' -ForegroundColor Red
        }
    }

    $recordedLauncherVersion = [string](Get-StateValue $state 'launcherFileVersion')
    if ([string]::IsNullOrWhiteSpace($recordedLauncherVersion)) {
        $recordedLauncherVersion = '(not recorded by this installation)'
    }
    Write-Host "Installed at:     $($state.installedAt)"
    Write-Host "Mode:             $([string](Get-StateValue $state 'mode'))"
    Write-Host "Launcher version: $recordedLauncherVersion"
    Write-Host "Official module:  $($state.officialModuleSha256)"
    Write-Host "Patched archive:  $VfsPath"
}

function Install-Patch {
    if ($Mode -eq 'CredentialResearch') {
        throw @'
CredentialResearch is currently stopped at its security gate:
  - Reading or exporting Chrome, Edge, or Google cookies is not permitted.
  - Local logs do not prove that a replayable, game-scoped token exists.
  - No verified Google token replay entry point has been found in the launcher API.

This mode will not capture or store credentials until all requirements are met.
Use -Mode BrowserAssist to install the verified browser-assistance mode.
'@
    }

    $blockingProcessNames = @(
        'nikke_launcher_google',
        'VersionService',
        'startup_runner'
    )
    $blockingProcesses = Get-Process -Name $blockingProcessNames -ErrorAction SilentlyContinue
    if ($blockingProcesses) {
        $runningNames = ($blockingProcesses.ProcessName | Sort-Object -Unique) -join ', '
        throw "Wait for the launcher update to finish, then exit all launcher and updater processes before continuing. Still running: $runningNames"
    }

    $previousState = Read-PatchState
    if (
        $Action -eq 'Repair' -and
        [string](Get-StateValue $previousState 'patchMode') -eq 'vfs-record' -and
        (Get-FileSha256 $VfsPath) -eq [string](Get-StateValue $previousState 'patchedVfsSha256')
    ) {
        Write-Section 'Repair check complete'
        Write-Host 'BrowserAssist is already installed and its VFS hash is valid.' -ForegroundColor Green
        Write-Host 'No files were changed.'
        return
    }

    if ([string](Get-StateValue $previousState 'patchMode') -eq 'vfs-record') {
        $previousPatchedHash = [string](Get-StateValue $previousState 'patchedVfsSha256')
        $previousBackup = [string](Get-StateValue $previousState 'originalVfsBackup')
        if (
            (Get-FileSha256 $VfsPath) -eq $previousPatchedHash -and
            (Test-Path -LiteralPath $previousBackup -PathType Leaf)
        ) {
            Copy-Item -LiteralPath $previousBackup -Destination $VfsPath -Force
            Remove-Item -LiteralPath $PatchStatePath -Force
            Write-Host 'Restored the official VFS from the previous patch before continuing.'
        }
    }

    Write-Section 'Extracting the official login module'
    $module = Get-OfficialLoginModule
    Write-Host ('Found the login module at VFS record 0x{0:x}; SHA-256 {1}' -f $module.RecordOffset, $module.Sha256)

    $patchedText = $module.Text
    foreach ($fragment in $PatchFragments) {
        if ($patchedText.Contains($fragment.Original)) {
            $patchedText = $patchedText.Replace($fragment.Original, $fragment.Patched)
            continue
        }
        if (-not $patchedText.Contains($fragment.Patched)) {
            throw "The login module no longer contains the expected fragment: $($fragment.Name)."
        }
    }

    foreach ($fragment in $PatchFragments) {
        if (-not $patchedText.Contains($fragment.Patched) -or $patchedText.Contains($fragment.Original)) {
            throw "Post-patch verification failed for fragment: $($fragment.Name)."
        }
    }

    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    $patchedByteLength = $utf8NoBom.GetByteCount($patchedText)
    if ($patchedByteLength -gt $module.Bytes.Length) {
        throw "Patched module exceeds the VFS indexed size ($patchedByteLength > $($module.Bytes.Length) bytes)."
    }
    if ($patchedByteLength -lt $module.Bytes.Length) {
        $patchedText += (' ' * ($module.Bytes.Length - $patchedByteLength))
    }
    $patchedBytes = $utf8NoBom.GetBytes($patchedText)
    if ($patchedBytes.Length -ne $module.Bytes.Length) {
        throw 'The patched module must exactly match the official VFS indexed byte length.'
    }
    $patchedHash = Get-BytesSha256 $patchedBytes

    New-Item -ItemType Directory -Path $PatchStateDirectory -Force | Out-Null

    $existingState = Read-PatchState
    $vfsHashBefore = Get-FileSha256 $VfsPath
    $backupPath = $null
    $existingPatchMode = [string](Get-StateValue $existingState 'patchMode')
    $existingPatchedVfsHash = [string](Get-StateValue $existingState 'patchedVfsSha256')
    $existingVfsBackup = [string](Get-StateValue $existingState 'originalVfsBackup')
    $reinstallingSameVfsPatch = $null -ne $existingState -and
        $existingPatchMode -eq 'vfs-record' -and
        $vfsHashBefore -eq $existingPatchedVfsHash -and
        (Test-Path -LiteralPath $existingVfsBackup -PathType Leaf)
    if ($reinstallingSameVfsPatch) {
        $backupPath = $existingVfsBackup
    }
    else {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupPath = Join-Path $PatchStateDirectory "client_ui.vfs.before-patch-$stamp.bak"
        Copy-Item -LiteralPath $VfsPath -Destination $backupPath
        Write-Host "Backed up the official UI archive: $backupPath"
    }

    $writeResult = Write-PatchedVfs -RecordOffset $module.RecordOffset -PatchedModuleBytes $patchedBytes
    $verificationModule = Get-OfficialLoginModule
    if ((Get-BytesSha256 $verificationModule.Bytes) -ne $patchedHash) {
        Copy-Item -LiteralPath $backupPath -Destination $VfsPath -Force
        throw 'Patched VFS failed its post-write integrity check; the original archive was restored.'
    }

    # Version 1/2 wrote an ignored loose-file override. Remove it only when it
    # is known to belong to that recorded patch.
    if (
        (Test-Path -LiteralPath $OverridePath -PathType Leaf) -and
        $null -ne $existingState -and
        (Get-StateValue $existingState 'patchedSha256') -and
        (Get-FileSha256 $OverridePath) -eq [string](Get-StateValue $existingState 'patchedSha256')
    ) {
        Remove-Item -LiteralPath $OverridePath -Force
    }

    $patchedVfsHash = Get-FileSha256 $VfsPath
    $state = [ordered]@{
        schema = 5
        installedAt = (Get-Date).ToString('o')
        launcherRoot = $LauncherRoot
        launcherFileVersion = (Get-Item -LiteralPath (Join-Path $LauncherRoot 'nikke_launcher_google.exe')).VersionInfo.FileVersion
        patchMode = 'vfs-record'
        mode = $Mode
        recordOffset = ('0x{0:x}' -f $module.RecordOffset)
        originalVfsBackup = $backupPath
        originalVfsSha256 = $vfsHashBefore
        patchedVfsSha256 = $patchedVfsHash
        officialModuleSha256 = $module.Sha256
        patchedModuleSha256 = $patchedHash
        compressedLength = $writeResult.CompressedLength
        payloadCapacity = $writeResult.PayloadCapacity
        behavior = 'Automatically invoke the official Google browser authorization flow when the launcher login component opens; do not capture credentials or bypass Google verification.'
    }
    $stateJson = $state | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($PatchStatePath, $stateJson, $utf8NoBom)

    Write-Section 'Installation complete'
    Write-Host 'BrowserAssist mode is installed.' -ForegroundColor Green
    Write-Host 'Start NIKKE normally. The launcher will invoke the official Google flow and open the system browser.'
    Write-Host 'Google verification must still be completed manually; this mode does not bypass authentication.'
    Write-Host 'The patch does not read or copy Google OAuth tokens, passwords, or browser cookies.'
}

function Uninstall-Patch {
    Write-Section 'Uninstalling the NIKKE Google login patch'
    $state = Read-PatchState
    if ($null -eq $state) {
        Write-Host 'No installed patch state was found.' -ForegroundColor Yellow
        return
    }

    $patchMode = [string](Get-StateValue $state 'patchMode')
    if ($patchMode -eq 'vfs-record') {
        $actualHash = Get-FileSha256 $VfsPath
        if ($actualHash -ne [string]$state.patchedVfsSha256 -and -not $Force) {
            throw 'The UI archive changed after patching. Re-run uninstall with -Force only if you intend to restore the recorded backup.'
        }
        $backupPath = [string]$state.originalVfsBackup
        if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
            throw "The original VFS backup is missing: $backupPath"
        }
        Copy-Item -LiteralPath $backupPath -Destination $VfsPath -Force
        Write-Host 'Restored the official UI archive saved before installation.'
    }
    elseif (Test-Path -LiteralPath $OverridePath -PathType Leaf) {
        $actualHash = Get-FileSha256 $OverridePath
        if ($actualHash -ne [string]$state.patchedSha256 -and -not $Force) {
            throw 'The override was modified after installation. Re-run uninstall with -Force to remove it.'
        }

        $backupPath = [string]$state.originalOverrideBackup
        if ($backupPath -and (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
            Copy-Item -LiteralPath $backupPath -Destination $OverridePath -Force
            Write-Host 'Restored the loose-file override that existed before installation.'
        }
        else {
            Remove-Item -LiteralPath $OverridePath -Force
            Write-Host 'Removed the patch override.'
        }
    }

    Remove-Item -LiteralPath $PatchStatePath -Force
    Write-Host 'Patch removed. The official launcher and login credentials were not modified.' -ForegroundColor Green
}

switch ($Action) {
    'Install' { Install-Patch }
    'Repair' { Install-Patch }
    'Uninstall' { Uninstall-Patch }
    'Status' { Show-Status }
}
