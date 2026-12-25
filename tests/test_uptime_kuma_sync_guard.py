#!/usr/bin/env python3
# /// script
# dependencies = ["pyyaml"]
# ///
"""Regression suite for the guards in `uptime-kuma/sync.py`.

On 2026-08-01 a deleted 1Password item broke `op run` wholesale; a later bare
`sync.py` invocation (no `op run` wrapper) substituted every `${VAR}` in
monitors.yaml with an empty string and wrote it straight into live monitors —
three URLs became `http://:PORT/...`, three bearer tokens went empty, six
monitors went down for ~17h. `load_config()`'s unresolved-name collection plus
`main()`'s abort-before-mutation gate (exit `EXIT_UNRESOLVED_ENV` = 2) is the
only thing standing between a bare invocation and a repeat. This suite pins
the properties that guard depends on.

Safety model — this suite NEVER reaches a real Uptime Kuma server:
`uptime_kuma_api` (the real package) is not installed in this interpreter, so
a fake module is injected into `sys.modules` *before* `sync.py` is imported.
The fake `UptimeKumaApi` opens no socket; every call it makes (login,
get_notifications, get_monitors, add_monitor, edit_monitor, delete_monitor,
disconnect) is only ever recorded to an in-memory call log. Tests that expect
the guard to abort assert the call log is empty for the API-touching methods
— a runtime tripwire, not code inspection. All config fixtures are temp YAML
files; the real `monitors.yaml` is only ever opened read-only, for the
non-env-literal grep in group 8.

Group 9 pins the second guard: `settings.notifications` declares the complete
provider set, and sync aborts (exit `EXIT_NOTIFICATIONS_DRIFT` = 3) before any
mutation when the live set differs — sync attaches every live provider to
every leaf, so one added in the UI doubles every alert and one deleted mutes
them, both silently.

Groups 10-12 pin the login retry policy: only a transient Socket.IO transport
failure is retried — a rejected login (`UptimeKumaException`) is surfaced at
once so a typo'd password cannot lock the account — and `--timeout` reaches the
client constructor.

Groups 13-14 pin the repeatable `--extra-config` (ordered merge into one group
list, an unresolved var in a later file aborts before any mutation).

Run (`uptime-kuma/.venv` only exists on the homelab server, since sync.py is
documented to run there; the PEP 723 header above declares pyyaml, so uv
builds a throwaway env):

    uv run tests/test_uptime_kuma_sync_guard.py      # = make test

Exit status is 0 only when every case matches.
"""

import importlib.util
import io
import os
import re
import sys
import tempfile
import types
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SYNC_PATH = REPO_ROOT / "uptime-kuma" / "sync.py"
MAIN_MONITORS_YAML = REPO_ROOT / "uptime-kuma" / "monitors.yaml"
PRIVATE_MONITORS_YAML = (
    REPO_ROOT.parent / "homelab-private" / "uptime-kuma" / "monitors.yaml"
)


# =============================================================================
# Fake uptime_kuma_api — no socket, ever. Injected into sys.modules before
# sync.py is imported, so `from uptime_kuma_api import UptimeKumaApi,
# MonitorType` binds to this instead of touching pip/network.
# =============================================================================

FAKE_KUMA_STATE = {
    "calls": [],
    "login_fail": False,
    "login_transient": 0,
    "notifications": [],
    "timeouts": [],
    "added": [],
    "monitors": [],
    "edited": [],
    "write_fail": False,
}

# Calls sync.py only makes once it is actually mutating/reading live monitor
# state (inside sync_monitors()) — never on the
# guard-abort path. "login"/"disconnect"/"__init__" are excluded: main()
# calls those unconditionally, before the guard even runs.
API_TOUCHING_METHODS = {
    "get_notifications",
    "get_monitors",
    "add_monitor",
    "edit_monitor",
    "delete_monitor",
}


def reset_fake_kuma():
    FAKE_KUMA_STATE["calls"] = []
    FAKE_KUMA_STATE["login_fail"] = False
    FAKE_KUMA_STATE["login_transient"] = 0
    FAKE_KUMA_STATE["notifications"] = []
    FAKE_KUMA_STATE["timeouts"] = []
    FAKE_KUMA_STATE["added"] = []
    FAKE_KUMA_STATE["monitors"] = []
    FAKE_KUMA_STATE["edited"] = []
    FAKE_KUMA_STATE["write_fail"] = False


def api_touching_calls():
    return [c for c in FAKE_KUMA_STATE["calls"] if c[0] in API_TOUCHING_METHODS]


class FakeUptimeKumaException(Exception):
    """Stand-in for `uptime_kuma_api.UptimeKumaException` — what a rejected
    login raises. sync.py never retries it."""


class FakeSocketIOError(Exception):
    pass


class FakeSocketIOConnectionError(FakeSocketIOError):
    pass


class FakeSocketIOTimeoutError(FakeSocketIOError):
    pass


class FakeMonitorType:
    HTTP = "http"
    KEYWORD = "keyword"
    DOCKER = "docker"
    PUSH = "push"
    MYSQL = "mysql"
    GROUP = "group"
    PING = "ping"
    PORT = "port"
    DNS = "dns"
    SQLSERVER = "sqlserver"
    POSTGRES = "postgres"
    MONGODB = "mongodb"
    REDIS = "redis"


