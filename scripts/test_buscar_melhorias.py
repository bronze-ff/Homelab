import copy
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location('upgrades', Path(__file__).with_name('buscar-melhorias.py'))
upgrades = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upgrades)

class UpgradeTests(unittest.TestCase):
    def setUp(self):
        self.records = [{'id': 2, 'monitored': True, 'hasFile': True, 'isAvailable': True,
                         'qualityProfileId': 10}]
        self.profiles = [{'id': 10, 'upgradeAllowed': True}]
        self.commands = []
        self.queue = []
        self.pages = None
        self.api = Mock(side_effect=self.request)
    def request(self, path, data=None):
        if path == 'qualityprofile': return self.profiles
        if path == 'queue/details': return self.queue
        if path == 'command': return self.commands if data is None else {'id': 123}
        if path.startswith('wanted/cutoff?'):
            page = int(path.rsplit('page=', 1)[1])
            return self.pages[page-1] if self.pages else {'records': copy.deepcopy(self.records), 'totalRecords': len(self.records)}
        raise AssertionError(path)
    def test_searches_monitored_movie_below_native_cutoff(self):
        self.assertIn('123', upgrades.run(self.api, 'radarr'))
        self.api.assert_called_with('command', {'name': 'MoviesSearch', 'movieIds': [2]})
    def test_skips_unreleased_unmonitored_missing_and_disabled_profile(self):
        for field, value in [('isAvailable', False), ('monitored', False), ('hasFile', False), ('qualityProfileId', 999)]:
            with self.subTest(field=field):
                self.records[0][field] = value
                self.assertIn('Nenhuma', upgrades.run(self.api, 'radarr'))
                self.records[0] = {'id': 2, 'monitored': True, 'hasFile': True, 'isAvailable': True, 'qualityProfileId': 10}
        self.profiles[0]['upgradeAllowed'] = False
        self.assertIn('Nenhuma', upgrades.run(self.api, 'radarr'))
    def test_stops_at_quality_goal_using_native_cutoff_list(self):
        self.records = []
        self.assertIn('Nenhuma', upgrades.run(self.api, 'radarr'))
    def test_does_not_duplicate_existing_search(self):
        self.commands = [{'name': 'SeasonSearch', 'status': 'started'}]
        self.assertIn('andamento', upgrades.run(self.api, 'sonarr'))
        self.assertEqual(self.api.call_count, 1)
    def test_skips_movies_already_downloading(self):
        self.queue = [{'movieId': 2}]
        self.assertIn('Nenhuma', upgrades.run(self.api, 'radarr'))
    def test_movie_batch_is_bounded(self):
        self.records = [dict(self.records[0], id=i) for i in range(12)]
        upgrades.run(self.api, 'radarr')
        self.assertEqual(self.api.call_args.args[1]['movieIds'], list(range(5)))
    def episode(self, episode_id=1, anime=False):
        return {'id': episode_id, 'monitored': True, 'hasFile': True, 'seriesId': 5,
                'airDateUtc': '2020-01-01T00:00:00Z',
                'series': {'id': 5, 'monitored': True, 'qualityProfileId': 10,
                           'seriesType': 'anime' if anime else 'standard'}}
    def test_searches_regular_series_and_anime_with_native_episode_ids(self):
        for anime in (False, True):
            with self.subTest(anime=anime):
                self.records = [self.episode(anime=anime)]
                upgrades.run(self.api, 'sonarr')
                self.api.assert_called_with('command', {'name': 'EpisodeSearch', 'episodeIds': [1]})
    def test_does_not_search_future_undated_or_unmonitored_episodes(self):
        for date in ('2999-01-01T00:00:00Z', None):
            self.records = [dict(self.episode(), airDateUtc=date)]
            self.assertIn('Nenhuma', upgrades.run(self.api, 'sonarr'))
        self.records = [self.episode()]
        self.records[0]['series']['monitored'] = False
        self.assertIn('Nenhuma', upgrades.run(self.api, 'sonarr'))
    def test_skips_series_with_download_in_progress(self):
        self.records = [self.episode()]
        self.queue = [{'seriesId': 5}]
        self.assertIn('Nenhuma', upgrades.run(self.api, 'sonarr'))
    def test_episode_batch_is_bounded(self):
        self.records = [self.episode(i) for i in range(30)]
        upgrades.run(self.api, 'sonarr')
        self.assertEqual(self.api.call_args.args[1]['episodeIds'], list(range(20)))
    def test_paginates_past_ineligible_items(self):
        self.pages = [{'records': [dict(self.records[0], isAvailable=False)], 'totalRecords': 101},
                      {'records': self.records, 'totalRecords': 101}]
        upgrades.run(self.api, 'radarr')
        self.api.assert_called_with('command', {'name': 'MoviesSearch', 'movieIds': [2]})
    def test_service_error_is_not_treated_as_success(self):
        self.api.side_effect = OSError('offline')
        with self.assertRaises(OSError): upgrades.run(self.api, 'radarr')

class ServiceIsolationTests(unittest.TestCase):
    def test_one_service_failure_does_not_skip_the_other(self):
        with patch.object(upgrades, 'connect', side_effect=[OSError('offline'), Mock()]) as connect, \
             patch.object(upgrades, 'run', return_value='Nenhuma melhoria') as run, \
             patch('builtins.print'):
            self.assertEqual(upgrades.main(), 1)
            self.assertEqual(connect.call_count, 2)
            self.assertEqual(run.call_args.args[1], 'sonarr')

class WaitTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        patcher = patch.multiple(upgrades.time, monotonic=lambda: self.now, sleep=self.sleep)
        patcher.start()
        self.addCleanup(patcher.stop)
    def sleep(self, seconds):
        self.now += seconds
    def test_waits_for_port_and_for_the_service_to_answer(self):
        api = Mock(side_effect=[ConnectionResetError(104, 'reset'), {'version': '1'}])
        with patch.object(upgrades, 'open_api', side_effect=[KeyError('7878/tcp'), api, api]) as opened:
            self.assertIs(upgrades.connect('radarr', 7878, 150), api)
        self.assertEqual(opened.call_count, 3)
        api.assert_called_with('system/status')
    def test_gives_up_at_the_deadline_with_the_last_error(self):
        with patch.object(upgrades, 'open_api', side_effect=OSError('offline')):
            with self.assertRaises(OSError): upgrades.connect('radarr', 7878, 150)
        self.assertLessEqual(self.now, 150)
    def test_ready_service_does_not_wait(self):
        with patch.object(upgrades, 'open_api', return_value=Mock()):
            upgrades.connect('sonarr', 8989, 150)
        self.assertEqual(self.now, 0)

if __name__ == '__main__': unittest.main()
