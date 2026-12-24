"""Options that hold a YAML list or map, in configs that are never started."""

import os
import signal
import subprocess
from pathlib import Path

import pytest
import requests
import yaml

from utils.fluent_bit_manager import FluentBitManager, FluentBitStartupError
from utils.test_service import FluentBitTestService

SERVICE = {"flush": 0.2, "grace": 1, "http_server": True, "hot_reload": True,
           "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"}


def make_config(path, *, filters=(), processors=None, output="null"):
    dummy = {"name": "dummy", "tag": "test"}
    if processors:
        dummy["processors"] = processors
    path.write_text(yaml.safe_dump({
        "service": SERVICE,
        "pipeline": {"inputs": [dummy], "filters": list(filters),
                     "outputs": [{"name": output, "match": "*"}]},
    }))
    return str(path)


def llm_tag(tags):
    return {"filters": [{"name": "llm_tag", "match": "none", "model_id": "mock",
                         "model_endpoint": "http://127.0.0.1:1", "tags": tags}]}


OPTIONS = {
    "processor_list": {"processors": {"logs": [
        {"name": "dedup", "ignore_fields": ["a", "b"], "ignore_regexes": ["^c"]}]}},
    "processor_map": {"processors": {"traces": [
        {"name": "sampling", "type": "probabilistic",
         "sampling_settings": {"sampling_percentage": 40}}]}},
    "processor_map_and_list": {"processors": {"traces": [
        {"name": "sampling", "type": "tail", "sampling_settings": {"decision_wait": "2s"},
         "conditions": [{"type": "status_code", "status_codes": ["ERROR"]}]}]}},
    "processor_without_settings": {"processors": {"traces": [
        {"name": "sampling", "type": "tail"}]}},
    "filter_list_of_maps": llm_tag([{"tag": "a", "prompt": "b"}]),
}


@pytest.mark.parametrize("options", OPTIONS.values(), ids=OPTIONS)
def test_dry_run_exits_cleanly(tmp_path, options):
    binary = FluentBitManager().binary_absolute_path
    result = subprocess.run(
        [binary, "--dry-run", "-c", make_config(tmp_path / "config.yaml", **options)],
        capture_output=True, text=True, timeout=30,
        env={**os.environ, "FLUENT_BIT_HTTP_MONITORING_PORT": "0"},
    )
    assert "configuration test is successful" in result.stdout + result.stderr
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("options", OPTIONS.values(), ids=OPTIONS)
def test_rejected_reload_keeps_the_agent_running(tmp_path, options):
    config = tmp_path / "config.yaml"
    service = FluentBitTestService(make_config(config))
    service.start()
    try:
        make_config(config, output="does_not_exist", **options)
        service.flb.send_signal(signal.SIGHUP)
        log = Path(service.flb.log_file)
        service.wait_for_condition(
            lambda: "does_not_exist" in log.read_text() or service.flb.process.poll() is not None,
            interval=0.1, description="rejected reload")

        # The agent must still accept a valid config afterwards.
        make_config(config, **options)

        def reloaded():
            assert service.flb.process.poll() is None, "the agent exited"
            service.flb.send_signal(signal.SIGHUP)
            try:
                return service.flb.get_reload_status().get("hot_reload_count", 0) >= 1
            except requests.RequestException:
                return False

        service.wait_for_condition(reloaded, timeout=15, description="valid reload")
    finally:
        service.stop()


@pytest.mark.parametrize("options, message", [
    (llm_tag("a"), "'tags' must be a list or a map"),
    ({"processors": {"logs": [{"name": "dedup", "ttl": ["1h", "2h"]}]}},
     "'ttl' does not accept a list or a map"),
], ids=["string_for_list", "list_for_value"])
def test_wrong_type_is_rejected(tmp_path, options, message):
    manager = FluentBitManager(make_config(tmp_path / "config.yaml", **options))
    try:
        with pytest.raises(FluentBitStartupError):
            manager.start()
        assert message in Path(manager.log_file).read_text()
    finally:
        manager.stop()
