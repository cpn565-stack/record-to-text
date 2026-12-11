#!/usr/bin/env python3
"""Run identical native presentation proxies in two worktrees on one macOS host.

Default run: two release builds, then 5 independent test processes per variant
and history count. This script never declares the full UXR-18 acceptance passed.
Uses only Python's standard library. See docs/performance-measurement.md.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import difflib
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import signal
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


HARNESS = Path("Tests/RecordToTextCoreTests/WorkspacePerformanceTests.swift")
HARNESS_VERSION = "workspace-presentation-v3"
SCHEMAS = {"workspace-presentation-v1": 1, "workspace-presentation-v2": 2, HARNESS_VERSION: 3}
SOURCE_FIXTURE = "initially-expanded-v3"
UI_SOURCE = Path("Sources/RecordToTextApp/MainWindow/JobListView.swift")
UI_NEEDLE = "    @State private var isOlderHistoryExpanded = false\n"
UI_REPLACEMENT = "    @State private var isOlderHistoryExpanded = true\n"
PACKAGE_NEEDLE = ('        .testTarget(\n'
                  '            name: "RecordToTextCoreTests",\n'
                  '            dependencies: ["RecordToTextCore", "RecordToTextApp"],\n'
                  '            path: "Tests/RecordToTextCoreTests",\n')
PACKAGE_REPLACEMENT = PACKAGE_NEEDLE + '            sources: ["WorkspacePerformanceTests.swift"],\n'
FILTER = "WorkspacePerformanceTests/testMeasureWorkspacePresentation"
DEFAULT_BASELINE = "cc51ca8c53bfe756958e3938581600cc2459730f"
COUNTS = (100, 500)
ROUNDS = 5
MAX_CV = 0.20
MAX_RELATIVE_RANGE = 0.50


def sha256(payload: bytes) -> str:
    return hashlib.sha256(payload).hexdigest()


def clean_revision(worktree: Path) -> str:
    if Path(capture(["git", "rev-parse", "--show-toplevel"], worktree)).resolve() != worktree:
        raise ValueError(f"Expected a repository/worktree root: {worktree}")
    if capture(["git", "status", "--porcelain", "--untracked-files=all"], worktree):
        raise ValueError(f"Input worktree must be clean; commit or isolate pending changes first: {worktree}")
    return capture(["git", "rev-parse", "HEAD"], worktree)


@contextmanager
def isolated_worktrees(inputs: dict[str, Path], revisions: dict[str, str], state: dict[str, object]):
    """Never instrument the caller's checkout; remove only worktrees we create."""
    temporary_root = Path(tempfile.mkdtemp(prefix="record-to-text-performance-"))
    created: dict[str, Path] = {}
    try:
        for label, source in inputs.items():
            destination = temporary_root / label
            capture(["git", "worktree", "add", "--detach", str(destination), revisions[label]], source)
            created[label] = destination
        yield created
    finally:
        errors = []
        for label, path in reversed(list(created.items())):
            try:
                capture(["git", "worktree", "remove", "--force", str(path)], inputs[label])
            except (OSError, subprocess.CalledProcessError) as error:
                errors.append(f"Could not remove owned temporary {label} worktree: {error}")
        state["cleanup_complete"] = not errors
        state["cleanup_errors"] = errors
        if not errors:
            shutil.rmtree(temporary_root)
        if errors:
            raise RuntimeError("; ".join(errors))


