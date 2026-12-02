param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CliArgs
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$Version = '1.3.1'
$ProjectUrl = 'https://github.com/stack-Error404/yt-downloader-cli'
$GitHubApiTags = 'https://api.github.com/repos/stack-Error404/yt-downloader-cli/tags?per_page=100'
$GitHubRaw = 'https://raw.githubusercontent.com/stack-Error404/yt-downloader-cli'
$DownloadDir = if ($env:YT_DOWNLOAD_DIR) { $env:YT_DOWNLOAD_DIR } else { Join-Path (Join-Path $HOME 'Downloads') 'YouTube' }
$CookiesFromBrowser = ''

$StateDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Error404MediaConsole' } else { Join-Path $HOME '.local/share/error404-media-console' }
$MinVersionFile = Join-Path $StateDir 'min-version.txt'

function Test-VersionGt([string]$A, [string]$B) {
    try { return ([version]$A) -gt ([version]$B) } catch { return $false }
}

# Bloqueia a execução se uma atualização já confirmada tornou esta cópia obsoleta.
# É uma checagem local (sem rede), então nunca falha por indisponibilidade de internet.
function Assert-MinVersion {
    if (-not (Test-Path -LiteralPath $MinVersionFile)) { return }
    $min = (Get-Content -LiteralPath $MinVersionFile -Raw -ErrorAction SilentlyContinue)
    if (-not $min) { return }
    $min = $min.Trim()
    if ($min -and (Test-VersionGt $min $Version)) {
        [Console]::Error.WriteLine("Esta cópia (v$Version) foi substituída por uma atualização já confirmada (v$min ou mais recente).")
        [Console]::Error.WriteLine('Abra um novo PowerShell (o PATH já deve apontar para a versão nova) ou reinstale com install.ps1.')
        exit 1
    }
}
Assert-MinVersion

# Reconhece links e URIs do Spotify e devolve o tipo e o id do recurso.
function Get-SpotifyTarget([string]$Url) {
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    $value = $Url.Trim()
    if ($value -match '^spotify:(playlist|album|track):([A-Za-z0-9]+)') {
        return @{ Kind = $Matches[1]; Id = $Matches[2] }
    }
    if ($value -notmatch '^[a-z][a-z0-9+.-]*://') { $value = "https://$value" }
    try { $uri = [Uri]$value } catch { return $null }
    $hostName = $uri.Host.ToLowerInvariant()
    if ($hostName -notin @('open.spotify.com', 'play.spotify.com')) { return $null }
    if ($uri.AbsolutePath -match '^/(playlist|album|track)/([A-Za-z0-9]+)') {
        return @{ Kind = $Matches[1]; Id = $Matches[2] }
    }
    return $null
}

function Show-Usage {
    @"
Error404 // Media Console v$Version

Uso: yt [opções]

Opções:
  -h, --help                 Mostra esta ajuda
  -v, --version              Mostra a versão
  -d, --download-dir PASTA   Usa outra pasta nesta execução
  --cookies-from-browser B   Lê cookies do navegador B (ex.: firefox)
  --spotify-list URL         Lista as faixas de uma playlist/album/faixa do Spotify

Sem opções, abre o menu interativo.
"@
}

# Le a lista de faixas de uma playlist/album/faixa do Spotify.
# Usa a API oficial quando ha credenciais; senao le a pagina publica (embed).
function Get-SpotifyTracks([string]$Kind, [string]$Id) {
    $clientId = $env:SPOTIFY_CLIENT_ID
    $clientSecret = $env:SPOTIFY_CLIENT_SECRET
    if ($clientId -and $clientSecret) {
        try {
            return Get-SpotifyTracksFromApi $Kind $Id $clientId $clientSecret
        } catch {
            Write-Host "API do Spotify indisponivel ($($_.Exception.Message)); usando a pagina publica." -ForegroundColor Yellow
        }
    }
    return Get-SpotifyTracksFromEmbed $Kind $Id
}

function New-SpotifyTrackRow([int]$Index, [string]$Title, [string]$Artist, [string]$Album, [int]$DurationMs) {
    return [pscustomobject]@{ Index = $Index; Title = $Title; Artist = $Artist; Album = $Album; DurationMs = $DurationMs }
}

function Get-SpotifyTracksFromApi([string]$Kind, [string]$Id, [string]$ClientId, [string]$ClientSecret) {
    $pair = "${ClientId}:${ClientSecret}"
    $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    $token = Invoke-RestMethod -Method Post -Uri 'https://accounts.spotify.com/api/token' -Headers @{ Authorization = "Basic $basic" } -Body @{ grant_type = 'client_credentials' } -TimeoutSec 20
    $headers = @{ Authorization = "Bearer $($token.access_token)" }
    $tracks = New-Object System.Collections.Generic.List[object]
    $name = ''
    if ($Kind -eq 'track') {
        $single = Invoke-RestMethod -Uri "https://api.spotify.com/v1/tracks/$Id" -Headers $headers -TimeoutSec 20
        $name = $single.name
        $tracks.Add((New-SpotifyTrackRow 1 $single.name (($single.artists | ForEach-Object { $_.name }) -join ', ') $single.album.name $single.duration_ms))
        return [pscustomobject]@{ Name = $name; Tracks = $tracks.ToArray() }
    }
    if ($Kind -eq 'album') {
        $album = Invoke-RestMethod -Uri "https://api.spotify.com/v1/albums/$Id" -Headers $headers -TimeoutSec 20
        $name = $album.name
        $url = "https://api.spotify.com/v1/albums/$Id/tracks?limit=50&offset=0"
    } else {
        $info = Invoke-RestMethod -Uri "https://api.spotify.com/v1/playlists/$Id?fields=name" -Headers $headers -TimeoutSec 20
        $name = $info.name
        $url = "https://api.spotify.com/v1/playlists/$Id/tracks?limit=100&offset=0"
    }
    while ($url) {
        $page = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 30
        foreach ($item in $page.items) {
            if ($Kind -eq 'album') { $track = $item } else { $track = $item.track }
            if ($null -eq $track) { continue }
            if ($track.PSObject.Properties.Name -contains 'is_local' -and $track.is_local) { continue }
            $tracks.Add((New-SpotifyTrackRow ($tracks.Count + 1) $track.name (($track.artists | ForEach-Object { $_.name }) -join ', ') $track.album.name $track.duration_ms))
        }
        $url = $page.next
    }
    return [pscustomobject]@{ Name = $name; Tracks = $tracks.ToArray() }
}

