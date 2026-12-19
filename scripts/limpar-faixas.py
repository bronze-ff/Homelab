#!/usr/bin/env python3
"""Limpa faixas dos arquivos da biblioteca do homelab, sem recodificar (ffmpeg -c copy).

Fica: vídeo, áudio no idioma original e em português (sem comentários), legendas em
português, capítulos e anexos (fontes de legenda ASS). Sai o resto. O idioma original vem
do Radarr/Sonarr. Cada arquivo é reescrito num temporário ao lado, conferido (mesma duração,
mesmas faixas esperadas) e só então substitui o original. Arquivos já limpos ficam
registrados em ~/.local/state/limpar-faixas.json (caminho -> tamanho) e não são refeitos.

Uso: limpar-faixas.py [--aplicar] [--so CAMINHO] [--min-idade-min 15]
Sem --aplicar só mostra o que faria.
"""
import json, os, re, subprocess, sys, time, urllib.request

# roda como o usuário 1000 (o mesmo do Radarr, Sonarr e Jellyfin), para o arquivo novo não ficar com dono root
DX = ["docker", "exec", "-u", "1000:1000", "jellyfin"]
FF = DX + ["/usr/lib/jellyfin-ffmpeg/ffmpeg"]
FP = DX + ["/usr/lib/jellyfin-ffmpeg/ffprobe"]
HOST = "/mnt/d/Homelab/media"          # /media do container = esta pasta no WSL
ESTADO = os.path.expanduser("~/.local/state/limpar-faixas.json")
POR = {"por", "pob", "pt", "ptb", "pt-br"}
ISO = {"English": "eng", "Japanese": "jpn", "Portuguese": "por", "Portuguese (Brazil)": "por", "Spanish": "spa",
       "French": "fre", "Korean": "kor", "German": "ger", "Italian": "ita", "Chinese": "chi"}
EQUIV = {"fre": {"fre", "fra"}, "ger": {"ger", "deu"}, "chi": {"chi", "zho"}}

def chave(s):
    x = subprocess.run(["sudo", "-n", "cat", f"/home/filippe/homelab-config/{s}/config.xml"], capture_output=True, text=True).stdout
    return re.search(r"<ApiKey>([^<]+)", x).group(1)

def api(url, s):
    return json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"X-Api-Key": chave(s)}), timeout=120))

def biblioteca():
    alvo = {}
    for m in api("http://127.0.0.1:7878/api/v3/movie", "radarr"):
        if m.get("hasFile"):
            alvo[m["movieFile"]["path"]] = (ISO.get((m.get("originalLanguage") or {}).get("name", ""), "?"), False)
    for s in api("http://127.0.0.1:8989/api/v3/series", "sonarr"):
        ol = ISO.get((s.get("originalLanguage") or {}).get("name", ""), "?")
        anime = s.get("seriesType") == "anime" or "/animes/" in s.get("path", "")
        for f in api(f"http://127.0.0.1:8989/api/v3/episodefile?seriesId={s['id']}", "sonarr"):
            alvo[f["path"]] = (ol, anime)
    return alvo

def plano(caminho, ol):
    d = json.loads(subprocess.run(FP + ["-v", "error", "-print_format", "json", "-show_streams", "-show_format", caminho],
                                  capture_output=True, text=True, check=True).stdout)
    origs = EQUIV.get(ol, {ol})
    def comentario(x):
        t = (x.get("tags", {}).get("title") or "").lower()
        return bool(x.get("disposition", {}).get("comment")) or "comment" in t or "comentár" in t
    auds = [x for x in d["streams"] if x["codec_type"] == "audio"]
    manter_a = [x for x in auds if not comentario(x) and (x.get("tags", {}).get("language", "und").lower() in POR | origs)]
    if not any(x.get("tags", {}).get("language", "und").lower() in origs for x in manter_a):
        primeiro = next((x for x in auds if not comentario(x)), auds[0] if auds else None)  # sem faixa marcada no original: fica a 1a
        if primeiro is not None and primeiro not in manter_a: manter_a.insert(0, primeiro)
    manter_l = [x for x in d["streams"] if x["codec_type"] == "subtitle" and x.get("tags", {}).get("language", "und").lower() in POR]
    sai = [x for x in d["streams"] if x["codec_type"] in ("audio", "subtitle") and x not in manter_a and x not in manter_l]
    return d, manter_a, manter_l, sai