class FakeUptimeKumaApi:
    """Records every call; opens no socket; never reaches a real server."""

    def __init__(self, url, timeout=10, **kwargs):
        FAKE_KUMA_STATE["calls"].append(("__init__", url))
        # Recorded so a test can prove --timeout reaches the client constructor.
        FAKE_KUMA_STATE["timeouts"].append(timeout)
        self.timeout = timeout
        self._monitor_cache = []

    def login(self, username, password):
        FAKE_KUMA_STATE["calls"].append(("login", username))
        # A leading run of transient socketio timeouts, then success — mirrors a
        # slow-broker login ack (the 2026-10-13 failure) that a retry recovers.
        if FAKE_KUMA_STATE["login_transient"] > 0:
            FAKE_KUMA_STATE["login_transient"] -= 1
            raise FakeSocketIOTimeoutError()
        # A rejected login: UptimeKumaException, which sync.py must NOT retry.
        if FAKE_KUMA_STATE["login_fail"]:
            raise FakeUptimeKumaException("fake login rejection (simulated, no real network)")
        # Like the library: the list is read at login, then only a getMonitorList refreshes it.
        self._monitor_cache = list(FAKE_KUMA_STATE["monitors"])

    def disconnect(self):
        FAKE_KUMA_STATE["calls"].append(("disconnect",))

    def get_notifications(self):
        FAKE_KUMA_STATE["calls"].append(("get_notifications",))
        return list(FAKE_KUMA_STATE["notifications"])

    def add_notification(self, **kwargs):
        FAKE_KUMA_STATE["calls"].append(("add_notification", kwargs.get("name")))
        FAKE_KUMA_STATE["notifications"].append({"id": 50, "name": kwargs["name"], "config": "{}"})
        return {"id": 50}

    def edit_notification(self, id_, **kwargs):
        FAKE_KUMA_STATE["calls"].append(("edit_notification", id_))
        return {"id": id_}

    def get_monitors(self):
        FAKE_KUMA_STATE["calls"].append(("get_monitors",))
        return list(self._monitor_cache)

    def _call(self, event, data=None):
        FAKE_KUMA_STATE["calls"].append(("_call", event))
        if event == "getMonitorList":
            self._monitor_cache = list(FAKE_KUMA_STATE["monitors"])
        return {"ok": True}

    def add_monitor(self, **kwargs):
        FAKE_KUMA_STATE["calls"].append(("add_monitor", kwargs.get("name")))
        if FAKE_KUMA_STATE["write_fail"]:
            raise FakeUptimeKumaException("fake add_monitor failure")
        # Full params, so a test can assert what build_monitor_params produced.
        FAKE_KUMA_STATE["added"].append(kwargs)
        return {"monitorID": 999}

    def edit_monitor(self, monitor_id, **kwargs):
        FAKE_KUMA_STATE["calls"].append(("edit_monitor", monitor_id))
        if FAKE_KUMA_STATE["write_fail"]:
            raise FakeUptimeKumaException("fake edit_monitor failure")
        FAKE_KUMA_STATE["edited"].append((monitor_id, kwargs))
        return True

    def pause_monitor(self, monitor_id):
        FAKE_KUMA_STATE["calls"].append(("pause_monitor", monitor_id))
        return True

    def resume_monitor(self, monitor_id):
        FAKE_KUMA_STATE["calls"].append(("resume_monitor", monitor_id))
        return True

    def delete_monitor(self, monitor_id):
        FAKE_KUMA_STATE["calls"].append(("delete_monitor", monitor_id))
        return True


def _install_fake_uptime_kuma_api():
    fake_mod = types.ModuleType("uptime_kuma_api")
    fake_mod.UptimeKumaApi = FakeUptimeKumaApi
    fake_mod.MonitorType = FakeMonitorType
    fake_mod.UptimeKumaException = FakeUptimeKumaException
    sys.modules["uptime_kuma_api"] = fake_mod


def _install_fake_socketio():
    """`sync.py` names the transient-transport classes from `socketio.exceptions`;
    the real python-socketio is absent here (same safety model as the fake
    uptime_kuma_api), so provide a module-shaped stand-in for them."""
    exceptions_mod = types.ModuleType("socketio.exceptions")
    exceptions_mod.SocketIOError = FakeSocketIOError
    exceptions_mod.ConnectionError = FakeSocketIOConnectionError
    exceptions_mod.TimeoutError = FakeSocketIOTimeoutError
    socketio_mod = types.ModuleType("socketio")
    socketio_mod.exceptions = exceptions_mod
    sys.modules["socketio"] = socketio_mod
    sys.modules["socketio.exceptions"] = exceptions_mod


_install_fake_socketio()
_install_fake_uptime_kuma_api()

_spec = importlib.util.spec_from_file_location("uk_sync_under_test", SYNC_PATH)
sync = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sync)  # module-level `from uptime_kuma_api import ...`
# resolves against the fake installed above — `if __name__ == "__main__"` does
# not fire here, so main() only ever runs when this suite calls it.


# =============================================================================
# Harness — scoped env + captured main() invocation.
# =============================================================================


@contextmanager
def scoped_env(set_vars=None, unset_vars=None, password="test-password"):
    """Save/restore exactly the env keys this invocation touches."""
    set_vars = dict(set_vars or {})
    unset_vars = list(unset_vars or [])
    if password is None:
        unset_vars.append("UPTIME_KUMA_PASSWORD")
    else:
        set_vars["UPTIME_KUMA_PASSWORD"] = password

    keys = set(set_vars) | set(unset_vars)
    saved = {k: os.environ.get(k) for k in keys}
    try:
        for k in unset_vars:
            os.environ.pop(k, None)
        for k, v in set_vars.items():
            os.environ[k] = v
        yield
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def run_main(argv, *, set_vars=None, unset_vars=None, password="test-password",
             login_fail=False, login_transient=0, notifications=None, monitors=None,
             write_fail=False):
    """Run sync.main() in-process against the fake API, capturing everything."""
    reset_fake_kuma()
    FAKE_KUMA_STATE["login_fail"] = login_fail
    FAKE_KUMA_STATE["login_transient"] = login_transient
    FAKE_KUMA_STATE["notifications"] = list(notifications or [])
    FAKE_KUMA_STATE["monitors"] = list(monitors or [])
    FAKE_KUMA_STATE["write_fail"] = write_fail
    old_argv = sys.argv
    stdout_buf, stderr_buf = io.StringIO(), io.StringIO()
    exit_code = 0
    try:
        with scoped_env(set_vars=set_vars, unset_vars=unset_vars, password=password):
            sys.argv = ["sync.py"] + argv
            try:
                with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
                    sync.main()
            except SystemExit as e:
                exit_code = e.code if isinstance(e.code, int) else (1 if e.code else 0)
    finally:
        sys.argv = old_argv
    return exit_code, stdout_buf.getvalue(), stderr_buf.getvalue()


def write_yaml(tmpdir: Path, name: str, content: str) -> str:
    path = tmpdir / name
    path.write_text(content)
    return str(path)


UNRESOLVED_FIXTURE = """\
settings:
  defaults: {{}}
groups:
  - name: TestGroup
    monitors:
      - name: test-monitor
        type: http
        url: http://${{{var}}}:8080/
"""

RESOLVED_FIXTURE = """\
settings:
  defaults:
    interval: 60
    timeout: 90
    maxretries: 3
    retry_interval: 60
    accepted_statuscodes:
      - 200-299
groups:
  - name: TestGroup
    interval: 200
    monitors:
      - name: test-monitor
        type: http
        url: ${var}
"""


# =============================================================================
# 1. Unset variable aborts: exit 2, name on stderr, API never touched.
# =============================================================================


def test_unset_variable_aborts():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          UNRESOLVED_FIXTURE.format(var="TEST_MISSING_VAR"))
        rc, out, err = run_main(["--config", cfg], unset_vars=["TEST_MISSING_VAR"])

        if rc != 2:
            failures.append(f"expected exit 2, got {rc} (stdout={out!r} stderr={err!r})")
        if "TEST_MISSING_VAR" not in err:
            failures.append(f"unresolved name not printed to stderr: {err!r}")
        touching = api_touching_calls()
        if touching:
            failures.append(f"API was touched despite the guard: {touching!r}")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 2. Set-to-empty aborts identically to unset.
# =============================================================================


