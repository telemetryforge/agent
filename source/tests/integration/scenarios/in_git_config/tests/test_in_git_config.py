"""End-to-end checks for the downstream git_config plugins."""

import os
import subprocess
import threading
import time
from base64 import b64encode
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

import pytest
import requests
import yaml

from utils.fluent_bit_manager import FluentBitStartupError
from utils.test_service import FluentBitTestService

SERVICE = {"flush": 0.2, "grace": 1, "http_server": True, "hot_reload": True,
           "http_port": "${FLUENT_BIT_HTTP_MONITORING_PORT}"}


class GitRepository:
    def __init__(self, path):
        self.path = path
        path.mkdir()
        self._git("init", "-q")
        self._git("checkout", "-q", "-b", "main")

    def _git(self, *args):
        subprocess.run(
            ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
            cwd=self.path, check=True, capture_output=True,
        )

    def commit(self, *, filters=(), **messages):
        """Commit one config per name, which writes that message over and over."""
        for name, message in messages.items():
            (self.path / f"{name}.yaml").write_text(yaml.safe_dump({
                "service": SERVICE,
                "pipeline": {
                    "inputs": [{"name": "dummy", "rate": 5, "tag": "out",
                                "dummy": f'{{"msg":"{message}"}}'}],
                    "filters": list(filters),
                    "outputs": [{"name": "file", "match": "*", "format": "plain",
                                 "path": "${GIT_CONFIG_TEST_OUTPUT}"}],
                },
            }))
        self._git("add", ".")
        self._git("commit", "-q", "-m", "update")

    def branch(self, name):
        self._git("checkout", "-q", "-b", name)

    def head(self):
        return subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.path, check=True,
                              capture_output=True, text=True).stdout.strip()


@pytest.fixture
def repository(tmp_path):
    return GitRepository(tmp_path / "repo")


class Agent:
    """Runs the agent with git_config until the expected messages are written."""

    def __init__(self, tmp_path):
        self.tmp_path = tmp_path
        self.config_dir = tmp_path / "state"
        self.runs = 0

    @property
    def header(self):
        return (self.config_dir / "configs" / "header.yaml").read_text()

    def _service(self, repo, path, ref="main", rewrite=None, **options):
        self.runs += 1
        output = self.tmp_path / f"output-{self.runs}"
        output.mkdir()
        config = self.tmp_path / "startup.yaml"
        config.write_text(yaml.safe_dump({
            "service": SERVICE,
            "customs": [{"name": "git_config", "repo": str(repo), "ref": ref,
                         "path": f"{path}.yaml", "config_dir": str(self.config_dir),
                         "poll_interval": 1, **options}],
            "pipeline": {"inputs": [{"name": "dummy", "tag": "startup"}],
                         "outputs": [{"name": "null", "match": "*"}]},
        }, sort_keys=False))
        if rewrite:
            rewrite(config)
        return output, FluentBitTestService(
            str(config), extra_env={"GIT_CONFIG_TEST_OUTPUT": str(output)})

    def start_only(self, repo, path, check, **options):
        """Run the agent without expecting a config from the repository."""
        _, service = self._service(repo, path, **options)
        service.start()
        try:
            check(service)
        finally:
            service.stop()

    def run(self, expected, **options):
        return self.run_update(expected, **options)

    def run_update(self, *expected, repo, path, check=None, update=None, **options):
        """Wait for each message in turn. Call update after the first one."""
        output, service = self._service(repo, path, **options)

        def written():
            path = output / "out"
            return path.read_text() if path.exists() else ""

        service.start()
        try:
            for message in expected:
                service.wait_for_condition(lambda: f'"{message}"' in written(), timeout=30,
                                           interval=0.1, description=f"message {message}")
                if update:
                    update(service)
                    update = None
            if check:
                check(service)
        finally:
            service.stop()
        # Every other message comes from a config that should not have been loaded.
        assert set(written().splitlines()) <= {f'{{"msg":"{text}"}}' for text in expected} | {""}
        return Path(service.flb.log_file).read_text()


@pytest.fixture
def agent(tmp_path):
    return Agent(tmp_path)


