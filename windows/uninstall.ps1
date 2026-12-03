# Removes everything install.ps1 (and SecFiles 1.x) registered.
$ErrorActionPreference = 'Stop'
$Root = 'Registry::HKEY_CURRENT_USER\Software\Classes'

$Keys = @(
    '.sex', 'SecFiles.File', '*\shell\SecFiles', 'Directory\shell\SecFiles',
    # SecFiles 1.x
    'SexFile', '*\shell\SexifyFile', 'Directory\shell\SexifyDirectory',
    'Directory\Background\shell\SexifyHere', 'Drive\shell\SexifyDrive',
    '*\shell\OpenWithSexHandler'
)

$removed = 0
foreach ($key in $Keys) {
    $path = "$Root\$key"
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Recurse -Force
        $removed++
    }
}

if ($removed -gt 0) {
    if (-not ('SecFiles.Shell' -as [type])) {
        Add-Type -Namespace SecFiles -Name Shell -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll")]
public static extern void SHChangeNotify(uint eventId, uint flags, System.IntPtr item1, System.IntPtr item2);
'@
    }
    [SecFiles.Shell]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
}

Write-Host "SecFiles: removed $removed registry entr$(if ($removed -eq 1) { 'y' } else { 'ies' })."
