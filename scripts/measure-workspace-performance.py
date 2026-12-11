#!/usr/bin/env python3
"""Run identical native presentation proxies in two worktrees on one macOS host.

Default run: two release builds, then 5 independent test processes per variant
and history count. This script never declares the full UXR-18 acceptance passed.
Uses only Python's standard library. See docs/performance-measurement.md.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import signal
import statistics
import subprocess
import sys
import time


HARNESS = Path("Tests/RecordToTextCoreTests/WorkspacePerformanceTests.swift")
FILTER = "WorkspacePerformanceTests/testMeasureWorkspacePresentation"
DEFAULT_BASELINE = "cc51ca8c53bfe756958e3938581600cc2459730f"
COUNTS = (100, 500)
ROUNDS = 5
MAX_CV = 0.20
MAX_RELATIVE_RANGE = 0.50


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


def read_run(directory: Path, entry: dict[str, object]) -> tuple[dict[str, object] | None, str | None]:
    if entry.get("exit_code") != 0:
        return None, f"test process exit code {entry.get('exit_code')}"
    try:
        data = json.loads((directory / str(entry["result"])).read_text(encoding="utf-8"))
        if data["schema_version"] != 1 or data["harness_version"] != "workspace-presentation-v1":
            raise ValueError("Unsupported harness schema")
        for key in ("variant", "history_count", "round"):
            if data[key] != entry[key]:
                raise ValueError(f"Result identity mismatch: {key}")
        metrics = data["metrics"]
        for key in ("active_progress_publish_ms", "active_progress_layout_ms", "active_update_to_layout_wall_proxy_ms"):
            finite_numbers(metrics[key], 50)
        finite_numbers(metrics["scroll_layout_ms"])
        for key in ("mount_first_render_proxy_ms", "peak_rss_process_bytes", "max_instrumented_sync_section_ms"):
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
    grouped: dict[tuple[str, int], list[dict[str, object]]] = {}
    failures = []
    all_runs = []
    for entry in manifest.get("runs", []):
        data, error = read_run(directory, entry)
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

    cases = []
    metric_names = (
        "mount_first_render_proxy_ms", "active_progress_layout_median_ms", "active_progress_layout_max_ms",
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
        if any(run["environment"].get("thermal_state", 0) >= 2 for run in baseline + candidate):
            quality_reasons.append("serious or critical thermal state observed")
        expanded = all(run["quality"]["history_expanded"] for run in baseline + candidate)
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
        "schema_version": 1, "overall_status": "partial_evidence_not_full_UXR18_acceptance",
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
                        "10% assessments apply only to named proxies; they do not pass the complete specification."],
    }
    save_json(directory / "summary.json", summary)
    write_markdown(directory / "summary.md", summary)
    return summary


def write_markdown(path: Path, summary: dict[str, object]) -> None:
    lines = ["# Native workspace presentation measurements", "",
             "Status: **partial evidence; full UXR-18 acceptance is not determined**.", "",
             "Values are medians across five independent test processes per revision and fixture size. "
             "Each raw JSON retains all 50 progress and 30 scroll samples. A 10% result applies only to the named proxy.", ""]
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
    baseline, candidate = args.baseline.resolve(), args.candidate.resolve()
    if baseline == candidate:
        raise ValueError("Use separate baseline and candidate worktrees")
    output = args.output.resolve()
    if (output / "manifest.json").exists():
        raise ValueError("Output already contains a run; choose a new directory to preserve evidence")
    expected = capture(["git", "rev-parse", args.baseline_revision], baseline)
    baseline_revision = capture(["git", "rev-parse", "HEAD"], baseline)
    if baseline_revision != expected:
        raise ValueError("Baseline worktree HEAD differs from --baseline-revision")
    baseline_status = capture(["git", "status", "--porcelain", "--untracked-files=all"], baseline)
    if any(line[3:] != str(HARNESS) for line in baseline_status.splitlines()):
        raise ValueError("Baseline worktree has changes beyond the identical measurement harness")
    payload = (candidate / HARNESS).read_bytes()
    target = baseline / HARNESS
    if target.exists() and target.read_bytes() != payload:
        raise ValueError("Baseline already has a different harness; resolve it explicitly before running")
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(payload)
    env = {key: value for key, value in os.environ.items() if not key.startswith("RECORD_TO_TEXT_PERF")}
    command = [args.swift, "test", "-c", "release", "-Xswiftc", "-DDEBUG", "--filter", FILTER]
    manifest = {
        "schema_version": 1, "created_at_epoch": time.time(), "fixture_epoch": time.time(),
        "baseline_revision": baseline_revision, "candidate_revision": capture(["git", "rev-parse", "HEAD"], candidate),
        "harness_sha256": hashlib.sha256(payload).hexdigest(), "swift_version": capture([args.swift, "--version"]),
        "host": {"system": platform.system(), "release": platform.release(), "machine": platform.machine(),
                 "node": platform.node()},
        "build_command": command, "builds_verified": False, "build_failures": [],
        "run_command": command + ["--skip-build"], "runs": [],
        "execution_order": "For each size, five rounds; odd rounds baseline/candidate, even rounds candidate/baseline.",
        "worktree_status": {label: capture(["git", "status", "--short"], path)
                            for label, path in (("baseline", baseline), ("candidate", candidate))},
    }
    save_json(output / "manifest.json", manifest)
    if not args.skip_build:
        for label, path in (("baseline", baseline), ("candidate", candidate)):
            print(f"Building {label}: Release + existing DEBUG test seam", flush=True)
            code, elapsed = run_logged(command, path, env, output / "logs" / f"build-{label}.log", args.build_timeout)
            if code:
                manifest["build_failures"].append({"variant": label, "exit_code": code, "elapsed_seconds": elapsed})
            save_json(output / "manifest.json", manifest)
        if manifest["build_failures"]:
            summarize(output)
            return 2
        manifest["builds_verified"] = True
    save_json(output / "manifest.json", manifest)

    worktrees = {"baseline": baseline, "candidate": candidate}
    for count in COUNTS:
        for round_number in range(1, ROUNDS + 1):
            order = ("baseline", "candidate") if round_number % 2 else ("candidate", "baseline")
            for label in order:
                name = f"{label}-{count}-round-{round_number}"
                relative_result = Path("raw") / f"{name}.json"
                relative_log = Path("logs") / f"{name}.log"
                measurement_env = dict(env, RECORD_TO_TEXT_PERF="1", RECORD_TO_TEXT_PERF_VARIANT=label,
                    RECORD_TO_TEXT_PERF_HISTORY_COUNT=str(count), RECORD_TO_TEXT_PERF_ROUND=str(round_number),
                    RECORD_TO_TEXT_PERF_FIXTURE_EPOCH=str(manifest["fixture_epoch"]),
                    RECORD_TO_TEXT_PERF_RESULT=str(output / relative_result))
                print(f"Measuring {name} in a new test process", flush=True)
                code, elapsed = run_logged(command + ["--skip-build"], worktrees[label], measurement_env,
                                           output / relative_log, args.run_timeout)
                manifest["runs"].append({"variant": label, "history_count": count, "round": round_number,
                    "result": str(relative_result), "log": str(relative_log), "exit_code": code,
                    "swift_test_process_wall_seconds": elapsed})
                save_json(output / "manifest.json", manifest)
    summary = summarize(output)
    print(f"Evidence: {output / 'summary.md'}", flush=True)
    print("These presentation proxies do not determine full UXR-18 acceptance.", flush=True)
    return 2 if summary["failed_runs"] else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, help="Existing detached baseline worktree")
    parser.add_argument("--candidate", type=Path, default=Path.cwd())
    parser.add_argument("--baseline-revision", default=DEFAULT_BASELINE)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--summarize", type=Path, metavar="RESULT_DIRECTORY", help="Recompute JSON/Markdown summary without running Swift")
    parser.add_argument("--swift", default="swift")
    parser.add_argument("--skip-build", action="store_true", help="Use prebuilt test bundles; reports build provenance as unverified")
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
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Performance harness: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
