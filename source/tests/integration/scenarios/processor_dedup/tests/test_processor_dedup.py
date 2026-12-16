"""End-to-end checks for the downstream dedup processor."""

import itertools
import json
import signal
import time

import pytest
import yaml

from utils.forward_client import send_batch
from utils.test_service import FluentBitTestService


class DedupPipeline:
    """Sends batches to in_forward and reads what survives dedup from out_file."""

    _markers = itertools.count()

    def __init__(self, tmp_path, *processors, storage=True, alias=None):
        self.output = tmp_path / "records.out"
        forward_input = {
            "name": "forward",
            "listen": "127.0.0.1",
            "port": "${FLUENT_BIT_TEST_LISTENER_PORT}",
            "processors": {"logs": [{"name": "dedup", **options} for options in processors]},
        }
        if alias:
            forward_input["alias"] = alias
        service = {
            "flush": 0.2,
            "grace": 1,
            "http_server": True,
            "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}",
            "hot_reload": True,
        }
        if storage:
            service["storage.path"] = str(tmp_path / "storage")
        config = tmp_path / "dedup.yaml"
        config.write_text(yaml.safe_dump({
            "service": service,
            "pipeline": {
                "inputs": [forward_input],
                "outputs": [{
                    "name": "file",
                    "match": "*",
                    "path": str(tmp_path),
                    "file": self.output.name,
                    "format": "plain",
                }],
            },
        }))
        self.service = FluentBitTestService(str(config))

    def __enter__(self):
        self.service.start()
        return self

    def __exit__(self, *_):
        self.service.stop()

    def _records(self):
        if not self.output.exists():
            return []
        # The last line can be incomplete while the output is still writing.
        return [json.loads(line) for line in self.output.read_text().split("\n")[:-1] if line]

    def _post(self, records):
        send_batch(self.service.flb_listener_port, "dedup", records)

    def send(self, records):
        """Send one batch and return the records that were kept from it."""
        before = len(self._records())
        self._post(records)
        # A unique record in a later batch marks the first one as fully processed.
        marker = {"~batch": f"{time.time_ns()}-{next(self._markers)}"}
        self._post([marker])
        self.service.wait_for_condition(
            lambda: marker in self._records(), timeout=15, interval=0.1,
            description="batch marker",
        )
        return [record for record in self._records()[before:] if "~batch" not in record]


def batch(**varying):
    (name, values), = varying.items()
    return [{"msg": "same", name: value} for value in values]


def pods(*names, field="pod_id"):
    return [{"msg": "same", "kubernetes": {field: name, "ns": "prod"}} for name in names]


def test_keeps_one_of_each_duplicate_in_a_batch(tmp_path):
    with DedupPipeline(tmp_path, {}) as pipeline:
        first, second = {"msg": "a"}, {"msg": "b"}
        assert pipeline.send([first, first, second, first, second]) == [first, second]
        assert pipeline.send([first, second]) == []


def test_keeps_first_record_when_the_last_one_is_dropped(tmp_path):
    with DedupPipeline(tmp_path, {}) as pipeline:
        assert pipeline.send([{"msg": "same"}] * 5) == [{"msg": "same"}]


def test_record_is_kept_again_after_ttl(tmp_path):
    with DedupPipeline(tmp_path, {"ttl": "2s"}) as pipeline:
        record = {"msg": "same"}
        assert pipeline.send([record]) == [record]
        assert pipeline.send([record]) == []
        time.sleep(4)
        assert pipeline.send([record]) == [record]


@pytest.mark.parametrize("options, ignored", [
    ({"ignore_fields": "seq"}, ["seq"]),
    ({"ignore_fields": ["seq"]}, ["seq"]),
    ({"ignore_fields": ["seq", "ts"]}, ["seq", "ts"]),
    ({"ignore_regexes": "^se"}, ["seq"]),
    ({"ignore_regexes": ["^se"]}, ["seq"]),
    ({"ignore_regexes": ["^se", "^ts$"]}, ["seq", "ts"]),
    ({"ignore_fields": "seq", "ignore_regexes": "^ts$"}, ["seq", "ts"]),
    ({"ignore_fields": ["seq"], "ignore_regexes": ["^ts$"]}, ["seq", "ts"]),
], ids=["field_string", "field_list", "fields_list", "regex_string", "regex_list",
        "regexes_list", "both_strings", "both_lists"])
