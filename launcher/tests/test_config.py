import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from launcher.config import ConfigStore, REPOSITORY, launch_spec, validate_config


class ConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / 'settings/config.json'
        self.store = ConfigStore(self.path)
        self.config = self.store.load()

    def test_defaults_and_independent_per_program_values(self):
        self.assertEqual(len(self.config['programs']), 6)
        first, second = self.config['programs'][:2]
        first['values']['modbus_host'] = '10.20.30.40'
        self.store.update(self.config)
        restored = ConfigStore(self.path).load()
        self.assertEqual(restored['programs'][0]['values']['modbus_host'], '10.20.30.40')
        self.assertEqual(restored['programs'][1]['values']['modbus_host'], '192.168.0.68')
        for program in restored['programs']:
            spec = launch_spec(restored, program, Path('/a repo with spaces'))
            self.assertEqual(spec['command'], ['/a repo with spaces/scripts/run-app.sh', program['id']])
            for key, variable in program['parameters'].items():
                self.assertEqual(spec['environment'][variable], str(program['values'][key]))

    def test_new_parameters_and_camera_names_are_data_not_shell_code(self):
        config = copy.deepcopy(self.config)
        camera = 'Hikvision A; $(touch NEVER) {braces}'
        config['cameras'].append(camera)
        program = config['programs'][0]
        program['values']['camera'] = camera
        config['parameters']['endpoint'] = {'label': 'OCR endpoint', 'type': 'string', 'default': 'tcp://127.0.0.1:5555'}
        config['parameters']['enabled'] = {'label': 'Guard', 'type': 'boolean', 'default': False}
        config['parameters']['mode'] = {'label': 'Mode', 'type': 'choice', 'choices': ['A', 'B'], 'default': 'B'}
        program['parameters'].update(endpoint='PADDLEOCR_ENDPOINT', enabled='GUARD', mode='MODE')
        program['command'] += ['--camera', '{camera}', '--guard={enabled}']
        validate_config(config)
        spec = launch_spec(config, program)
        self.assertEqual(spec['command'][-2:], [camera, '--guard=0'])
        self.assertEqual(spec['environment']['SEQUENCE_OCR_CAMERA'], camera)
        self.assertEqual(spec['environment']['GUARD'], '0')
        self.assertEqual(spec['environment']['MODE'], 'B')

    def test_debug_flag_is_config_only_strict_and_authoritative(self):
        self.assertIs(self.config['debug_mode'], False)
        for enabled in (False, True):
            config = copy.deepcopy(self.config)
            config['debug_mode'] = enabled
            for program in config['programs']:
                program['environment'] = {'OCR_DEBUG_MODE': '0' if enabled else '1'}
                self.assertEqual(launch_spec(config, program)['environment']['OCR_DEBUG_MODE'], '1' if enabled else '0')
            self.store.update(config)
            self.assertIs(ConfigStore(self.path).load()['debug_mode'], enabled)
        legacy = copy.deepcopy(self.config)
        legacy.pop('debug_mode')
        validate_config(legacy)
        self.assertEqual(launch_spec(legacy, legacy['programs'][0])['environment']['OCR_DEBUG_MODE'], '0')
        for invalid in ('true', 'false', 0, 1, None, []):
            config = copy.deepcopy(self.config)
            config['debug_mode'] = invalid
            with self.assertRaisesRegex(ValueError, 'debug_mode'):
                validate_config(config)
            with self.assertRaisesRegex(ValueError, 'debug_mode'):
                launch_spec(config, config['programs'][0])

    def test_invalid_addresses_do_not_replace_saved_configuration(self):
        before = self.path.read_bytes()
        for address in ['', '192.168.1.999', '127.0.0.1;echo invalid', 'localhost']:
            config = copy.deepcopy(self.config)
            config['programs'][0]['values']['modbus_host'] = address
            with self.assertRaises(ValueError):
                self.store.update(config)
            self.assertEqual(self.path.read_bytes(), before)

    def test_angle_classifier_is_independent_json_only_and_defaults_off(self):
        programs = self.config['programs']
        for program in programs[:4]:
            self.assertIs(program['use_angle_cls'], False)
            self.assertNotIn('use_angle_cls', program['parameters'])
            program['environment']['PADDLEOCR_USE_ANGLE_CLS'] = '1'
            self.assertEqual(launch_spec(self.config, program)['environment']['PADDLEOCR_USE_ANGLE_CLS'], '0')
        programs[0]['use_angle_cls'] = True
        self.store.update(self.config)
        restored = ConfigStore(self.path).load()
        for index, program in enumerate(restored['programs'][:4]):
            self.assertEqual(launch_spec(restored, program)['environment']['PADDLEOCR_USE_ANGLE_CLS'],
                             '1' if index == 0 else '0')
        self.assertNotIn('use_angle_cls', programs[4])
        self.assertNotIn('PADDLEOCR_USE_ANGLE_CLS', launch_spec(self.config, programs[4])['environment'])
        programs[0].pop('use_angle_cls')
        self.assertEqual(launch_spec(self.config, programs[0])['environment']['PADDLEOCR_USE_ANGLE_CLS'], '0')
        for invalid in ('true', 1, None):
            programs[0]['use_angle_cls'] = invalid
            with self.assertRaisesRegex(ValueError, 'use_angle_cls'):
                validate_config(self.config)
            with self.assertRaisesRegex(ValueError, 'use_angle_cls'):
                launch_spec(self.config, programs[0])

    def test_dispatch_is_json_only_independent_and_authoritative(self):
        chinese_program = next(program for program in self.config['programs']
                               if program['id'] == 'Engraving+Compare')
        self.assertEqual(chinese_program['ocr_dispatch'], 'gpu')
        self.assertEqual(launch_spec(self.config, chinese_program)['environment']['PADDLEOCR_DISPATCH'], 'gpu')
        for program in self.config['programs']:
            self.assertNotIn('ocr_dispatch', program['parameters'])
            for dispatch in ('cpu', 'gpu', 'auto'):
                program['ocr_dispatch'] = dispatch
                program['environment']['PADDLEOCR_DISPATCH'] = 'wrong'
                validate_config(self.config)
                self.assertEqual(launch_spec(self.config, program)['environment']['PADDLEOCR_DISPATCH'], dispatch)
            program.pop('ocr_dispatch')
            self.assertEqual(launch_spec(self.config, program)['environment']['PADDLEOCR_DISPATCH'], 'cpu')
        for invalid in ('cuda', '', True, None, []):
            self.config['programs'][0]['ocr_dispatch'] = invalid
            with self.assertRaisesRegex(ValueError, 'ocr_dispatch'):
                validate_config(self.config)

    def test_engraving_compare_plot_capacity_is_json_only_and_bounded(self):
        program = next(p for p in self.config['programs'] if p['id'] == 'Engraving+Compare')
        self.assertEqual(program['production_plot_capacity'], 10)
        self.assertEqual(launch_spec(self.config, program)['environment']['ENGRAVING_COMPARE_PLOT_CAPACITY'], '10')
        for capacity in (5, 25, 100):
            program['production_plot_capacity'] = capacity
            validate_config(self.config)
            self.assertEqual(launch_spec(self.config, program)['environment']['ENGRAVING_COMPARE_PLOT_CAPACITY'], str(capacity))
        for capacity in (4, 101, True, 10.0, '10', None):
            program['production_plot_capacity'] = capacity
            with self.assertRaisesRegex(ValueError, 'production_plot_capacity'):
                validate_config(self.config)
            with self.assertRaisesRegex(ValueError, 'production_plot_capacity'):
                launch_spec(self.config, program)

    def test_packaging_back_comparison_has_independent_settings_and_capacity(self):
        original, clone = self.config['programs'][-2:]
        original_before = copy.deepcopy(original)
        self.assertEqual(clone['id'], 'PackagingBack+Compare')
        self.assertNotEqual(original['instance_key'], clone['instance_key'])
        self.assertNotEqual(original['values']['camera'], clone['values']['camera'])
        clone['values']['modbus_host'] = '10.20.30.41'
        clone['production_plot_capacity'] = 25
        spec = launch_spec(self.config, clone)
        self.assertEqual(spec['environment']['PACKAGING_BACK_COMPARE_CAMERA'], 'MV-SUA131GC#0')
        self.assertEqual(spec['environment']['PACKAGING_BACK_COMPARE_MODBUS_HOST'], '10.20.30.41')
        self.assertEqual(spec['environment']['PACKAGING_BACK_COMPARE_PLOT_CAPACITY'], '25')
        self.assertEqual(spec['environment']['PADDLEOCR_DISPATCH'], 'gpu')
        self.assertFalse(any(key.startswith('ENGRAVING_COMPARE_') for key in spec['environment']))
        self.assertEqual(original, original_before)
        for invalid in (4, 101, True, '10', None):
            clone['production_plot_capacity'] = invalid
            with self.assertRaisesRegex(ValueError, 'production_plot_capacity'):
                validate_config(self.config)
            with self.assertRaisesRegex(ValueError, 'production_plot_capacity'):
                launch_spec(self.config, clone)

    def test_add_packaging_back_to_site_config_preserves_settings_and_is_idempotent(self):
        site = copy.deepcopy(self.config)
        site['programs'].pop()
        site['programs'][4]['values']['modbus_host'] = '10.20.30.99'
        site['programs'][4]['production_plot_capacity'] = 100
        site['cameras'].remove('MV-SUA131GC#0')
        self.store.update(site)
        before = self.path.read_bytes()
        command = [sys.executable, str(REPOSITORY / 'scripts/add-packaging-back-compare.py'), '--config', str(self.path)]
        subprocess.run(command, check=True, capture_output=True, text=True)
        restored = ConfigStore(self.path).load()
        self.assertEqual(restored['programs'][:-1], site['programs'])
        self.assertEqual(restored['programs'][-1]['id'], 'PackagingBack+Compare')
        backups = list(self.path.parent.glob('config.json.before-packaging-back-*'))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_bytes(), before)
        after = self.path.read_bytes()
        subprocess.run(command, check=True, capture_output=True, text=True)
        self.assertEqual(self.path.read_bytes(), after)
        self.assertEqual(list(self.path.parent.glob('config.json.before-packaging-back-*')), backups)

    def test_external_program_list_edits_are_not_overwritten(self):
        config = copy.deepcopy(self.config)
        config['programs'].pop()
        self.path.write_text(json.dumps(config))
        with self.assertRaisesRegex(ValueError, '外部修改'):
            self.store.update(self.config)
        self.assertEqual(len(ConfigStore(self.path).load()['programs']), 5)

    def test_empty_program_list_valid_and_malformed_file_preserved(self):
        config = copy.deepcopy(self.config)
        config['programs'] = []
        self.store.update(config)
        self.assertEqual(ConfigStore(self.path).load()['programs'], [])
        self.path.write_text('{broken JSON')
        with self.assertRaises(ValueError):
            ConfigStore(self.path).load()
        self.assertEqual(self.path.read_text(), '{broken JSON')

    def test_bad_templates_and_duplicate_environment_bindings_fail(self):
        program = copy.deepcopy(self.config['programs'][0])
        program['command'].append('{missing}')
        with self.assertRaisesRegex(ValueError, '模板'):
            launch_spec(self.config, program)
        config = copy.deepcopy(self.config)
        config['programs'][0]['parameters']['camera'] = config['programs'][0]['parameters']['modbus_host']
        with self.assertRaisesRegex(ValueError, '同一环境变量'):
            validate_config(config)


if __name__ == '__main__':
    unittest.main()