function Get-SpotifyTracksFromEmbed([string]$Kind, [string]$Id) {
    $uri = "https://open.spotify.com/embed/$Kind/$Id"
    $response = Invoke-WebRequest -Uri $uri -Headers @{ 'User-Agent' = 'Mozilla/5.0' } -TimeoutSec 30 -UseBasicParsing
    $match = [regex]::Match($response.Content, '(?s)<script id="__NEXT_DATA__" type="application/json">(.*?)</script>')
    if (-not $match.Success) { throw 'Nao foi possivel ler a pagina do Spotify.' }
    $json = $match.Groups[1].Value | ConvertFrom-Json
    $entity = $json.props.pageProps.state.data.entity
    $rows = New-Object System.Collections.Generic.List[object]
    $index = 0
    if ($Kind -eq 'track' -or -not $entity.trackList) {
        $artist = if ($entity.artists) { (($entity.artists | ForEach-Object { $_.name }) -join ', ') } else { '' }
        $title = if ($entity.title) { $entity.title } else { $entity.name }
        $album = if ($entity.name) { $entity.name } else { $title }
        $duration = if ($entity.duration) { [int]$entity.duration } else { 0 }
        $rows.Add((New-SpotifyTrackRow 1 $title $artist $album $duration))
    } else {
        foreach ($entry in $entity.trackList) {
            if ($entry.PSObject.Properties.Name -contains 'isPlayable' -and -not $entry.isPlayable) { continue }
            $index++
            $artist = ($entry.subtitle -replace [char]0x00A0, ' ')
            $rows.Add((New-SpotifyTrackRow $index $entry.title $artist $entity.name ([int]$entry.duration)))
        }
    }
    return [pscustomobject]@{ Name = $entity.name; Tracks = $rows.ToArray() }
}

function Format-SpotifyDuration([int]$Milliseconds) {
    $total = [int][Math]::Floor($Milliseconds / 1000)
    return ('{0}:{1:00}' -f [int][Math]::Floor($total / 60), ($total % 60))
}

# Imprime a lista de faixas e devolve o codigo de saida (0 = ok, 2 = erro).
function Show-SpotifyList([string]$Url) {
    $target = Get-SpotifyTarget $Url
    if (-not $target) {
        [Console]::Error.WriteLine('Link do Spotify invalido. Use um link de playlist, album ou faixa.')
        return 2
    }
    try {
        $result = Get-SpotifyTracks $target.Kind $target.Id
    } catch {
        [Console]::Error.WriteLine("Falha ao ler o Spotify: $($_.Exception.Message)")
        return 2
    }
    if (-not $result.Tracks -or $result.Tracks.Count -eq 0) {
        [Console]::Error.WriteLine('Nenhuma faixa encontrada.')
        return 2
    }
    Write-Host $result.Name -ForegroundColor Red
    foreach ($track in $result.Tracks) {
        Write-Host ('{0:00}  {1} - {2}  ({3})' -f $track.Index, $track.Artist, $track.Title, (Format-SpotifyDuration $track.DurationMs))
    }
    return 0
}



# Converte "1,3,5-8" (ou vazio / "tudo") em uma lista de faixas, na ordem original.
function Select-SpotifyTracks($Tracks, [string]$Selection) {
    $wanted = @{}
    if ([string]::IsNullOrWhiteSpace($Selection) -or $Selection.Trim() -match '^(t|tudo|all|\*)$') {
        foreach ($track in $Tracks) { $wanted[$track.Index] = $true }
    } else {
        foreach ($part in ($Selection -split ',')) {
            $piece = $part.Trim()
            if ($piece -match '^(\d+)\s*-\s*(\d+)$') {
                $first = [int]$Matches[1]
                $last = [int]$Matches[2]
                if ($first -gt $last) { $swap = $first; $first = $last; $last = $swap }
                foreach ($track in $Tracks) {
                    if ($track.Index -ge $first -and $track.Index -le $last) { $wanted[$track.Index] = $true }
                }
            } elseif ($piece -match '^\d+$') {
                $wanted[[int]$piece] = $true
            }
        }
    }
    return @($Tracks | Where-Object { $wanted.ContainsKey($_.Index) })
}

function ConvertTo-SafeFileName([string]$Name) {
    $safe = $Name -replace '[\\/:*?"<>|]', '_'
    $safe = ($safe -replace '\s+', ' ').Trim()
    if ($safe.Length -gt 100) { $safe = $safe.Substring(0, 100).Trim() }
    if (-not $safe) { $safe = 'sem-nome' }
    return $safe
}

# Procura a faixa no YouTube e devolve o id do video com duracao mais proxima.
function Find-YouTubeMatch($Track) {
    $query = "ytsearch5:$($Track.Artist) - $($Track.Title)"
    $lines = & yt-dlp --ignore-config --no-warnings --skip-download --print "%(id)s`t%(title)s`t%(duration)s" $query 2>$null
    if (-not $lines) { return $null }
    $targetSeconds = [int][Math]::Floor($Track.DurationMs / 1000)
    $best = $null
    $bestDiff = [double]::MaxValue
    foreach ($line in @($lines)) {
        $fields = $line -split "`t"
        if ($fields.Count -lt 3) { continue }
        $seconds = 0.0
        if (-not [double]::TryParse($fields[2], [ref]$seconds)) { continue }
        $diff = [Math]::Abs($seconds - $targetSeconds)
        if ($diff -lt $bestDiff) { $bestDiff = $diff; $best = $fields[0] }
    }
    if ($null -eq $best) { return $null }
    if ($bestDiff -gt 60) { Write-Host ('  aviso: melhor resultado tem {0:N0}s de diferenca' -f $bestDiff) -ForegroundColor Yellow }
    return $best
}

# Baixa o audio do video e regrava as tags com os metadados do Spotify.
function Save-SpotifyTrack($Track, [string]$VideoId, [string]$DestDir) {
    $fileName = ('{0:00} - {1} - {2}.mp3' -f $Track.Index, (ConvertTo-SafeFileName $Track.Artist), (ConvertTo-SafeFileName $Track.Title))
    $finalPath = Join-Path $DestDir $fileName
    if (Test-Path -LiteralPath $finalPath) {
        Write-Host '  ja existe, pulando' -ForegroundColor DarkGray
        return 'skipped'
    }
    $tempDir = Join-Path ([IO.Path]::GetTempPath()) ('yt-spotify-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    try {
        $tempPattern = Join-Path $tempDir 'audio.%(ext)s'
        & yt-dlp --ignore-config --no-playlist --no-warnings --no-progress -f 'bestaudio/best' -x --audio-format mp3 --audio-quality 0 -o $tempPattern "https://www.youtube.com/watch?v=$VideoId" | Out-Null
        $tempMp3 = Join-Path $tempDir 'audio.mp3'
        if (-not (Test-Path -LiteralPath $tempMp3)) { return 'failed' }
        & ffmpeg -y -loglevel error -i $tempMp3 -c copy -metadata "title=$($Track.Title)" -metadata "artist=$($Track.Artist)" -metadata "album=$($Track.Album)" -metadata "track=$($Track.Index)" $finalPath | Out-Null
        if (Test-Path -LiteralPath $finalPath) { return 'ok' }
        return 'failed'
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue -LiteralPath $tempDir
    }
}

