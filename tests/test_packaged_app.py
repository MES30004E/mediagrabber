import json
import plistlib
from types import SimpleNamespace

import pytest

from scripts.check_packaged_app import verify


def bundle(tmp_path, *, executable="Morgan Media Downloader"):
    app = tmp_path / "App.app"; (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/MacOS" / executable).write_text("synthetic executable")
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.morgan.media-downloader", "CFBundleExecutable": executable,
    }))
    return app


@pytest.mark.parametrize("executable", ["MediaGrabber", "Morgan Media Downloader"])
def test_packaged_gui_probe_requires_cocoa_frozen_render_and_clean_shutdown(tmp_path, executable):
    app = bundle(tmp_path, executable=executable)
    def run(command, **kwargs):
        assert command[0] == str(app / "Contents/MacOS" / executable)
        assert kwargs["env"]["QT_QPA_PLATFORM"] == "cocoa" and kwargs["env"]["PATH"] == "/usr/bin:/bin"
        assert "PYTHONPATH" not in kwargs["env"] and "DYLD_LIBRARY_PATH" not in kwargs["env"]
        from pathlib import Path
        Path(command[-1]).write_text(json.dumps({"schema": 1, "result": "passed", "qt_platform": "cocoa", "frozen": True,
            "rendered": True, "closed_cleanly": True, "bundled_dependency_discovery": True,
            "tabs": ["Download", "Queue", "History", "Console", "Settings"]}))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    assert verify(app, runner=run)["qt_platform"] == "cocoa"


def test_packaged_gui_probe_refuses_a_plist_naming_an_unrelated_entry_point(tmp_path):
    app = bundle(tmp_path, executable="UnrelatedTool")
    with pytest.raises(RuntimeError, match="GUI entry point"):
        verify(app, runner=lambda *args, **kwargs: pytest.fail("Unrelated executable launched"))


@pytest.mark.parametrize("bad_field,bad_value", [("frozen", False), ("qt_platform", "offscreen"), ("rendered", False),
    ("closed_cleanly", False), ("bundled_dependency_discovery", False)])
def test_packaged_gui_probe_never_accepts_source_headless_or_partial_success(tmp_path, bad_field, bad_value):
    app = bundle(tmp_path)
    def run(command, **kwargs):
        from pathlib import Path
        data = {"schema": 1, "result": "passed", "qt_platform": "cocoa", "frozen": True,
            "rendered": True, "closed_cleanly": True, "bundled_dependency_discovery": True,
            "tabs": ["Download", "Queue", "History", "Console", "Settings"]}
        data[bad_field] = bad_value; Path(command[-1]).write_text(json.dumps(data))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    with pytest.raises(RuntimeError): verify(app, runner=run)


def test_failed_startup_report_preserves_redacted_diagnostic(tmp_path):
    app = bundle(tmp_path)
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[-1]).write_text(json.dumps({"result": "failed", "error_type": "RuntimeError", "error": "synthetic startup failure cookie=[redacted]"}))
        return SimpleNamespace(returncode=2, stdout="", stderr="")
    with pytest.raises(RuntimeError, match="synthetic startup failure"):
        verify(app, runner=run)