def test_changed_path_loads_the_new_file(agent, repository):
    repository.commit(one="from one", two="from two")
    agent.run("from one", repo=repository.path, path="one")
    agent.run("from two", repo=repository.path, path="two")
    agent.run("from one", repo=repository.path, path="one")


def test_changed_ref_loads_the_new_branch(agent, repository):
    repository.commit(one="from main")
    repository.branch("next")
    repository.commit(one="from next")
    agent.run("from main", repo=repository.path, path="one")
    agent.run("from next", repo=repository.path, path="one", ref="next")


def test_changed_repo_loads_the_new_repository(agent, repository, tmp_path):
    repository.commit(one="from first")
    other = GitRepository(tmp_path / "other")
    other.commit(one="from second")
    agent.run("from first", repo=repository.path, path="one")
    agent.run("from second", repo=other.path, path="one")


def test_state_without_a_recorded_source_is_not_reused(agent, repository):
    """State written by versions that did not record where it came from."""
    repository.commit(one="from one", two="from two")
    agent.run("from one", repo=repository.path, path="one")
    (agent.config_dir / "configs" / "source").unlink(missing_ok=True)
    agent.run("from two", repo=repository.path, path="two")


def test_saved_config_is_used_while_the_repository_is_unavailable(agent, repository):
    repository.commit(one="from one")
    agent.run("from one", repo=repository.path, path="one")
    repository.path.rename(repository.path.with_name("moved"))
    log = agent.run("from one", repo=repository.path, path="one")
    assert "found existing git config to load on startup" in log


@pytest.mark.parametrize("item", ["- name: git_config", "-\n  name: git_config"],
                         ids=["same_line", "next_line"])
def test_customs_list_without_indentation_survives_the_reload(agent, repository, item):
    repository.commit(one="from one")

    def rewrite(config):
        text = config.read_text()
        assert "customs:\n- name: git_config" in text
        config.write_text(text.replace("- name: git_config", item))

    agent.run("from one", repo=repository.path, path="one", rewrite=rewrite)
    assert "poll_interval: 1" in agent.header


def test_changed_settings_survive_the_reload(agent, repository):
    repository.commit(one="from one")
    agent.run("from one", repo=repository.path, path="one")
    agent.run("from one", repo=repository.path, path="one", poll_interval=2)
    assert "poll_interval: 2" in agent.header


# Passes --dry-run, but the agent cannot start with it.
CANNOT_START = {"name": "parser", "match": "*", "key_name": "msg", "parser": "not_defined"}
# Refused before the running config is stopped.
REFUSED = {"name": "grep", "match": "*", "not_an_option": "value"}


def run_until_exit(agent, repository, **options):
    """Start the agent and wait for a config from the repository to stop it."""
    _, service = agent._service(repository.path, "one", **options)
    try:
        service.start()
        service.wait_for_condition(lambda: service.flb.process.poll() is not None,
                                   timeout=20, interval=0.1, description="the agent to exit")
    except FluentBitStartupError:
        pass  # It can exit before it is seen as started.
    finally:
        service.stop()


def test_previous_config_is_used_after_a_commit_that_cannot_start(agent, repository):
    repository.commit(one="working")
    agent.run("working", repo=repository.path, path="one")
    repository.commit(one="broken", filters=[CANNOT_START])
    run_until_exit(agent, repository)
    # The branch still has the broken commit, which must not be tried again.
    agent.run("working", repo=repository.path, path="one",
              check=lambda service: time.sleep(3))
    repository.commit(one="repaired")
    agent.run_update("working", "repaired", repo=repository.path, path="one")


def test_startup_config_is_used_after_a_first_commit_that_cannot_start(agent, repository):
    repository.commit(one="broken", filters=[CANNOT_START])
    run_until_exit(agent, repository)

    def still_running(service):
        time.sleep(3)
        assert service.flb.process.poll() is None

    agent.start_only(repository.path, "one", still_running)
    repository.commit(one="repaired")
    agent.run("repaired", repo=repository.path, path="one")