def prepare_instrumentation(worktree: Path, revision: str) -> list[dict[str, object]]:
    """Prepare exact edits without mutating; both revisions validate first."""
    plans = []
    for relative, needle, replacement, recipe in (
        (UI_SOURCE, UI_NEEDLE, UI_REPLACEMENT, "seed-existing-older-history-state-true"),
        (Path("Package.swift"), PACKAGE_NEEDLE, PACKAGE_REPLACEMENT, "restrict-existing-test-target-to-identical-harness"),
    ):
        original = (worktree / relative).read_bytes()
        text = original.decode("utf-8")
        if text.count(needle) != 1:
            raise ValueError(f"Expected exactly one instrumentation needle in {relative} at {revision}")
        if relative == Path("Package.swift") and text.count(".testTarget(") != 1:
            raise ValueError("Expected exactly one existing test target; refusing ambiguous instrumentation")
        patched = text.replace(needle, replacement, 1).encode("utf-8")
        diff = "".join(difflib.unified_diff(text.splitlines(keepends=True),
                       patched.decode("utf-8").splitlines(keepends=True),
                       fromfile=f"a/{relative}", tofile=f"b/{relative}"))
        plans.append({"path": str(relative), "source_commit": revision, "recipe": recipe,
                      "original_sha256": sha256(original), "patched_sha256": sha256(patched),
                      "diff_sha256": sha256(diff.encode("utf-8")), "original": original,
                      "patched": patched, "diff": diff})
    return plans


def apply_instrumentation(worktree: Path, label: str, plans: list[dict[str, object]],
                          payload: bytes, output: Path) -> list[dict[str, object]]:
    target = worktree / HARNESS
    if target.exists() and target.read_bytes() != payload:
        raise ValueError(f"{label} commit contains a different measurement harness")
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(payload)
    audit = []
    for plan in plans:
        path = worktree / plan["path"]
        if path.read_bytes() != plan["original"]:
            raise ValueError(f"Measurement source changed after validation: {path}")
        path.write_bytes(plan["patched"])
        diff_path = Path("instrumentation") / f"{label}-{path.name}.diff"
        (output / diff_path).parent.mkdir(parents=True, exist_ok=True)
        (output / diff_path).write_text(plan["diff"], encoding="utf-8")
        record = {key: value for key, value in plan.items() if key not in ("original", "patched", "diff")}
        record["diff"] = str(diff_path)
        audit.append(record)
    return audit


def save_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n", encoding="utf-8")
    temporary.replace(path)


def capture(command: list[str], cwd: Path | None = None) -> str:
    return subprocess.check_output(command, cwd=cwd, text=True, stderr=subprocess.STDOUT).strip()


def run_logged(command: list[str], cwd: Path, env: dict[str, str], log: Path, timeout: int) -> tuple[int, float]:
    log.parent.mkdir(parents=True, exist_ok=True)
    started = time.perf_counter()
    with log.open("w", encoding="utf-8") as output:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=output,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            # Stop only this invocation's process group, including XCTest or
            # compiler children, so an expired round cannot contaminate the next.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            output.write(f"\nHarness runner timeout after {timeout} seconds.\n")
            code = 124
    return code, time.perf_counter() - started


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    index = (len(ordered) - 1) * fraction
    lower, upper = math.floor(index), math.ceil(index)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (index - lower)


def distribution(values: list[float]) -> dict[str, object]:
    if not values:
        return {"n": 0, "values": [], "unstable": True}
    median = statistics.median(values)
    mean = statistics.mean(values)
    cv = statistics.pstdev(values) / mean if mean > 0 else 0.0
    relative_range = (max(values) - min(values)) / median if median > 0 else 0.0
    return {
        "n": len(values), "values": values, "median": median, "min": min(values), "max": max(values),
        "p10": percentile(values, 0.10), "p90": percentile(values, 0.90), "mean": mean,
        "population_cv": cv, "range_over_median": relative_range,
        "unstable": cv > MAX_CV or relative_range > MAX_RELATIVE_RANGE,
    }


def finite_numbers(value: object, expected: int | None = None) -> list[float]:
    if not isinstance(value, list) or (expected is not None and len(value) != expected):
        raise ValueError(f"Expected numeric array of length {expected}")
    if any(isinstance(item, bool) or not isinstance(item, (int, float))
           or not math.isfinite(item) or item < 0 for item in value):
        raise ValueError("Invalid timing sample")
    return [float(item) for item in value]