# $AutoSelect = 'auto' baixa todas as faixas sem perguntar (modo fila);
# 'interactive' (padrão) pede a seleção de faixas ao usuário.
function Spotify-DownloadOne([string]$Url, [string]$AutoSelect = 'interactive') {
    Clear-Menu
    Write-Host 'Spotify (playlist, album ou faixa em MP3)' -ForegroundColor Red
    Write-Host 'O audio vem do YouTube; os metadados vem do Spotify.' -ForegroundColor DarkGray
    $target = Get-SpotifyTarget $Url
    if (-not $target) {
        Write-Host 'Link do Spotify invalido. Use playlist, album ou faixa.' -ForegroundColor Red
        if ($AutoSelect -ne 'auto') { Pause-Menu }
        return $false
    }
    try {
        $result = Get-SpotifyTracks $target.Kind $target.Id
    } catch {
        Write-Host "Falha ao ler o Spotify: $($_.Exception.Message)" -ForegroundColor Red
        if ($AutoSelect -ne 'auto') { Pause-Menu }
        return $false
    }
    if (-not $result.Tracks -or $result.Tracks.Count -eq 0) {
        Write-Host 'Nenhuma faixa encontrada.' -ForegroundColor Red
        if ($AutoSelect -ne 'auto') { Pause-Menu }
        return $false
    }
    Write-Host "`n$($result.Name) - $($result.Tracks.Count) faixas`n" -ForegroundColor Cyan
    foreach ($track in $result.Tracks) {
        Write-Host ('{0:00}  {1} - {2}  ({3})' -f $track.Index, $track.Artist, $track.Title, (Format-SpotifyDuration $track.DurationMs))
    }
    if ($AutoSelect -eq 'auto') {
        Write-Host "`nBaixando todas as $($result.Tracks.Count) faixas da fila...`n" -ForegroundColor Green
        $picked = @($result.Tracks)
    } else {
        $selection = Read-Host "`nFaixas (ENTER = todas, ex.: 1,3,5-8)"
        $picked = @(Select-SpotifyTracks $result.Tracks $selection)
    }
    if ($picked.Count -eq 0) {
        Write-Host 'Nenhuma faixa selecionada.' -ForegroundColor Red
        if ($AutoSelect -ne 'auto') { Pause-Menu }
        return $false
    }
    $destDir = Join-Path (Join-Path $DownloadDir 'Spotify') (ConvertTo-SafeFileName $result.Name)
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    Write-Host "`n$($picked.Count) faixa(s) para: $destDir`n" -ForegroundColor Cyan
    $ok = 0
    $skipped = 0
    $failed = @()
    $position = 0
    foreach ($track in $picked) {
        $position++
        Write-Host ('[{0}/{1}] {2} - {3}' -f $position, $picked.Count, $track.Artist, $track.Title) -ForegroundColor White
        $videoId = Find-YouTubeMatch $track
        if (-not $videoId) {
            Write-Host '  nao encontrado no YouTube' -ForegroundColor Yellow
            $failed += "$($track.Artist) - $($track.Title)"
            continue
        }
        $status = Save-SpotifyTrack $track $videoId $destDir
        if ($status -eq 'ok') { $ok++ }
        elseif ($status -eq 'skipped') { $skipped++ }
        else {
            Write-Host '  falhou ao baixar' -ForegroundColor Yellow
            $failed += "$($track.Artist) - $($track.Title)"
        }
    }
    Write-Host "`nConcluido: $ok baixada(s), $skipped ja existia(m), $($failed.Count) falha(s)." -ForegroundColor Green
    foreach ($item in $failed) { Write-Host "  falhou: $item" -ForegroundColor Yellow }
    if ($AutoSelect -ne 'auto') { Complete-Download 0 }
    return $true
}

function Start-SpotifyDownload {
    if (-not (Read-Url)) { Pause-Menu; return }
    Spotify-DownloadOne $script:Url
}

function Add-ToSpotifyQueue {
    # Loop: permite adicionar vários links sem voltar ao menu principal.
    while ($true) {
        Clear-Menu
        Write-Host 'Adicionar link do Spotify a fila' -ForegroundColor Red
        Write-Host 'Cole o link da playlist, album ou faixa do Spotify (ou digite "voltar").' -ForegroundColor DarkGray
        $url = Read-Host 'Cole o link'
        if ([string]::IsNullOrWhiteSpace($url)) {
            Write-Host 'Link vazio.' -ForegroundColor Red
            continue
        }
        if ($url.Trim().ToLowerInvariant() -eq 'voltar') {
            Write-Host 'Retornando ao menu...'
            Pause-Menu
            return
        }
        $target = Get-SpotifyTarget $url
        if (-not $target) {
            Write-Host 'Link do Spotify invalido. Use playlist, album ou faixa.' -ForegroundColor Red
            Pause-Menu
            continue
        }
        $script:SpotifyQueue.Add($url.Trim()) | Out-Null
        Write-Host "`n=== Fila Spotify atual ($($script:SpotifyQueue.Count) itens) ===" -ForegroundColor Cyan
        for ($i = 0; $i -lt $script:SpotifyQueue.Count; $i++) {
            Write-Host ("  {0}: {1}" -f ($i + 1), $script:SpotifyQueue[$i])
        }
        $again = Read-Host "`nDeseja adicionar outro link? [s/ENTER para continuar, n para voltar ao menu]"
        if ($again -and $again.Trim().ToLowerInvariant() -notin @('s', 'sim')) {
            Write-Host 'Retornando ao menu...'
            Pause-Menu
            return
        }
    }
}

