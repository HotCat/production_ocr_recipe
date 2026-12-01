import unittest

from launcher.gpu_monitor import format_gpu_status, parse_nvidia_smi_csv


class GpuMonitorTests(unittest.TestCase):
    def test_parses_t4_and_other_cards_without_losing_names(self):
        devices = parse_nvidia_smi_csv(
            '0, Tesla T4, 79, 93\n1, NVIDIA GeForce RTX 3090, 42, 8\n')
        self.assertEqual(devices, [
            {'index': 0, 'name': 'Tesla T4', 'temperature_c': 79, 'utilization_percent': 93},
            {'index': 1, 'name': 'NVIDIA GeForce RTX 3090', 'temperature_c': 42, 'utilization_percent': 8},
        ])

    def test_temperature_and_load_unavailable_are_displayed_safely(self):
        devices = parse_nvidia_smi_csv('0, Tesla T4, N/A, [Not Supported]\n')
        message, color = format_gpu_status(devices)
        self.assertIn('Tesla T4', message)
        self.assertIn('温度不可用', message)
        self.assertIn('负载不可用', message)
        self.assertEqual(color, '#16704b')

    def test_warns_for_hot_gpu_and_escalates_at_85_degrees(self):
        _, warning = format_gpu_status(parse_nvidia_smi_csv('0, Tesla T4, 80, 90\n'))
        _, critical = format_gpu_status(parse_nvidia_smi_csv('0, Tesla T4, 85, 90\n'))
        self.assertEqual(warning, '#a15c00')
        self.assertEqual(critical, '#b42318')

    def test_missing_device_has_neutral_status(self):
        message, color = format_gpu_status([])
        self.assertIn('未检测到 NVIDIA GPU', message)
        self.assertEqual(color, '#64748b')


if __name__ == '__main__':
    unittest.main()
