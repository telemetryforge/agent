"""Outputs with workers must stop when the grace period ends, whatever the server does."""

import json
import signal
import socket
import threading
import time
from contextlib import contextmanager

import pytest
import requests
import yaml

from utils.test_service import FluentBitTestService

RECORD = {"log": "in flight"}


def connecting(port):
    """Count the connections to the port that the server did not answer yet."""
    syn_sent, remote = "02", f"0100007F:{port:04X}"
    with open("/proc/net/tcp", encoding="ascii") as sockets:
        return sum(line.split()[2:4] == [remote, syn_sent] for line in sockets)


@contextmanager
def stalled_server(mode):
    """Yield the port and an event that is set once the agent is waiting."""
    waiting = threading.Event()
    connections = []
    with socket.create_server(("127.0.0.1", 0), backlog=0) as server:
        port = server.getsockname()[1]
        if mode == "connect":
            # Fill the queue of the server, so that further connections hang.
            for _ in range(4):
                client = socket.socket()
                client.setblocking(False)
                client.connect_ex(("127.0.0.1", port))
                connections.append(client)
            time.sleep(0.5)
            stalled = connecting(port)
            assert stalled > 0, "the queue of the server is not full"
            waiting.is_set = lambda: connecting(port) > stalled
        else:
            def accept():
                try:
                    while True:
                        connection, _ = server.accept()
                        connections.append(connection)
                        connection.recv(65536)
                        waiting.set()
                except OSError:
                    pass
            threading.Thread(target=accept, daemon=True).start()
        try:
            yield port, waiting
        finally:
            server.close()
            for connection in connections:
                connection.close()


def make_service(tmp_path, port, service=None, **output):
    config = tmp_path / "shutdown.yaml"
    config.write_text(yaml.safe_dump({
        "service": {"flush": 0.2, "grace": 1, "http_server": True, "hot_reload": True,
                    "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}",
                    "storage.path": str(tmp_path / "storage"), **(service or {})},
        "pipeline": {
            "inputs": [{"name": "dummy", "tag": "test", "samples": 1,
                        "dummy": json.dumps(RECORD), "storage.type": "filesystem"}],
            "outputs": [{"name": "http", "match": "test", "host": "127.0.0.1",
                         "port": port, "format": "json", "workers": 2,
                         "net.connect_timeout": 60, **output}],
        },
    }))
    return FluentBitTestService(str(config))


def stop_in_flight(service, waiting):
    """Stop the agent while it waits for the server and return the seconds it took."""
    service.start()
    try:
        service.wait_for_condition(waiting.is_set, interval=0.1, description="request")
        time.sleep(1)
        start = time.monotonic()
        service.flb.send_signal(signal.SIGTERM)
        service.wait_for_condition(lambda: service.flb.process.poll() is not None,
                                   timeout=30, interval=0.1, description="agent exit")
        assert service.flb.process.returncode == 0
        return time.monotonic() - start
    finally:
        service.stop()


@pytest.mark.parametrize("mode, output", [
    ("reply", {}),
    ("connect", {}),
    ("handshake", {"tls": True, "tls.verify": False}),
], ids=["no_reply", "no_connection", "no_tls_handshake"])
def test_stalled_server_does_not_delay_the_shutdown(tmp_path, mode, output):
    with stalled_server(mode) as (port, waiting):
        assert stop_in_flight(make_service(tmp_path, port, **output), waiting) < 15


@contextmanager
def working_server():
    """Yield the port and a function that counts the records received."""
    received = []
    with socket.create_server(("127.0.0.1", 0)) as server:
        def accept():
            try:
                while True:
                    connection, _ = server.accept()
                    with connection:
                        data = b""
                        while b"in flight" not in data:
                            chunk = connection.recv(65536)
                            if not chunk:
                                break
                            data += chunk
                        if b"in flight" not in data:
                            continue
                        received.append(data)
                        connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            except OSError:
                pass
        threading.Thread(target=accept, daemon=True).start()
        yield server.getsockname()[1], lambda: b"".join(received).count(b"in flight")


def test_aborted_request_is_sent_again_after_a_restart(tmp_path):
    with stalled_server("reply") as (port, waiting):
        stop_in_flight(make_service(tmp_path, port), waiting)

    with working_server() as (port, count):
        service = make_service(tmp_path, port)
        service.start()
        try:
            # One record is new, the other was in flight when the agent stopped.
            service.wait_for_condition(lambda: count() >= 2, timeout=15, interval=0.1,
                                       description="both records")
        finally:
            service.stop()


def test_stalled_server_does_not_delay_a_hot_reload(tmp_path):
    # By default a reload waits for every delivery, whatever the grace period is.
    use_grace = {"hot_reload.ensure_thread_safety": False}
    with stalled_server("reply") as (port, waiting), working_server() as (new_port, count):
        service = make_service(tmp_path, port, use_grace)
        service.start()

        def reloaded():
            assert service.flb.process.poll() is None, "the agent exited"
            try:
                return service.flb.get_reload_status().get("hot_reload_count", 0) == 1
            except requests.RequestException:
                return False

        try:
            service.wait_for_condition(waiting.is_set, interval=0.1, description="request")
            time.sleep(1)
            make_service(tmp_path, new_port, use_grace)
            start = time.monotonic()
            service.flb.send_signal(signal.SIGHUP)
            service.wait_for_condition(reloaded, timeout=30, interval=0.1,
                                       description="hot reload")
            assert time.monotonic() - start < 15

            # The new config sends its own record and the one that was in flight.
            service.wait_for_condition(lambda: count() >= 2, timeout=15, interval=0.1,
                                       description="both records")
        finally:
            service.stop()