def queue_payload(count=100):
    data = {"schema": 1, "result": "passed", "qt_platform": "cocoa", "frozen": True,
        "rendered": True, "closed_cleanly": True, "bundled_dependency_discovery": True,
        "tabs": ["Download", "Queue", "History", "Console", "Settings"]}
    stages = ("analyse", "enqueue", "start", "progress-two-active", "pause-all", "resume-all", "cancel-selected", "reload", "remove-selected-keep-files")
    queue = {"schema": 1, "result": "passed", "items": count, "platform": "darwin", "cycles": [], "measurements": [],
        "max_owned_workers": 2, "confirmation_requests": 2, "cleanup_fixture": None, "worker_errors": 0,
        "network_attempts": 0, "keychain_attempts": 0, "deletion_attempts": 0, "process_attempts": 0,
        "timing_budgets":{"limits_seconds":{"queue":90,"collections":90},"elapsed_seconds":{"queue":1.,"collections":1.}}}
    writes = {"analyse": 0, "enqueue": count, "start": 2, "progress-two-active": 2, "pause-all": count,
        "resume-all": count, "cancel-selected": count, "reload": 0, "remove-selected-keep-files": count}
    for cycle in (1, 2):
        queue["cycles"].append({"cycle": cycle, "analysed": count, "enqueued": count, "started_workers": 2,
            "acknowledged_workers": 2, "cancelled": count, "restored": count, "removed": count, "remaining": 0, "active_tasks": 0,
            "confirmation_requests": 1, "queue_rendered": True,
            "progress_checks":{"sampled_rows":2,"track_changes":2,"label_changes":2,"start_percent":0.0,"end_percent":37.5},
            "selection_checks": {"filtered": count, "status": count, "all": count, "none": 0, "visible": 5,
                "cleared_hidden": True, "viewport_matched": True, "sql_writes": 0, "sql_commits": 0, "sql_statements": 0, "owned_tasks": 0, "wall_seconds": .01},
            "restart_checks": {"restarted": count, "confirmation_requests": 1, "prepared_rows": count, "committed_rows": count,
                "max_owned_workers": 1, "max_slice": 32, "gui_cleanup_calls": 0, "worker_errors": 0,
                "membership_preserved": True, "wall_seconds": .1, "cpu_seconds": .1, "max_heartbeat_gap_seconds": .01},
            "collection_checks": {"admitted": count, "groups": 2, "group_size": count//2, "filtered_rows": count//2,
                "hidden_rows": 0, "incremental_full_syncs": 0, "incremental_summary_rows": 2,
                "action_confirmations": 3, "clear_confirmations": 4, "completed_retained": 1,
                "cancelled": count//2-1, "cleared_completed": 1, "cleared_cancelled": count//2-1,
                "cleared_failed": 1, "cleared_collection": count//2-1, "remaining": 0, "active_tasks": 0,
                "other_group_unchanged": True, "persisted_membership": True, "primary_completed_clear": True,
                "wall_seconds": .1, "cpu_seconds": .1, "max_heartbeat_gap_seconds": .01}})
        for stage in stages:
            queue["measurements"].append({"cycle": cycle, "operation": stage, "wall_seconds": .01, "cpu_seconds": .01,
                "max_heartbeat_gap_seconds": .01, "peak_rss_mib": 128.0, "current_rss_mib": 120.0,
                "native_threads": 8, "active_tasks": 2 if stage in {"start", "progress-two-active"} else 0,
                "progress_widgets": 0, "sql": {"statements": writes[stage]+2, "writes": writes[stage], "commits": 1}})
    data["queue"] = queue
    return data


def test_packaged_queue_probe_requests_two_real_cycles_and_does_not_inherit_tokens(tmp_path, monkeypatch):
    app = bundle(tmp_path); monkeypatch.setenv("SYNTHETIC_SECRET_TOKEN", "must-not-enter-child")
    def run(command, **kwargs):
        from pathlib import Path
        assert command[command.index("--queue-items")+1] == "100"
        assert kwargs["timeout"] >= 120 and "SYNTHETIC_SECRET_TOKEN" not in kwargs["env"]
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(queue_payload()))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    assert verify(app, runner=run, queue_items=100)["queue"]["items"] == 100


@pytest.mark.parametrize("defect",["missing","no_track","no_label","wrong_start","wrong_end","boolean","missing_row"])
def test_packaged_queue_requires_actual_inside_cell_progress_evidence(defect):
    from scripts.check_packaged_app import validate_queue
    queue=queue_payload()["queue"]
    for cycle in queue["cycles"]:
        cycle["progress_checks"]={"sampled_rows":2,"track_changes":2,"label_changes":2,"start_percent":0.0,"end_percent":37.5}
    cycle=queue["cycles"][0]; checks=cycle["progress_checks"]
    if defect=="missing": cycle.pop("progress_checks")
    elif defect=="no_track": checks["track_changes"]=0
    elif defect=="no_label": checks["label_changes"]=0
    elif defect=="wrong_start": checks["start_percent"]=37.5
    elif defect=="wrong_end": checks["end_percent"]=0.0
    elif defect=="boolean": checks["sampled_rows"]=True
    elif defect=="missing_row": checks["sampled_rows"]=1
    with pytest.raises(RuntimeError): validate_queue(queue,100)


@pytest.mark.parametrize("defect", ["no_queue", "no_cycles", "wrong_count", "boolean_count", "outstanding_owner",
    "missing_stage", "duplicate_cycle", "network_attempt", "wrong_platform", "row_widgets", "nan_timing",
    "no_measured_workers", "no_measured_memory", "no_persisted_enqueue", "reload_writes"])
