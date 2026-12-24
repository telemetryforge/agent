"""Connection tests for the telemetryforge custom plugin.

Every token in this file is a dummy value.
"""

import http.server
import json
import os
import socket
import ssl
import subprocess
import threading

import pytest

from utils.fluent_bit_manager import FluentBitManager, fluent_bit_binary_version
from utils.test_service import FluentBitTestService


REGISTRATION_TOKEN = "dummy-registration-token"
AGENT_TOKEN = "dummy-agent-token"
AGENT_ID = "dummy-agent-id"
TLS_HANDSHAKE_RECORD = 0x16


class RawListener:
    """Plain TCP listener that records what each client sends first."""

    def __init__(self, replies=()):
        self.replies = list(replies)
        self.received = []
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            with client:
                client.settimeout(5)
                replies = list(self.replies)
                while True:
                    try:
                        data = client.recv(65536)
                    except OSError:
                        break
                    if not data:
                        break
                    self.received.append(data)
                    if not replies:
                        break
                    client.sendall(replies.pop(0))

    def stop(self):
        self.sock.close()


class MockManager:
    """Fleet Manager stand-in, over TLS when a certificate is given."""

    def __init__(self, cert=None, key=None, max_version=None):
        self.requests = []
        manager = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                tls = getattr(self.connection, "version", None)
                manager.requests.append(
                    {
                        "tls_version": tls() if tls else None,
                        "cipher": self.connection.cipher()[0] if tls else None,
                        "target": self.path,
                        "token": self.headers.get("Authorization"),
                        "query": body["query"],
                        "variables": body["variables"],
                    }
                )
                if "createAgent" in body["query"]:
                    data = {
                        "createAgent": {
                            "id": AGENT_ID,
                            "token": AGENT_TOKEN,
                            "createdAt": "2026-01-01T00:00:00Z",
                        }
                    }
                else:
                    data = {"ok": True}
                payload = json.dumps({"data": data}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, fmt, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.handle_error = lambda request, client_address: None
        self.port = self.server.server_address[1]
        if cert:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            if max_version:
                context.maximum_version = max_version
            self.server.socket = context.wrap_socket(
                self.server.socket, server_side=True, do_handshake_on_connect=False
            )
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def named(self, operation):
        return [r for r in self.requests if operation in r["query"]]

    def stop(self):
        self.server.shutdown()
        self.server.server_close()


class ConnectProxy:
    """CONNECT proxy that sends every tunnel to one fixed port."""

    def __init__(self, target_port):
        self.target_port = target_port
        self.connect_requests = []
        self.tunnelled = b""
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(client,), daemon=True).start()

    def _handle(self, client):
        with client:
            request = client.recv(65536)
            self.connect_requests.append(request)
            if not request.startswith(b"CONNECT "):
                return
            with socket.create_connection(("127.0.0.1", self.target_port)) as target:
                client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                back = threading.Thread(target=self._pump, args=(target, client), daemon=True)
                back.start()
                self._pump(client, target, record=True)
                back.join(timeout=5)

    def _pump(self, source, sink, record=False):
        try:
            while True:
                data = source.recv(65536)
                if not data:
                    break
                if record:
                    self.tunnelled += data
                sink.sendall(data)
            sink.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def stop(self):
        self.sock.close()


def openssl(*args, cwd):
    subprocess.run(["openssl", *args], cwd=cwd, check=True, capture_output=True)


def issue_certificate(directory, name, san):
    (directory / f"{name}.ext").write_text(f"subjectAltName={san}\n")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name}",
            "-keyout", f"{name}.key", "-out", f"{name}.csr", cwd=directory)
    openssl("x509", "-req", "-in", f"{name}.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-days", "2", "-extfile", f"{name}.ext",
            "-out", f"{name}.pem", cwd=directory)
    return str(directory / f"{name}.pem"), str(directory / f"{name}.key")


@pytest.fixture(scope="module")
def certificates(tmp_path_factory):
    directory = tmp_path_factory.mktemp("certificates")
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
            "-subj", "/CN=test-ca", "-keyout", "ca.key", "-out", "ca.pem", cwd=directory)
    return {
        "ca": str(directory / "ca.pem"),
        "local": issue_certificate(directory, "local", "IP:127.0.0.1"),
        "manager": issue_certificate(directory, "manager", "DNS:manager.example.test"),
    }


