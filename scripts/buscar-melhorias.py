#!/usr/bin/env python3
"""Complementa o RSS com buscas limitadas de melhorias no Radarr e Sonarr."""
from datetime import datetime, timezone
import json
import subprocess
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET

# Ao ligar o PC ou sair do modo jogo, os contêineres levam um tempo para responder.
# Prazo somado dos dois serviços; tem de caber no TimeoutStartSec=5min da unidade.
WAIT_SECONDS = 150
RETRY_SECONDS = 5


def run(api, service):
    if any(c['status'] in ('queued', 'started') and c['name'].endswith('Search')
           for c in api('command')):
        return 'Busca em andamento; nova tentativa no próximo horário.'
    movie = service == 'radarr'
    limit = 5 if movie else 20
    enabled = {p['id'] for p in api('qualityprofile') if p['upgradeAllowed']}
    queued = {q.get('movieId' if movie else 'seriesId') for q in api('queue/details')}
    sort = 'movies.lastSearchTime' if movie else 'episodes.lastSearchTime'
    selected = []
    page = 1
    now = datetime.now(timezone.utc)
    while len(selected) < limit:
        result = api(f'wanted/cutoff?monitored=true&pageSize=100&includeSeries=true&sortKey={sort}&sortDirection=ascending&page={page}')
        for item in result['records']:
            owner = item if movie else item['series']
            if not item['monitored'] or not item['hasFile'] or not owner['monitored']:
                continue
            if owner['qualityProfileId'] not in enabled or owner['id'] in queued:
                continue
            if movie:
                if not item['isAvailable']:
                    continue
            else:
                airdate = item.get('airDateUtc')
                if not airdate or datetime.fromisoformat(airdate.replace('Z', '+00:00')) > now:
                    continue
            selected.append(item['id'])
            if len(selected) == limit:
                break
        if not result['records'] or page * 100 >= result['totalRecords']:
            break
        page += 1
    if not selected:
        return 'Nenhuma melhoria elegível abaixo da meta de qualidade.'
    command = api('command', {'name': 'MoviesSearch' if movie else 'EpisodeSearch',
                             'movieIds' if movie else 'episodeIds': selected})
    return f"Busca iniciada: comando {command['id']}, itens {selected}"


def open_api(service, port):
    key = ET.parse(f'/home/filippe/homelab-config/{service}/config.xml').getroot().findtext('ApiKey')
    container = json.loads(subprocess.check_output(['docker', 'inspect', service], text=True))[0]
    binding = container['NetworkSettings']['Ports'][f'{port}/tcp'][0]
    base = f"http://{binding['HostIp']}:{binding['HostPort']}/api/v3/"

    def api(path, data=None):
        request = urllib.request.Request(
            base + path, data=None if data is None else json.dumps(data).encode(),
            headers={'X-Api-Key': key, 'Content-Type': 'application/json'})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)

    return api


def connect(service, port, deadline):
    """Espera o serviço responder; depois do prazo, repassa o último erro."""
    while True:
        try:
            api = open_api(service, port)
            api('system/status')
            return api
        # Sem porta publicada (LookupError/TypeError), docker parado, conexão recusada ou resposta incompleta.
        except (OSError, LookupError, TypeError, ValueError, subprocess.SubprocessError):
            if time.monotonic() + RETRY_SECONDS > deadline:
                raise
            time.sleep(RETRY_SECONDS)


def main():
    failed = False
    deadline = time.monotonic() + WAIT_SECONDS
    for service, port in [('radarr', 7878), ('sonarr', 8989)]:
        try:
            print(f'{service}: {run(connect(service, port, deadline), service)}', flush=True)
        except Exception as error:
            print(f'{service}: falha ao verificar melhorias: {error}', file=sys.stderr, flush=True)
            failed = True
    return int(failed)


if __name__ == '__main__':
    sys.exit(main())
