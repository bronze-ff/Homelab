#!/usr/bin/env bash
# Backup noturno do home lab (timer homelab-backup, 04:30): configs dos serviços + .env + compose
# num .tar.gz no HD (D:\Homelab\backups), guardando os 7 mais novos. Fica de fora o que se refaz
# sozinho: caches, metadados e imagens do Jellyfin, transcodes, logs, capas e snapshots do Frigate.
# Também copia os backups diários da Casa Local (.data) para o mesmo HD.
# Os bancos SQLite saem também em sqlite-consistente/ (API de backup do SQLite, coerente mesmo com o
# serviço gravando): para restaurar, use esses no lugar dos .db copiados vivos.
# O .env tem senhas: o arquivo fica só no HD local deste PC; não envie para nuvem sem cifrar.
set -euo pipefail
CONFIG="${CONFIG_PATH:-$HOME/homelab-config}"
STACK="${STACK:-$HOME/homelab}"
DEST="${BACKUP_DEST:-/mnt/d/Homelab/backups}"
CASA="${CASA_BACKUPS:-/mnt/c/Users/adm/AppData/Local/CasaLocal/backups}"
KEEP=7
COPY="${BACKUP_COPY:-/mnt/e/Homelab/backups-copia}"   # 2º disco (SSD E:): o HD D: é o único com mídia e backups
stamp=$(date +%Y%m%d)
mkdir -p "$DEST"
snap=$(mktemp -d)
trap 'rm -rf "$snap"' EXIT
python3 - "$CONFIG" "$snap/sqlite-consistente" <<'PY'
import pathlib, sqlite3, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
skip = {"cache", "repos", "frigate-media", "Backups", "model_cache"}
for db in sorted(p for ext in ("*.db", "*.sqlite", "*.sqlite3") for p in src.rglob(ext)):
    # Nem todo .db é SQLite (ex.: frigate/backup.db vazio): esses seguem só na cópia normal.
    if skip & set(db.relative_to(src).parts) or db.open("rb").read(16) != b"SQLite format 3\x00":
        continue
    out = dst / db.relative_to(src)
    out.parent.mkdir(parents=True, exist_ok=True)
    a, b = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30), sqlite3.connect(out)
    a.backup(b)
    assert b.execute("PRAGMA quick_check").fetchone()[0] == "ok", db
    a.close(), b.close()
PY
tmp="$DEST/.homelab-$stamp.tar.gz.tmp"
tar --create --gzip --file "$tmp" \
    --warning=no-file-changed --warning=no-file-removed --ignore-failed-read \
    --exclude='jellyfin/cache' --exclude='jellyfin/data/metadata' --exclude='jellyfin/metadata' \
    --exclude='jellyfin/data/subtitles' --exclude='jellyfin/data/trickplay' --exclude='*/transcodes' \
    --exclude='*/log' --exclude='*/logs' --exclude='*.log' --exclude='*/MediaCover' \
    --exclude='frigate-media' --exclude='frigate/model_cache' --exclude='*/Backups' \
    --exclude='configarr/repos' --exclude='*/cache' \
    -C "$CONFIG" . \
    -C "$snap" sqlite-consistente \
    -C "$STACK" .env docker-compose.wsl.yml || [ $? -eq 1 ]   # 1 = arquivo mudou durante a cópia (SQLite vivo)
mv "$tmp" "$DEST/homelab-$stamp.tar.gz"
ls -1 "$DEST"/homelab-*.tar.gz | head -n -"$KEEP" | xargs -r rm -f
if [ -d "$CASA" ]; then
    mkdir -p "$DEST/casa-local"
    cp -u "$CASA"/casa-data-*.zip "$DEST/casa-local/" 2>/dev/null || true
    ls -1 "$DEST"/casa-local/casa-data-*.zip 2>/dev/null | head -n -"$KEEP" | xargs -r rm -f
fi
if [ -d "$(dirname "$(dirname "$COPY")")" ]; then   # só com o drive montado (/mnt/e)
    mkdir -p "$COPY"
    cp "$DEST/homelab-$stamp.tar.gz" "$COPY/"
    ls -1 "$COPY"/homelab-*.tar.gz | head -n -"$KEEP" | xargs -r rm -f
fi
echo "backup ok: $(du -h "$DEST/homelab-$stamp.tar.gz" | cut -f1)"
