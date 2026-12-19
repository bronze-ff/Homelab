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
# O ntfy do debian foi removido em 19/12/2026: sem aviso no celular. Para voltar a avisar, defina VIGIA_NTFY com a URL do tópico.
NTFY=${VIGIA_NTFY:-off}
EXT='exe|scr|bat|cmd|com|lnk|msi|vbs|vbe|js|jse|ps1|jar|hta|pif|dll|cpl|wsf|reg|iso|img'
# Atalhos .url de propaganda (09/12/2026): os torrents brasileiros trazem "BAIXAR OUTRAS SERIES.url" etc. junto do
# episódio. Antes o vigia os tratava como executável e apagava; o torrent nunca chegava a 100% (swarm sem seeder para
# baixar o .url de novo) e o Sonarr ficava esperando para sempre. Agora: marca o arquivo como "não baixar" no
# qBittorrent (o torrent completa sem ele) e só então apaga. Não bloqueia o release nem avisa no celular.
qbt() { docker exec qbittorrent curl -s -m 30 "$@"; }
mapfile -d '' urls < <(find "$DIR" -type f -iname '*.url' -print0 2>/dev/null)
if [ ${#urls[@]} -gt 0 ]; then
  qbt "http://localhost:8080/api/v2/torrents/info" > /tmp/vigia-qbt.json 2>/dev/null
  for f in "${urls[@]}"; do
    ctr="/media${f#/mnt/d/Homelab/media}"
    alvo=$(python3 -c '
import json,sys
f=sys.argv[1]
try: ts=json.load(open("/tmp/vigia-qbt.json"))
except Exception: sys.exit()
for t in ts:
    cp=t.get("content_path","").rstrip("/")
    if cp and f.startswith(cp+"/"): print(t["hash"], f[len(t["save_path"].rstrip("/"))+1:]); break' "$ctr")
    if [ -n "$alvo" ]; then
      h=${alvo%% *}; rel=${alvo#* }
      idx=$(qbt "http://localhost:8080/api/v2/torrents/files?hash=$h" | python3 -c '
import json,sys
for f in json.load(sys.stdin):
    if f["name"]==sys.argv[1]: print(f["index"])' "$rel")
      [ -n "$idx" ] && qbt -o /dev/null -X POST --data "hash=$h&id=$idx&priority=0" "http://localhost:8080/api/v2/torrents/filePrio" \
        && echo "atalho .url marcado como não baixar: $rel"
    fi
    rm -f "$f" && echo "atalho .url apagado: $f"
  done
fi
mapfile -d '' achados < <(find "$DIR" -type f -regextype posix-extended -iregex ".*\.($EXT)$" -print0 2>/dev/null)
# Pelo conteúdo (19/12/2026): "Dexter Resurrection S02E08 1080p WEB H264-CAKES" (LimeTorrents) era um .exe de 1,1 GB
# SEM extensão e passou pelo filtro acima. Aqui lê o começo de cada arquivo: programa do Windows (MZ + assinatura PE)
# ou do Linux (ELF) entra na lista, seja qual for o nome.
mapfile -d '' por_conteudo < <(python3 - "$DIR" <<'PY'
import os, sys
for raiz, _, nomes in os.walk(sys.argv[1]):
    for nome in nomes:
        p = os.path.join(raiz, nome)
        try:
            with open(p, 'rb') as h:
                cab = h.read(64)
                exe = cab[:4] == b'\x7fELF'
                if cab[:2] == b'MZ' and len(cab) == 64:
                    h.seek(int.from_bytes(cab[60:64], 'little'))
                    exe = h.read(4) == b'PE\0\0'
        except OSError:
            continue
        if exe:
            sys.stdout.write(p + '\0')
PY
)
declare -A visto=()
for f in "${achados[@]}"; do visto["$f"]=1; done
for f in "${por_conteudo[@]}"; do [ -n "${visto[$f]:-}" ] || achados+=("$f"); done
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