def read_run(directory: Path, entry: dict[str, object], version: str) -> tuple[dict[str, object] | None, str | None]:
    if entry.get("exit_code") != 0:
        return None, f"test process exit code {entry.get('exit_code')}"
    try:
        data = json.loads((directory / str(entry["result"])).read_text(encoding="utf-8"))
        expected_schema = SCHEMAS[version]
        if data["schema_version"] != expected_schema or data["harness_version"] != version:
            raise ValueError("Mixed or unsupported harness schema/version; different versions are not comparable")
        for key in ("variant", "history_count", "round"):
            if data[key] != entry[key]:
                raise ValueError(f"Result identity mismatch: {key}")
        for section in ("metrics", "configuration", "environment", "quality"):
            if not isinstance(data.get(section), dict):
                raise ValueError(f"Missing result object: {section}")
        for key in ("os_version", "architecture", "hardware_model", "physical_memory_bytes"):
            if key not in data["environment"]:
                raise ValueError(f"Missing host metadata: {key}")
        for key in ("startup_inventory_settled", "visible_window", "mount_readiness_verified", "history_expanded", "native_scroll_found"):
            if type(data["quality"].get(key)) is not bool:
                raise ValueError(f"Missing Boolean quality field: {key}")
        metrics = data["metrics"]
        progress_count = 50 if version == "workspace-presentation-v1" else 10
        for key in ("active_progress_publish_ms", "active_progress_layout_ms", "active_update_to_layout_wall_proxy_ms"):
            finite_numbers(metrics[key], progress_count)
        if data["configuration"]["progress_updates"] != progress_count:
            raise ValueError("Progress sample configuration mismatch")
        if data["configuration"].get("requested_scroll_samples") != 30:
            raise ValueError("Scroll sample configuration mismatch")
        finite_numbers(metrics["scroll_layout_ms"])
        extent_keys = ["scroll_range_points", "scroll_position_changes"]
        if version != "workspace-presentation-v1":
            extent_keys += ["initial_scroll_range_points", "scroll_observed_span_points"]
        if version == HARNESS_VERSION:
            if type(data["quality"].get("view_did_appear")) is not bool:
                raise ValueError("Missing Boolean quality field: view_did_appear")
            extent_keys += ["mount_viewport_width_points", "mount_viewport_height_points", "mount_scroll_range_points"]
        for key in extent_keys:
            finite_numbers([data["quality"][key]], 1)
        mount_key = "mount_first_render_proxy_ms" if version == "workspace-presentation-v1" else "initially_expanded_render_proxy_ms"
        for key in (mount_key, "peak_rss_process_bytes", "max_instrumented_sync_section_ms"):
            if not isinstance(metrics[key], (int, float)) or not math.isfinite(metrics[key]) or metrics[key] <= 0:
                raise ValueError(f"Invalid scalar metric: {key}")
        return data, None
    except (OSError, ValueError, KeyError, TypeError) as error:
        return None, str(error)


def metric_values(runs: list[dict[str, object]], key: str) -> list[float]:
    values = []
    for run in runs:
        metrics = run["metrics"]
        if key == "active_progress_layout_median_ms":
            value = statistics.median(metrics["active_progress_layout_ms"])
        elif key == "active_progress_layout_max_ms":
            value = max(metrics["active_progress_layout_ms"])
        elif key == "active_progress_publish_max_ms":
            value = max(metrics["active_progress_publish_ms"])
        elif key == "active_update_to_layout_wall_proxy_median_ms":
            value = statistics.median(metrics["active_update_to_layout_wall_proxy_ms"])
        elif key == "scroll_layout_median_ms":
            if not metrics["scroll_layout_ms"]:
                continue
            value = statistics.median(metrics["scroll_layout_ms"])
        else:
            value = metrics[key]
        values.append(float(value))
    return values


