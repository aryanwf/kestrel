param(
    [string]$Name = "yolo26l_idd",
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$TrainArgs = @()
)

$ErrorActionPreference = "Stop"
$TrainHome = if ($env:KESTREL_TRAIN_HOME) { $env:KESTREL_TRAIN_HOME } else { "C:\Users\xd\dev\kestrel-train" }
$Code = if ($env:KESTREL_DETECTOR_CODE) { $env:KESTREL_DETECTOR_CODE }
        elseif (Test-Path (Join-Path $PSScriptRoot "train.py")) { $PSScriptRoot }
        else { Join-Path $TrainHome "detector" }
$Python = Join-Path $TrainHome ".venv\Scripts\python.exe"
$Last = Join-Path $TrainHome "runs\$Name\weights\last.pt"
$LogDir = Join-Path $TrainHome "logs"
New-Item -ItemType Directory -Force $LogDir | Out-Null
$Log = Join-Path $LogDir ("{0}_{1:yyyyMMdd_HHmmss}.log" -f $Name, (Get-Date))

if (-not ("Kestrel.Power" -as [type])) {
    Add-Type -Namespace Kestrel -Name Power -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint flags);
"@
}
$Continuous = [uint32]"0x80000000"
$SystemRequired = [uint32]"0x00000001"

$env:KESTREL_TRAIN_HOME = $TrainHome
$env:PYTHONUNBUFFERED = "1"
$env:PYTHONIOENCODING = "utf-8"

if (Test-Path $Last) {
    $Arguments = @("train.py", "--name", $Name, "--resume")
    Write-Host "Resuming $Name from $Last"
} else {
    $Arguments = @("train.py", "--name", $Name) + $TrainArgs
    Write-Host "Starting $Name"
}
Write-Host "Code: $Code"
Write-Host "Log: $Log"

[void][Kestrel.Power]::SetThreadExecutionState($Continuous -bor $SystemRequired)
Push-Location $Code
try {
    & $Python @Arguments 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $Log -Append
    $ExitCode = $LASTEXITCODE
} finally {
    Pop-Location
    [void][Kestrel.Power]::SetThreadExecutionState($Continuous)
}
Write-Host "train.py exited with code $ExitCode. Run this script again to resume."
exit $ExitCode
