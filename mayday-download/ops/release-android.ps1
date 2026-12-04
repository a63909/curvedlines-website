[CmdletBinding(DefaultParameterSetName = 'ExistingApk')]
param(
    [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int] $ReleaseNumber,
    [Parameter(Mandatory, ParameterSetName = 'ExistingApk')][string] $Apk,
    [Parameter(Mandatory, ParameterSetName = 'ExistingApk')][string] $HomeApk,
    [Parameter(Mandatory, ParameterSetName = 'Build')][ValidateRange(1, 2147483647)][int] $VersionCode,
    [switch] $NotifyInstalled,
    [string] $BuildTools = 'D:/Android_SDK/build-tools/35.0.0',
    [string] $SshTarget = 'root@153.76.172.25',
    [string] $SshKey
)

$ErrorActionPreference = 'Stop'
$showcase = Split-Path $PSScriptRoot -Parent
$repo = (Resolve-Path (Join-Path $showcase '../..')).Path
$releaseTools = Join-Path $repo 'app/release-tools'

if ($PSCmdlet.ParameterSetName -eq 'Build') {
    $java = if ($env:JAVA_HOME) { Join-Path $env:JAVA_HOME 'bin/java.exe' } else { (Get-Command java.exe).Source }
    Push-Location $repo
    try {
        # Use the wallet profile from app/ and compile both APKs together in this working tree.
        $before = & (Join-Path $releaseTools 'Get-MaydayAndroidSourceDigest.ps1')
        & $java -cp 'gradle/wrapper/gradle-wrapper.jar' org.gradle.wrapper.GradleWrapperMain `
            ':app:assembleStdRelease' ':app:assembleStdHome' "-Pcolorchain.versionCode=$VersionCode"
        if ($LASTEXITCODE -ne 0) { throw 'Сборка пары Mayday не удалась.' }
        $after = & (Join-Path $releaseTools 'Get-MaydayAndroidSourceDigest.ps1')
        if ($before -ne $after) { throw 'Общий код изменился во время сборки. Соберите пару заново.' }
    } finally {
        Pop-Location
    }
    $Apk = Join-Path $repo 'app/build/outputs/apk/std/release/app-std-release.apk'
    $HomeApk = Join-Path $repo 'app/build/outputs/apk/std/home/app-std-home.apk'
}

$file = Get-Item -LiteralPath $Apk
$pair = & (Join-Path $releaseTools 'Test-MaydayAndroidPair.ps1') -PublicApk $file.FullName -HomeApk $HomeApk -BuildTools $BuildTools
$version = $pair.VersionName
$digest = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()

$update = $null
if ($NotifyInstalled) {
    $temporaryPath = Join-Path ([IO.Path]::GetTempPath()) ("mayday-release-" + [guid]::NewGuid().ToString('N'))
    $temporaryDirectory = New-Item -ItemType Directory -Path $temporaryPath
    try {
        $approvedArtifact = $file.FullName
        if ($file.Name -cne "mayday-$ReleaseNumber.apk") {
            $approvedArtifact = Join-Path $temporaryDirectory.FullName "mayday-$ReleaseNumber.apk"
            Copy-Item -LiteralPath $file.FullName -Destination $approvedArtifact
        }
        $current = Invoke-RestMethod -Uri 'https://mayday.colorchain.ru/updates/android-std.json' -TimeoutSec 25
        $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($current.payload)) | ConvertFrom-Json
        if ($payload.release -and $pair.VersionCode -le $payload.release.version) {
            throw 'Публичное обновление должно иметь более высокий Android versionCode.'
        }
        $revision = [Math]::Max([DateTimeOffset]::UtcNow.ToUnixTimeSeconds(), [long]($payload.revision + 1))
        $policy = & (Join-Path $releaseTools 'New-MaydayUpdatePolicy.ps1') -Channel android-std `
            -Artifact $approvedArtifact -ApprovedSha256 $digest -Version $pair.VersionCode `
            -Revision $revision -OutputDirectory $temporaryDirectory.FullName -BuildToolsDirectory $BuildTools
        $update = [IO.File]::ReadAllBytes($policy.FullName)
    } finally {
        if ($file.Name -cne "mayday-$ReleaseNumber.apk" -and (Test-Path -LiteralPath $approvedArtifact -PathType Leaf)) {
            Remove-Item -LiteralPath $approvedArtifact
        }
        $policyPath = Join-Path $temporaryDirectory.FullName 'android-std.json'
        if (Test-Path -LiteralPath $policyPath -PathType Leaf) { Remove-Item -LiteralPath $policyPath }
        [IO.Directory]::Delete($temporaryDirectory.FullName)
    }
}

$ssh = [System.Diagnostics.ProcessStartInfo]::new((Get-Command ssh.exe).Source)
$ssh.UseShellExecute = $false
$ssh.RedirectStandardInput = $true
$ssh.RedirectStandardOutput = $true
$ssh.RedirectStandardError = $true
$arguments = @('-T', '-o', 'BatchMode=yes')
if ($SshKey) { $arguments += @('-o', 'IdentitiesOnly=yes', '-i', (Resolve-Path -LiteralPath $SshKey).Path) }
$arguments += @('--', $SshTarget, '/usr/local/sbin/mayday-publish-website-apk',
                '--publish', $ReleaseNumber, $version, $file.Length, $digest)
if ($update) { $arguments += @('--update-bytes', $update.Length) }
foreach ($argument in $arguments) { $ssh.ArgumentList.Add([string] $argument) }

$apkStream = $file.OpenRead()
try {
    $process = [System.Diagnostics.Process]::Start($ssh)
    try {
        $result = $process.StandardOutput.ReadToEndAsync()
        $diagnostic = $process.StandardError.ReadToEndAsync()
        try {
            if ($update) { $process.StandardInput.BaseStream.Write($update, 0, $update.Length) }
            $apkStream.CopyTo($process.StandardInput.BaseStream)
        } catch [System.Management.Automation.MethodInvocationException] {
            if ($_.Exception.InnerException -isnot [System.IO.IOException]) { throw }
        } finally {
            $process.StandardInput.Close()
        }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "Сайт не принял APK. $($diagnostic.Result.Trim())" }
        $reply = $result.Result.Trim()
        $published = ConvertFrom-Json -InputObject $reply
        if ($published.sha256 -ne $digest -or $published.filename -ne "mayday-$ReleaseNumber.apk") {
            throw 'Подтверждение сайта не совпало с отправленным APK.'
        }
    } finally {
        $process.Dispose()
    }
} finally {
    $apkStream.Dispose()
}

$releaseFile = Join-Path $showcase 'dist/release.mjs'
$source = Get-Content -Raw -LiteralPath $releaseFile
$source = $source -replace '(?m)^export const androidRelease = .*;$', "export const androidRelease = $reply;"
[System.IO.File]::WriteAllText($releaseFile, $source)
if ($update) {
    [IO.File]::WriteAllBytes((Join-Path $showcase 'dist/updates/android-std.json'), $update)
}
& node (Join-Path $showcase 'build.mjs')
if ($LASTEXITCODE -ne 0) { throw 'APK опубликован, но локальная витрина не пересобралась.' }
Write-Output "Готово. https://mayday.colorchain.ru/releases/mayday.apk (mayday-$ReleaseNumber.apk)"
