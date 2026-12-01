"""Parse the concise NVIDIA telemetry shown in the launcher."""
from __future__ import annotations


def parse_nvidia_smi_csv(output: str) -> list[dict]:
    """Parse ``index,name,temperature,utilization`` CSV, tolerating N/A fields."""
    devices = []
    for line in output.splitlines():
        fields = [field.strip() for field in line.split(',', 3)]
        if len(fields) != 4:
            continue
        index, name, temperature, utilization = fields
        try:
            index_value = int(index)
        except ValueError:
            continue
        devices.append({
            'index': index_value,
            'name': name or 'NVIDIA GPU',
            'temperature_c': _number_or_none(temperature),
            'utilization_percent': _number_or_none(utilization),
        })
    return devices


def _number_or_none(value: str) -> int | None:
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def format_gpu_status(devices: list[dict]) -> tuple[str, str]:
    """Return display text and a stylesheet color for current GPU telemetry."""
    if not devices:
        return 'GPU 温度：未检测到 NVIDIA GPU 或 nvidia-smi 暂不可用', '#64748b'
    ordered = sorted(devices, key=lambda device: device['index'])
    parts = []
    hottest = None
    for device in ordered:
        temperature = device['temperature_c']
        utilization = device['utilization_percent']
        temp_text = f'{temperature}°C' if temperature is not None else '温度不可用'
        load_text = f'{utilization}%' if utilization is not None else '负载不可用'
        role = '主卡' if device['index'] == 0 else f'GPU{device["index"]}'
        parts.append(f'{role} {device["name"]}：{temp_text} / {load_text}')
        if temperature is not None:
            hottest = temperature if hottest is None else max(hottest, temperature)
    if hottest is not None and hottest >= 85:
        color = '#b42318'
    elif hottest is not None and hottest >= 80:
        color = '#a15c00'
    else:
        color = '#16704b'
    return 'GPU 状态：' + '；'.join(parts), color