def test_packaged_queue_probe_rejects_partial_or_misleading_evidence(tmp_path, defect):
    app = bundle(tmp_path); data = queue_payload(); queue = data["queue"]
    if defect == "no_queue": data.pop("queue")
    elif defect == "no_cycles": queue["cycles"] = []
    elif defect == "wrong_count": queue["cycles"][0]["removed"] = 99
    elif defect == "boolean_count": queue["cycles"][0]["started_workers"] = True
    elif defect == "outstanding_owner": queue["cycles"][0]["active_tasks"] = 1
    elif defect == "missing_stage": queue["measurements"].pop()
    elif defect == "duplicate_cycle": queue["cycles"][1]["cycle"] = 1
    elif defect == "network_attempt": queue["network_attempts"] = 1
    elif defect == "wrong_platform": queue["platform"] = "linux"
    elif defect == "row_widgets": queue["measurements"][0]["progress_widgets"] = 100
    elif defect == "nan_timing": queue["measurements"][0]["wall_seconds"] = float("nan")
    elif defect == "no_measured_workers": queue["measurements"][2]["active_tasks"] = 0
    elif defect == "no_measured_memory": queue["measurements"][0]["current_rss_mib"] = 0
    elif defect == "no_persisted_enqueue": queue["measurements"][1]["sql"]["writes"] = 0
    elif defect == "reload_writes": queue["measurements"][7]["sql"]["writes"] = 100
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(data))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    with pytest.raises(RuntimeError): verify(app, runner=run, queue_items=100)


def test_native_queue_crash_preserves_safe_stack_but_not_arbitrary_child_logs(tmp_path):
    app = bundle(tmp_path)
    def run(command, **kwargs):
        return SimpleNamespace(returncode=-6, stdout="cookie=synthetic-cookie", stderr=
            'Fatal Python error: Aborted\nCurrent thread 0x123:\n  File "/synthetic/queue.py", line 4 in run\ncookie=synthetic-cookie\n')
    with pytest.raises(RuntimeError) as error: verify(app, runner=run, queue_items=100)
    assert "-6" in str(error.value) and "Aborted" in str(error.value)
    assert "/synthetic/queue.py" in str(error.value) and "synthetic-cookie" not in str(error.value)


def test_native_queue_timeout_preserves_only_bounded_safe_trace(tmp_path):
    import subprocess
    def run(command, **kwargs):
        raise subprocess.TimeoutExpired(command, 150, stderr=(b'Fatal Python error: Aborted\n'
            b'  File "/synthetic/cookie=synthetic-cookie.py", line 4 in run\n'
            b'authorization=synthetic-authorization\n') * 100)
    with pytest.raises(RuntimeError) as error: verify(bundle(tmp_path), runner=run, queue_items=100)
    detail = str(error.value)
    assert "timed out" in detail and "Aborted" in detail and len(detail) < 5000
    assert "synthetic-cookie" not in detail and "synthetic-authorization" not in detail


def test_native_teardown_crash_after_report_still_preserves_stack(tmp_path):
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(queue_payload()))
        return SimpleNamespace(returncode=-6, stdout="", stderr='Fatal Python error: Aborted\n  File "/synthetic/late.py", line 4 in run\ncookie=synthetic-cookie\n')
    with pytest.raises(RuntimeError) as error: verify(bundle(tmp_path), runner=run, queue_items=100)
    assert "Aborted" in str(error.value) and "/synthetic/late.py" in str(error.value)
    assert "synthetic-cookie" not in str(error.value)


def test_queue_validator_requires_committed_writes(tmp_path):
    data = queue_payload()
    for measurement in data["queue"]["measurements"]: measurement["sql"]["commits"] = 0
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(data))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    with pytest.raises(RuntimeError): verify(bundle(tmp_path), runner=run, queue_items=100)


def test_standalone_checker_reports_native_failure_without_source_on_pythonpath(tmp_path):
    import os
    from pathlib import Path
    import subprocess
    import sys
    app = bundle(tmp_path)
    executable = app / "Contents/MacOS/Morgan Media Downloader"
    executable.write_text('#!/bin/sh\nprintf "%s\\n" "Fatal Python error: Aborted" >&2\nexit 6\n')
    executable.chmod(0o700)
    result = subprocess.run([sys.executable, "-I", str(Path(__file__).resolve().parents[1] / "scripts/check_packaged_app.py"),
                             str(app), "--queue-items", "100"], cwd=tmp_path,
                            env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and "Aborted" in result.stderr
    assert "ModuleNotFoundError" not in result.stderr and "exit 6" in result.stderr


@pytest.mark.parametrize("defect", ["missing", "filtered", "visible", "none", "hidden", "writes", "boolean", "viewport"])
def test_packaged_queue_requires_actual_selection_evidence(tmp_path, defect):
    data = queue_payload(); cycle = data["queue"]["cycles"][0]; checks = cycle["selection_checks"]
    if defect == "missing": cycle.pop("selection_checks")
    elif defect == "filtered": checks["filtered"] = 99
    elif defect == "visible": checks["visible"] = 101
    elif defect == "none": checks["none"] = 1
    elif defect == "hidden": checks["cleared_hidden"] = False
    elif defect == "writes": checks["sql_writes"] = 1
    elif defect == "boolean": checks["owned_tasks"] = False
    elif defect == "viewport": checks["viewport_matched"] = False
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(data))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    with pytest.raises(RuntimeError): verify(bundle(tmp_path), runner=run, queue_items=100)