function Process-SpotifyQueue {
    Clear-Menu
    if ($script:SpotifyQueue.Count -eq 0) {
        Write-Host 'A fila Spotify esta vazia.' -ForegroundColor Cyan
        Pause-Menu
        return
    }
    Write-Host "Processando fila Spotify ($($script:SpotifyQueue.Count) item(ns))..." -ForegroundColor Cyan
    Write-Host 'Os itens serao processados automaticamente em sequencia.' -ForegroundColor Cyan
    $total = $script:SpotifyQueue.Count
    for ($i = 0; $i -lt $total; $i++) {
        $url = $script:SpotifyQueue[$i]
        Write-Host "=================================================="
        Write-Host ("PROCESSANDO ITEM {0}/{1}: {2}" -f ($i + 1), $total, $url)
        Write-Host "=================================================="
        $ok = Spotify-DownloadOne $url 'auto'
        if (-not $ok) { Write-Host 'Falha ao processar este item, seguindo para o proximo.' -ForegroundColor Yellow }
        if ($i -lt $total - 1) {
            Write-Host "`nPronto. Iniciando proximo item automaticamente em 3 segundos..." -ForegroundColor Cyan
            Start-Sleep -Seconds 3
        }
    }
    $script:SpotifyQueue.Clear()
    Write-Host "`nProcessamento da fila concluido. Fila limpa." -ForegroundColor Green
    Pause-Menu
}


for ($i = 0; $i -lt $CliArgs.Count; $i++) {
    switch ($CliArgs[$i]) {
        { $_ -in '-h', '--help' } { Show-Usage; exit 0 }
        { $_ -in '-v', '--version' } { "yt $Version"; exit 0 }
        { $_ -in '-d', '--download-dir' } {
            if ($i + 1 -ge $CliArgs.Count -or [string]::IsNullOrWhiteSpace($CliArgs[$i + 1]) -or $CliArgs[$i + 1].StartsWith('-')) {
                [Console]::Error.WriteLine("Erro: $($CliArgs[$i]) exige uma pasta.")
                exit 2
            }
            $i++
            $DownloadDir = $CliArgs[$i]
        }
        { $_ -like '--download-dir=*' } {
            $DownloadDir = $_.Substring('--download-dir='.Length)
            if ([string]::IsNullOrWhiteSpace($DownloadDir) -or $DownloadDir.StartsWith('-')) {
                [Console]::Error.WriteLine('Erro: --download-dir exige uma pasta válida.')
                exit 2
            }
        }
        '--cookies-from-browser' {
            if ($i + 1 -ge $CliArgs.Count -or [string]::IsNullOrWhiteSpace($CliArgs[$i + 1]) -or $CliArgs[$i + 1].StartsWith('-')) {
                [Console]::Error.WriteLine('Erro: --cookies-from-browser exige um navegador.')
                exit 2
            }
            $i++
            $CookiesFromBrowser = $CliArgs[$i]
        }
        { $_ -like '--cookies-from-browser=*' } {
            $CookiesFromBrowser = $_.Substring('--cookies-from-browser='.Length)
            if ([string]::IsNullOrWhiteSpace($CookiesFromBrowser) -or $CookiesFromBrowser.StartsWith('-')) {
                [Console]::Error.WriteLine('Erro: --cookies-from-browser exige um navegador válido.')
                exit 2
            }
        }
        { $_ -in '--spotify-list' } {
            if ($i + 1 -ge $CliArgs.Count -or [string]::IsNullOrWhiteSpace($CliArgs[$i + 1]) -or $CliArgs[$i + 1].StartsWith('-')) {
                [Console]::Error.WriteLine('Erro: --spotify-list exige um link do Spotify.')
                exit 2
            }
            $i++
            exit (Show-SpotifyList $CliArgs[$i])
        }
        { $_ -like '--spotify-list=*' } { exit (Show-SpotifyList $_.Substring('--spotify-list='.Length)) }
        default {
            [Console]::Error.WriteLine((Show-Usage))
            exit 2
        }
    }
}

$OutputDir = $DownloadDir.Replace('%', '%%')
$script:Url = ''
$script:SpotifyQueue = [System.Collections.Generic.List[string]]::new()

function Assert-Dependencies {
    $missing = @()
    if (-not (Get-Command yt-dlp -ErrorAction SilentlyContinue)) { $missing += 'yt-dlp' }
    if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { $missing += 'ffmpeg' }
    if ($missing.Count) {
        throw "Dependências ausentes: $($missing -join ', '). Execute novamente install.ps1 ou use winget."
    }
    New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
}

function Clear-Menu {
    if (-not $env:NO_COLOR) { Clear-Host }
}

function Read-Url {
    $script:Url = Read-Host 'Cole o link'
    if ([string]::IsNullOrWhiteSpace($script:Url)) {
        Write-Host 'Link vazio.' -ForegroundColor Red
        return $false
    }
    return $true
}

function Get-PlatformLabel([string]$Url) {
    if ($Url -notmatch '^[a-z][a-z0-9+.-]*://') { $Url = "https://$Url" }
    try { $urlHost = ([Uri]$Url).Host.ToLowerInvariant() } catch { return 'yt-dlp (detecção automática)' }
    switch ($urlHost) {
        { $_ -in 'youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtu.be' } { return 'YouTube' }
        { $_ -in 'tiktok.com', 'www.tiktok.com', 'vm.tiktok.com' } { return 'TikTok' }
        { $_ -in 'instagram.com', 'www.instagram.com' } { return 'Instagram' }
        { $_ -in 'facebook.com', 'www.facebook.com', 'm.facebook.com', 'fb.watch', 'www.facebook.watch' } { return 'Facebook' }
        { $_ -in 'twitter.com', 'www.twitter.com', 'x.com', 'www.x.com' } { return 'X/Twitter' }
    }
    return 'yt-dlp (detecção automática)'
}

function Pause-Menu {
    [void](Read-Host 'Pressione ENTER para voltar ao menu')
}

function Open-DownloadFolder {
    Start-Process explorer.exe -ArgumentList $DownloadDir
}

function Complete-Download([int]$Status) {
    if ($Status -eq 0) {
        Write-Host "`nDownload concluído. Arquivos em: $DownloadDir" -ForegroundColor Green
    } else {
        Write-Host "`nO download não foi concluído (código $Status)." -ForegroundColor Red
        Write-Host 'Se o site exigir login ou o conteúdo for privado, escolha a opção 10 no menu para usar os cookies do navegador.' -ForegroundColor Cyan
    }
    while ($true) {
        $choice = Read-Host "`n[1] Abrir pasta  [2] Voltar ao menu  [0] Sair"
        switch ($choice) {
            '1' { Open-DownloadFolder }
            { $_ -in '2', '' } { return }
            '0' { exit 0 }
            default { Write-Host 'Opção inválida.' -ForegroundColor Red }
        }
    }
}