def summarize(directory: Path) -> dict[str, object]:
    manifest = json.loads((directory / "manifest.json").read_text(encoding="utf-8"))
    version = manifest.get("harness_version", "workspace-presentation-v1")
    if version not in SCHEMAS:
        raise ValueError("Unsupported manifest harness version")
    uses_expanded_fixture = version != "workspace-presentation-v1"
    is_v3 = version == HARNESS_VERSION
    grouped: dict[tuple[str, int], list[dict[str, object]]] = {}
    failures = []
    all_runs = []
    for entry in manifest.get("runs", []):
        data, error = read_run(directory, entry, version)
        if error:
            failures.append({"variant": entry["variant"], "history_count": entry["history_count"],
                             "round": entry["round"], "reason": error, "log": entry["log"]})
            continue
        grouped.setdefault((str(entry["variant"]), int(entry["history_count"])), []).append(data)
        all_runs.append(data)

    host_signatures = {
        (run["environment"]["os_version"], run["environment"]["architecture"],
         run["environment"]["hardware_model"], run["environment"]["physical_memory_bytes"])
        for run in all_runs
    }
    host_verified = (len(host_signatures) == 1 and all_runs
                     and all(run["environment"]["architecture"] == "arm64" for run in all_runs))
    global_reasons = []
    if not host_verified:
        global_reasons.append("missing or mismatched Apple Silicon host metadata")
    if any("Mixed or unsupported harness" in failure["reason"] for failure in failures):
        global_reasons.append("mixed harness versions are not comparable")
    reduce_motion_values = [run.get("configuration", {}).get("reduce_motion") for run in all_runs]
    if (not reduce_motion_values
            or any(type(value) is not bool for value in reduce_motion_values)
            or len(set(reduce_motion_values)) != 1
            or any(run.get("quality", {}).get("reduce_motion_preference_unchanged") is not True for run in all_runs)):
        global_reasons.append("missing, mismatched or changed Reduce Motion preference")
    if not manifest.get("builds_verified", False):
        global_reasons.append("release build commands were not verified by this runner")
    if manifest.get("build_failures"):
        global_reasons.append("a worktree failed to build")
    if uses_expanded_fixture:
        audit = manifest.get("instrumentation", {})
        expected_fixture = SOURCE_FIXTURE if is_v3 else "initially-expanded-v2"
        audit_verified = manifest.get("source_fixture") == expected_fixture and all_runs
        expected_hashes = {}
        for label in ("baseline", "candidate"):
            records = audit.get(label, [])
            expected_hashes[label] = {record.get("path"): record.get("patched_sha256") for record in records}
            if len(records) != 2 or set(expected_hashes[label]) != {str(UI_SOURCE), "Package.swift"}:
                audit_verified = False
            for record in records:
                try:
                    if (record.get("source_commit") != manifest[f"{label}_revision"]
                            or any(not isinstance(record.get(key), str) or len(record[key]) != 64
                                   or any(char not in "0123456789abcdef" for char in record[key])
                                   for key in ("original_sha256", "patched_sha256", "diff_sha256"))
                            or sha256((directory / record["diff"]).read_bytes()) != record["diff_sha256"]):
                        audit_verified = False
                except (KeyError, OSError, TypeError):
                    audit_verified = False
        for run in all_runs:
            config = run["configuration"]
            hashes = expected_hashes.get(run["variant"], {})
            if (config.get("source_fixture") != expected_fixture
                    or config.get("ui_patch_sha256") != hashes.get(str(UI_SOURCE))
                    or config.get("package_patch_sha256") != hashes.get("Package.swift")):
                audit_verified = False
        if not audit_verified:
            global_reasons.append("initially-expanded source fixture or test-target audit was not verified")
        window_keys = ("window_key_at_mount", "application_active_at_mount", "window_key_at_end", "application_active_at_end")
        if (any(type(run["quality"].get(key)) is not bool for run in all_runs for key in window_keys)
                or len({tuple(run["quality"].get(key) for key in window_keys) for run in all_runs}) != 1
                or any(run["quality"].get("window_key_at_mount") != run["quality"].get("window_key_at_end")
                       or run["quality"].get("application_active_at_mount") != run["quality"].get("application_active_at_end")
                       for run in all_runs)):
            global_reasons.append("missing, mismatched or changed native key-window/application-active state")

    cases = []
    metric_names = (
        "initially_expanded_render_proxy_ms" if uses_expanded_fixture else "mount_first_render_proxy_ms",
        "active_progress_layout_median_ms", "active_progress_layout_max_ms",
        "active_update_to_layout_wall_proxy_median_ms",
        "active_progress_publish_max_ms", "scroll_layout_median_ms", "peak_rss_process_bytes",
    )
    for count in COUNTS:
        baseline = grouped.get(("baseline", count), [])
        candidate = grouped.get(("candidate", count), [])
        quality_reasons = list(global_reasons)
        if len(baseline) != ROUNDS or len(candidate) != ROUNDS:
            quality_reasons.append("fewer than five valid fresh-process rounds for a variant")
        if any(not run["quality"]["startup_inventory_settled"] for run in baseline + candidate):
            quality_reasons.append("startup inventory did not settle before measurement")
        if any(not run["quality"].get("visible_window") or not run["quality"].get("mount_readiness_verified")
               for run in baseline + candidate):
            quality_reasons.append("visible native mount readiness was not verified")
        if is_v3 and any(not run["quality"]["view_did_appear"]
                         or any(run["quality"][key] <= 0 for key in (
                             "mount_viewport_width_points", "mount_viewport_height_points", "mount_scroll_range_points"))
                         for run in baseline + candidate):
            quality_reasons.append("first-visible native viewport readiness was not verified")
        if any(run["environment"].get("thermal_state", 0) >= 2 for run in baseline + candidate):
            quality_reasons.append("serious or critical thermal state observed")
        expanded = all(run["quality"]["history_expanded"] for run in baseline + candidate)
        if uses_expanded_fixture:
            expanded = bool(baseline and candidate) and expanded and all(
                run["configuration"].get("minimum_scroll_range_points") == count * 20
                and (is_v3 or run["quality"].get("initial_scroll_range_points", 0) >= count * 20)
                and run["quality"].get("scroll_range_points", 0) >= count * 20
                and run["quality"].get("scroll_observed_span_points", 0) >= count * 10
                and run["quality"].get("scroll_position_changes", 0) >= 20
                for run in baseline + candidate
            )
            if not expanded:
                quality_reasons.append("initially-expanded native extent and position changes were not verified in every round")
        scroll_verified = bool(baseline and candidate) and expanded and all(
            run["quality"]["native_scroll_found"] and run["quality"]["scroll_range_points"] > 0
            and run["quality"]["scroll_position_changes"] > 0 and len(run["metrics"]["scroll_layout_ms"]) == 30
            for run in baseline + candidate
        )
        metrics_report = {}
        for key in metric_names:
            base = distribution(metric_values(baseline, key))
            new = distribution(metric_values(candidate, key))
            reasons = list(quality_reasons)
            if (key.startswith("active_") or key == "peak_rss_process_bytes") and not expanded:
                reasons.append("expanded-history state was not verified in every round")
            if key.startswith("scroll_") and not scroll_verified:
                reasons.append("expanded native scrolling was not verified in every round")
            if base["unstable"]:
                reasons.append("baseline distribution is unstable")
            if new["unstable"]:
                reasons.append("candidate distribution is unstable")
            delta = None
            if base.get("median", 0) > 0 and "median" in new:
                delta = (new["median"] / base["median"] - 1) * 100
            if reasons or delta is None:
                assessment = "inconclusive"
            elif delta > 10:
                assessment = "potential_proxy_regression"
            else:
                assessment = "within_10_percent_proxy_band"
            metrics_report[key] = {"baseline": base, "candidate": new,
                                   "median_change_percent": delta, "assessment": assessment, "reasons": reasons}
        base_max = max(metric_values(baseline, "max_instrumented_sync_section_ms"), default=0)
        new_max = max(metric_values(candidate, "max_instrumented_sync_section_ms"), default=0)
        if quality_reasons or not expanded or base_max > 100:
            stall_assessment = "inconclusive"
        elif new_max > 100:
            stall_assessment = "investigate_new_over_100ms_in_instrumented_sections"
        else:
            stall_assessment = "no_over_100ms_observed_in_instrumented_sections_only"
        cases.append({"history_count": count, "metrics": metrics_report,
                      "quality_reasons": quality_reasons, "scroll_verified": scroll_verified,
                      "instrumented_sync_sections": {"baseline_max_ms": base_max, "candidate_max_ms": new_max,
                                                     "assessment": stall_assessment}})

    summary = {
        "schema_version": SCHEMAS[version], "harness_version": version,
        "scene": "initially-expanded workspace" if uses_expanded_fixture else "legacy v1 workspace; expansion attempted via AX",
        "progress_updates_per_process": 10 if uses_expanded_fixture else 50,
        "overall_status": "partial_evidence_not_full_UXR18_acceptance",
        "manifest": "manifest.json", "cases": cases, "failed_runs": failures,
        "distribution_policy": {"rounds_per_variant_and_count": ROUNDS, "unstable_if_population_cv_above": MAX_CV,
                                "or_range_over_median_above": MAX_RELATIVE_RANGE,
                                "note": "Operational noise screen chosen for this harness, not a specification acceptance threshold or statistical significance test."},
        "not_measured": ["production launch-to-first-user-interaction", "all main-thread stalls and frame deadlines",
                         "app-only physical memory footprint", "toolbar/window-server presentation", "VoiceOver and full keyboard journey"],
        "limitations": ["Five process runs do not establish statistical significance or causality.",
                        "Do not compare runs collected on different runners as same-machine evidence.",
                        "OS/file caches are not flushed; order alternates between variants.",
                        "Process RSS includes the XCTest process and synthetic fixture objects.",
                        "Publication-to-layout wall proxy includes Task.yield scheduling and deferred work, not continuous main-thread blocking.",
                        "A visible background window does not establish foreground interaction or contrast behavior.",
                        "Do not compare different harness versions, or candidate measurements on different runners, as paired before/after evidence.",
                        "10% assessments apply only to named proxies; they do not pass the complete specification."],
    }
    save_json(directory / "summary.json", summary)
    write_markdown(directory / "summary.md", summary)
    return summary