def limpar(caminho, ol, aplicar):
    d, ma, ml, sai = plano(caminho, ol)
    if not sai: return "ja limpo"
    desc = f"sai {len(sai)} ({', '.join(x['codec_type'][0] + ':' + x.get('tags', {}).get('language', 'und') for x in sai[:8])}{'...' if len(sai) > 8 else ''})"
    if not aplicar: return "faria: " + desc
    pasta, nome = os.path.split(caminho)
    ext = os.path.splitext(nome)[1].lower()
    # temporário oculto e sem extensão de vídeo: Bazarr, Radarr e Jellyfin não o tratam como mídia
    tmp = os.path.join(pasta, "." + nome + ".limpando.tmp")
    formato = {".mkv": "matroska", ".mp4": "mp4", ".m4v": "mp4", ".avi": "avi"}.get(ext, "matroska")
    mapas = ["-map", "0:v"] + sum((["-map", f"0:{x['index']}"] for x in ma + ml), []) + ["-map", "0:t?"]
    # o primeiro áudio mantido vira o padrão; legendas sem padrão (o Jellyfin escolhe pela preferência do usuário)
    disp = ["-disposition:a", "0", "-disposition:a:0", "default", "-disposition:s", "0"]
    cmd = FF + ["-v", "error", "-nostdin", "-y", "-i", caminho] + mapas + ["-map_metadata", "0", "-map_chapters", "0", "-c", "copy"] + disp + ["-f", formato, tmp]
    r = subprocess.run(["nice", "-n", "15", "ionice", "-c3"] + cmd, capture_output=True, text=True)
    if r.returncode != 0:
        subprocess.run(DX + ["rm", "-f", tmp])
        return "ERRO ffmpeg: " + r.stderr.strip()[-200:]
    n = json.loads(subprocess.run(FP + ["-v", "error", "-print_format", "json", "-show_streams", "-show_format", tmp], capture_output=True, text=True).stdout)
    # compara a duração do vídeo, não a do arquivo: tirar uma faixa de áudio mais longa encurta o arquivo sem perder vídeo
    def vdur(probe):
        v = next((x for x in probe["streams"] if x["codec_type"] == "video"), {})
        if v.get("duration"): return float(v["duration"])
        t = v.get("tags", {}).get("DURATION") or v.get("tags", {}).get("DURATION-eng")
        if t:
            h, m, sec = t.split(":"); return int(h) * 3600 + int(m) * 60 + float(sec)
        return float(probe["format"].get("duration") or 0)
    dur0, dur1 = vdur(d), vdur(n)
    cnt = lambda s, t: sum(1 for x in s["streams"] if x["codec_type"] == t)
    ok = abs(dur0 - dur1) < 2 and cnt(n, "video") == cnt(d, "video") and cnt(n, "audio") == len(ma) and cnt(n, "subtitle") == len(ml)
    if not ok:
        subprocess.run(DX + ["rm", "-f", tmp])
        return f"ERRO conferencia: dur {dur0:.0f}->{dur1:.0f} audio {cnt(n,'audio')}/{len(ma)} leg {cnt(n,'subtitle')}/{len(ml)}"
    subprocess.run(DX + ["mv", "-f", tmp, caminho], check=True)
    return f"limpo: {desc} | {int(d['format']['size'])/2**30:.2f}->{int(n['format']['size'])/2**30:.2f}GB"

def main():
    aplicar = "--aplicar" in sys.argv
    so = sys.argv[sys.argv.index("--so") + 1] if "--so" in sys.argv else None
    idade = int(sys.argv[sys.argv.index("--min-idade-min") + 1]) if "--min-idade-min" in sys.argv else 15
    estado = json.load(open(ESTADO)) if os.path.exists(ESTADO) else {}
    try:
        alvo = biblioteca()
    except (OSError, ValueError) as e:   # 19/12/2026: Radarr/Sonarr parados (modo jogo, atualização) não são falha
        print(f"Radarr/Sonarr fora do ar ({e}); tenta de novo no próximo ciclo")
        return
    for caminho, (ol, anime) in sorted(alvo.items()):
        if so and so not in caminho: continue
        host = caminho.replace("/media", HOST, 1)
        if not os.path.exists(host): continue
        st = os.stat(host)
        if estado.get(caminho) == st.st_size: continue
        if time.time() - st.st_mtime < idade * 60: print(f"recente, depois: {caminho}"); continue
        try: res = limpar(caminho, ol, aplicar)
        except Exception as e: res = f"ERRO {e}"
        print(f"{caminho.split('/media/')[-1][:75]} | orig={ol} | {res}", flush=True)
        if aplicar and (res.startswith("limpo") or res == "ja limpo"):
            estado[caminho] = os.stat(host).st_size
            os.makedirs(os.path.dirname(ESTADO), exist_ok=True); json.dump(estado, open(ESTADO, "w"), indent=0)

if __name__ == "__main__":
    main()
