"""End-to-end checks for the conditions and settings of the sampling processor."""

import hashlib
import json
from pathlib import Path

import pytest
import requests
import yaml

from utils.fluent_bit_manager import FluentBitStartupError
from utils.test_service import FluentBitTestService


def make_service(tmp_path, sampling, *, receive=True):
    sampler = {"traces": [{"name": "sampling", **sampling}]}
    if receive:
        source = {"name": "opentelemetry", "listen": "127.0.0.1",
                  "port": "${FLUENT_BIT_TEST_LISTENER_PORT}", "processors": sampler}
    else:
        # Binds no port, for configs that are expected to fail before any data arrives.
        source = {"name": "dummy", "processors": sampler}
    config = tmp_path / "sampling.yaml"
    config.write_text(yaml.safe_dump({
        "service": {"flush": 0.2, "grace": 1, "http_server": True,
                    "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"},
        "pipeline": {
            "inputs": [source],
            "outputs": [{"name": "stdout", "match": "*", "format": "otlp_json"}],
        },
    }, sort_keys=False))
    return FluentBitTestService(str(config))


def tail(*conditions):
    return {"type": "tail", "sampling_settings": {"decision_wait": "1s"},
            "conditions": list(conditions)}


def attributes(values):
    result = []
    for key, value in values.items():
        if isinstance(value, bool):
            result.append({"key": key, "value": {"boolValue": value}})
        elif isinstance(value, int):
            result.append({"key": key, "value": {"intValue": str(value)}})
        else:
            result.append({"key": key, "value": {"stringValue": value}})
    return result


def resource_spans(name, span_attributes=None, resource_attributes=None):
    """One span in a trace of its own, so that each span is kept or dropped alone."""
    trace_id = hashlib.md5(name.encode()).hexdigest()
    return {
        "resource": {"attributes": attributes(resource_attributes or {})},
        "scopeSpans": [{"scope": {"name": "test"}, "spans": [{
            "traceId": trace_id,
            "spanId": trace_id[:16],
            "name": name,
            "kind": 1,
            "startTimeUnixNano": "1700000000000000000",
            "endTimeUnixNano": "1700000000000000001",
            "attributes": attributes(span_attributes or {}),
        }]}],
    }


def output_span_names(log_file):
    content = Path(log_file).read_text(errors="replace")
    decoder = json.JSONDecoder()
    names = []
    start = content.find('{"resourceSpans"')
    while start != -1:
        try:
            payload, end = decoder.raw_decode(content[start:])
        except json.JSONDecodeError:
            end = 1
        else:
            for resource in payload["resourceSpans"]:
                for scope in resource.get("scopeSpans", []):
                    names += [span["name"] for span in scope.get("spans", [])]
        start = content.find('{"resourceSpans"', start + end)
    return names


def sample(tmp_path, sampling, spans, kept):
    """Send the spans in one request and return the names of the spans that are output.

    The last span must be one that is kept. The processor decides on the traces in the
    order they arrived, so once it is output, every other span has been decided too.
    """
    assert spans[-1]["scopeSpans"][0]["spans"][0]["name"] in kept
    service = make_service(tmp_path, sampling)
    service.start()
    try:
        response = requests.post(
            f"http://127.0.0.1:{service.flb_listener_port}/v1/traces",
            data=json.dumps({"resourceSpans": spans}),
            headers={"Content-Type": "application/json"}, timeout=5)
        assert response.status_code in (200, 201), response.text
        service.wait_for_condition(
            lambda: set(kept) <= set(output_span_names(service.flb.log_file)),
            timeout=15, interval=0.2, description=f"spans {sorted(kept)}")
        names = output_span_names(service.flb.log_file)
    finally:
        service.stop()
    return sorted(names)


def assert_rejected(tmp_path, sampling, message):
    service = make_service(tmp_path, sampling, receive=False)
    with pytest.raises(FluentBitStartupError):
        service.start()
    log = next(Path(service.flb.results_dir).glob("fluent_bit.log")).read_text()
    assert message in log