function Configure-BrowserCookies {
    Clear-Menu
    Write-Host 'Usar cookies do navegador' -ForegroundColor Red
    Write-Host "`nUse esta opção se o site pedir login ou indicar que o conteúdo é privado."
    Write-Host 'Feche o navegador escolhido antes de continuar.'
    $choice = Read-Host "`n[1] Firefox  [2] Chrome  [3] Edge  [4] Brave  [0] Cancelar`nEscolha"
    $browser = switch ($choice) {
        '1' { 'firefox' }
        '2' { 'chrome' }
        '3' { 'edge' }
        '4' { 'brave' }
        '0' { return }
        '' { return }
        default { Write-Host 'Opção inválida.' -ForegroundColor Red; Pause-Menu; return }
    }
    $script:CookiesFromBrowser = $browser
    Write-Host "`nCookies configurados para: $browser"
    Write-Host 'Os próximos downloads desta sessão usarão essa conta.'
    Pause-Menu
}

function Start-Download([string]$Mode, [bool]$Playlist) {
    Clear-Menu
    Write-Host $Mode -ForegroundColor Red
    if (-not (Read-Url)) { Pause-Menu; return }
    $platform = Get-PlatformLabel $script:Url
    $arguments = @('--ignore-config', '--embed-metadata')
    if ($Playlist) {
        $arguments += @('--yes-playlist', '-o', "$OutputDir/%(playlist_title,playlist_id|Playlist)s/%(playlist_index|0)02d - %(title)s [%(id)s].%(ext)s")
    } else {
        $arguments += @('--no-playlist', '-o', "$OutputDir/%(title)s [%(id)s].%(ext)s")
    }
    if ($Mode -eq 'MP3') {
        $arguments += @('-x', '--audio-format', 'mp3', '--audio-quality', '0', '--embed-thumbnail')
    } else {
        $arguments += @('-f', 'bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b', '--merge-output-format', 'mp4', '--remux-video', 'mp4')
    }
    if ($CookiesFromBrowser) { $arguments += @('--cookies-from-browser', $CookiesFromBrowser) }
    Write-Host "`n$platform — iniciando...`n"
    & yt-dlp @arguments '--' $script:Url
    Complete-Download $LASTEXITCODE
}

function Start-TikTokDownload {
    Clear-Menu
    Write-Host 'TikTok (vídeo individual)' -ForegroundColor Red
    if (-not (Read-Url)) { Pause-Menu; return }
    $arguments = @(
        '--ignore-config', '--no-playlist', '--embed-metadata',
        '-f', 'bv*+ba/b', '--merge-output-format', 'mp4', '--remux-video', 'mp4',
        '-o', "$OutputDir/TikTok/%(uploader,channel|TikTok)s - %(title)s [%(id)s].%(ext)s"
    )
    if ($CookiesFromBrowser) { $arguments += @('--cookies-from-browser', $CookiesFromBrowser) }
    & yt-dlp @arguments '--' $script:Url
    Complete-Download $LASTEXITCODE
}

function Select-Quality {
    Clear-Menu
    Write-Host 'Escolher qualidade (vídeo individual MP4)' -ForegroundColor Red
    if (-not (Read-Url)) { Pause-Menu; return }
    $formatArguments = @('--ignore-config', '--no-playlist')
    if ($CookiesFromBrowser) { $formatArguments += @('--cookies-from-browser', $CookiesFromBrowser) }
    $formatArguments += @('-F', '--', $script:Url)
    & yt-dlp @formatArguments
    if ($LASTEXITCODE -ne 0) { Write-Host 'Falha ao buscar formatos.' -ForegroundColor Red; Pause-Menu; return }
    $video = Read-Host 'Código do formato de vídeo'
    if ($video -notmatch '^[A-Za-z0-9_.-]+$') { Write-Host 'Código de vídeo inválido.' -ForegroundColor Red; Pause-Menu; return }
    $audio = Read-Host 'Código do formato de áudio (ENTER = automático)'
    if ($audio -and $audio -notmatch '^[A-Za-z0-9_.-]+$') { Write-Host 'Código de áudio inválido.' -ForegroundColor Red; Pause-Menu; return }
    $selector = if ($audio) { "$video+$audio" } else { "$video+bestaudio/$video" }
    $arguments = @(
        '--ignore-config', '--no-playlist', '-f', $selector,
        '--merge-output-format', 'mp4', '--remux-video', 'mp4', '--embed-metadata',
        '-o', "$OutputDir/%(title)s [%(id)s].%(ext)s"
    )
    if ($CookiesFromBrowser) { $arguments += @('--cookies-from-browser', $CookiesFromBrowser) }
    & yt-dlp @arguments '--' $script:Url
    Complete-Download $LASTEXITCODE
}

function Update-Dependencies {
    Clear-Menu
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host 'winget não está disponível. Atualize yt-dlp e ffmpeg manualmente.' -ForegroundColor Red
        Pause-Menu
        return
    }
    winget upgrade --id yt-dlp.yt-dlp --exact --accept-package-agreements --accept-source-agreements
    winget upgrade --id Gyan.FFmpeg --exact --accept-package-agreements --accept-source-agreements
    Pause-Menu
}

# Baixa a tag $Tag (versão $NewVersion), valida o SHA-256 e a sintaxe, e só então
# substitui o script instalado. Nunca executa o conteúdo baixado antes dessa validação.
function Install-Update([string]$Tag, [string]$NewVersion) {
    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) {
        Write-Host 'Não foi possível localizar o arquivo do script para atualizar.' -ForegroundColor Red
        return $false
    }
    $dir = Split-Path -Parent $selfPath
    $tmp = Join-Path $dir ('.yt.update.' + [Guid]::NewGuid().ToString('N') + '.ps1')
    try {
        $baseUrl = "$GitHubRaw/$Tag"
        Invoke-WebRequest -Uri "$baseUrl/yt.ps1" -OutFile $tmp -TimeoutSec 30 -ErrorAction Stop | Out-Null
        $manifest = (Invoke-WebRequest -Uri "$baseUrl/checksums.sha256" -TimeoutSec 30 -ErrorAction Stop).Content
        $match = [regex]::Match($manifest, '(?im)^([0-9a-f]{64})\s+\*?yt\.ps1$')
        if (-not $match.Success) {
            Write-Host 'Checksum de yt.ps1 não encontrado na versão remota.' -ForegroundColor Red
            return $false
        }
        $expected = $match.Groups[1].Value
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash
        if ($actual -ne $expected) {
            Write-Host 'Falha de integridade: SHA-256 inesperado para a nova versão.' -ForegroundColor Red
            return $false
        }
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) {
            Write-Host 'A nova versão baixada tem erro de sintaxe; atualização cancelada.' -ForegroundColor Red
            return $false
        }
        Move-Item -Force -LiteralPath $tmp -Destination $selfPath
        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        Set-Content -LiteralPath $MinVersionFile -Value $NewVersion -NoNewline
        return $true
    } catch {
        Write-Host "Falha ao baixar ou instalar a nova versão: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        Remove-Item -Force -ErrorAction SilentlyContinue -LiteralPath $tmp
    }
}

