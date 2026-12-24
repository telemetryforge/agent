"""End-to-end checks for the downstream llm_tag filter, using a mock model server."""

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest
import yaml

from utils.forward_client import send_batch
from utils.test_service import FluentBitTestService

ERROR = {"log": "ERROR disk failed"}
SLOW = {"log": "SLOW query"}
BOTH = {"log": "ERROR SLOW query failed"}
PLAIN = {"log": "started"}


class MockModel(ThreadingHTTPServer):
    """Answers yes to rule 1 for ERROR messages and to rule 2 for SLOW ones."""

    daemon_threads = True

    def __init__(self, status=200):
        self.status = status
        self.requests = []
        super().__init__(("127.0.0.1", 0), self.Handler)

    def __enter__(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.shutdown()
        self.server_close()

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.requests.append((self.path, request))
            if self.path == "/slow-output":
                time.sleep(4)
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            # The prompt holds the message, then one numbered line per rule.
            message = request["messages"][-1]["content"].split("1.")[0]
            answers = ["yes" if word in message else "no" for word in ("ERROR", "SLOW")]
            content = "\n".join(f"{i}: {answer}" for i, answer in enumerate(answers, 1))
            body = json.dumps({
                "choices": [{"message": {"role": "assistant", "content": content}}],
            }).encode()
            self.send_response(self.server.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass


def run_filter(tmp_path, records, expected, *, status=200, **options):
    """Send one batch and check the records written for each tag."""
    out = tmp_path / "out"
    out.mkdir()
    marker = {"marker": "end of batch"}

    def written(tag):
        path = out / tag
        if not path.exists():
            return []
        # The last line can be incomplete while the output is still writing.
        return [json.loads(line) for line in path.read_text().split("\n")[:-1] if line]

    with MockModel(status) as model:
        config = tmp_path / "llm_tag.yaml"
        config.write_text(yaml.safe_dump({
            "service": {"flush": 0.2, "grace": 1, "http_server": True,
                        "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"},
            "pipeline": {
                "inputs": [{"name": "forward", "listen": "127.0.0.1",
                            "port": "${FLUENT_BIT_TEST_LISTENER_PORT}"}],
                "filters": [{
                    "name": "llm_tag",
                    "match": "original",
                    "model_endpoint": f"http://127.0.0.1:{model.server_port}",
                    "model_id": "mock",
                    "model_timeout": 5000,
                    "tags": [{"tag": "errors", "prompt": "Is this an error?"},
                             {"tag": "slow", "prompt": "Is this slow?"}],
                    **options,
                }],
                # Without a file name, each tag is written to its own file.
                "outputs": [{"name": "file", "match": "*", "path": str(out),
                             "format": "plain"}],
            },
        }))
        service = FluentBitTestService(str(config))
        service.start()
        try:
            # Records without a message are never sent to the model, so the marker
            # always keeps its tag and shows that the first batch was processed.
            for batch in (records, [marker]):
                send_batch(service.flb_listener_port, "original", batch)
            service.wait_for_condition(
                lambda: marker in written("original")
                and all(len(written(tag)) >= len(expected.get(tag, []))
                        for tag in ("errors", "slow")),
                timeout=15, interval=0.1, description="tagged records",
            )
        finally:
            service.stop()

    actual = {tag: written(tag) for tag in ("original", "errors", "slow")}
    actual["original"].remove(marker)
    assert actual == {"original": [], "errors": [], "slow": [], **expected}
    return model.requests


def test_original_is_dropped_when_every_record_matches(tmp_path):
    run_filter(tmp_path, [ERROR] * 3, {"errors": [ERROR] * 3})


def test_unmatched_records_keep_their_tag(tmp_path):
    run_filter(tmp_path, [ERROR, PLAIN, SLOW],
               {"original": [PLAIN], "errors": [ERROR], "slow": [SLOW]})


def test_nothing_changes_when_no_record_matches(tmp_path):
    run_filter(tmp_path, [PLAIN, PLAIN], {"original": [PLAIN, PLAIN]})


def test_keep_record_keeps_the_original_as_well(tmp_path):
    run_filter(tmp_path, [ERROR, ERROR], {"original": [ERROR] * 2, "errors": [ERROR] * 2},
               keep_record=True)


@pytest.mark.parametrize("mode, slow", [("first", []), ("all", [BOTH])])
def test_tags_match_mode(tmp_path, mode, slow):
    run_filter(tmp_path, [BOTH], {"errors": [BOTH], "slow": slow}, tags_match_mode=mode)


def test_records_are_kept_when_the_model_fails(tmp_path):
    run_filter(tmp_path, [ERROR, PLAIN], {"original": [ERROR, PLAIN]}, status=500)


def test_request_sent_to_the_model(tmp_path):
    (path, request), = run_filter(tmp_path, [ERROR], {"errors": [ERROR]})
    assert path == "/v1/chat/completions"
    assert request["model"] == "mock"
    prompt = request["messages"][-1]["content"]
    for text in (ERROR["log"], "Is this an error?", "Is this slow?"):
        assert text in prompt


def test_shutdown_with_a_tagged_record_in_flight(tmp_path):
    """The delivery outlasts the grace period (strict Valgrind checks the memory use)."""
    with MockModel() as model:
        config = tmp_path / "llm_tag.yaml"
        url = {"host": "127.0.0.1", "port": model.server_port}
        config.write_text(yaml.safe_dump({
            "service": {"flush": 0.2, "grace": 1, "http_server": True,
                        "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"},
            "pipeline": {
                "inputs": [{"name": "dummy", "tag": "original", "samples": 1,
                            "dummy": json.dumps(ERROR)}],
                "filters": [{"name": "llm_tag", "match": "original", "model_id": "mock",
                             "model_endpoint": f"http://127.0.0.1:{model.server_port}",
                             "tags": [{"tag": "errors", "prompt": "Is this an error?"}]}],
                "outputs": [{"name": "http", "match": "errors", "uri": "/slow-output",
                             "format": "json", **url}],
            },
        }))
        service = FluentBitTestService(str(config))
        service.start()
        try:
            service.wait_for_condition(
                lambda: "/slow-output" in [path for path, _ in model.requests],
                timeout=15, interval=0.1, description="delivery of the tagged record")
        finally:
            service.stop()