@pytest.mark.parametrize("defect", ["missing", "restarted", "confirmations", "prepare", "commit", "workers", "slice", "gui", "errors", "boolean"])
def test_packaged_queue_requires_bounded_restart_evidence(tmp_path, defect):
    data = queue_payload(); cycle = data["queue"]["cycles"][0]; checks = cycle["restart_checks"]
    if defect == "missing": cycle.pop("restart_checks")
    elif defect == "restarted": checks["restarted"] = 99
    elif defect == "confirmations": checks["confirmation_requests"] = 100
    elif defect == "prepare": checks["prepared_rows"] = 0
    elif defect == "commit": checks["committed_rows"] = 99
    elif defect == "workers": checks["max_owned_workers"] = 2
    elif defect == "slice": checks["max_slice"] = 33
    elif defect == "gui": checks["gui_cleanup_calls"] = 1
    elif defect == "errors": checks["worker_errors"] = 1
    elif defect == "boolean": checks["gui_cleanup_calls"] = False
    def run(command, **kwargs):
        from pathlib import Path
        Path(command[command.index("--startup-check")+1]).write_text(json.dumps(data))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    with pytest.raises(RuntimeError): verify(bundle(tmp_path), runner=run, queue_items=100)


@pytest.mark.parametrize("defect", ["missing", "merged", "broadened", "rescan", "notifications", "actions", "clears",
    "completed", "cancelled", "failed_clear", "collection_clear", "retained", "owner", "other_group", "persistence", "nan", "boolean", "restart_membership", "primary"])
def test_packaged_queue_requires_actual_scoped_collection_evidence(defect):
    from scripts.check_packaged_app import validate_queue
    queue=queue_payload()["queue"]; cycle=queue["cycles"][0]; checks=cycle["collection_checks"]
    if defect=="missing": cycle.pop("collection_checks")
    elif defect=="merged": checks["groups"]=1
    elif defect=="broadened": checks["filtered_rows"]=100
    elif defect=="rescan": checks["incremental_full_syncs"]=1
    elif defect=="notifications": checks["incremental_summary_rows"]=100
    elif defect=="actions": checks["action_confirmations"]=50
    elif defect=="clears": checks["clear_confirmations"]=100
    elif defect=="completed": checks["completed_retained"]=0
    elif defect=="cancelled": checks["cancelled"]=50
    elif defect=="failed_clear": checks["cleared_failed"]=0
    elif defect=="collection_clear": checks["cleared_collection"]=50
    elif defect=="retained": checks["remaining"]=1
    elif defect=="owner": checks["active_tasks"]=1
    elif defect=="other_group": checks["other_group_unchanged"]=False
    elif defect=="persistence": checks["persisted_membership"]=False
    elif defect=="nan": checks["wall_seconds"]=float("nan")
    elif defect=="boolean": checks["hidden_rows"]=False
    elif defect=="restart_membership": cycle["restart_checks"]["membership_preserved"]=False
    elif defect=="primary": checks["primary_completed_clear"]=False
    with pytest.raises(RuntimeError): validate_queue(queue,100)


@pytest.mark.parametrize("defect",["missing","original_limit","collection_limit","original_elapsed","collection_elapsed","nan","boolean"])
def test_packaged_queue_requires_separate_but_unweakened_fixture_budgets(defect):
    from scripts.check_packaged_app import validate_queue
    queue=queue_payload()["queue"]; budget=queue["timing_budgets"]
    if defect=="missing": queue.pop("timing_budgets")
    elif defect=="original_limit": budget["limits_seconds"]["queue"]=180
    elif defect=="collection_limit": budget["limits_seconds"]["collections"]=180
    elif defect=="original_elapsed": budget["elapsed_seconds"]["queue"]=90.1
    elif defect=="collection_elapsed": budget["elapsed_seconds"]["collections"]=90.1
    elif defect=="nan": budget["elapsed_seconds"]["queue"]=float("nan")
    elif defect=="boolean": budget["elapsed_seconds"]["collections"]=True
    with pytest.raises(RuntimeError): validate_queue(queue,100)