def route(value):
    return {"http.route": value}


def test_regex_condition_keeps_matching_spans(tmp_path):
    names = sample(tmp_path, tail({
        "type": "string_attribute", "key": "http.route",
        "match_type": "regex", "values": ["^/checkout.*"],
    }), [
        resource_spans("cart", route("/cart")),
        resource_spans("no_route"),
        resource_spans("not_a_string", {"http.route": 42}),
        resource_spans("checkout", route("/checkout")),
        resource_spans("checkout_42", route("/checkout/42")),
        resource_spans("resource", resource_attributes=route("/checkout/7")),
    ], kept=["checkout", "checkout_42", "resource"])
    assert names == ["checkout", "checkout_42", "resource"]


def test_regex_condition_matches_any_of_its_patterns(tmp_path):
    names = sample(tmp_path, tail({
        "type": "string_attribute", "key": "http.route",
        "match_type": "regex", "values": ["^/checkout", "^/pay"],
    }), [
        resource_spans("cart", route("/cart")),
        resource_spans("pay", route("/pay/1")),
    ], kept=["pay"])
    assert names == ["pay"]


def test_strict_condition_keeps_equal_values(tmp_path):
    names = sample(tmp_path, tail({
        "type": "string_attribute", "key": "http.route",
        "match_type": "strict", "values": ["/checkout"],
    }), [
        resource_spans("checkout_42", route("/checkout/42")),
        resource_spans("checkout", route("/checkout")),
    ], kept=["checkout"])
    assert names == ["checkout"]


def test_invalid_regex_is_rejected(tmp_path):
    assert_rejected(tmp_path, tail({
        "type": "string_attribute", "key": "http.route",
        "match_type": "regex", "values": ["^/checkout", "("],
    }), "failed to create condition type 'string_attribute'")


@pytest.mark.parametrize("bounds", [{}, {"min_value": 0, "max_value": 0}],
                         ids=["no_bounds", "unused_bounds"])
def test_numeric_exists_condition(tmp_path, bounds):
    names = sample(tmp_path, tail({
        "type": "numeric_attribute", "key": "http.status", "match_type": "exists",
        **bounds,
    }), [
        resource_spans("no_status"),
        resource_spans("string_status", {"http.status": "200"}),
        resource_spans("status", {"http.status": 200}),
    ], kept=["status"])
    assert names == ["status"]


@pytest.mark.parametrize("missing", ["min_value", "max_value"])
def test_numeric_strict_condition_needs_both_bounds(tmp_path, missing):
    condition = {"type": "numeric_attribute", "key": "http.status",
                 "match_type": "strict", "min_value": 200, "max_value": 299}
    del condition[missing]
    assert_rejected(tmp_path, tail(condition), f"missing '{missing}' in condition")


def test_boolean_exists_condition(tmp_path):
    names = sample(tmp_path, tail({
        "type": "boolean_attribute", "key": "retry", "match_type": "exists",
    }), [
        resource_spans("no_retry"),
        resource_spans("retry_false", {"retry": False}),
    ], kept=["retry_false"])
    assert names == ["retry_false"]


def test_boolean_strict_condition_needs_a_value(tmp_path):
    assert_rejected(tmp_path, tail({
        "type": "boolean_attribute", "key": "retry", "match_type": "strict",
    }), "missing boolean 'value' in condition")


@pytest.mark.parametrize("sampling_type", ["probabilistic", "tail"])
@pytest.mark.parametrize("settings", [None, {}], ids=["no_settings", "empty_settings"])
def test_default_settings_are_used(tmp_path, sampling_type, settings):
    sampling = {"type": sampling_type}
    if settings is not None:
        sampling["sampling_settings"] = settings
    service = make_service(tmp_path, sampling)
    service.start()
    try:
        assert service.flb.process.poll() is None
    finally:
        service.stop()