@pytest.fixture
def servers():
    started = []

    def start(server):
        started.append(server)
        return server

    yield start
    for server in started:
        server.stop()


@pytest.fixture(autouse=True)
def no_proxy_environment(monkeypatch):
    for name in ("HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"):
        monkeypatch.delenv(name, raising=False)


def write_config(tmp_path, api_url, **properties):
    settings = {
        "name": "telemetryforge",
        "api_url": api_url,
        "api_token": REGISTRATION_TOKEN,
        "agent_name": "integration-test",
        "session_store_path": str(tmp_path / "session"),
        **properties,
    }
    config = {
        "service": {
            "flush": 1,
            "log_level": "info",
            "http_server": "on",
            "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}",
        },
        "customs": [settings],
        "pipeline": {
            "inputs": [{"name": "dummy"}],
            "outputs": [{"name": "null", "match": "*"}],
        },
    }
    path = tmp_path / "agent.yaml"
    # JSON is valid YAML
    path.write_text(json.dumps(config))
    return str(path)


def run_until_exit(config, timeout=30):
    """Run an agent that is expected to fail registration, return its log."""
    env = dict(os.environ, FLUENT_BIT_HTTP_MONITORING_PORT="0")
    result = subprocess.run(
        [FluentBitManager(config).binary_absolute_path, "-c", config],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout,
    )
    return result.stdout


def run_registered(config, condition):
    """Run a working agent until the condition holds, then stop it."""
    service = FluentBitTestService(config)
    try:
        service.start()
        service.wait_for_condition(condition, timeout=30, interval=0.2)
    finally:
        service.stop()


def test_https_url_starts_with_tls_handshake(tmp_path, servers):
    listener = servers(RawListener())

    run_until_exit(write_config(tmp_path, f"https://127.0.0.1:{listener.port}/graphql"))

    assert listener.received
    assert listener.received[0][0] == TLS_HANDSHAKE_RECORD
    assert REGISTRATION_TOKEN.encode() not in b"".join(listener.received)