function Get-LatestVersionTag {
    try {
        $tags = Invoke-RestMethod -Uri $GitHubApiTags -Headers @{ 'User-Agent' = 'yt-downloader-cli'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 10 -ErrorAction Stop
    } catch {
        return $null
    }
    $candidates = @($tags | Where-Object { $_.name -match '^v\d+\.\d+\.\d+$' } | ForEach-Object { $_.name })
    if ($candidates.Count -eq 0) { return '' }
    $best = $candidates[0]
    foreach ($t in $candidates) {
        if (Test-VersionGt ($t.TrimStart('v')) ($best.TrimStart('v'))) { $best = $t }
    }
    return $best
}

function Invoke-SelfUpdate {
    Clear-Menu
    Write-Host 'Atualizar do GitHub' -ForegroundColor Red
    Write-Host "Consultando as releases em $ProjectUrl...`n"
    $tag = Get-LatestVersionTag
    if ($null -eq $tag) {
        Write-Host 'Não foi possível verificar atualizações agora (rede indisponível ou GitHub inacessível).' -ForegroundColor Red
        Write-Host "Tente novamente mais tarde; sua instalação atual (v$Version) continua funcionando normalmente."
        Pause-Menu
        return
    }
    if ($tag -eq '') {
        Write-Host 'Não foi possível encontrar tags de versão no GitHub.' -ForegroundColor Red
        Pause-Menu
        return
    }
    $latest = $tag.TrimStart('v')
    $selfPath = $PSCommandPath
    Write-Host "`nVersao no GitHub:" -ForegroundColor Red
    Write-Host "  Instalada:  v$Version"
    Write-Host "  Disponivel: v$latest" -ForegroundColor Green
    Write-Host "  Arquivo:    $selfPath"
    Write-Host "  Detalhes:   $ProjectUrl/tree/$tag`n" -ForegroundColor Cyan

    if (Test-VersionGt $Version $latest) {
        Write-Host "Sua copia local (v$Version) e mais nova que a ultima release (v$latest)." -ForegroundColor Cyan
        Write-Host 'Nada a fazer - a versao local sera mantida.'
        Pause-Menu
        return
    }

    if (Test-VersionGt $latest $Version) {
        $resp = Read-Host "Baixar a v$latest do GitHub e substituir a copia instalada? [s/N]"
    } else {
        Write-Host "Voce ja esta na v$Version." -ForegroundColor Green
        $resp = Read-Host 'Baixar e substituir a copia instalada por esta versao exata (reinstalar)? [s/N]'
    }
    if ($resp -notmatch '^[sSyY]$') {
        Write-Host 'Atualização cancelada.'
        Pause-Menu
        return
    }
    if (Install-Update $tag $latest) {
        Write-Host "`nCopia substituida por v$latest." -ForegroundColor Green
        Write-Host 'Encerrando para aplicar a nova versão — execute yt novamente.'
        exit 0
    }
    Pause-Menu
}

function Show-About {
    Clear-Menu
    Write-Host "ERROR404 // MEDIA CONSOLE v$Version" -ForegroundColor Red
    Write-Host "`nCriado por Error404"
    Write-Host "Projeto: $ProjectUrl"
    Write-Host 'YouTube, TikTok e outras plataformas reconhecidas pelo yt-dlp.'
    Write-Host "Downloads: $DownloadDir"
    Write-Host 'Use apenas conteúdo que você tem direito de baixar.'
    Pause-Menu
}

# ---------------------------------------------------------------------------
# Interface do menu (visual ERROR-404): moldura, banner, barra de seleção.
# Precisa de terminal com cores 24 bits (Windows Terminal, PowerShell 7 ou
# Windows 10+); caso contrário, o menu numerado simples é usado (também com
# NO_COLOR=1, sem console interativo ou YT_MENU=simple).
# ---------------------------------------------------------------------------
$Esc = [string][char]27
$FReset = "${Esc}[0m${Esc}[48;2;0;0;0m"
$FBold = "${Esc}[1m"
$CBorder = "${Esc}[38;2;29;74;36m"
$CLine = "${Esc}[38;2;58;74;64m"
$CDivider = "${Esc}[38;2;76;32;38m"
$CDim = "${Esc}[38;2;132;148;137m"
$CRed = "${Esc}[38;2;255;45;70m"
$CPink = "${Esc}[38;2;255;51;85m"
$CGreen = "${Esc}[38;2;93;255;56m"
$CCyan = "${Esc}[38;2;94;231;255m"
$CWhite = "${Esc}[38;2;228;238;229m"
$CSelected = "${Esc}[48;2;93;255;56m${Esc}[38;2;0;0;0m"

$MenuLabels = @(
    'Vídeo MP4', 'Áudio MP3', 'Playlist MP4', 'Playlist MP3', 'Escolher qualidade',
    'TikTok', 'Abrir pasta de downloads', 'Atualizar dependências', 'Sobre',
    'Usar cookies do navegador', 'Atualizar do GitHub', 'Spotify (playlist MP3)',
    'Fila Spotify: Adicionar link', 'Fila Spotify: Baixar tudo', 'Sair'
)
$MenuCodes = @(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 0)

# Smiley em 14 colunas x 11 linhas de pontos Braille (gerado por tools/gen-banner.py).
# Cada célula tem 3 dígitos hexadecimais: máscara Braille (2) e intensidade do vermelho (1).
$SmileyRows = @(
    '000 000 000 36a f6a ffa f6a e4a c49 408 000 000 000 000'
    '000 000 000 000 c0b c4d 000 099 19b 3ba a6c 40d 000 000'
    '000 808 f4b 1ec 0ba 097 000 000 000 000 000 39b c6c 000'
    '80b 7ec 019 000 c08 409 000 80a e4c e4b 409 000 39a 46c'
    'feb 078 000 bea 1ba 0bb 000 08a 017 b9a 03b 000 000 ff9'
    'b9a c79 000 b8a 80a 000 000 000 80a f8a 000 000 a0c 07c'
    '000 3bc e6b 788 b89 1fc 76b 3fa 0bc 017 80b f4a 0fb 000'
    '000 000 08b 3bb f6a e4b e7b e4b 34b 7eb 0bc 000 000 000'
    '000 000 000 000 189 000 000 000 000 47a 000 000 000 000'
    '000 000 000 000 000 000 000 000 000 479 000 000 000 000'
    '000 000 000 000 000 000 000 000 000 078 000 000 000 000'
)
$Art404 = @(
    '██  ██  ████  ██  ██',
    '██  ██ ██  ██ ██  ██',
    '██████ ██  ██ ██████',
    '    ██ ██  ██     ██',
    '    ██  ████      ██'
)
$script:SmileyLines = $null

function Get-VisibleLength([string]$Text) {
    return ($Text -replace "$([char]27)\[[0-9;]*m", '').Length
}

function Format-Pad([string]$Text, [int]$Width) {
    $missing = $Width - (Get-VisibleLength $Text)
    if ($missing -gt 0) { return $Text + (' ' * $missing) }
    return $Text
}

function Format-Center([string]$Text, [int]$Width) {
    $left = [int][Math]::Floor(($Width - (Get-VisibleLength $Text)) / 2)
    if ($left -lt 0) { $left = 0 }
    return (' ' * $left) + $Text
}

# Converte o smiley em linhas ANSI: um caractere Braille por célula, cor pela intensidade.
function Get-SmileyLines {
    if ($script:SmileyLines) { return $script:SmileyLines }
    $levelFg = foreach ($level in 0..15) {
        $green = [int][Math]::Floor($level * $level * 40 / 225)
        $blue = [int][Math]::Floor($level * $level * 62 / 225)
        "${Esc}[38;2;$([int]($level * 255 / 15));$green;$($blue)m"
    }
    $result = foreach ($row in $SmileyRows) {
        $line = New-Object System.Text.StringBuilder
        foreach ($cell in $row.Split(' ')) {
            $mask = [Convert]::ToInt32($cell.Substring(0, 2), 16)
            if ($mask -eq 0) {
                [void]$line.Append(' ')
            } else {
                $level = [Convert]::ToInt32($cell.Substring(2, 1), 16)
                [void]$line.Append($levelFg[$level]).Append([char](0x2800 + $mask))
            }
        }
        $line.ToString() + $FReset
    }
    $script:SmileyLines = @($result)
    return $script:SmileyLines
}

# Monta as linhas do quadro para um terminal $Cols x $Rows com o item $Selected marcado.
# Devolve $null quando a janela é pequena demais para a moldura.
function New-Frame([int]$Selected, [int]$Cols, [int]$Rows) {
    $w = [Math]::Min(76, $Cols - 2)
    if ($w -lt 44) { return $null }
    $n = $MenuCodes.Count
    $header = 0
    if ($w -ge 66 -and $Rows -ge (22 + $n)) { $header = 11 }
    elseif ($w -ge 66 -and $Rows -ge (17 + $n)) { $header = 6 }
    if ($Rows -lt (11 + $n + $header)) { return $null }

    $pad = ' ' * [int][Math]::Floor(($Cols - $w - 2) / 2)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $line = { param([string]$Inner) $lines.Add($pad + $CBorder + '│' + $FReset + (Format-Pad $Inner $w) + $CBorder + '│' + $FReset) }

    $lines.Add($pad + $CBorder + '┌' + ('─' * $w) + '┐' + $FReset)
    $dots = " ${CRed}●${FReset} ${CGreen}●${FReset} ${CGreen}●${FReset}"
    & $line ((Format-Pad $dots ($w - 14)) + "${CDim}/dev/tty — yt ${FReset}")

    if ($header -eq 11) {
        $smiley = Get-SmileyLines
        for ($i = 0; $i -lt 11; $i++) {
            $right = switch ($i) {
                { $_ -ge 1 -and $_ -le 5 } { "   ${CPink}${FBold}$($Art404[$_ - 1])${FReset}" }
                7 { "   ${CWhite}${FBold}ERROR-404${FReset}" }
                8 { "   ${CDim}O sinal foi perdido no caminho.${FReset}" }
                9 { "   ${CDim}Console online.${FReset}" }
                default { '' }
            }
            & $line ((Format-Pad ((' ' * 8) + $smiley[$i]) 30) + "${CDivider}│${FReset}" + $right)
        }
    } elseif ($header -eq 6) {
        for ($i = 0; $i -lt 6; $i++) {
            $right = switch ($i) {
                2 { "   ${CWhite}${FBold}ERROR-404${FReset}" }
                3 { "   ${CDim}O sinal foi perdido no caminho.${FReset}" }
                4 { "   ${CDim}Console online.${FReset}" }
                default { '' }
            }
            $left = ''
            if ($i -ge 1) { $left = "   ${CPink}${FBold}$($Art404[$i - 1])${FReset}" }
            & $line ((Format-Pad $left 26) + "${CDivider}│${FReset}" + $right)
        }
    }

    & $line ''
    & $line (Format-Center "${CRed}${FBold}ERROR404 // MEDIA CONSOLE${FReset}" $w)
    & $line (Format-Center "${CRed}[ v${Version} ]${FReset}" $w)
    $rule = '  ' + $CLine + ('─' * ($w - 4)) + $FReset
    & $line $rule
    & $line "  ${CCyan}status: online // select an option${FReset}"
    for ($i = 0; $i -lt $MenuCodes.Count; $i++) {
        $num = '{0:00}' -f $MenuCodes[$i]
        if ($i -eq $Selected) {
            & $line ('  ' + $CSelected + (Format-Pad " $num  $($MenuLabels[$i])" ($w - 4)) + $FReset)
        } else {
            & $line "   ${CRed}${num}${CGreen}  $($MenuLabels[$i])${FReset}"
        }
    }
    & $line ''
    & $line $rule
    $short = $DownloadDir
    if ($HOME -and $short.StartsWith($HOME, [StringComparison]::OrdinalIgnoreCase)) { $short = '~' + $short.Substring($HOME.Length) }
    $max = $w - 4 - 11 - 3
    if ($short.Length -gt $max) { $short = '…' + $short.Substring($short.Length - ($max - 1)) }
    & $line "  ${CDim}downloads: ${short}_ ${Esc}[5m${CWhite}█${FReset}"
    $lines.Add($pad + $CBorder + '└' + ('─' * $w) + '┘' + $FReset)
    return $lines.ToArray()
}

function Write-Frame([string[]]$Lines, [bool]$Clear) {
    $out = New-Object System.Text.StringBuilder
    [void]$out.Append($FReset).Append("${Esc}[H")
    if ($Clear) { [void]$out.Append("${Esc}[2J") }
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        [void]$out.Append($Lines[$i]).Append("${Esc}[K")
        if ($i -lt $Lines.Count - 1) { [void]$out.Append("`r`n") }
    }
    [void]$out.Append("${Esc}[J")
    [Console]::Out.Write($out.ToString())
}