def test_ignored_fields_do_not_make_records_unique(tmp_path, options, ignored):
    with DedupPipeline(tmp_path, options) as pipeline:
        records = [{"msg": "same", **{name: i for name in ignored}} for i in range(4)]
        assert pipeline.send(records) == records[:1]
        other = {"msg": "other", **{name: 0 for name in ignored}}
        assert pipeline.send([other]) == [other]


@pytest.mark.parametrize("options", [
    {"ignore_fields": ["kubernetes.pod_id"]},
    {"ignore_regexes": ["^kubernetes\\.pod_"]},
    {"ignore_regexes": ["pod_id"]},
], ids=["field", "anchored_regex", "unanchored_regex"])
def test_nested_field_is_ignored(tmp_path, options):
    with DedupPipeline(tmp_path, options) as pipeline:
        records = pods("a", "b", "c")
        assert pipeline.send(records) == records[:1]
        # Only the named field is ignored, not its siblings.
        other = {"msg": "same", "kubernetes": {"pod_id": "a", "ns": "test"}}
        assert pipeline.send([other]) == [other]


def test_regex_anchored_to_top_level_does_not_match_nested_fields(tmp_path):
    with DedupPipeline(tmp_path, {"ignore_regexes": ["^pod_"]}) as pipeline:
        records = pods("a", "b")
        assert pipeline.send(records) == records
        assert pipeline.send(batch(pod_id=["a", "b"])) == batch(pod_id=["a"])


def test_names_containing_dots_are_matched(tmp_path):
    options = {"ignore_fields": ["trace.id", "kubernetes.labels.app.io/hash"]}
    with DedupPipeline(tmp_path, options) as pipeline:
        records = [
            {"trace.id": i, "kubernetes": {"labels": {"app.io/hash": i, "app": "web"}}}
            for i in range(3)
        ]
        assert pipeline.send(records) == records[:1]


def test_nesting_is_part_of_record_identity(tmp_path):
    with DedupPipeline(tmp_path, {"ignore_fields": ["unused"]}) as pipeline:
        records = [{"a": {"b": 1}}, {"a": {}, "b": 1}, {"a": {"b": {}}}, {"a.b": 1}]
        assert pipeline.send(records) == records


def test_state_survives_restart_with_storage_path(tmp_path):
    record = {"msg": "same"}
    for expected in ([record], [], []):
        with DedupPipeline(tmp_path, {}) as pipeline:
            assert pipeline.send([record]) == expected
    databases = list((tmp_path / "storage" / "dedup").iterdir())
    assert len(databases) == 1


def test_persisted_state_still_expires(tmp_path):
    record = {"msg": "same"}
    with DedupPipeline(tmp_path, {"ttl": "2s"}) as pipeline:
        assert pipeline.send([record]) == [record]
    time.sleep(4)
    with DedupPipeline(tmp_path, {"ttl": "2s"}) as pipeline:
        assert pipeline.send([record]) == [record]


def test_state_is_temporary_without_storage_path(tmp_path):
    record = {"msg": "same"}
    for _ in range(2):
        with DedupPipeline(tmp_path, {}, storage=False) as pipeline:
            assert pipeline.send([record]) == [record]


def test_state_survives_hot_reload(tmp_path):
    record = {"msg": "same"}
    with DedupPipeline(tmp_path, {}) as pipeline:
        assert pipeline.send([record]) == [record]
        pipeline.service.flb.send_signal(signal.SIGHUP)
        pipeline.service.flb.wait_for_hot_reload_count(1)
        assert pipeline.send([record]) == []


def test_processors_on_one_input_keep_separate_state(tmp_path):
    # The second processor would drop everything if it shared the first one's state.
    options = {"ignore_fields": ["seq"]}
    with DedupPipeline(tmp_path, {}, options, alias="web/front end") as pipeline:
        records = batch(seq=[1, 2])
        assert pipeline.send(records) == records[:1]
    assert len(list((tmp_path / "storage" / "dedup").iterdir())) == 2


def test_agents_sharing_storage_path_both_start(tmp_path):
    record = {"msg": "same"}
    other = tmp_path / "other"
    other.mkdir()
    with DedupPipeline(tmp_path, {}) as first:
        (other / "storage").symlink_to(tmp_path / "storage")
        with DedupPipeline(other, {}) as second:
            assert first.send([record, record]) == [record]
            assert second.send([record, record]) == [record]