def test_registers_over_verified_tls(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["local"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"], "metrics_interval": 1})

    run_registered(config, lambda: manager.named("addMetrics"))

    assert manager.named("createAgent")[0]["token"] == REGISTRATION_TOKEN
    assert manager.named("addMetrics")[0]["token"] == AGENT_TOKEN


def test_untrusted_certificate_is_rejected(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["local"]))

    log = run_until_exit(write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql"))

    assert manager.requests == []
    assert "failed to register agent" in log


def test_certificate_for_another_host_is_rejected(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["manager"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"]})

    log = run_until_exit(config)

    assert manager.requests == []
    assert "failed to register agent" in log


def test_vhost_sets_the_expected_certificate_name(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["manager"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"],
                             "tls.vhost": "manager.example.test"})

    run_registered(config, lambda: manager.named("createAgent"))


def test_verification_can_be_turned_off(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["manager"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.verify": "off"})

    run_registered(config, lambda: manager.named("createAgent"))


def test_min_version_is_applied(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["local"], max_version=ssl.TLSVersion.TLSv1_2))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"],
                             "tls.min_version": "TLSv1.3"})

    log = run_until_exit(config)

    assert manager.requests == []
    assert "failed to register agent" in log


def test_max_version_is_applied(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["local"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"],
                             "tls.max_version": "TLSv1.2"})

    run_registered(config, lambda: manager.named("createAgent"))

    assert manager.named("createAgent")[0]["tls_version"] == "TLSv1.2"


@pytest.mark.parametrize("setting", ["tls.min_version", "tls.max_version"])
def test_unknown_version_is_refused(tmp_path, servers, certificates, setting):
    manager = servers(MockManager(*certificates["local"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"], setting: "TLSv1.4"})

    log = run_until_exit(config)

    assert manager.requests == []
    assert f"invalid {setting} 'TLSv1.4'" in log


@pytest.mark.parametrize(
    "versions, message",
    [
        ({"tls.min_version": "TLSv1.3", "tls.max_version": "TLSv1.2"},
         "tls.min_version 'TLSv1.3' is newer than tls.max_version 'TLSv1.2'"),
        # Below the default minimum of TLSv1.1
        ({"tls.max_version": "TLSv1"},
         "tls.min_version 'TLSv1.1' is newer than tls.max_version 'TLSv1'"),
    ],
)
def test_empty_version_range_is_refused(tmp_path, servers, certificates, versions, message):
    manager = servers(MockManager(*certificates["local"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"], **versions})

    log = run_until_exit(config)

    assert manager.requests == []
    assert message in log


def test_ciphers_are_applied(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["local"]))
    config = write_config(tmp_path, f"https://127.0.0.1:{manager.port}/graphql",
                          **{"tls.ca_file": certificates["ca"],
                             "tls.max_version": "TLSv1.2",
                             "tls.ciphers": "ECDHE-RSA-AES128-GCM-SHA256"})

    run_registered(config, lambda: manager.named("createAgent"))

    assert manager.named("createAgent")[0]["cipher"] == "ECDHE-RSA-AES128-GCM-SHA256"


def test_https_through_proxy_uses_a_tunnel(tmp_path, servers, certificates):
    manager = servers(MockManager(*certificates["manager"]))
    proxy = servers(ConnectProxy(manager.port))
    config = write_config(tmp_path, "https://manager.example.test/graphql",
                          proxy=f"http://127.0.0.1:{proxy.port}",
                          **{"tls.ca_file": certificates["ca"]})

    run_registered(config, lambda: manager.named("createAgent"))

    assert proxy.connect_requests[0].startswith(b"CONNECT manager.example.test:443 ")
    assert REGISTRATION_TOKEN.encode() not in b"".join(proxy.connect_requests)
    assert proxy.tunnelled[0] == TLS_HANDSHAKE_RECORD
    assert REGISTRATION_TOKEN.encode() not in proxy.tunnelled


def test_proxy_option_wins_over_environment(tmp_path, servers, certificates, monkeypatch):
    manager = servers(MockManager(*certificates["manager"]))
    proxy = servers(ConnectProxy(manager.port))
    other = servers(RawListener())
    monkeypatch.setenv("HTTP_PROXY", f"http://127.0.0.1:{other.port}")
    # Keeps the health check of the test harness away from the proxy
    monkeypatch.setenv("NO_PROXY", "127.0.0.1")
    config = write_config(tmp_path, "https://manager.example.test/graphql",
                          proxy=f"http://127.0.0.1:{proxy.port}",
                          **{"tls.ca_file": certificates["ca"]})

    run_registered(config, lambda: manager.named("createAgent"))

    assert proxy.connect_requests[0].startswith(b"CONNECT manager.example.test:443 ")
    assert other.received == []


def test_refused_tunnel_does_not_expose_the_token(tmp_path, servers):
    proxy = servers(RawListener(replies=[b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"]))
    config = write_config(tmp_path, "https://manager.example.test/graphql",
                          proxy=f"http://127.0.0.1:{proxy.port}")

    log = run_until_exit(config)

    received = b"".join(proxy.received)
    assert received.startswith(b"CONNECT manager.example.test:443 ")
    assert REGISTRATION_TOKEN.encode() not in received
    assert "failed to register agent" in log


def test_http_through_proxy_names_the_destination(tmp_path, servers):
    # The mock manager plays the proxy: it records the request target it was given
    proxy = servers(MockManager())
    config = write_config(tmp_path, "http://manager.example.test:8081/graphql",
                          proxy=f"http://127.0.0.1:{proxy.port}")

    run_registered(config, lambda: proxy.named("createAgent"))

    assert proxy.named("createAgent")[0]["target"] == "http://manager.example.test:8081/graphql"


def test_version_is_sent_on_restart(tmp_path, servers):
    manager = servers(MockManager())
    config = write_config(tmp_path, f"http://127.0.0.1:{manager.port}/graphql")

    run_registered(config, lambda: manager.named("createAgent"))
    assert manager.named("updateAgent") == []

    run_registered(config, lambda: manager.named("updateAgent"))

    assert len(manager.named("createAgent")) == 1
    update = manager.named("updateAgent")[0]
    expected = "v" + ".".join(str(part) for part in fluent_bit_binary_version())
    assert update["token"] == AGENT_TOKEN
    assert update["variables"]["in"]["agentID"] == AGENT_ID
    assert update["variables"]["in"]["version"] == expected
    assert manager.named("createAgent")[0]["variables"]["input"]["version"] == expected
