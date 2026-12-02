<#
.SYNOPSIS
  Publica uma nova versao do Error404 // Media Console.

.DESCRIPTION
  Faz o fluxo completo de release:
    1. Descobre a versao atual lendo o arquivo "yt".
    2. Calcula ou recebe a nova versao.
    3. Atualiza a versao em yt, yt.ps1, install.sh, install.ps1, README,
       docs/index.html e testes.
    4. Recalcula o checksums.sha256.
    5. Valida a sintaxe e roda os testes.
    6. Faz commit, cria a tag vX.Y.Z e envia main + tag ao GitHub.
    7. Verifica se a release publicada tem os mesmos checksums.

.EXAMPLE
  pwsh tools/release.ps1
  # sobe o patch automaticamente (1.3.1 -> 1.3.2)

.EXAMPLE
  pwsh tools/release.ps1 2.0.0 -Message "feat: nova interface"

.EXAMPLE
  pwsh tools/release.ps1 1.3.5 -DryRun
  # mostra o que seria feito, sem alterar nada

.EXAMPLE
  pwsh tools/release.ps1 1.3.5 -SkipTests -SkipPush
  # atualiza os arquivos, commita e cria a tag local, sem enviar
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Version = '',

    [string]$Message = '',

    [switch]$SkipTests,
    [switch]$SkipPush,
    [switch]$SkipVerify,
    [switch]$Force,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$ProjectDir = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $ProjectDir

function Find-Git {
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            'C:\Program Files\Git\cmd\git.exe',
            'C:\Program Files (x86)\Git\cmd\git.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    throw 'git nao encontrado. Instale o Git ou adicione-o ao PATH.'
}

function Find-Bash {
    $cmd = Get-Command bash -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            'C:\Program Files\Git\bin\bash.exe',
            'C:\Program Files\Git\usr\bin\bash.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

$Git = Find-Git

function Invoke-GitOutput {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & $Git @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') falhou (codigo $LASTEXITCODE)"
    }
    return $output
}

function Invoke-Git {
    param([Parameter(Mandatory)][string[]]$Arguments)
    & $Git @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') falhou (codigo $LASTEXITCODE)"
    }
}

$ytPath = Join-Path $ProjectDir 'yt'
$ps1Path = Join-Path $ProjectDir 'yt.ps1'
$installShPath = Join-Path $ProjectDir 'install.sh'
$installPs1Path = Join-Path $ProjectDir 'install.ps1'

# --- Versao atual -----------------------------------------------------------
if (-not (Test-Path -LiteralPath $ytPath)) {
    throw "Arquivo yt nao encontrado em $ProjectDir"
}
$ytText = [IO.File]::ReadAllText($ytPath)
$versionMatch = [regex]::Match($ytText, 'VERSION="(\d+\.\d+\.\d+)"')
if (-not $versionMatch.Success) {
    throw 'Nao foi possivel ler VERSION="x.y.z" do arquivo yt.'
}
$current = $versionMatch.Groups[1].Value

# --- Nova versao ------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($Version)) {
    $parts = $current.Split('.')
    $Version = '{0}.{1}.{2}' -f [int]$parts[0], [int]$parts[1], ([int]$parts[2] + 1)
}
$Version = $Version.Trim().TrimStart('v', 'V')
if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Versao invalida: '$Version'. Use o formato X.Y.Z (ex.: 1.3.2)."
}
if ($Version -eq $current) {
    throw "A nova versao ($Version) e igual a atual. Informe uma versao diferente."
}

# --- Checagens de repositorio ----------------------------------------------
$dirty = Invoke-GitOutput @('status', '--porcelain')
$branch = (Invoke-GitOutput @('rev-parse', '--abbrev-ref', 'HEAD')).Trim()
$existingTag = Invoke-GitOutput @('tag', '--list', "v$Version")

$commitMessage = if ([string]::IsNullOrWhiteSpace($Message)) { "release: v$Version" } else { $Message }

Write-Host ''
Write-Host "Release: v$current -> v$Version" -ForegroundColor Cyan
Write-Host "Branch : $branch"
Write-Host "Mensagem: $commitMessage"
Write-Host ''

if ($DryRun) {
    Write-Host 'Modo -DryRun: nenhuma alteracao sera feita.' -ForegroundColor Yellow
    if ($dirty -and -not $Force) {
        Write-Host '  AVISO: ha alteracoes nao commitadas; a release real pediria confirmacao para inclui-las.' -ForegroundColor Yellow
    }
    if ($branch -ne 'main' -and -not $Force) {
        Write-Host "  AVISO: branch atual e '$branch'; a release real exigiria -Force." -ForegroundColor Yellow
    }
    if ($existingTag) {
        Write-Host "  AVISO: a tag v$Version ja existe; escolha outra versao." -ForegroundColor Yellow
    }
    Write-Host 'Arquivos que seriam atualizados:'
    foreach ($f in @('yt', 'yt.ps1', 'install.sh', 'install.ps1', 'README.md', 'docs/index.html', 'tests/test.sh', 'tests/test-windows.ps1')) {
        Write-Host "  - $f"
    }
    Write-Host 'Depois: checksums.sha256, testes, commit, tag e push.'
    exit 0
}