def test_empty_variable_aborts_identically():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          UNRESOLVED_FIXTURE.format(var="TEST_EMPTY_VAR"))

        rc_unset, _, err_unset = run_main(
            ["--config", cfg], unset_vars=["TEST_EMPTY_VAR"])
        rc_empty, _, err_empty = run_main(
            ["--config", cfg], set_vars={"TEST_EMPTY_VAR": ""})

        if rc_unset != 2 or rc_empty != 2:
            failures.append(
                f"expected both to abort with exit 2, got unset={rc_unset} "
                f"empty={rc_empty}")
        if "TEST_EMPTY_VAR" not in err_unset or "TEST_EMPTY_VAR" not in err_empty:
            failures.append(
                f"unresolved name missing from stderr — unset={err_unset!r} "
                f"empty={err_empty!r}")
        touching = api_touching_calls()
        if touching:
            failures.append(f"API was touched despite the guard: {touching!r}")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 3. --dry-run aborts too — the pre-flight must not be more permissive than
#    a real run.
# =============================================================================


def test_dry_run_aborts_too():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          UNRESOLVED_FIXTURE.format(var="TEST_DRYRUN_MISSING"))
        rc, out, err = run_main(["--config", cfg, "--dry-run"],
                                 unset_vars=["TEST_DRYRUN_MISSING"])

        if rc != 2:
            failures.append(f"--dry-run did not abort: rc={rc} stdout={out!r} "
                             f"stderr={err!r}")
        if "TEST_DRYRUN_MISSING" not in err:
            failures.append(f"unresolved name not printed to stderr: {err!r}")
        touching = api_touching_calls()
        if touching:
            failures.append(
                f"--dry-run reached the API despite the guard: {touching!r}")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 4. A fully-resolved environment does NOT abort — the false-positive check.
# =============================================================================


def test_resolved_environment_does_not_abort():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          RESOLVED_FIXTURE.format(var="TEST_OK_URL"))
        rc, out, err = run_main(
            ["--config", cfg],
            set_vars={"TEST_OK_URL": "http://example.local:8080/health"})

        if rc == 2:
            failures.append(
                f"a fully-resolved config was blocked by the guard: "
                f"stdout={out!r} stderr={err!r}")
        elif rc != 0:
            failures.append(f"unexpected non-zero exit {rc} for a resolved "
                             f"config: stdout={out!r} stderr={err!r}")
        touching = {c[0] for c in api_touching_calls()}
        expected = {"get_notifications", "get_monitors", "add_monitor"}
        if not expected.issubset(touching):
            failures.append(
                f"expected sync to actually run and reach {expected}, only "
                f"reached {touching} — a false positive isn't the only way "
                f"this guard can regress")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 5. Collection spans BOTH config files — a guard checking only the first
#    file was the explicit design trap this pins against.
# =============================================================================


def test_collection_spans_both_config_files():
    failures = []
    passed = 0
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # Case A: main config clean, extra config carries the unresolved var.
        main_cfg = write_yaml(tmp, "main-a.yaml",
                               RESOLVED_FIXTURE.format(var="TEST_MAIN_OK"))
        extra_cfg = write_yaml(
            tmp, "extra-a.yaml",
            UNRESOLVED_FIXTURE.format(var="TEST_EXTRA_MISSING").replace(
                "TestGroup", "ExtraGroup"))
        rc, out, err = run_main(
            ["--config", main_cfg, "--extra-config", extra_cfg],
            set_vars={"TEST_MAIN_OK": "http://ok.local/"},
            unset_vars=["TEST_EXTRA_MISSING"])
        case_a_failures = []
        if rc != 2:
            case_a_failures.append(
                f"case A (clean main, dirty extra): expected exit 2, got {rc} "
                f"(stdout={out!r} stderr={err!r})")
        if "TEST_EXTRA_MISSING" not in err:
            case_a_failures.append(
                f"case A: extra-config's unresolved var missing from stderr: "
                f"{err!r} — a guard checking only the first file would miss this")
        if api_touching_calls():
            case_a_failures.append(f"case A: API touched: {api_touching_calls()!r}")
        failures.extend(case_a_failures)
        passed += 0 if case_a_failures else 1

        # Case B: main config carries the unresolved var, extra config clean.
        main_cfg2 = write_yaml(
            tmp, "main-b.yaml",
            UNRESOLVED_FIXTURE.format(var="TEST_MAIN_MISSING"))
        extra_cfg2 = write_yaml(
            tmp, "extra-b.yaml",
            RESOLVED_FIXTURE.format(var="TEST_EXTRA_OK").replace(
                "TestGroup", "ExtraGroup"))
        rc2, out2, err2 = run_main(
            ["--config", main_cfg2, "--extra-config", extra_cfg2],
            set_vars={"TEST_EXTRA_OK": "http://ok.local/"},
            unset_vars=["TEST_MAIN_MISSING"])
        case_b_failures = []
        if rc2 != 2:
            case_b_failures.append(
                f"case B (dirty main, clean extra): expected exit 2, got {rc2} "
                f"(stdout={out2!r} stderr={err2!r})")
        if "TEST_MAIN_MISSING" not in err2:
            case_b_failures.append(
                f"case B: main-config's unresolved var missing from stderr: "
                f"{err2!r}")
        if api_touching_calls():
            case_b_failures.append(f"case B: API touched: {api_touching_calls()!r}")
        failures.extend(case_b_failures)
        passed += 0 if case_b_failures else 1

    return 2, passed, failures


# =============================================================================
# 6. Orphan deletion runs only when every --require-config file loaded: a run
#    that lost a config would list its monitors as orphans and delete them.
# =============================================================================


def test_orphan_deletion_requires_loaded_configs():
    failures = []
    fixture = PLAIN_FIXTURE.format(mtype="http")
    live = [{"id": 5, "name": "TestGroup"}, {"id": 6, "name": "plain-mon"}, {"id": 42, "name": "gone-mon"}]
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", fixture)
        absent = str(Path(td) / "private.yaml")
        extra_cfg = write_yaml(Path(td), "extra.yaml", "settings:\n  defaults: {}\ngroups: []\n")
        cases = [
            ("no --require-config", ["--delete-orphans"], False),
            ("required file absent", ["--delete-orphans", "--require-config", absent], False),
            ("required extra config absent", ["--delete-orphans", "--extra-config", absent, "--require-config", absent], False),
            ("every required file loaded", ["--delete-orphans", "--require-config", cfg], True),
            ("existing extra config counts as loaded", ["--delete-orphans", "--extra-config", extra_cfg, "--require-config", extra_cfg, "--require-config", cfg], True),
        ]
        for label, extra, allowed in cases:
            rc, out, err = run_main(["--config", cfg] + extra, monitors=live)
            deleted = [c for c in FAKE_KUMA_STATE["calls"] if c[0] == "delete_monitor"]
            added = [c for c in FAKE_KUMA_STATE["calls"] if c[0] == "add_monitor"]
            if allowed:
                if rc != 0 or deleted != [("delete_monitor", 42)]:
                    failures.append(f"{label}: expected gone-mon deleted: rc={rc} deleted={deleted!r} err={err!r}")
            elif rc == 0 or deleted or added:
                failures.append(f"{label}: must refuse with nothing written: rc={rc} calls={FAKE_KUMA_STATE['calls']!r}")
    total = len(cases)
    return total, total - len(failures), failures