def test_next_commit_is_loaded_after_a_refused_one(agent, repository):
    repository.commit(one="working")

    def refuse_then_repair(service):
        repository.commit(one="broken", filters=[REFUSED])
        service.wait_for_condition(
            lambda: "Reloading is halted" in Path(service.flb.log_file).read_text(),
            timeout=20, interval=0.1, description="the commit to be refused")
        time.sleep(3)
        repository.commit(one="repaired")

    log = agent.run_update("working", "repaired", repo=repository.path, path="one",
                           update=refuse_then_repair)
    assert log.count("Reloading is halted") == 1


def test_working_config_is_kept_when_stopped_before_the_next_poll(agent, repository):
    repository.commit(one="working")
    agent.run("working", repo=repository.path, path="one", poll_interval=4)
    repository.path.rename(repository.path.with_name("moved"))
    agent.run("working", repo=repository.path, path="one")


# Longer than the agent is given to write the expected messages, so that only the
# fetch at startup can load a config from the repository.
NO_POLL = {"fetch_on_startup": True, "poll_interval": 600}


def test_startup_fetch_loads_the_config_before_the_first_poll(agent, repository):
    repository.commit(one="from one")
    log = agent.run("from one", repo=repository.path, path="one", **NO_POLL)
    assert "fetching the latest config at startup" in log


def test_startup_fetch_skips_an_out_of_date_saved_config(agent, repository):
    repository.commit(one="first")
    agent.run("first", repo=repository.path, path="one")
    repository.commit(one="second")
    # Nothing else may be written, so the saved config must not be loaded first.
    log = agent.run("second", repo=repository.path, path="one", **NO_POLL)
    assert "triggering startup reload with existing config" not in log


def test_startup_fetch_loads_an_up_to_date_saved_config(agent, repository):
    repository.commit(one="from one")
    agent.run("from one", repo=repository.path, path="one")
    log = agent.run("from one", repo=repository.path, path="one", **NO_POLL)
    assert "triggering startup reload with existing config" in log
    assert "new commit detected" not in log


def test_startup_fetch_uses_the_saved_config_while_the_repository_is_unavailable(
        agent, repository):
    repository.commit(one="from one")
    agent.run("from one", repo=repository.path, path="one")
    repository.path.rename(repository.path.with_name("moved"))
    log = agent.run("from one", repo=repository.path, path="one", **NO_POLL)
    assert "failed to get remote SHA" in log
    assert "using the saved config" in log


def test_startup_fetch_without_a_saved_config_keeps_the_startup_config(agent, tmp_path):
    def still_running(service):
        path = Path(service.flb.log_file)
        service.wait_for_condition(lambda: "failed to get remote SHA" in path.read_text(),
                                   timeout=10, interval=0.1, description="failed fetch")
        time.sleep(2)
        assert service.flb.process.poll() is None
        assert "triggering hot reload" not in path.read_text()

    agent.start_only(tmp_path / "missing", "one", still_running, **NO_POLL)


def test_startup_fetch_of_a_refused_commit_loads_the_saved_config(agent, repository):
    repository.commit(one="working")
    agent.run("working", repo=repository.path, path="one")
    repository.commit(one="broken", filters=[REFUSED])
    log = agent.run("working", repo=repository.path, path="one", **NO_POLL)
    assert log.count("Reloading is halted") == 1
    assert "loading the saved config instead" in log


def test_startup_fetch_skips_a_commit_that_cannot_start(agent, repository):
    repository.commit(one="working")
    agent.run("working", repo=repository.path, path="one")
    repository.commit(one="broken", filters=[CANNOT_START])
    run_until_exit(agent, repository, **NO_POLL)
    # The commit is fetched again, but must not stop the agent a second time.
    log = agent.run("working", repo=repository.path, path="one",
                    check=lambda service: time.sleep(3), **NO_POLL)
    assert "new commit detected" not in log