function Enable-VirtualTerminal {
    try {
        Add-Type -Namespace Yt -Name Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int handle);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr handle, out int mode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr handle, int mode);
'@
        $handle = [Yt.Native]::GetStdHandle(-11)
        $mode = 0
        if (-not [Yt.Native]::GetConsoleMode($handle, [ref]$mode)) { return $false }
        return [Yt.Native]::SetConsoleMode($handle, ($mode -bor 4))
    } catch {
        return $false
    }
}

function Initialize-Ui {
    if ($env:NO_COLOR -or $env:YT_MENU -eq 'simple') { return $false }
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    if ($PSVersionTable.PSEdition -eq 'Desktop' -and -not $env:WT_SESSION) {
        if (-not (Enable-VirtualTerminal)) { return $false }
    }
    return $true
}

# Menu com setas, j/k, Home/End, Enter e digitação do número (ex.: 1, 01, 10).
# Devolve o código clássico da opção, ou $null se a janela não comporta o visual.
function Show-InteractiveMenu {
    $selected = 0
    $count = $MenuCodes.Count
    $numBuf = ''
    $dirty = $true
    $clear = $true
    $size = ''
    [Console]::Out.Write("${Esc}[?25l")
    try {
        while ($true) {
            if ($dirty) {
                $size = "$([Console]::WindowWidth)x$([Console]::WindowHeight)"
                $frame = New-Frame $selected ([Console]::WindowWidth) ([Console]::WindowHeight)
                if (-not $frame) { return $null }
                Write-Frame $frame $clear
                $dirty = $false
                $clear = $false
            }
            while (-not [Console]::KeyAvailable) {
                Start-Sleep -Milliseconds 50
                if ("$([Console]::WindowWidth)x$([Console]::WindowHeight)" -ne $size) { $dirty = $true; $clear = $true; break }
            }
            if ($dirty) { continue }

            $key = [Console]::ReadKey($true)
            $char = [string]$key.KeyChar
            if ($char -notmatch '^[0-9]$') { $numBuf = '' }
            switch ($key.Key) {
                'UpArrow' { $selected = ($selected + $count - 1) % $count; $dirty = $true }
                'DownArrow' { $selected = ($selected + 1) % $count; $dirty = $true }
                'Home' { $selected = 0; $dirty = $true }
                'End' { $selected = $count - 1; $dirty = $true }
                'Enter' { return $MenuCodes[$selected] }
            }
            switch -Regex ($char) {
                '^[kK]$' { $selected = ($selected + $count - 1) % $count; $dirty = $true }
                '^[jJ]$' { $selected = ($selected + 1) % $count; $dirty = $true }
                '^[qQ]$' { return 0 }
                '^[0-9]$' {
                    $numBuf += $char
                    if ($numBuf.Length -gt 2) { $numBuf = $char }
                    for ($attempt = 0; $attempt -lt 2; $attempt++) {
                        $match = [Array]::IndexOf($MenuCodes, [int]$numBuf)
                        if ($match -ge 0) { $selected = $match; $dirty = $true; break }
                        $numBuf = $char
                    }
                }
            }
        }
    } finally {
        [Console]::Out.Write("${Esc}[0m${Esc}[?25h")
    }
}