def test_monitor_added_after_login_is_found():
    """The library caches the list read at login. A monitor created after login
    must be found by the re-read before the add (getMonitorList refreshes it)."""
    failures = []
    fixture = PLAIN_FIXTURE.format(mtype="http")
    original_login = FakeUptimeKumaApi.login

    def login_then_add_elsewhere(self, username, password):
        original_login(self, username, password)
        FAKE_KUMA_STATE["monitors"].append({"id": 77, "name": "plain-mon"})

    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", fixture)
        FakeUptimeKumaApi.login = login_then_add_elsewhere
        try:
            rc, out, err = run_main(["--config", cfg])
        finally:
            FakeUptimeKumaApi.login = original_login
    if ("add_monitor", "plain-mon") in FAKE_KUMA_STATE["calls"]:
        failures.append(f"monitor created after login was added again: calls={FAKE_KUMA_STATE['calls']!r}")
    if rc != 1 or "already exists (id=77)" not in out:
        failures.append(f"a monitor created after login must be refused loudly: rc={rc} out={out!r}")
    return 2, 2 - len(failures), failures


# =============================================================================
# =============================================================================
# 7. Exit code 2 is distinct from the failure modes it must not be confused
#    with (missing password, Kuma login failure) — both are 1, not 2.
# =============================================================================


def test_exit_code_distinct_from_other_failures():
    failures = []

    rc_password, _, _ = run_main([], password=None)
    if rc_password == 2:
        failures.append(f"missing-password exit code collided with the guard's "
                         f"exit 2 (got {rc_password})")

    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          RESOLVED_FIXTURE.format(var="TEST_LOGIN_OK"))
        rc_login, _, _ = run_main(
            ["--config", cfg],
            set_vars={"TEST_LOGIN_OK": "http://ok.local/"}, login_fail=True)
        if rc_login == 2:
            failures.append(f"Kuma login failure exit code collided with the "
                             f"guard's exit 2 (got {rc_login})")

        rc_guard, _, _ = run_main(
            ["--config", write_yaml(Path(td), "unresolved.yaml",
                                     UNRESOLVED_FIXTURE.format(var="TEST_DISTINCT"))],
            unset_vars=["TEST_DISTINCT"])
        if rc_guard != 2:
            failures.append(f"guard's own exit code drifted off 2 (got {rc_guard})")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 8. Non-env ${...} literals — the substitution regex matches ANY ${...} in
#    the YAML, not just env refs. Pin current real-file behaviour (grep) and
#    document the trap with a synthetic literal.
# =============================================================================


IDENTIFIER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")


def _grep_var_refs(path: Path):
    if not path.exists():
        return None
    return re.findall(r"\$\{([^}]+)\}", path.read_text())


def test_real_configs_have_no_stray_literals():
    failures = []
    report = []

    for label, path in (
        ("uptime-kuma/monitors.yaml", MAIN_MONITORS_YAML),
        ("../homelab-private/uptime-kuma/monitors.yaml", PRIVATE_MONITORS_YAML),
    ):
        refs = _grep_var_refs(path)
        if refs is None:
            report.append(f"{label}: not found locally, skipped")
            continue
        stray = [r for r in refs if not IDENTIFIER_RE.match(r)]
        report.append(f"{label}: {len(refs)} ${{...}} refs, "
                       f"{len(set(refs))} unique, {len(stray)} non-env-shaped")
        if stray:
            failures.append(
                f"{label}: found ${{...}} literal(s) that are not valid env-var "
                f"names — these would abort the guard: {stray!r}")

    print("  [grep] " + " | ".join(report))

    total = 1
    return total, (total if not failures else 0), failures


def test_synthetic_non_env_literal_would_abort():
    """Documents the trap: a literal ${...} with non-identifier content (e.g.
    a stray description) is matched by the substitution regex exactly like a
    real env ref, and WOULD trip the guard. This is correct/expected —
    pinned here so it's a known behaviour, not a surprise."""
    failures = []
    with tempfile.TemporaryDirectory() as td:
        content = (
            "settings:\n  defaults: {}\ngroups:\n  - name: TestGroup\n"
            "    monitors:\n      - name: test-monitor\n        type: http\n"
            "        url: http://example.local/\n"
            "        headers:\n"
            "          X-Note: '${this is not an env var}'\n"
        )
        cfg = write_yaml(Path(td), "monitors.yaml", content)
        rc, out, err = run_main(["--config", cfg])

        if rc != 2:
            failures.append(
                f"a non-identifier ${{...}} literal did not abort as expected: "
                f"rc={rc} stdout={out!r} stderr={err!r}")
        if "this is not an env var" not in err:
            failures.append(f"the literal's raw content should be printed as "
                             f"the 'unresolved name': {err!r}")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 9. Declared notification set — live providers must equal
#    settings.notifications exactly, checked before any mutation.
# =============================================================================


NOTIFICATIONS_FIXTURE = """\
settings:
  defaults: {}
  notifications:
    - ntfy - Alerts
groups:
  - name: TestGroup
    monitors:
      - name: test-monitor
        type: http
        url: http://example.local/
"""

MUTATING_METHODS = {"add_monitor", "edit_monitor", "delete_monitor"}


def _mutating_calls():
    return [c for c in FAKE_KUMA_STATE["calls"] if c[0] in MUTATING_METHODS]


def test_notification_set_guard():
    failures = []
    passed = 0
    live_ntfy = {"id": 2, "name": "ntfy - Alerts"}
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", NOTIFICATIONS_FIXTURE)

        cases = [
            ("exact match proceeds", [live_ntfy], 0, True),
            ("extra live provider aborts", [live_ntfy, {"id": 3, "name": "Pushover"}], 3, False),
            ("missing live provider aborts", [], 3, False),
            ("renamed provider aborts", [{"id": 2, "name": "ntfy"}], 3, False),
        ]
        for label, live, want_rc, want_mutation in cases:
            rc, out, err = run_main(["--config", cfg], notifications=live)
            case_failures = []
            if rc != want_rc:
                case_failures.append(
                    f"{label}: expected exit {want_rc}, got {rc} "
                    f"(stdout={out!r} stderr={err!r})")
            mutated = bool(_mutating_calls())
            if mutated != want_mutation:
                case_failures.append(
                    f"{label}: mutation={mutated}, expected {want_mutation}: "
                    f"{_mutating_calls()!r}")
            if want_rc == 3 and "settings.notifications" not in err:
                case_failures.append(f"{label}: drift not named on stderr: {err!r}")
            failures.extend(case_failures)
            passed += 0 if case_failures else 1

        # --dry-run must not be more permissive than a real run.
        rc, out, err = run_main(["--config", cfg, "--dry-run"], notifications=[])
        if rc != 3:
            failures.append(f"--dry-run did not abort on drift: rc={rc} stderr={err!r}")
        else:
            passed += 1

    return len(cases) + 1, passed, failures


