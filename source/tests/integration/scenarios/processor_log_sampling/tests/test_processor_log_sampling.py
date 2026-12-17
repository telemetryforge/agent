"""End-to-end checks for the downstream log_sampling processor."""

import json
import time
from pathlib import Path

import pytest
import yaml

from utils.fluent_bit_manager import FluentBitStartupError
from utils.forward_client import send_batch
from utils.test_service import FluentBitTestService


def make_service(tmp_path, options):
    config = tmp_path / "log_sampling.yaml"
    config.write_text(yaml.safe_dump({
        "service": {"flush": 0.2, "grace": 1, "http_server": True,
                    "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"},
        "pipeline": {
            "inputs": [{
                "name": "forward",
                "listen": "127.0.0.1",
                "port": "${FLUENT_BIT_TEST_LISTENER_PORT}",
                "processors": {"logs": [{"name": "log_sampling", **options}]},
            }],
            "outputs": [{"name": "file", "match": "*", "path": str(tmp_path),
                         "file": "records.out", "format": "plain"}],
        },
    }, sort_keys=False))
    return FluentBitTestService(str(config))


@pytest.mark.parametrize("order", [
    ("window_type", "window_size", "max_logs_per_window"),
    ("max_logs_per_window", "window_size", "window_type"),
], ids=["type_first", "type_last"])
@pytest.mark.parametrize("window_type", ["fixed", "sliding"])
def test_limit_and_window_size_are_applied(tmp_path, window_type, order):
    values = {"window_type": window_type, "window_size": 3600, "max_logs_per_window": 3}
    service = make_service(tmp_path, {name: values[name] for name in order})
    output = tmp_path / "records.out"
    service.start()
    try:
        send_batch(service.flb_listener_port, "logs", [{"n": n} for n in range(10)])
        # The batch is one chunk, so the third record shows that all were sampled.
        service.wait_for_condition(
            lambda: output.exists() and output.read_text().count("\n") >= 3,
            interval=0.1, description="records")
        log = Path(service.flb.log_file).read_text()
    finally:
        service.stop()
    assert f"window_type: {window_type}" in log
    assert "window_size: 3600 seconds" in log
    assert [json.loads(line) for line in output.read_text().splitlines()] == [
        {"n": n} for n in range(3)
    ]


@pytest.mark.parametrize("window_type", ["fixed", "sliding"])
def test_limit_applies_to_each_window_of_a_backlog(tmp_path, window_type):
    """Records from before the agent started have windows of their own."""
    service = make_service(tmp_path, {
        "window_type": window_type, "window_size": 60, "max_logs_per_window": 3})
    output = tmp_path / "records.out"
    now = int(time.time())
    service.start()
    try:
        for age in (0, 36000, 35900, 35800):
            send_batch(service.flb_listener_port, "logs",
                       [{"age": age, "n": n} for n in range(5)], timestamp=now - age)
        # Nothing has used this window yet, so the record is always kept.
        send_batch(service.flb_listener_port, "logs", [{"end": True}], timestamp=now + 600)
        service.wait_for_condition(
            lambda: output.exists() and '"end"' in output.read_text(),
            interval=0.1, description="last record")
    finally:
        service.stop()
    records = [json.loads(line) for line in output.read_text().splitlines()]
    assert records == [{"age": age, "n": n} for age in (0, 36000, 35900, 35800)
                       for n in range(3)] + [{"end": True}]


@pytest.mark.parametrize("options", [
    {"window_type": "sliding", "window_size": 0},
    {"window_type": "fixed", "window_size": -1},
    {"window_type": "exponential", "decay_interval": 0},
    {"window_type": "unknown"},
], ids=["zero_window", "negative_window", "zero_interval", "unknown_type"])
def test_invalid_settings_are_rejected(tmp_path, options):
    service = make_service(tmp_path, options)
    with pytest.raises(FluentBitStartupError):
        service.start()
    log = next(Path(service.flb.results_dir).glob("fluent_bit.log")).read_text()
    assert f"invalid {list(options)[-1]}" in log
