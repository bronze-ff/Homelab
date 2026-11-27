#!/bin/bash
# Legendas PT-BR embutidas -> arquivo externo (.pt-BR.srt / .pt-BR.forced.srt) ao lado do vídeo.
#
# Por quê: o Jellyfin liga sozinho a legenda externa .pt-BR.srt (idioma "pt-br", igual à preferência do
# usuário), mas a embutida vem marcada só como "por" e fica desligada. O Bazarr conta a embutida como
# resolvida e não baixa outra. Extrair mantém a legenda oficial da edição, sem gastar cota do OpenSubtitles.
#
# Roda pelo timer homelab-legendas (a cada 30 min) e pode ser chamado à mão. Usa o ffmpeg do container do Jellyfin.
# Só lê o cabeçalho (ffprobe) dos vídeos que ainda não têm .pt-BR.srt; extrair lê o arquivo inteiro, em
# prioridade baixa. Vídeos sem faixa PT-BR de texto vão para a lista de pulo e não são sondados de novo.
#
# 23/11/2026: edições da Netflix trazem duas faixas "por" (Brasil e Portugal). No .mkv, a brasileira passa a
# ser a padrão e a outra vira "Português (Portugal)", para o player não cair nela antes de ver o .srt.
# Quando sai legenda nova, pede ao Jellyfin para reler a biblioteca (no disco D ele não percebe sozinho).
set -u
SKIP=/home/filippe/homelab-config/legendas-embutidas.skip
touch "$SKIP"
docker ps --format '{{.Names}}' | grep -qx jellyfin || { echo "jellyfin parado; nada a fazer"; exit 0; }

marca_br() { # $1 = arquivo .mkv, $2 = índice ffprobe da faixa BR (igual ao id do mkvmerge)
  command -v mkvpropedit >/dev/null || return 0
  local args
  args=$(mkvmerge -J "$1" | python3 -c '
import json,sys,shlex
br=int(sys.argv[1]); a=[]
por=[t for t in json.load(sys.stdin)["tracks"] if t["type"]=="subtitles"
     and t["properties"].get("language") in ("por","pob") and not t["properties"].get("forced_track")]
if len(por)<2: sys.exit()   # uma faixa só: nada a desempatar
for t in por:
    p=t["properties"]; ok=t["id"]==br
    a+=["--edit","track:%d"%p["number"],"--set","flag-default=%d"%ok,
        "--set","language-ietf="+("pt-BR" if ok else "pt-PT"),"--set","name=Português ("+("Brasil" if ok else "Portugal")+")"]
print(" ".join(map(shlex.quote,a)))' "$2")
  [ -n "$args" ] && eval "mkvpropedit \"\$1\" $args" >/dev/null && echo "faixas marcadas: $1"
}

feitos=0
while IFS= read -r -d '' host; do
  base="${host%.*}"
  [ -e "$base.pt-BR.srt" ] && continue
  ls "$base".pt-BR*.srt >/dev/null 2>&1 && continue          # já tem (ex.: .pt-BR.hi.srt do Bazarr)
  grep -qxF "$host" "$SKIP" && continue
  ctr="/media${host#/mnt/d/Homelab/media}"
  # índice|codec|forced|idioma|título  das faixas de legenda
  info=$(docker exec jellyfin /usr/lib/jellyfin-ffmpeg/ffprobe -v error -select_streams s \
         -show_entries stream=index,codec_name:stream_disposition=forced:stream_tags=language,title -of compact=p=0:nk=1 "$ctr" 2>/dev/null)
  escolhe() { # $1 = 0 normal / 1 forçada -> imprime o índice da faixa brasileira
    echo "$info" | awk -F'|' -v want="$1" '
      tolower($4) ~ /^(por|pob|pt|pt-br)$/ && $3 == want && $2 ~ /^(subrip|ass|ssa|mov_text|webvtt|text)$/ {
        t = tolower($5)
        if (t ~ /portugal|iberian|europ|pt-pt/) next
        if (t ~ /bra[sz]il|(^|[^a-z])br([^a-z]|$)|pt-br/) { print $1; found = 1; exit }
        if (cand == "") cand = $1; n++
      }
      END { if (!found && n == 1) print cand }'   # uma única faixa "por" sem dizer que é de Portugal: assume BR
  }
  n=$(escolhe 0); f=$(escolhe 1)
  if [ -z "$n" ]; then echo "$host" >> "$SKIP"; continue; fi
  docker exec -u 1000:1000 jellyfin nice -n 15 /usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error -i "$ctr" -map "0:$n" -c:s srt "${ctr%.*}.pt-BR.srt" \
    && { echo "ok: $base.pt-BR.srt"; feitos=$((feitos+1)); } || echo "FALHOU: $host #$n"
  if [ -n "$f" ] && [ ! -e "$base.pt-BR.forced.srt" ]; then
    docker exec -u 1000:1000 jellyfin nice -n 15 /usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -v error -i "$ctr" -map "0:$f" -c:s srt "${ctr%.*}.pt-BR.forced.srt" && echo "ok: forçada"
  fi
  case "$host" in *.mkv|*.MKV) marca_br "$host" "$n" ;; esac
done < <(find /mnt/d/Homelab/media/filmes /mnt/d/Homelab/media/series /mnt/d/Homelab/media/animes -type f \( -iname '*.mkv' -o -iname '*.mp4' \) -print0)
echo "extraídas: $feitos"

if [ "$feitos" -gt 0 ]; then
  k=$(docker exec seerr node -e 'console.log(require("/app/config/settings.json").jellyfin.apiKey||"")' 2>/dev/null)
  [ -n "$k" ] && curl -s -o /dev/null -w "Jellyfin: releitura pedida (%{http_code})\n" -X POST \
    -H "Authorization: MediaBrowser Token=\"$k\"" http://127.0.0.1:8096/jellyfin/Library/Refresh
fi