def test_provider_drift_aborts_before_writes():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", NTFY_FIXTURE)
        rc, out, err = run_main(["--config", cfg], set_vars={"TEST_NTFY_TOKEN": "t0ken"},
                                notifications=[{"id": 9, "name": "Pushover", "config": "{}"}])
        if rc != 3 or any(c[0] in ("add_notification", "edit_notification") for c in FAKE_KUMA_STATE["calls"]):
            failures.append(f"provider drift did not abort before a write: rc={rc} calls={FAKE_KUMA_STATE['calls']!r}")
    return 1, 1 - len(failures), failures


NTFY_FIXTURE = """\
settings:
  defaults: {}
  notifications:
    - ntfy - Alerts
  ntfy:
    - name: ntfy - Alerts
      url: http://ntfy:80
      topic: alerts
      token_env: TEST_NTFY_TOKEN
      priority: 4
groups:
  - name: TestGroup
    monitors:
      - name: test-monitor
        type: http
        url: http://example.local/
"""

NTFY_LIVE = {
    "id": 4, "name": "ntfy - Alerts", "isDefault": False,
    "ntfyserverurl": "http://ntfy:80", "ntfytopic": "alerts", "ntfyPriority": 4,
    "ntfyAuthenticationMethod": "accessToken", "ntfyaccesstoken": "t0ken",
}


def test_ntfy_provider_convergence():
    failures = []
    env = {"TEST_NTFY_TOKEN": "t0ken"}

    def writes():
        return [c for c in FAKE_KUMA_STATE["calls"] if c[0] in ("add_notification", "edit_notification")]

    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", NTFY_FIXTURE)

        # Absent: created (http:// accepted), guard counts it as live, token not echoed.
        rc, out, err = run_main(["--config", cfg], set_vars=env, notifications=[])
        if rc != 0 or ("add_notification", "ntfy - Alerts") not in FAKE_KUMA_STATE["calls"]:
            failures.append(f"missing ntfy provider not created: rc={rc} err={err!r}")
        if "t0ken" in out + err:
            failures.append("token leaked to output")

        # Dry-run: guard passes on the would-be-created provider, nothing written.
        rc, out, err = run_main(["--config", cfg, "--dry-run"], set_vars=env, notifications=[])
        if rc != 0 or writes():
            failures.append(f"dry-run aborted or wrote: rc={rc} err={err!r}")

        # Converged: no write.
        rc, out, err = run_main(["--config", cfg], set_vars=env, notifications=[dict(NTFY_LIVE)])
        if rc != 0 or writes():
            failures.append(f"converged provider was written: rc={rc} calls={writes()!r}")

        # Drift on any of topic/url/priority/token: update.
        for field, value in (("ntfytopic", "other"), ("ntfyserverurl", "http://x:80"),
                             ("ntfyPriority", 3), ("ntfyaccesstoken", "old")):
            rc, out, err = run_main(["--config", cfg], set_vars=env,
                                    notifications=[{**NTFY_LIVE, field: value}])
            if ("edit_notification", 4) not in FAKE_KUMA_STATE["calls"]:
                failures.append(f"{field} drift not updated")

        # Invalid config or unset token aborts with rc 2 before any write.
        broken = {
            "missing topic": NTFY_FIXTURE.replace("      topic: alerts\n", ""),
            "bad priority": NTFY_FIXTURE.replace("priority: 4", "priority: 9"),
        }
        for label, text in broken.items():
            bad = write_yaml(Path(td), "bad.yaml", text)
            rc, out, err = run_main(["--config", bad], set_vars=env, notifications=[])
            if rc != 2 or "t0ken" in out + err or writes() or _mutating_calls():
                failures.append(f"{label}: not refused cleanly: rc={rc}")
        rc, out, err = run_main(["--config", cfg], unset_vars=["TEST_NTFY_TOKEN"], notifications=[])
        if rc != 2 or writes() or _mutating_calls():
            failures.append(f"unset token env did not abort before any write: rc={rc}")
    return 10, 10 - len(failures), failures


def test_real_config_declares_notifications():
    """The real monitors.yaml must carry the block — a guard that only runs
    when declared is no guard if the declaration goes missing."""
    failures = []
    import yaml
    with open(MAIN_MONITORS_YAML) as f:
        declared = yaml.safe_load(f).get("settings", {}).get("notifications")
    if not declared:
        failures.append("uptime-kuma/monitors.yaml has no settings.notifications")
    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 10-12. Login retry policy: only transient transport failures are retried; a
#    rejected login (UptimeKumaException) is surfaced at once, and --timeout
#    reaches the client. The exact exception classes live in
#    `sync.RETRYABLE_LOGIN_ERRORS`.
# =============================================================================


def test_timeout_flag_reaches_client():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          RESOLVED_FIXTURE.format(var="TEST_TIMEOUT_OK"))
        rc, out, err = run_main(
            ["--config", cfg, "--timeout", "12.5"],
            set_vars={"TEST_TIMEOUT_OK": "http://ok.local/"})

        if rc != 0:
            failures.append(f"run failed: rc={rc} stdout={out!r} stderr={err!r}")
        if FAKE_KUMA_STATE["timeouts"] != [12.5]:
            failures.append(f"--timeout did not reach the client constructor: "
                             f"saw {FAKE_KUMA_STATE['timeouts']!r}")

    total = 1
    return total, (total if not failures else 0), failures


def test_auth_failure_is_not_retried():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml",
                          RESOLVED_FIXTURE.format(var="TEST_AUTH_OK"))
        rc, out, err = run_main(
            ["--config", cfg],
            set_vars={"TEST_AUTH_OK": "http://ok.local/"}, login_fail=True)

        logins = [c for c in FAKE_KUMA_STATE["calls"] if c[0] == "login"]
        if len(logins) != 1:
            failures.append(f"a rejected login must not be retried — expected 1 "
                             f"login call, got {len(logins)}: {FAKE_KUMA_STATE['calls']!r}")
        if rc == 0:
            failures.append(f"a rejected login should fail the run: rc={rc}")
        if "Error:" not in err:
            failures.append(f"the failure was not reported on stderr: {err!r}")

    total = 1
    return total, (total if not failures else 0), failures


def test_transient_login_timeout_is_retried():
    failures = []
    saved_backoff = sync.LOGIN_BACKOFF_SECONDS
    sync.LOGIN_BACKOFF_SECONDS = 0  # do not sleep ~2 s for real
    try:
        with tempfile.TemporaryDirectory() as td:
            cfg = write_yaml(Path(td), "monitors.yaml",
                              RESOLVED_FIXTURE.format(var="TEST_RETRY_OK"))
            rc, out, err = run_main(
                ["--config", cfg],
                set_vars={"TEST_RETRY_OK": "http://ok.local/"}, login_transient=1)

            if rc != 0:
                failures.append(f"a single transient login timeout should recover: "
                                 f"rc={rc} stdout={out!r} stderr={err!r}")
            logins = [c for c in FAKE_KUMA_STATE["calls"] if c[0] == "login"]
            if len(logins) != 2:
                failures.append(f"expected the timeout to be retried exactly once "
                                 f"(2 logins), got {len(logins)}: "
                                 f"{FAKE_KUMA_STATE['calls']!r}")
            if "attempt 1/3 failed" not in err:
                failures.append(f"the retried attempt was not reported: {err!r}")
    finally:
        sync.LOGIN_BACKOFF_SECONDS = saved_backoff

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================
# 13-14. Repeatable --extra-config.
# =============================================================================