function Show-SimpleMenu {
    Clear-Menu
    Write-Host "ERROR404 // MEDIA CONSOLE  [ v$Version ]" -ForegroundColor Red
    Write-Host "`nstatus: online // select an option`n" -ForegroundColor Cyan
    for ($i = 0; $i -lt $MenuCodes.Count; $i++) {
        Write-Host ('{0:00}' -f $MenuCodes[$i]) -ForegroundColor Red -NoNewline
        Write-Host "  $($MenuLabels[$i])" -ForegroundColor Green
    }
    Write-Host "`nDownloads: $DownloadDir`n"
}

function Invoke-MenuChoice([string]$Choice) {
    if ($Choice -match '^0\d$') { $Choice = $Choice.Substring(1) }
    switch ($Choice) {
        '1' { Start-Download 'MP4' $false }
        '2' { Start-Download 'MP3' $false }
        '3' { Start-Download 'MP4' $true }
        '4' { Start-Download 'MP3' $true }
        '5' { Select-Quality }
        '6' { Start-TikTokDownload }
        '7' { Open-DownloadFolder }
        '8' { Update-Dependencies }
        '9' { Show-About }
        '10' { Configure-BrowserCookies }
        '11' { Invoke-SelfUpdate }
        '12' { Start-SpotifyDownload }
        '13' { Add-ToSpotifyQueue }
        '14' { Process-SpotifyQueue }
        '0' { exit 0 }
        default { Write-Host 'Opção inválida.' -ForegroundColor Red; Pause-Menu }
    }
}

# Prévia de um quadro (usada em testes e para conferir o visual): $env:YT_PREVIEW = '100x40'
if ($env:YT_PREVIEW) {
    $previewCols = 100
    $previewRows = 40
    if ($env:YT_PREVIEW -match '^(\d+)x(\d+)$') { $previewCols = [int]$Matches[1]; $previewRows = [int]$Matches[2] }
    $previewSelected = 0
    if ($env:YT_PREVIEW_SEL) { $previewSelected = [int]$env:YT_PREVIEW_SEL }
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    $previewFrame = New-Frame $previewSelected $previewCols $previewRows
    if (-not $previewFrame) {
        [Console]::Error.WriteLine('Janela pequena demais para a prévia.')
        exit 1
    }
    [Console]::Out.Write((($previewFrame -join "`n") + "`n"))
    exit 0
}

Assert-Dependencies
$UseUi = Initialize-Ui
while ($true) {
    $choice = $null
    if ($UseUi) {
        $code = Show-InteractiveMenu
        if ($null -ne $code) { $choice = [string]$code }
    }
    if ($null -eq $choice) {
        Show-SimpleMenu
        $choice = Read-Host 'Escolha'
    }
    Invoke-MenuChoice $choice
}
