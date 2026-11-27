#!/bin/bash
# Vigia de executáveis nos downloads (timer homelab-vigia, a cada 2 min).
#
# Por quê: torrents falsos chegam com nome de episódio/filme e conteúdo .exe (14/11/2026: "Nocturne S01E03 ...
# MeGusta" era um .exe de 828 MB vindo do Knaben). A lista de exclusão do qBittorrent não barra quando o torrent
# entra por magnet, o Sonarr/Radarr só recusa a importação e o arquivo fica no disco; o Defender não o pegou.
# Aqui: acha executável em /media/torrents, remove o download pelo Sonarr/Radarr com blocklist (eles procuram
# outra versão sozinhos), apaga o que sobrar e avisa no celular (ntfy do debian, tópico casa-sistema).
set -u
DIR=/mnt/d/Homelab/media/torrents
C=/home/filippe/homelab-config
NTFY=${VIGIA_NTFY:-https://debian.tail634fb2.ts.net:10000/casa-sistema}   # VIGIA_NTFY=off nos testes
EXT='exe|scr|bat|cmd|com|lnk|msi|vbs|vbe|js|jse|ps1|jar|hta|pif|url|dll|cpl|wsf|reg|iso|img'
mapfile -d '' achados < <(find "$DIR" -type f -regextype posix-extended -iregex ".*\.($EXT)$" -print0 2>/dev/null)
# Exceções pedidas pelo Filippe (uma pasta por linha, caminho completo em /mnt/d/...): nada dentro delas é apagado.
EXC="$C/vigia-excecoes.txt"
if [ -s "$EXC" ] && [ ${#achados[@]} -gt 0 ]; then
  filtrados=()
  for f in "${achados[@]}"; do
    pula=0
    while IFS= read -r e; do [ -n "$e" ] && [[ "$f" == "${e%/}"/* ]] && pula=1; done < "$EXC"
    [ $pula -eq 0 ] && filtrados+=("$f")
  done
  achados=("${filtrados[@]}")
fi
[ ${#achados[@]} -eq 0 ] && exit 0
key() { grep -oP '(?<=<ApiKey>)[^<]+' "$C/$1/config.xml"; }
remove_da_fila() { # app porta chave caminho-no-container
  docker exec "$1" curl -s -m 30 -H "X-Api-Key: $3" "http://localhost:$2/api/v3/queue?pageSize=200" \
  | python3 -c '
import json,sys
alvo=sys.argv[1]
for q in json.load(sys.stdin).get("records",[]):
    out=q.get("outputPath") or ""
    if out and (alvo==out or alvo.startswith(out.rstrip("/")+"/")): print(q["id"])' "$4" \
  | while read -r id; do
      docker exec "$1" curl -s -m 30 -o /dev/null -X DELETE -H "X-Api-Key: $3" \
        "http://localhost:$2/api/v3/queue/$id?removeFromClient=true&blocklist=true&skipRedownload=false" && echo "$1: fila $id removida com blocklist"
    done
}
RK=$(key radarr); SK=$(key sonarr)
for f in "${achados[@]}"; do
  ctr="/media${f#/mnt/d/Homelab/media}"
  echo "executável encontrado: $f"
  remove_da_fila sonarr 8989 "$SK" "$ctr"
  remove_da_fila radarr 7878 "$RK" "$ctr"
  sleep 3
  [ -e "$f" ] && rm -f "$f" && echo "apagado: $f"
  [ "$NTFY" = off ] || curl -fsS -m 20 -H "Title: Vírus bloqueado no home lab" -H "Priority: 4" -H "Tags: shield" \
    -d "Download falso apagado e bloqueado: $(basename "$f")" "$NTFY" >/dev/null || true
done