def _fragment(group, monitor, extra_lines=""):
    return (
        "groups:\n"
        f"  - name: {group}\n"
        "    monitors:\n"
        f"      - name: {monitor}\n"
        "        type: http\n"
        f"        url: {extra_lines or 'http://example.local/'}\n"
    )


def test_two_extra_configs_merge_in_order():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        main_cfg = write_yaml(tmp, "main.yaml", _fragment("TestGroup", "main-mon"))
        extra1 = write_yaml(tmp, "extra1.yaml", _fragment("TestGroup", "e1-mon")
                            + "  - name: G2\n    monitors:\n      - name: e1-g2-mon\n"
                              "        type: http\n        url: http://example.local/\n")
        extra2 = write_yaml(tmp, "extra2.yaml", _fragment("G2", "e2-g2-mon")
                            + "  - name: TestGroup\n    monitors:\n      - name: e2-mon\n"
                              "        type: http\n        url: http://example.local/\n")
        missing = str(tmp / "absent.yaml")

        rc, out, err = run_main(
            ["--config", main_cfg, "--extra-config", extra1,
             "--extra-config", missing, "--extra-config", extra2])
        added = [c[1] for c in FAKE_KUMA_STATE["calls"] if c[0] == "add_monitor"]
        expected = ["TestGroup", "main-mon", "e1-mon", "e2-mon",
                    "G2", "e1-g2-mon", "e2-g2-mon"]
        if rc != 0:
            failures.append(f"merge run failed: rc={rc} stderr={err!r}")
        if added != expected:
            failures.append(f"merged group list wrong: expected {expected!r}, got {added!r}")
        if missing in out or out.count("Merged extra config") != 2:
            failures.append(f"a missing extra file must be skipped silently: {out!r}")

    total = 1
    return total, (total if not failures else 0), failures


def test_unresolved_var_in_second_extra_config_aborts():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        main_cfg = write_yaml(tmp, "main.yaml", _fragment("TestGroup", "main-mon"))
        extra1 = write_yaml(tmp, "extra1.yaml", _fragment("TestGroup", "e1-mon"))
        extra2 = write_yaml(
            tmp, "extra2.yaml",
            _fragment("G2", "e2-mon", extra_lines="https://${TEST_SECOND_MISSING}:8795/h/x"))

        rc, out, err = run_main(
            ["--config", main_cfg, "--extra-config", extra1, "--extra-config", extra2],
            unset_vars=["TEST_SECOND_MISSING"])
        if rc != 2:
            failures.append(f"expected exit 2, got {rc} (stdout={out!r} stderr={err!r})")
        if "TEST_SECOND_MISSING" not in err:
            failures.append(f"second extra config's unresolved var not named: {err!r}")
        if api_touching_calls():
            failures.append(f"API touched despite the guard: {api_touching_calls()!r}")

    total = 1
    return total, (total if not failures else 0), failures


# =============================================================================

# =============================================================================
# 15. Alert routing: the factory door only, except the watchers. A leaf carries
#    every provider but the direct ones; a watcher carries all; a group none.
#    A watcher that matches no monitor aborts (exit 4) before any mutation, and
#    the watcher table in docs/ntfy.md equals settings.watchers in the real config.
# =============================================================================

ROUTES_FIXTURE = """\
settings:
  defaults: {{}}
  notifications:
    - ntfy - Alerts
    - Door
  direct_notifications:
    - ntfy - Alerts
  watchers:
    - {watcher}
groups:
  - name: TestGroup
    monitors:
      - name: routed-mon
        type: http
        url: http://example.local/
      - name: watcher-mon
        type: http
        url: http://example.local/
"""

ROUTES_LIVE = [{"id": 2, "name": "ntfy - Alerts"}, {"id": 3, "name": "Door"}]


def test_alert_routing():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", ROUTES_FIXTURE.format(watcher="watcher-mon"))
        rc, out, err = run_main(["--config", cfg], notifications=ROUTES_LIVE)
        by_name = {a["name"]: a["notificationIDList"] for a in FAKE_KUMA_STATE["added"]}
        expected = {"TestGroup": [], "routed-mon": [3], "watcher-mon": [2, 3]}
        if rc != 0 or by_name != expected:
            failures.append(f"routing wrong: rc={rc} expected={expected!r} got={by_name!r} err={err!r}")

        bad = write_yaml(Path(td), "bad.yaml", ROUTES_FIXTURE.format(watcher="typo-mon"))
        rc, out, err = run_main(["--config", bad], notifications=ROUTES_LIVE)
        if rc != 4 or any(c[0] in ("add_monitor", "edit_monitor", "add_notification") for c in FAKE_KUMA_STATE["calls"]):
            failures.append(f"unknown watcher did not abort before mutation: rc={rc} err={err!r}")
        rc, out, err = run_main(["--config", bad, "--dry-run"], notifications=ROUTES_LIVE)
        if rc != 4:
            failures.append(f"--dry-run did not abort on an unknown watcher: rc={rc}")

        lone = write_yaml(Path(td), "lone.yaml", ROUTES_FIXTURE.replace("  watchers:\n    - {watcher}\n", "").format())
        rc, out, err = run_main(["--config", lone], notifications=ROUTES_LIVE)
        if rc != 4:
            failures.append(f"direct_notifications without watchers did not abort: rc={rc}")


        # An existing DB monitor skips the update but its routing still converges,
        # through an edit that carries nothing but the provider list.
        db_cfg = write_yaml(Path(td), "db.yaml", ROUTES_FIXTURE.format(watcher="watcher-mon").replace(
            "      - name: routed-mon\n        type: http\n        url: http://example.local/\n",
            "      - name: routed-mon - MySQL\n        type: mysql\n"))
        live_db = [{"id": 7, "name": "routed-mon - MySQL", "notificationIDList": [2, 3]}]
        rc, out, err = run_main(["--config", db_cfg, "--dry-run"], notifications=ROUTES_LIVE, monitors=live_db)
        if rc != 0 or FAKE_KUMA_STATE["edited"] or "[NOTIFY-DRIFT] routed-mon - MySQL" not in out:
            failures.append(f"dry-run must show DB routing drift and not edit: rc={rc} out={out!r}")
        rc, out, err = run_main(["--config", db_cfg], notifications=ROUTES_LIVE, monitors=live_db)
        if rc != 0 or FAKE_KUMA_STATE["edited"] != [(7, {"notificationIDList": [3]})]:
            failures.append(f"DB monitor routing not converged by a notifications-only edit: edited={FAKE_KUMA_STATE['edited']!r}")

    return 5, 5 - len(failures), failures


# =============================================================================
# 16. Sync fidelity: an unmapped type raises instead of becoming HTTP, a failed
#    write makes the exit code non-zero (after finishing the rest), and a
#    converged monitor is not edited.
# =============================================================================