def test_startup_fetch_publishes_the_loaded_commit(agent, repository):
    """The info metric must not wait for the next poll after a reload."""
    repository.commit(one="from one")
    sha = repository.head()[:7]

    def scrape(service):
        url = f"http://127.0.0.1:{service.flb.http_monitoring_port}/api/v2/metrics/prometheus"
        service.wait_for_condition(
            lambda: f'sha="{sha}"' in requests.get(url, timeout=5).text,
            timeout=10, interval=0.2, description="git_config info metric")

    agent.run("from one", repo=repository.path, path="one", check=scrape, **NO_POLL)


class GitHttpServer(ThreadingHTTPServer):
    """Serves repositories over HTTP using the CGI program shipped with git."""

    daemon_threads = True

    def __init__(self, root, password=None):
        self.root = root
        self.password = password
        super().__init__(("127.0.0.1", 0), self.Handler)

    def __enter__(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.shutdown()
        self.server_close()

    class Handler(BaseHTTPRequestHandler):
        def handle_git(self):
            expected = b64encode(f"user:{self.server.password}".encode()).decode()
            if self.server.password and self.headers.get("Authorization") != f"Basic {expected}":
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="git"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            url = urlsplit(self.path)
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            result = subprocess.run(
                ["git", "-c", "safe.directory=*", "http-backend"], input=body,
                capture_output=True, check=True,
                env={**os.environ, "GIT_PROJECT_ROOT": str(self.server.root),
                     "GIT_HTTP_EXPORT_ALL": "1", "PATH_INFO": url.path,
                     "QUERY_STRING": url.query, "REQUEST_METHOD": self.command,
                     "CONTENT_TYPE": self.headers.get("Content-Type", ""),
                     "CONTENT_LENGTH": str(len(body))},
            )
            headers, _, content = result.stdout.partition(b"\r\n\r\n")
            headers = dict(line.split(": ", 1) for line in headers.decode().split("\r\n"))
            self.send_response(int(headers.pop("Status", "200 OK").split()[0]))
            for name, value in headers.items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content)

        do_GET = do_POST = handle_git

        def log_message(self, *_):
            pass


def test_credentials_are_not_exposed(agent, repository, tmp_path):
    repository.commit(one="from one")
    metrics = []

    def scrape(service):
        url = f"http://127.0.0.1:{service.flb.http_monitoring_port}/api/v2/metrics/prometheus"
        metrics.append(service.wait_for_condition(
            lambda: (text := requests.get(url, timeout=5).text)
            and "fluentbit_git_config_info{" in text and text,
            description="git_config metrics"))

    with GitHttpServer(tmp_path) as server:
        host = f"127.0.0.1:{server.server_port}/repo/.git"
        log = agent.run("from one", repo=f"http://user:s3cr3t@{host}", path="one",
                        check=scrape)
    source = (agent.config_dir / "configs" / "source").read_text()
    for text in (metrics[0], log, source):
        assert host in text
        assert "s3cr3t" not in text


def test_rotated_credentials_are_used_for_the_next_commit(agent, repository, tmp_path):
    repository.commit(one="first")
    with GitHttpServer(tmp_path, password="old") as server:
        url = f"http://user:{{}}@127.0.0.1:{server.server_port}/repo/.git"
        agent.run("first", repo=url.format("old"), path="one")
        server.password = "new"
        log = agent.run("first", repo=url.format("new"), path="one")
        # Only the credentials changed, so the saved config is still valid.
        assert "found existing git config to load on startup" in log
        (agent.config_dir / "configs" / "cur.ref").unlink()
        repository.commit(one="second")
        agent.run("second", repo=url.format("new"), path="one")


def test_password_containing_an_at_sign_is_masked(agent, repository):
    # libgit2 rejects this URL, but the whole password must be masked in the log.
    repository.commit(one="from one")
    agent.run("from one", repo=repository.path, path="one")
    logs = []

    def wait_for_poll(service):
        path = Path(service.flb.log_file)
        logs.append(service.wait_for_condition(
            lambda: "failed to get remote SHA" in path.read_text() and path.read_text(),
            description="failed poll"))

    agent.start_only("http://user:s3cr3t@token@127.0.0.1:1/repo", "one", wait_for_poll)
    assert "@127.0.0.1:1/repo" in logs[0]
    assert "s3cr3t" not in logs[0]
    assert "token@" not in logs[0]
