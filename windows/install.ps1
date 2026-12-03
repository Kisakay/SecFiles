# Registers SecFiles for the current user: .sex file type and Explorer
# context menu entries for files and folders. No admin rights needed.
param(
    [Parameter(Mandatory = $true)]
    [string]$ExecutablePath
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ExecutablePath)) {
    Write-Error "Executable not found: $ExecutablePath"
    exit 1
}
$Exe = (Resolve-Path -LiteralPath $ExecutablePath).Path
$Root = 'Registry::HKEY_CURRENT_USER\Software\Classes'
$MenuText = 'Encrypt / decrypt with SecFiles'

function Set-Key([string]$Path, [hashtable]$Values) {
    New-Item -Path $Path -Force | Out-Null
    foreach ($name in $Values.Keys) {
        Set-ItemProperty -LiteralPath $Path -Name $name -Value $Values[$name]
    }
}

# Entries written by SecFiles 1.x.
$Legacy = @(
    '.sex', 'SexFile',
    '*\shell\SexifyFile', 'Directory\shell\SexifyDirectory',
    'Directory\Background\shell\SexifyHere', 'Drive\shell\SexifyDrive',
    '*\shell\OpenWithSexHandler'
)
foreach ($key in $Legacy) {
    $path = "$Root\$key"
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}

# .sex file type: double-click decrypts.
Set-Key "$Root\.sex" @{ '(Default)' = 'SecFiles.File'; 'Content Type' = 'application/x-secfiles' }
Set-Key "$Root\SecFiles.File" @{ '(Default)' = 'SecFiles encrypted file' }
Set-Key "$Root\SecFiles.File\DefaultIcon" @{ '(Default)' = "$Exe,0" }
Set-Key "$Root\SecFiles.File\shell\open" @{ '(Default)' = 'Decrypt with SecFiles' }
Set-Key "$Root\SecFiles.File\shell\open\command" @{ '(Default)' = "`"$Exe`" decrypt --pause `"%1`"" }

# Context menu on any file and on folders: encrypts plain files,
# decrypts .sex files, asks for mixed folders.
foreach ($key in @('*\shell\SecFiles', 'Directory\shell\SecFiles')) {
    Set-Key "$Root\$key" @{ '(Default)' = $MenuText; 'Icon' = "$Exe,0" }
    Set-Key "$Root\$key\command" @{ '(Default)' = "`"$Exe`" --pause `"%1`"" }
}

# Tell Explorer that associations changed (SHCNE_ASSOCCHANGED).
if (-not ('SecFiles.Shell' -as [type])) {
    Add-Type -Namespace SecFiles -Name Shell -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll")]
public static extern void SHChangeNotify(uint eventId, uint flags, System.IntPtr item1, System.IntPtr item2);
'@
}
[SecFiles.Shell]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)

Write-Host "SecFiles registered for $env:USERNAME ($Exe)."