PLAIN_FIXTURE = """\
settings:
  defaults: {{}}
groups:
  - name: TestGroup
    monitors:
      - name: plain-mon
        type: {mtype}
        url: http://example.local/
"""


def test_sync_fidelity():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        bad = write_yaml(Path(td), "bad.yaml", PLAIN_FIXTURE.format(mtype="kafka"))
        rc, out, err = run_main(["--config", bad])
        if rc == 0 or "plain-mon" not in err or "kafka" not in err or FAKE_KUMA_STATE["added"]:
            failures.append(f"unknown type must abort naming monitor and type, nothing created: rc={rc} err={err!r}")
        try:
            sync.get_monitor_type("nope", "m1")
            failures.append("get_monitor_type accepted an unknown type")
        except ValueError as e:
            if "m1" not in str(e) or "nope" not in str(e):
                failures.append(f"ValueError lacks monitor/type: {e}")
        for t in ("postgres", "mongodb", "redis", "mssql"):
            try:
                sync.get_monitor_type(t, "m")
            except ValueError:
                failures.append(f"DB type {t} must map")

        ok = write_yaml(Path(td), "ok.yaml", PLAIN_FIXTURE.format(mtype="http"))
        live = [{"id": 1, "name": "TestGroup", "type": "group", "notificationIDList": []},
                {"id": 2, "name": "plain-mon", "type": "http", "url": "http://example.local/", "notificationIDList": []}]
        rc, out, err = run_main(["--config", ok], monitors=live, write_fail=True)
        if rc == 0 or "[ERROR] Failed to update" not in out:
            failures.append(f"failed edit must exit non-zero: rc={rc} out={out!r}")
        if len([c for c in FAKE_KUMA_STATE["calls"] if c[0] == "edit_monitor"]) < 2:
            failures.append("a failed edit must not stop the remaining monitors")
        rc, out, err = run_main(["--config", ok], write_fail=True)
        if rc == 0 or "[ERROR] Failed to create" not in out:
            failures.append(f"failed create must exit non-zero: rc={rc} out={out!r}")

        # Converged monitors (same params as the config builds) are not edited.
        params = sync.build_monitor_params({"name": "plain-mon", "type": "http", "url": "http://example.local/"}, {}, {}, 1)
        converged = [{"id": 1, "name": "TestGroup", "type": "group", "interval": 200, "timeout": 90, "maxretries": 3,
                      "retryInterval": 60, "active": True, "accepted_statuscodes": ["200-299"], "method": "GET",
                      "resendInterval": 0, "notificationIDList": []},
                     {**params, "id": 2, "type": "http", "notificationIDList": []}]
        rc, out, err = run_main(["--config", ok], monitors=converged)
        if rc != 0 or FAKE_KUMA_STATE["edited"] or "[OK] plain-mon" not in out:
            failures.append(f"unchanged monitor was edited: rc={rc} edited={FAKE_KUMA_STATE['edited']!r} out={out!r}")
        drifted = [converged[0], {**converged[1], "interval": 5}]
        rc, out, err = run_main(["--config", ok, "--dry-run"], monitors=drifted)
        if "[UPDATE] plain-mon" not in out or FAKE_KUMA_STATE["edited"]:
            failures.append(f"changed monitor must show [UPDATE] and dry-run must not edit: out={out!r}")
        rc, out, err = run_main(["--config", ok], monitors=drifted)
        if [e[0] for e in FAKE_KUMA_STATE["edited"]] != [2]:
            failures.append(f"only the drifted monitor may be edited: {FAKE_KUMA_STATE['edited']!r}")

    return 8, 8 - len(failures), failures


PUSH_FIXTURE = """\
settings:
  defaults: {{}}
groups:
  - name: TestGroup
    monitors:
      - name: push-mon
        type: push
{extra}"""


def test_push_pause_state():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        paused = write_yaml(Path(td), "paused.yaml", PUSH_FIXTURE.format(extra="        active: false\n"))
        plain = write_yaml(Path(td), "plain.yaml", PUSH_FIXTURE.format(extra=""))
        group = {"id": 1, "name": "TestGroup", "type": "group", "notificationIDList": []}

        def live(active):
            return [group, {"id": 2, "name": "push-mon", "type": "push", "active": active, "notificationIDList": []}]

        def calls(kind):
            return [c for c in FAKE_KUMA_STATE["calls"] if c[0] == kind]

        run_main(["--config", paused], monitors=live(True))
        if calls("pause_monitor") != [("pause_monitor", 2)]:
            failures.append(f"`active: false` push monitor was not paused: {FAKE_KUMA_STATE['calls']!r}")
        run_main(["--config", paused, "--dry-run"], monitors=live(True))
        if calls("pause_monitor"):
            failures.append("dry-run must not pause")
        rc, out, err = run_main(["--config", paused, "--dry-run"], monitors=live(True))
        if "[UPDATE] push-mon" not in out or "active" not in out:
            failures.append(f"pending pause must show in the dry-run: out={out!r}")
        run_main(["--config", paused], monitors=live(False))
        if calls("pause_monitor") or calls("resume_monitor"):
            failures.append("an already paused push monitor must not be paused or resumed again")
        run_main(["--config", paused])
        if calls("pause_monitor") != [("pause_monitor", 999)]:
            failures.append(f"a new `active: false` push monitor must be created, then paused: {FAKE_KUMA_STATE['calls']!r}")
        # Without the key a push monitor keeps whatever state Kuma holds.
        run_main(["--config", plain], monitors=live(False))
        if calls("resume_monitor") or calls("pause_monitor"):
            failures.append("a push monitor without `active` must keep its live pause state")

    return 6, 6 - len(failures), failures


def test_watcher_table_matches_docs():
    import yaml
    failures = []
    with open(MAIN_MONITORS_YAML) as f:
        settings = yaml.safe_load(f).get("settings", {})
    watchers = sorted(settings.get("watchers") or [])
    docs = (REPO_ROOT / "docs" / "ntfy.md").read_text()
    section = docs.split("## Kuma alert routing", 1)[-1].split("\n## ", 1)[0]
    documented = sorted(re.findall(r"^\| `([^`]+)` \|", section, re.M))
    if not watchers:
        failures.append("monitors.yaml has no settings.watchers")
    if watchers != documented:
        failures.append(f"docs/ntfy.md watcher table {documented!r} differs from settings.watchers {watchers!r}")
    if (settings.get("direct_notifications") or []) != ["ntfy - Alerts"]:
        failures.append("settings.direct_notifications must be exactly ['ntfy - Alerts']")
    return 1, 1 - bool(failures), failures