if ($dirty) {
    Write-Host 'Alteracoes nao commitadas que entrarao no commit de release:' -ForegroundColor Yellow
    foreach ($line in $dirty) { Write-Host "  $line" -ForegroundColor DarkGray }
    if (-not $Force) {
        $resp = Read-Host 'Continuar e incluir essas alteracoes no commit? [s/N]'
        if ($resp -notmatch '^[sSyY]$') {
            throw 'Release cancelada. Faça commit antes ou use -Force.'
        }
    }
}
if ($branch -ne 'main' -and -not $Force) {
    throw "Branch atual '$branch' nao e 'main'. Use -Force para continuar mesmo assim."
}
if ($existingTag) {
    throw "A tag v$Version ja existe. Escolha outra versao."
}

# --- Atualizacao dos arquivos ----------------------------------------------
function Update-VersionInFile {
    param(
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)][string]$Old,
        [Parameter(Mandatory)][string]$New
    )
    $path = Join-Path $ProjectDir $FileName
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Warning "Arquivo nao encontrado: $FileName"
        return
    }
    $bytes = [IO.File]::ReadAllBytes($path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [IO.File]::ReadAllText($path)
    $pattern = '(?<![\d.])' + [regex]::Escape($Old) + '(?![\d.])'
    $matches = [regex]::Matches($text, $pattern)
    if ($matches.Count -eq 0) {
        Write-Warning "Nenhuma ocorrencia de $Old em $FileName"
        return
    }
    $newText = [regex]::Replace($text, $pattern, $New)
    $encoding = New-Object System.Text.UTF8Encoding($hasBom)
    [IO.File]::WriteAllText($path, $newText, $encoding)
    Write-Host ("  {0}: {1} ocorrencia(s)" -f $FileName, $matches.Count) -ForegroundColor DarkGray
}

Write-Host 'Atualizando versoes...' -ForegroundColor Cyan
foreach ($file in @(
        'yt',
        'yt.ps1',
        'install.sh',
        'install.ps1',
        'README.md',
        'docs/index.html',
        'tests/test.sh',
        'tests/test-windows.ps1')) {
    Update-VersionInFile -FileName $file -Old $current -New $Version
}

