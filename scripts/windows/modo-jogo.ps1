# Modo jogo local do home lab deste PC (WSL "homelab").
# Quando o CS2 ou o GTA VI (larp) abre: para os serviços pesados (qBittorrent, *arr, Seerr), pausa os timers
# que dependem deles e devolve a memória do WSL ao Windows. O Jellyfin continua ligado.
# 2 min depois que o jogo fecha: religa exatamente o que tinha parado.
# Iniciado no logon pela tarefa agendada "HomelabModoJogo". Log em modo-jogo.log, estado em modo-jogo.estado.json.
# Se o PC reiniciar no meio de uma partida, o estado salvo faz ele religar tudo 2 min depois do logon.
$ErrorActionPreference = 'Continue'
$base      = $PSScriptRoot
$log       = Join-Path $base 'modo-jogo.log'
$estadoArq = Join-Path $base 'modo-jogo.estado.json'
$jogos     = @('cs2', 'larp')             # nomes de processo, sem .exe (larp = GTA VI no E:\Games\Larp)
$pesados   = @('qbittorrent', 'radarr', 'sonarr', 'prowlarr', 'bazarr', 'seerr')   # Filebrowser removido em 19/12/2026
$timers    = @('homelab-vigia.timer', 'homelab-media-upgrades.timer', 'homelab-limpar-faixas.timer', 'homelab-legendas.timer')
# chamam o *arr ou o ffmpeg; parados evitam falha e alerta. limpar-faixas e legendas entraram em 19/12/2026
# (a limpeza falhou 76x numa semana chamando o Radarr/Sonarr parados).
$saidaSeg  = 120
$intervalo = 10

function Escreve($m) {
    $linha = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m
    Add-Content -Path $log -Value $linha -Encoding utf8
    if ((Get-Item $log).Length -gt 512KB) { Move-Item $log "$log.1" -Force }
}

# Roda um script bash como root na distro (em base64, para as aspas não quebrarem).
function NoWsl([string]$script) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script))
    $saida = & wsl.exe -d homelab -u root -- bash -c "echo $b64 | base64 -d | bash" 2>&1
    @($saida | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
}

function MemWslMB {
    $p = Get-Process -Name vmmemWSL -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { [int]($p.PrivateMemorySize64 / 1MB) } else { 0 }
}

function SalvaEstado($estado) {
    $estado | ConvertTo-Json | Set-Content -Path $estadoArq -Encoding utf8
}

function LeEstado {
    try {
        $e = Get-Content $estadoArq -Raw -ErrorAction Stop | ConvertFrom-Json
        @{ modo = [string]$e.modo; parados = @($e.parados | Where-Object { $_ }); jogo = [string]$e.jogo }
    } catch {
        @{ modo = 'lab'; parados = @(); jogo = '' }
    }
}

function EntraJogo($jogo) {
    $antes = MemWslMB
    $ativos = NoWsl "docker ps --format '{{.Names}}'"
    $parar = @($pesados | Where-Object { $ativos -contains $_ })
    # Salva antes de parar: se algo cair no meio, a volta ainda sabe o que religar.
    $estado = @{ modo = 'jogo'; parados = $parar; jogo = $jogo }
    SalvaEstado $estado
    $lista = $parar -join ' '
    $script = "systemctl stop $($timers -join ' ')`n"
    # 60 s: com 20 s o qBittorrent e os *arr eram mortos à força (código 137) antes de fechar direito.
    if ($lista) { $script += "docker stop -t 60 $lista >/dev/null`n" }
    $script += "sync; echo 3 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory`n"
    NoWsl $script | ForEach-Object { Escreve "wsl: $_" }
    Start-Sleep -Seconds 20   # o autoMemoryReclaim devolve aos poucos
    Escreve ("modo jogo ON ({0}): parados [{1}]; timers pausados; WSL {2} MB -> {3} MB" -f $jogo, $lista, $antes, (MemWslMB))
    $estado
}

function SaiJogo($estado) {
    $lista = @($estado.parados) -join ' '
    $script = ''
    if ($lista) { $script += "docker start $lista >/dev/null`n" }
    $script += "systemctl start $($timers -join ' ')`n"
    # Com o Prowlarr parado, o Sonarr/Radarr põem os indexadores em pausa por "falha" e ficam horas sem buscar.
    # Este script (em segundo plano, para não travar este laço) testa cada um e escreve o resultado neste log.
    if ($estado.parados -contains 'sonarr' -or $estado.parados -contains 'radarr') {
        $script += "systemd-run --no-block --collect --unit=homelab-liberar-indexadores-`$(date +%s) /home/filippe/homelab/scripts/liberar-indexadores.sh`n"
    }
    NoWsl $script | ForEach-Object { Escreve "wsl: $_" }
    $novo = @{ modo = 'lab'; parados = @(); jogo = '' }
    SalvaEstado $novo
    Escreve "modo jogo OFF: religados [$lista]; timers de volta"
    $novo
}

# Uma cópia só: em 12/12/2026 duas rodaram juntas (Stop-ScheduledTask mata só o conhost, não este powershell)
# e disputaram o arquivo de estado, que ficou com a lista de parados vazia.
$trava = New-Object System.Threading.Mutex($false, 'Global\HomelabModoJogo')
if (-not $trava.WaitOne(0)) { Escreve 'outra cópia do modo jogo já está rodando; esta sai'; exit }
Escreve 'vigia do modo jogo iniciado'
$estado = LeEstado
if ($estado.modo -eq 'jogo') { Escreve "estado salvo: modo jogo ($($estado.jogo)); sai sozinho se o jogo não estiver aberto" }
$sumiuEm = $null

while ($true) {
    try {
        $proc = Get-Process -Name $jogos -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($proc) {
            $sumiuEm = $null
            if ($estado.modo -ne 'jogo') { $estado = EntraJogo $proc.ProcessName }
        } elseif ($estado.modo -eq 'jogo') {
            if (-not $sumiuEm) { $sumiuEm = Get-Date; Escreve 'jogo fechou; religando em 2 min se não abrir de novo' }
            if (((Get-Date) - $sumiuEm).TotalSeconds -ge $saidaSeg) { $estado = SaiJogo $estado; $sumiuEm = $null }
        }
    } catch {
        Escreve "erro: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds $intervalo
}
