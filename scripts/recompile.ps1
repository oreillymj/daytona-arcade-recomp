# recompile.ps1
#
# PowerShell port of recompile.py.
#
# Recompiles the i960, TGP and sound-board programs from ROMs,
# generates C++ sources, and builds the game.
#
# Run it directly (as zig-setup.ps1 -UsePowerShell does):
#   powershell -ExecutionPolicy Bypass -File scripts\recompile.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\recompile.ps1 -Set daytona -BuildDir build-daytona
#   powershell -ExecutionPolicy Bypass -File scripts\recompile.ps1 -FastInaccuracy
#
# or dot-source it and call the function, which returns the exit code:
#   . .\scripts\recompile.ps1
#   recompile -Set daytona93
#
# -BuildDir is relative to the repository root, or an absolute path.
#
# Exit codes:
#   0 = success
#   1 = build or operational failure
#   3 = ROM set rejected by m2import

$script:RecompileRoot = Split-Path -Parent $PSScriptRoot


function Invoke-RecompileCommand {
    param(
        [Parameter(Mandatory)]
        [string] $FilePath,

        [string[]] $Arguments = @(),

        [switch] $AllowNonZeroExitCode
    )

    Write-Host ("+ {0} {1}" -f $FilePath, ($Arguments -join ' '))

    # Out-Host: the tool's output is shown, and stays out of the caller's return value.
    & $FilePath @Arguments | Out-Host

    $script:LastRecompileExitCode = $LASTEXITCODE

    if ($script:LastRecompileExitCode -ne 0 -and
        -not $AllowNonZeroExitCode) {
        throw "Command failed with exit code $script:LastRecompileExitCode`: $FilePath"
    }
}