# --- Checksums --------------------------------------------------------------
function Update-Checksums {
    $path = Join-Path $ProjectDir 'checksums.sha256'
    if (-not (Test-Path -LiteralPath $path)) {
        throw 'checksums.sha256 nao encontrado.'
    }
    $lines = [IO.File]::ReadAllLines($path)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $m = [regex]::Match($line, '^([0-9a-fA-F]{64})\s+\*?(.+)$')
        if ($m.Success) {
            $file = $m.Groups[2].Value.Trim()
            $full = Join-Path $ProjectDir $file
            if (Test-Path -LiteralPath $full) {
                $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $full).Hash.ToLowerInvariant()
                $out.Add("$hash  $file")
                Write-Host ("  checksum {0}: {1}..." -f $file, $hash.Substring(0, 12)) -ForegroundColor DarkGray
                continue
            }
        }
        $out.Add($line)
    }
    [IO.File]::WriteAllText($path, (($out -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

Write-Host 'Atualizando checksums...' -ForegroundColor Cyan
Update-Checksums

# --- Testes -----------------------------------------------------------------
function Assert-PowerShellFiles {
    foreach ($Name in @('yt.ps1', 'install.ps1')) {
        $path = Join-Path $ProjectDir $Name
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        if ($errors.Count) {
            throw "Erro de sintaxe em ${Name}: $($errors[0].Message)"
        }
    }

    $ps1Bytes = [IO.File]::ReadAllBytes($ps1Path)
    $ps1HasBom = ($ps1Bytes.Length -ge 3 -and $ps1Bytes[0] -eq 0xEF -and $ps1Bytes[1] -eq 0xBB -and $ps1Bytes[2] -eq 0xBF)
    if (-not $ps1HasBom) { throw 'yt.ps1 precisa de BOM UTF-8.' }

    $installBytes = [IO.File]::ReadAllBytes($installPs1Path)
    $installHasBom = ($installBytes.Length -ge 3 -and $installBytes[0] -eq 0xEF -and $installBytes[1] -eq 0xBB -and $installBytes[2] -eq 0xBF)
    if ($installHasBom) { throw 'install.ps1 nao pode ter BOM UTF-8.' }
}

function Invoke-Tests {
    Assert-PowerShellFiles
    Write-Host '  sintaxe dos .ps1 OK' -ForegroundColor Green

    $psCommand = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $psCommand) { $psCommand = Get-Command powershell.exe -ErrorAction SilentlyContinue }
    if ($psCommand) {
        & $psCommand.Source -NoLogo -NoProfile -File (Join-Path $ProjectDir 'tests/test-windows.ps1')
        if ($LASTEXITCODE -ne 0) { throw 'Testes PowerShell falharam.' }
        Write-Host '  testes PowerShell OK' -ForegroundColor Green
    }

    $Bash = Find-Bash
    if ($Bash) {
        & $Bash -n $ytPath $installShPath (Join-Path $ProjectDir 'tests/test.sh')
        if ($LASTEXITCODE -ne 0) { throw 'Sintaxe bash falhou.' }
        Write-Host '  sintaxe bash OK' -ForegroundColor Green

        $shellcheck = Get-Command shellcheck -ErrorAction SilentlyContinue
        if ($shellcheck) {
            & $shellcheck.Source $ytPath $installShPath (Join-Path $ProjectDir 'tests/test.sh')
            if ($LASTEXITCODE -ne 0) { throw 'shellcheck falhou.' }
            Write-Host '  shellcheck OK' -ForegroundColor Green
        } else {
            Write-Host '  shellcheck ausente (o CI roda no Linux)' -ForegroundColor DarkGray
        }

        if ($IsLinux -or $IsMacOS) {
            & $Bash (Join-Path $ProjectDir 'tests/test.sh')
            if ($LASTEXITCODE -ne 0) { throw 'Testes bash falharam.' }
            Write-Host '  testes bash OK' -ForegroundColor Green
        } else {
            Write-Host '  suite bash completa fica para o CI Linux (no Windows o python3 e um alias falso)' -ForegroundColor DarkGray
        }
    } else {
        Write-Host '  bash ausente: pulei a validacao bash' -ForegroundColor Yellow
    }
}

if ($SkipTests) {
    Write-Host 'Testes pulados (-SkipTests).' -ForegroundColor Yellow
} else {
    Write-Host 'Rodando testes...' -ForegroundColor Cyan
    Invoke-Tests
}

# --- Commit, tag e push -----------------------------------------------------
Write-Host 'Commitando...' -ForegroundColor Cyan
Invoke-Git @('add', '-A')
Invoke-Git @('commit', '-m', $commitMessage)
$commitHash = (Invoke-GitOutput @('rev-parse', '--short', 'HEAD')).Trim()

Invoke-Git @('tag', '-a', "v$Version", '-m', "v$Version")
Write-Host "  commit $commitHash, tag v$Version" -ForegroundColor DarkGray

if ($SkipPush) {
    Write-Host 'Push pulado (-SkipPush). A tag foi criada localmente.' -ForegroundColor Yellow
} else {
    Write-Host 'Enviando main e tag ao GitHub...' -ForegroundColor Cyan
    Invoke-Git @('push', 'origin', 'main')
    Invoke-Git @('push', 'origin', "v$Version")

    if (-not $SkipVerify) {
        Write-Host 'Verificando a release publicada...' -ForegroundColor Cyan
        $url = "https://raw.githubusercontent.com/stack-Error404/yt-downloader-cli/v$Version/checksums.sha256"
        $remote = $null
        for ($attempt = 1; $attempt -le 6; $attempt++) {
            try {
                $remote = (Invoke-WebRequest -Uri $url -TimeoutSec 20 -UseBasicParsing).Content
                if ($remote) { break }
            } catch {
                Start-Sleep -Seconds 2
            }
        }
        if (-not $remote) {
            Write-Warning 'Nao foi possivel baixar o checksums da release ainda (propagacao do GitHub). Verifique manualmente.'
        } else {
            $localMap = @{}
            foreach ($line in ([IO.File]::ReadAllText((Join-Path $ProjectDir 'checksums.sha256')) -split "`n")) {
                $m = [regex]::Match($line, '^([0-9a-f]{64})\s+\*?(.+)$')
                if ($m.Success) { $localMap[$m.Groups[2].Value.Trim()] = $m.Groups[1].Value }
            }
            $remoteMap = @{}
            foreach ($line in ($remote -split "`n")) {
                $m = [regex]::Match($line, '^([0-9a-f]{64})\s+\*?(.+)$')
                if ($m.Success) { $remoteMap[$m.Groups[2].Value.Trim()] = $m.Groups[1].Value }
            }
            foreach ($file in @('yt', 'yt.ps1')) {
                if ($localMap[$file] -ne $remoteMap[$file]) {
                    throw "Checksum remoto de $file nao confere. Release inconsistente."
                }
            }
            Write-Host '  release verificada: checksums remotos batem.' -ForegroundColor Green
        }
    }
}

Write-Host ''
Write-Host "Release v$Version publicada com sucesso." -ForegroundColor Green
Write-Host "A opcao 11 (Atualizar do GitHub) nos clientes ja consegue instalar a v$Version."
