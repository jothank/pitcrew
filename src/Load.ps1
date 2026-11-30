# Dot-source this file to load every PitCrew function into the caller's scope, then call
# Initialize-PcContext. Keeping one list here makes a future single-file build a simple concat.

$script:PcSourceFiles = @(
    'Core\Context.ps1'
    'Core\I18n.ps1'
    'Core\Registry.ps1'
    'Core\Actions.ps1'
    'Core\Tweaks.ps1'
    'Core\RestorePoint.ps1'
    'Core\Pix.ps1'
    'Core\Update.ps1'
    'Core\Stats.ps1'
    'Modules\Drivers.ps1'
    'Modules\Cleanup.ps1'
    'Modules\Apps.ps1'
    'Modules\Maintenance.ps1'
    'Modules\Memory.ps1'
    'Modules\Startup.ps1'
    'Modules\Devices.ps1'
    'Modules\Dashboard.ps1'
    'Modules\Monitor.ps1'
    'Modules\Analysis.ps1'
    'Modules\Updates.ps1'
    'Modules\Kits.ps1'
    'Modules\WindowsUpdate.ps1'
    'Modules\Security.ps1'
    'Modules\DiskSpace.ps1'
    'Modules\Health.ps1'
    'Modules\GameMode.ps1'
    'Modules\Programs.ps1'
    'Modules\Schedule.ps1'
)

foreach ($pcFile in $script:PcSourceFiles) {
    . (Join-Path $PSScriptRoot $pcFile)
}
Remove-Variable pcFile
