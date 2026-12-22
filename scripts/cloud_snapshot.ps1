# Read a master-scoped snapshot or verify an existing one under this Windows user.
param([string]$VerifyFile)
$ErrorActionPreference = 'Stop'
$baseUri = 'https://salon-board.onrender.com'
$scope = [System.Security.Cryptography.DataProtectionScope]::CurrentUser
$encoding = [System.Text.Encoding]::UTF8
if ($VerifyFile) {
    $file = Get-Item -LiteralPath $VerifyFile
} else {
    $options = @{TimeoutSec=100; MaximumRedirection=0; UserAgent='BodyBalanceBackup/1.0'; Headers=@{Accept='application/json'}}
    $profile = Invoke-RestMethod @options -Uri "$baseUri/api/mobile/session" -Method Post -SessionVariable backupSession
    if ($profile.role -ne 'master' -or !$profile.master_id) { throw 'Invalid master profile' }
    $data = Invoke-RestMethod @options -Uri "$baseUri/api/sync/bootstrap" -WebSession $backupSession
    foreach ($key in 'clients','appointments','breaks','masters','services') {
        if ($data.$key -isnot [array]) { throw "Missing $key" }
    }
    if (!$data.server_time -or $data.masters.id -notcontains $profile.master_id) { throw 'Invalid snapshot' }
    foreach ($row in ($data.appointments + $data.breaks)) {
        if ($row.master_id -ne $profile.master_id) { throw 'Unexpected master' }
    }
    # Never archive master credentials.
    $data.masters = @($data.masters | Select-Object id,uuid,name,color,initials,updated_at,deleted_at,version)
    $bytes = $encoding.GetBytes((ConvertTo-Json -InputObject $data -Depth 30 -Compress))
    $encrypted = [System.Security.Cryptography.ProtectedData]::Protect($bytes,$null,$scope)
    $folder = Join-Path $env:LOCALAPPDATA 'BodyBalance\CloudSnapshots'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $target = Join-Path $folder ("cloud-" + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff') + ".dpapi")
    $stream = [System.IO.File]::Open($target,'CreateNew','Write','None')
    try { $stream.Write($encrypted,0,$encrypted.Length) } finally { $stream.Dispose() }
    $file = Get-Item -LiteralPath $target
}
$plain = [System.Security.Cryptography.ProtectedData]::Unprotect([System.IO.File]::ReadAllBytes($file.FullName),$null,$scope)
if (!$VerifyFile -and ![System.Linq.Enumerable]::SequenceEqual[byte]($plain,$bytes)) { throw 'Readback mismatch' }
$copy = ConvertFrom-Json -InputObject $encoding.GetString($plain)
[pscustomobject]@{
    File=$file.FullName
    ServerTime=$copy.server_time
    ActiveAppointments=@($copy.appointments | Where-Object { !$_.deleted_at }).Count
    ActiveClients=@($copy.clients | Where-Object { !$_.deleted_at }).Count
    ActiveBreaks=@($copy.breaks | Where-Object { !$_.deleted_at }).Count
}