function Get-RecompileTool {
    param(
        [Parameter(Mandatory)]
        [string] $Build,

        [Parameter(Mandatory)]
        [string] $Config,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $exe = if ($env:OS -eq 'Windows_NT') {
        "$Name.exe"
    } else {
        $Name
    }

    $candidates = @(
        (Join-Path $Build $exe)
        (Join-Path (Join-Path $Build $Config) $exe)
    )

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    throw "recompile: $Name was not built in $Build"
}

function recompile {
    [CmdletBinding()]
    param(
        [ValidateSet('daytona93', 'daytona')]
        [string] $Set = 'daytona93',

        [string] $BuildDir = 'build',

        [string] $Config = 'Release',

        [switch] $FastInaccuracy
    )

    $root = $script:RecompileRoot
    $build = if ([IO.Path]::IsPathRooted($BuildDir)) {
        $BuildDir
    } else {
        Join-Path $root $BuildDir
    }
    $cache = Join-Path (Join-Path $build 'rom_cache') $Set

    # @( ) around the whole pipeline: one match alone would be a string, and $roms[0] its first letter.
    $roms = @(
        "roms\$Set.zip", "roms\$Set.7z" |
            ForEach-Object { Join-Path $root $_ } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    )

    $buildCommand = @(
        '--build', $build,
        '--config', $Config
    )

    $oldLocation = Get-Location

    try {
        Set-Location -LiteralPath $root

        # Configure the build for the selected ROM set.
        Invoke-RecompileCommand -FilePath 'cmake' -Arguments @(
            '-S', '.',
            '-B', $build,
            "-DM2_ROMSET=$Set"
        )

        # Import ROMs if any required cached files are missing.
        $requiredCacheFiles = @(
            'tgp_program.bin',
            'sound_program.bin',
            'pcm1.bin'
        )

        $cacheComplete = $true

        foreach ($file in $requiredCacheFiles) {
            if (-not (Test-Path -LiteralPath (Join-Path $cache $file) -PathType Leaf)) {
                $cacheComplete = $false
                break
            }
        }

        if (-not $cacheComplete) {
            if ($roms.Count -eq 0) {
                Write-Error "recompile: put your ROM set at roms\$Set.zip (or .7z) first"
                return 1
            }

            Invoke-RecompileCommand -FilePath 'cmake' -Arguments (
                $buildCommand + @('--target', 'm2import')
            )

            $m2import = Get-RecompileTool `
                -Build $build `
                -Config $Config `
                -Name 'm2import'

            
			Invoke-RecompileCommand `
				-FilePath $m2import `
				-Arguments @($roms[0], $cache) `
				-AllowNonZeroExitCode

			if ($script:LastRecompileExitCode -ne 0) {
				Write-Error "recompile: m2import rejected the ROM set."
				return 3
			}
        }

        # Build the three recompilers.
        Invoke-RecompileCommand -FilePath 'cmake' -Arguments (
            $buildCommand + @(
                '--target',
                'm2recomp',
                'm2tgprecomp',
                'm2sndrecomp'
            )
        )

        $m2recomp = Get-RecompileTool -Build $build -Config $Config -Name 'm2recomp'
        $m2tgprecomp = Get-RecompileTool -Build $build -Config $Config -Name 'm2tgprecomp'
        $m2sndrecomp = Get-RecompileTool -Build $build -Config $Config -Name 'm2sndrecomp'

        # Clear generated i960 sources, as the Python script does.
        $gen = Join-Path (Join-Path $build 'gen') $Set

        if (Test-Path -LiteralPath $gen -PathType Container) {
            Get-ChildItem -LiteralPath $gen -File |
                Remove-Item -Force
        } else {
            New-Item -ItemType Directory -Path $gen -Force | Out-Null
        }

        $recompArgs = @(
            (Join-Path $cache 'program.bin'),
            $gen,
            '--seeds',
            "seeds\$Set.txt"
        )

        $hooks = "seeds\${Set}_hooks.txt"

        if (Test-Path -LiteralPath (Join-Path $root $hooks) -PathType Leaf) {
            $recompArgs += @('--hooks', $hooks)
        }

        if ($FastInaccuracy) {
            $recompArgs += '--fast_inaccuracy'
        }

        Invoke-RecompileCommand -FilePath $m2recomp -Arguments $recompArgs

        # Generate TGP C++.
        $tgp = Join-Path (Join-Path $build 'gen') "${Set}_tgp"
        New-Item -ItemType Directory -Path $tgp -Force | Out-Null

        $tgpArgs = @(
            (Join-Path $cache 'tgp_program.bin'),
            (Join-Path $tgp 'tgp_gen.cpp')
        )

        if ($FastInaccuracy) {
            $tgpArgs += '--fast_inaccuracy'
        }

        Invoke-RecompileCommand -FilePath $m2tgprecomp -Arguments $tgpArgs

        # Generate sound-board C++.
        $snd = Join-Path (Join-Path $build 'gen') "${Set}_snd"
        New-Item -ItemType Directory -Path $snd -Force | Out-Null

        Invoke-RecompileCommand -FilePath $m2sndrecomp -Arguments @(
            (Join-Path $cache 'sound_program.bin'),
            (Join-Path $snd 'snd_gen.cpp')
        )

        # Reconfigure to include the newly generated C++ files.
        Invoke-RecompileCommand -FilePath 'cmake' -Arguments @(
            '-S', '.',
            '-B', $build
        )

        # Build the game and check tools.
        Invoke-RecompileCommand -FilePath 'cmake' -Arguments (
            $buildCommand + @('--parallel')
        )

        return 0
    }
    catch {
        Write-Error "recompile: $($_.Exception.Message)"
        return 1
    }
    finally {
        Set-Location -LiteralPath $oldLocation
    }
}

# Run directly (not dot-sourced): recompile with the script's arguments.
# try/catch: a bad argument is an error in the call itself, and must not exit 0.
if ($MyInvocation.InvocationName -ne '.') {
    $recompileExit = 1
    try {
        $recompileExit = recompile @args
    }
    catch {
        Write-Host "recompile: $($_.Exception.Message)" -ForegroundColor Red
    }
    exit $recompileExit
}
