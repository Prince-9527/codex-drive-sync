param(
    [Parameter(Mandatory=$true)][ValidateSet('Read','Enable','Save')][string]$Action,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-zA-Z0-9_-]{12,120}$')][string]$Folder,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-f0-9]{64}$')][string]$Pin,
    [ValidatePattern('^\d\d$')][string]$Key,
    [string]$ProjectId,
    [string]$ThreadId,
    [string]$Versions,
    [switch]$Pending,
    [string]$ExpectedRevision
)
$ErrorActionPreference = 'Stop'
$base = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
$file = Join-Path $base 'codex-drive-sync-sidebar.json'
$bindingFile = Join-Path $base 'codex-drive-sync.json'

function Read-LocalConfig([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Linked local configuration'
    }
    return ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path))
}
function Assert-Binding($Value) {
    if ($Value.folder -cne $Folder -or $Value.pin -ne $Pin) { throw 'Sidebar binding mismatch' }
}

if ($Action -eq 'Read' -and !(Test-Path -LiteralPath $file)) {
    Write-Output '{"projects":{}}'
    return
}
Assert-Binding (Read-LocalConfig $bindingFile)
$lock = $null
try {
    if ($Action -ne 'Read') {
        # Serialize the short compare-and-swap only. Never hold a lock across app calls.
        $lock = [IO.FileStream]::new("$file.lock", [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
    }
    $state = [pscustomobject]@{folder=$Folder; pin=$Pin; projects=[pscustomobject]@{}}
    if (Test-Path -LiteralPath $file) {
        $state = Read-LocalConfig $file
        Assert-Binding $state
    }
    if ($Action -eq 'Read') {
        ConvertTo-Json -InputObject $state -Depth 6 -Compress
        return
    }
    if (!$Key -or !$ProjectId) { throw 'Missing project or receipt' }
    $prior = $state.projects.$Key
    if ($Action -eq 'Enable') {
        if ($prior -or $Pending) { throw 'Project already configured or invalid initial state' }
    } else {
        if (!$prior -or !$ExpectedRevision -or $prior.revision -cne $ExpectedRevision) {
            throw 'Sidebar receipt changed, reload before continuing'
        }
        if ($prior.projectId -cne $ProjectId -or ($prior.threadId -and $prior.threadId -cne $ThreadId)) {
            throw 'Sidebar destination changed'
        }
    }
    $uuid = '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    if ($ProjectId -notmatch $uuid -or ($ThreadId -and $ThreadId -notmatch $uuid)) {
        throw 'Invalid Codex destination'
    }
    $names = @(if ($Versions) { $Versions.Split(',') })
    foreach ($name in $names) {
        if ($name -cnotmatch "^cds1-$Key-[a-f0-9-]{36}-\d{17}-[a-f0-9]{64}\.txt$") {
            throw 'Invalid snapshot name'
        }
    }
    $receipt = [pscustomobject]@{
        projectId = $ProjectId
        threadId = [string]$ThreadId
        versions = @(if ($Pending) { $prior.versions } else { $names })
        pendingVersions = @(if ($Pending) { $names })
        pending = $Pending.IsPresent
        revision = [guid]::NewGuid().ToString()
    }
    $state.projects | Add-Member -MemberType NoteProperty -Name $Key -Value $receipt -Force
    $temp = "$file.$($receipt.revision).tmp"
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $state -Depth 6 -Compress), [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($file)) { [IO.File]::Replace($temp,$file,[NullString]::Value) }
    else { [IO.File]::Move($temp,$file) }
    ConvertTo-Json -InputObject $receipt -Depth 4 -Compress
} finally {
    if ($lock) { $lock.Dispose() }
}
