#!/bin/bash
# Libera os indexadores do Sonarr e do Radarr depois do modo jogo (12/12/2026).
# Com o Prowlarr parado durante o jogo, o Sonarr/Radarr marcam todos os indexadores como "em falha" e ficam
# horas sem buscar. Testar cada indexador limpa essa pausa. Chamado pelo modo-jogo.ps1 (SaiJogo) via systemd-run.
LOGWIN=/mnt/c/Users/filip/HomelabWSL/modo-jogo.log
ESTADO=/mnt/c/Users/filip/HomelabWSL/modo-jogo.estado.json
# Se um jogo abrir no meio (o modo jogo para os containers), sai sem testar: senão marca tudo como falha de novo.
emjogo() { grep -qE '"modo": *"jogo"' "$ESTADO" 2>/dev/null; }
sai_se_jogo() { emjogo && { printf '%s  indexadores: jogo abriu, liberação cancelada (roda de novo na próxima saída)\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOGWIN"; exit 0; }; }
chave() { docker exec "$1" sh -c 'grep -o "<ApiKey>[^<]*" /config/config.xml' 2>/dev/null | sed 's/<ApiKey>//'; }
pronto() { curl -sf -m 10 -H "X-Api-Key: $2" "$1/system/status" >/dev/null; }
resumo=""
# Prowlarr precisa estar de pé antes, senão o teste falha de novo.
PK=$(chave prowlarr)
for i in $(seq 1 36); do sai_se_jogo; docker exec prowlarr curl -sf -m 10 -H "X-Api-Key: $PK" http://127.0.0.1:9696/api/v1/system/status >/dev/null && break; sleep 5; done
for app in sonarr:8989 radarr:7878; do
  sai_se_jogo
  n=${app%%:*}; U="http://127.0.0.1:${app##*:}/api/v3"
  K=$(chave $n)
  for i in $(seq 1 36); do sai_se_jogo; [ -n "$K" ] && pronto "$U" "$K" && break; sleep 5; K=$(chave $n); done
  r=$(python3 - "$U" "$K" "$ESTADO" <<'P'
import json,sys,urllib.request
import re
U,K,E=sys.argv[1:]
def emjogo():
    try: return re.search(r'"modo":\s*"jogo"',open(E,encoding="utf-8-sig").read()) is not None
    except Exception: return False
def req(m,u,body=None):
    r=urllib.request.Request(U+u,data=body,method=m,headers={"X-Api-Key":K,"Content-Type":"application/json"})
    return urllib.request.urlopen(r,timeout=120)
try: idx=json.load(req("GET","/indexer"))
except Exception as e: print("API fora:",e); sys.exit()
ok=[];falha=[]
for i in idx:
    if emjogo(): print("JOGO"); sys.exit()
    if not (i.get("enableRss") or i.get("enableAutomaticSearch") or i.get("enableInteractiveSearch")): continue
    try: req("POST","/indexer/test",json.dumps(i).encode()); ok.append(i["name"])
    except Exception: falha.append(i["name"].replace(" (Prowlarr)",""))
print(f"{len(ok)} ok" + (f", fora: {', '.join(falha)}" if falha else ""))
P
)
  [ "$r" = JOGO ] && sai_se_jogo
  echo "$n: $r"; resumo="$resumo $n $r;"
done
printf '%s  indexadores liberados:%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$resumo" >> "$LOGWIN"