def write_markdown(path: Path, summary: dict[str, object]) -> None:
    lines = ["# Native workspace presentation measurements", "",
             "Status: **partial evidence; full UXR-18 acceptance is not determined**.", "",
             f"Harness: `{summary['harness_version']}`. Scene: **{summary['scene']}**.", "",
             "Values are medians across five independent test processes per revision and fixture size. "
             f"Each raw JSON retains all {summary['progress_updates_per_process']} progress and 30 scroll samples. "
             "A 10% result applies only to the named proxy. The wall proxy includes Task.yield scheduling; "
             "synchronous layout alone excludes deferred work.", ""]
    for case in summary["cases"]:
        lines += [f"## {case['history_count']} completed history rows + one synthetic active job", "",
                  "| Metric | Baseline median | Candidate median | Change | Assessment |",
                  "| --- | ---: | ---: | ---: | --- |"]
        for name, item in case["metrics"].items():
            base, new = item["baseline"].get("median"), item["candidate"].get("median")
            def number(value: float | None) -> str:
                return "unavailable" if value is None else f"{value:,.3f}"
            delta = item["median_change_percent"]
            lines.append(f"| `{name}` | {number(base)} | {number(new)} | "
                         f"{'unavailable' if delta is None else f'{delta:+.1f}%'} | {item['assessment']} |")
        lines += ["", "`*_bytes` fields are bytes; `*_ms` fields are milliseconds.", "",
                  f"Instrumented sections: `{case['instrumented_sync_sections']['assessment']}`.", ""]
        reasons = sorted({reason for item in case["metrics"].values() for reason in item["reasons"]})
        if reasons:
            lines += ["Reasons limiting comparison:", ""] + [f"- {reason}" for reason in reasons] + [""]
    lines += ["## Limits", ""] + [f"- {item}" for item in summary["limitations"]]
    lines += ["", "Not measured:", ""] + [f"- {item}" for item in summary["not_measured"]]
    if summary["failed_runs"]:
        lines += ["", "## Missing or failed rounds", ""] + [f"- {item}" for item in summary["failed_runs"]]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def run_comparison(args: argparse.Namespace) -> int:
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise ValueError("Run measurements on one Apple Silicon macOS host; --summarize works elsewhere")
    inputs = {"baseline": args.baseline.resolve(), "candidate": args.candidate.resolve()}
    if inputs["baseline"] == inputs["candidate"]:
        raise ValueError("Use separate baseline and candidate input worktrees")
    output = args.output.resolve()
    if (output / "manifest.json").exists():
        raise ValueError("Output already contains a run; choose a new directory to preserve evidence")
    revisions = {label: clean_revision(path) for label, path in inputs.items()}
    expected = capture(["git", "rev-parse", args.baseline_revision], inputs["baseline"])
    if revisions["baseline"] != expected:
        raise ValueError("Baseline worktree HEAD differs from --baseline-revision")
    # Read the committed harness, never an uncommitted caller-side source file.
    payload = subprocess.check_output(["git", "show", f"{revisions['candidate']}:{HARNESS}"], cwd=inputs["candidate"])
    if HARNESS_VERSION.encode("utf-8") not in payload:
        raise ValueError("Candidate commit does not contain the v3 harness")
    env = {key: value for key, value in os.environ.items() if not key.startswith("RECORD_TO_TEXT_PERF")}
    command = [args.swift, "test", "-c", "release", "-Xswiftc", "-DDEBUG", "--filter", FILTER]
    created_at = time.time()
    isolation = {"strategy": "temporary detached measurement worktrees; input worktrees are read-only",
                 "cleanup_complete": False, "cleanup_errors": []}
    manifest = {
        "schema_version": 3, "harness_version": HARNESS_VERSION, "source_fixture": SOURCE_FIXTURE,
        "created_at_epoch": created_at, "fixture_epoch": created_at,
        "baseline_revision": revisions["baseline"], "candidate_revision": revisions["candidate"],
        "harness_sha256": sha256(payload), "swift_version": capture([args.swift, "--version"]),
        "host": {"system": platform.system(), "release": platform.release(), "machine": platform.machine(),
                 "node": platform.node()},
        "progress_updates_per_process": 10, "scroll_samples_per_process": 30,
        "build_command": command, "builds_verified": False, "build_failures": [], "build_runs": [],
        "run_command": command + ["--skip-build"], "runs": [],
        "execution_order": "For each size, five rounds; odd rounds baseline/candidate, even rounds candidate/baseline.",
        "worktree_status": {label: "clean" for label in inputs},
        "measurement_worktrees": isolation, "instrumentation": {},
    }
    save_json(output / "manifest.json", manifest)
    try:
        with isolated_worktrees(inputs, revisions, isolation) as worktrees:
            plans = {label: prepare_instrumentation(path, revisions[label]) for label, path in worktrees.items()}
            for label, path in worktrees.items():
                manifest["instrumentation"][label] = apply_instrumentation(path, label, plans[label], payload, output)
            save_json(output / "manifest.json", manifest)
            for label, path in worktrees.items():
                print(f"Building {label}: Release + DEBUG seam, isolated harness target, initially-expanded source fixture", flush=True)
                code, elapsed = run_logged(command, path, env, output / "logs" / f"build-{label}.log", args.build_timeout)
                build = {"variant": label, "exit_code": code, "elapsed_seconds": elapsed}
                manifest["build_runs"].append(build)
                if code:
                    manifest["build_failures"].append(build)
                save_json(output / "manifest.json", manifest)
            manifest["builds_verified"] = not manifest["build_failures"]
            save_json(output / "manifest.json", manifest)
            if manifest["builds_verified"]:
                for count in COUNTS:
                    for round_number in range(1, ROUNDS + 1):
                        order = ("baseline", "candidate") if round_number % 2 else ("candidate", "baseline")
                        for label in order:
                            hashes = {record["path"]: record["patched_sha256"] for record in manifest["instrumentation"][label]}
                            for relative, expected_hash in hashes.items():
                                if sha256((worktrees[label] / relative).read_bytes()) != expected_hash:
                                    raise ValueError(f"Instrumented source changed before measurement: {label}/{relative}")
                            if sha256((worktrees[label] / HARNESS).read_bytes()) != manifest["harness_sha256"]:
                                raise ValueError("Identical measurement harness changed after build")
                            name = f"{label}-{count}-round-{round_number}"
                            relative_result = Path("raw") / f"{name}.json"
                            relative_log = Path("logs") / f"{name}.log"
                            measurement_env = dict(env, RECORD_TO_TEXT_PERF="1", RECORD_TO_TEXT_PERF_VARIANT=label,
                                RECORD_TO_TEXT_PERF_HISTORY_COUNT=str(count), RECORD_TO_TEXT_PERF_ROUND=str(round_number),
                                RECORD_TO_TEXT_PERF_FIXTURE_EPOCH=str(manifest["fixture_epoch"]),
                                RECORD_TO_TEXT_PERF_SOURCE_FIXTURE=SOURCE_FIXTURE,
                                RECORD_TO_TEXT_PERF_UI_PATCH_SHA256=hashes[str(UI_SOURCE)],
                                RECORD_TO_TEXT_PERF_PACKAGE_PATCH_SHA256=hashes["Package.swift"],
                                RECORD_TO_TEXT_PERF_RESULT=str(output / relative_result))
                            print(f"Measuring {name} in a new test process", flush=True)
                            code, elapsed = run_logged(command + ["--skip-build"], worktrees[label], measurement_env,
                                                       output / relative_log, args.run_timeout)
                            manifest["runs"].append({"variant": label, "history_count": count, "round": round_number,
                                "result": str(relative_result), "log": str(relative_log), "exit_code": code,
                                "swift_test_process_wall_seconds": elapsed})
                            save_json(output / "manifest.json", manifest)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        manifest["runner_error"] = str(error)
        raise
    finally:
        # The context manager removes only the temporary worktrees it created.
        # No source edits, builds or cleanup writes target the caller's checkout.
        save_json(output / "manifest.json", manifest)
    summary = summarize(output)
    print(f"Evidence: {output / 'summary.md'}", flush=True)
    print("Initially-expanded presentation proxies do not determine full UXR-18 acceptance.", flush=True)
    return 2 if manifest["build_failures"] or summary["failed_runs"] else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, help="Existing detached baseline worktree")
    parser.add_argument("--candidate", type=Path, default=Path.cwd())
    parser.add_argument("--baseline-revision", default=DEFAULT_BASELINE)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--summarize", type=Path, metavar="RESULT_DIRECTORY", help="Recompute JSON/Markdown summary without running Swift")
    parser.add_argument("--swift", default="swift")
    parser.add_argument("--build-timeout", type=int, default=1800)
    parser.add_argument("--run-timeout", type=int, default=180)
    args = parser.parse_args()
    try:
        if args.summarize:
            summarize(args.summarize.resolve())
            return 0
        if not args.baseline or not args.output:
            parser.error("--baseline and --output are required for measurement")
        return run_comparison(args)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"Performance harness: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