def test_no_duplicate_adds():
    """The name is the identity: a duplicate name already live aborts (exit 5,
    nothing written, dry-run too); a monitor that appears between the first
    read and the add is not added a second time."""
    failures = []
    fixture = PLAIN_FIXTURE.format(mtype="http")
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", fixture)

        dup = [{"id": 1, "name": "plain-mon"}, {"id": 2, "name": "plain-mon"}]
        for extra in ([], ["--dry-run"]):
            rc, out, err = run_main(["--config", cfg] + extra, monitors=dup)
            writes = [c for c in FAKE_KUMA_STATE["calls"] if c[0] in ("add_monitor", "edit_monitor", "delete_monitor", "add_notification")]
            if rc != 5 or writes or "plain-mon (ids 1, 2)" not in err:
                failures.append(f"duplicate live name {extra}: rc={rc} writes={writes!r} err={err!r}")

        # Present in the list from the second read on (the first read is the sync's snapshot).
        reads = {"n": 0}
        original = FakeUptimeKumaApi.get_monitors

        def racing_get_monitors(self):
            reads["n"] += 1
            result = original(self)
            if reads["n"] >= 2:
                result.append({"id": 77, "name": "plain-mon"})
            return result

        FakeUptimeKumaApi.get_monitors = racing_get_monitors
        try:
            rc, out, err = run_main(["--config", cfg])
        finally:
            FakeUptimeKumaApi.get_monitors = original
        added = [c for c in FAKE_KUMA_STATE["calls"] if c == ("add_monitor", "plain-mon")]
        if added:
            failures.append(f"monitor added although its name appeared before the add: {added!r}")
        if rc != 1 or "already exists (id=77)" not in out:
            failures.append(f"a refused add must be loud: rc={rc} out={out!r}")

        rc, out, err = run_main(["--config", cfg])
        if rc != 0 or [c for c in FAKE_KUMA_STATE["calls"] if c[0] == "add_monitor"] != [("add_monitor", "TestGroup"), ("add_monitor", "plain-mon")]:
            failures.append(f"an absent monitor must still be created: rc={rc} calls={FAKE_KUMA_STATE['calls']!r}")

        live = [{"id": 5, "name": "TestGroup"}, {"id": 6, "name": "plain-mon"}]
        rc, out, err = run_main(["--config", cfg], monitors=live)
        if any(c[0] == "add_monitor" for c in FAKE_KUMA_STATE["calls"]):
            failures.append(f"existing names must add nothing: {FAKE_KUMA_STATE['calls']!r}")
    return 5, 5 - len(failures), failures


RESEND_FIXTURE = """\
settings:
  defaults:
    resend_hours: 6
  notifications:
    - ntfy - Alerts
    - Factory door
  direct_notifications:
    - ntfy - Alerts
  watchers:
    - watch-mon
groups:
  - name: TestGroup
    monitors:
      - name: leaf-mon
        type: push
      - name: watch-mon
        type: push
      - name: own-mon
        type: push
        resend_interval: 1
      - name: db-mon
        type: postgres
"""


def test_resend_interval():
    failures = []
    defaults = {"resend_hours": 6}
    for interval, want in ((60, 360), (250, 87), (172800, 1)):
        got = sync.build_monitor_params({"name": "m", "interval": interval}, defaults, {})["resendInterval"]
        if got != want:
            failures.append(f"interval {interval}: resendInterval {got}, want {want}")
    providers = [{"id": 1, "name": "ntfy - Alerts"}, {"id": 2, "name": "Factory door"}]
    live = [{"id": 5, "name": "db-mon", "type": "postgres", "interval": 250, "resendInterval": 0,
             "notificationIDList": [2]}]
    with tempfile.TemporaryDirectory() as td:
        cfg = write_yaml(Path(td), "monitors.yaml", RESEND_FIXTURE)
        rc, out, err = run_main(["--config", cfg, "--dry-run"], notifications=providers, monitors=live)
        if rc != 0 or "db-mon (id=5): resendInterval" not in out or FAKE_KUMA_STATE["edited"]:
            failures.append(f"dry-run must show the DB monitor and edit nothing: rc={rc} out={out!r}")
        rc, out, err = run_main(["--config", cfg], notifications=providers, monitors=live)
        if FAKE_KUMA_STATE["edited"] != [(5, {"resendInterval": 87})]:
            failures.append(f"DB monitor with 0 not edited to 87: {FAKE_KUMA_STATE['edited']!r}")
        added = {a["name"]: a["resendInterval"] for a in FAKE_KUMA_STATE["added"]}
        want = {"TestGroup": 0, "leaf-mon": 360, "watch-mon": 0, "own-mon": 1}
        if added != want:
            failures.append(f"created monitors: resendInterval {added!r}, want {want!r}")

    return 6, 6 - len(failures), failures


GROUPS = [
    ("1. unset variable aborts", test_unset_variable_aborts),
    ("2. set-to-empty aborts identically", test_empty_variable_aborts_identically),
    ("3. --dry-run aborts too", test_dry_run_aborts_too),
    ("4. resolved env does NOT abort", test_resolved_environment_does_not_abort),
    ("5. collection spans both config files", test_collection_spans_both_config_files),
    ("6. orphan deletion needs the loaded configs", test_orphan_deletion_requires_loaded_configs),
    ("7. exit 2 distinct from other failures", test_exit_code_distinct_from_other_failures),
    ("8a. real configs — no stray literals", test_real_configs_have_no_stray_literals),
    ("8b. synthetic non-env literal documented", test_synthetic_non_env_literal_would_abort),
    ("9a. notification set guard", test_notification_set_guard),
    ("9b. real config declares notifications", test_real_config_declares_notifications),
    ("9c. provider drift aborts before writes", test_provider_drift_aborts_before_writes),
    ("9d. ntfy provider convergence", test_ntfy_provider_convergence),
    ("10. --timeout reaches the client", test_timeout_flag_reaches_client),
    ("11. rejected login is not retried", test_auth_failure_is_not_retried),
    ("12. transient timeout is retried", test_transient_login_timeout_is_retried),
    ("13. two extra configs merge in order", test_two_extra_configs_merge_in_order),
    ("14. unresolved var in 2nd extra aborts", test_unresolved_var_in_second_extra_config_aborts),
    ("15a. alert routing", test_alert_routing),
    ("15b. watcher table matches docs", test_watcher_table_matches_docs),
    ("16. sync fidelity", test_sync_fidelity),
    ("17. push pause state", test_push_pause_state),
    ("19. resend interval", test_resend_interval),
    ("18. no duplicate adds", test_no_duplicate_adds),
    ("18b. monitor added after login is found", test_monitor_added_after_login_is_found),
]


def main() -> int:
    all_failures = []
    grand_total = grand_passed = 0

    for name, fn in GROUPS:
        total, passed, failures = fn()
        grand_total += total
        grand_passed += passed
        print(f"{name:<42} {passed}/{total}")
        all_failures.extend(f"[{name}] {msg}" for msg in failures)

    if all_failures:
        print("\nFAILURES:")
        for msg in all_failures:
            print(f"  {msg}")
        print(f"\n{grand_passed}/{grand_total} passed, "
              f"{grand_total - grand_passed} failed")
        return 1

    print(f"\nall {grand_total} cases as expected")
    return 0


if __name__ == "__main__":
    sys.exit(main())
