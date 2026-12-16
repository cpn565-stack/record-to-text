#!/usr/bin/env python3
"""Metal-free contract tests for the MLX helper's outer transcription loop."""

from __future__ import annotations

from contextlib import nullcontext
from pathlib import Path
import hashlib
import io
import json
import os
import struct
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


RESOURCE_DIRECTORY = (
    Path(__file__).parents[1]
    / "Sources"
    / "RecordToTextApp"
    / "Resources"
)
sys.path.insert(0, str(RESOURCE_DIRECTORY))

import qwen_asr_local_checkpoint as cp  # noqa: E402

# The runner reserves stdout for JSONL at import time. Restore the test runner's
# stdout immediately after import; emit() is replaced in each test below.
_ORIGINAL_STDOUT_FD = os.dup(sys.stdout.fileno())
try:
    import qwen_asr_mlx_runner as mlx_runner  # noqa: E402
finally:
    os.dup2(_ORIGINAL_STDOUT_FD, sys.stdout.fileno())
    os.close(_ORIGINAL_STDOUT_FD)


class FakeResult:
    def __init__(self, text: str, generation_tokens: int = 1) -> None:
        self.text = text
        self.generation_tokens = generation_tokens


class FakeAudio:
    """Sliceable audio stand-in so 16 kHz v2 tests avoid large sample lists."""

    def __init__(self, start: int, length: int) -> None:
        self.start = start
        self.length = length

    def __len__(self) -> int:
        return self.length

    def __getitem__(self, item: slice) -> "FakeAudio":
        start, stop, step = item.indices(self.length)
        if step != 1:
            raise ValueError("strided slicing is not expected")
        return FakeAudio(self.start + start, max(0, stop - start))


class FakeModel:
    sample_rate = 1

    def __init__(self, results, *, sample_rate: int = 1) -> None:
        self._results = iter(results)
        self.chunk_lengths = []
        self.sample_rate = sample_rate

    def generate(self, _span, **_arguments):
        self.chunk_lengths.append(len(_span))
        result = next(self._results)
        if isinstance(result, BaseException):
            raise result
        return result


class MLXRunnerTests(unittest.TestCase):
    prompt = "這是一段中文會議錄音。請忠實轉錄音訊內容，不要摘要、改寫、刪除或補充。"

    def make_request(self, directory: str) -> dict[str, object]:
        root = Path(directory)
        audio = root / "input.wav"
        audio.write_bytes(b"fake wav")
        return {
            "jobID": "test-job",
            "audioPath": str(audio),
            "outputPath": str(root / "transcript.txt"),
            "modelID": "mlx-community/Qwen3-ASR-1.7B-8bit",
            "modelRevision": "a" * 40,
            "language": "Chinese",
            "prompt": self.prompt,
            "terms": [],
            "modelCacheDirectory": str(root / "models"),
            "offline": True,
            "allowMissingPrompt": False,
            "maximumTokens": 10,
            "chunkDurationSeconds": 2,
        }

    def run_with_fake_runtime(
        self,
        request,
        model,
        events,
        *,
        audio_length=4,
        audio=None,
        runtime_capability=(True, False),
    ):
        utils = types.ModuleType("mlx_audio.stt.utils")
        utils.load_audio = (
            (lambda _path: audio)
            if audio is not None
            else (lambda _path: list(range(audio_length)))
        )
        mlx_audio = types.ModuleType("mlx_audio")
        mlx_audio_stt = types.ModuleType("mlx_audio.stt")

        with patch.dict(
            sys.modules,
            {
                "mlx_audio": mlx_audio,
                "mlx_audio.stt": mlx_audio_stt,
                "mlx_audio.stt.utils": utils,
            },
        ), patch.object(mlx_runner, "emit", side_effect=lambda event_type, **payload: events.append((event_type, payload))), patch.object(
            mlx_runner,
            "static_capability",
            return_value=(True, False),
        ), patch.object(
            mlx_runner,
            "load_model_once",
            return_value=(model, *runtime_capability),
        ), patch.object(
            mlx_runner,
            "heartbeat",
            side_effect=lambda _message: nullcontext(),
        ):
            return mlx_runner.transcribe(request)

    def test_missing_checkpoint_v2_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            request = self.make_request(directory)
            with self.assertRaisesRegex(ValueError, "checkpointV2 is required"):
                mlx_runner.validate_request(request)
            events: list[tuple[str, dict]] = []
            model = FakeModel([FakeResult("應被拒絕")])
            with self.assertRaisesRegex(ValueError, "checkpointV2 is required"):
                self.run_with_fake_runtime(request, model, events)
            self.assertEqual(model.chunk_lengths, [])
            self.assertFalse(Path(request["outputPath"]).exists())

    def test_invalid_time_offset_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            request = self.make_request(directory)
            request["checkpointV2"] = self.checkpoint_v2_block(
                directory, prompt_channel=mlx_runner.PROMPT_CHANNEL_SYSTEM
            )
            for offset in [-1, float("nan"), float("inf"), True, "120"]:
                with self.subTest(offset=offset):
                    request["timeOffsetSeconds"] = offset
                    with self.assertRaisesRegex(ValueError, "timeOffsetSeconds"):
                        mlx_runner.validate_request(request)

    def checkpoint_v2_block(self, directory: str, *, prompt_channel: str) -> dict:
        """A syntactically valid block; the coordinates are never reached here.

        The prompt channel is asserted before any audio is decoded, so these
        tests need the field validated but not a real plan on disk.
        """
        return {
            "directory": str(Path(directory) / "local-checkpoint-v2"),
            "rootID": "root-fixture0000000",
            "planID": "plan-" + "0" * 59,
            "identityDigest": "i" * 64,
            "sampleRate": 16_000,
            "audioStartSample": 0,
            "workStartSample": 0,
            "workEndSample": 4,
            "promptChannel": prompt_channel,
        }

    def test_a_checkpoint_declaring_another_channel_is_refused(self):
        """The frozen identity says the glossary travelled as a system prompt.

        Running it through `context` instead would write differently-conditioned
        text into leaves that a later resume treats as already proven.
        """
        with tempfile.TemporaryDirectory() as directory:
            request = self.make_request(directory)
            request["checkpointV2"] = self.checkpoint_v2_block(
                directory, prompt_channel=mlx_runner.PROMPT_CHANNEL_CONTEXT
            )
            model = FakeModel([FakeResult("文字")])
            with self.assertRaises(mlx_runner.CheckpointContractError) as caught:
                self.run_with_fake_runtime(request, model, [])
            self.assertEqual(caught.exception.code, "local_identity_mismatch")
            self.assertEqual(model.chunk_lengths, [], "no audio may be transcribed")

    def test_a_runtime_that_lost_the_declared_channel_is_refused(self):
        """Static capability promised system_prompt; the loaded model has neither.

        A downgraded MLX-Audio must not quietly produce glossary-free text under
        a checkpoint that claims the glossary was applied.
        """
        with tempfile.TemporaryDirectory() as directory:
            request = self.make_request(directory)
            request["checkpointV2"] = self.checkpoint_v2_block(
                directory, prompt_channel=mlx_runner.PROMPT_CHANNEL_SYSTEM
            )
            model = FakeModel([FakeResult("文字")])
            with self.assertRaises(mlx_runner.CheckpointContractError) as caught:
                self.run_with_fake_runtime(
                    request, model, [], runtime_capability=(False, False)
                )
            self.assertEqual(caught.exception.code, "local_identity_mismatch")
            self.assertEqual(model.chunk_lengths, [])

    def test_configure_environment_clears_offline_flags_when_switching_online(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {}, clear=False):
            offline_req = self.make_request(directory)
            offline_req["offline"] = True
            mlx_runner.configure_environment(offline_req)
            self.assertEqual(os.environ.get("HF_HUB_OFFLINE"), "1")
            self.assertEqual(os.environ.get("TRANSFORMERS_OFFLINE"), "1")

            online_req = dict(offline_req)
            online_req["offline"] = False
            mlx_runner.configure_environment(online_req)
            self.assertNotIn("HF_HUB_OFFLINE", os.environ)
            self.assertNotIn("TRANSFORMERS_OFFLINE", os.environ)

    def test_load_model_once_releases_previous_cached_model_before_loading_next(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            model_dir_a = Path(directory) / "model-a"
            model_dir_b = Path(directory) / "model-b"
            model_dir_a.mkdir()
            model_dir_b.mkdir()

            observed_cache_during_second_load: list[object] = []
            clear_cache_calls: list[str] = []

            def fake_load_model(reference: str):
                if reference == str(model_dir_b):
                    observed_cache_during_second_load.append(mlx_runner._MODEL_CACHE)
                return FakeModel([FakeResult("ok")])

            utils = types.ModuleType("mlx_audio.stt.utils")
            utils.load_model = fake_load_model
            mlx_audio = types.ModuleType("mlx_audio")
            mlx_audio_stt = types.ModuleType("mlx_audio.stt")
            mlx_mod = types.ModuleType("mlx")
            mlx_core = types.ModuleType("mlx.core")
            mlx_core.clear_cache = lambda: clear_cache_calls.append("cleared")
            mlx_mod.core = mlx_core

            old_cache = mlx_runner._MODEL_CACHE
            try:
                mlx_runner._MODEL_CACHE = None
                with patch.dict(
                    sys.modules,
                    {
                        "mlx_audio": mlx_audio,
                        "mlx_audio.stt": mlx_audio_stt,
                        "mlx_audio.stt.utils": utils,
                        "mlx": mlx_mod,
                        "mlx.core": mlx_core,
                    },
                ), patch.object(mlx_runner, "emit"), patch.object(
                    mlx_runner, "heartbeat", side_effect=lambda _msg: nullcontext()
                ), patch.object(mlx_runner.gc, "collect", wraps=mlx_runner.gc.collect) as gc_spy:
                    req_a = self.make_request(directory)
                    req_a["modelID"] = str(model_dir_a)
                    req_a["modelRevision"] = "rev-a"
                    mlx_runner.load_model_once(req_a)
                    self.assertIsNotNone(mlx_runner._MODEL_CACHE)

                    req_b = dict(req_a)
                    req_b["modelID"] = str(model_dir_b)
                    req_b["modelRevision"] = "rev-b"
                    mlx_runner.load_model_once(req_b)

                    self.assertEqual(observed_cache_during_second_load, [None])
                    self.assertGreaterEqual(gc_spy.call_count, 1)
                    self.assertEqual(clear_cache_calls, ["cleared"])
                    self.assertEqual(mlx_runner._MODEL_CACHE[0], str(model_dir_b))
            finally:
                mlx_runner._MODEL_CACHE = old_cache

    def _build_v2_three_leaf_request(
        self,
        directory: str,
        *,
        silence_intervals: list[tuple[int, int]] | None = None,
        display_groups: list[dict[str, object]] | None = None,
    ) -> tuple[dict[str, object], Path, int]:
        root = Path(directory)
        sample_rate = 16_000
        leaf_samples = 40 * sample_rate
        total_samples = 3 * leaf_samples
        root_id = "root-ac05fixture000"
        plan_id = "plan-" + "0" * 59
        chunks = [
            ("node-1111111111111111", 0, leaf_samples),
            ("node-2222222222222222", leaf_samples, 2 * leaf_samples),
            ("node-3333333333333333", 2 * leaf_samples, total_samples),
        ]

        request = self.make_request(directory)
        audio = Path(str(request["audioPath"]))
        payload = struct.pack("<h", 7) * total_samples
        fmt = b"fmt " + struct.pack(
            "<IHHIIHH", 16, 1, 1, sample_rate, sample_rate * 2, 2, 16
        )
        data = b"data" + struct.pack("<I", len(payload)) + payload
        body = fmt + data
        audio.write_bytes(b"RIFF" + struct.pack("<I", 4 + len(body)) + b"WAVE" + body)
        pcm_sha256 = hashlib.sha256(payload).hexdigest()

        v2 = root / "local-checkpoint-v2"
        (v2 / "roots").mkdir(parents=True)
        (v2 / "audio").mkdir(parents=True)

        norm_profile = {
            "version": "rec2t-local-normalize-v1",
            "sampleRate": sample_rate,
            "channels": 1,
            "codec": "pcm_s16le",
            "byteOrder": "little",
            "trackSelection": "a:0",
            "stripVideo": True,
            "sliceSeek": "input-seek-on-source",
            "rootExtraction": "output-seek-on-normalized-pcm",
        }
        norm_digest = cp.sha256_text(cp.canonical_dumps(norm_profile))
        identity = {
            "schemaVersion": cp.SCHEMA_VERSION,
            "jobID": "test-job",
            "source": {
                "sourceSHA256": "f" * 64,
                "sourceByteCount": 1_000_000,
                "workStartSample": 0,
                "workEndSample": total_samples,
            },
            "normalizationProfile": norm_profile,
            "inference": {"modelID": "mlx-community/Qwen3-ASR-1.7B-8bit"},
        }
        identity_bytes = cp.canonical_dumps(identity).encode("utf-8")
        cp.atomic_write_bytes(identity_bytes, v2 / "identity.json")
        identity_digest = hashlib.sha256(identity_bytes).hexdigest()

        manifest: dict[str, object] = {
            "schemaVersion": cp.SCHEMA_VERSION,
            "jobID": "test-job",
            "identityDigest": identity_digest,
            "inferenceDigest": "inf-" + "0" * 60,
            "normalizationDigest": norm_digest,
            "sampleRate": sample_rate,
            "workStartSample": 0,
            "workEndSample": total_samples,
            "planID": plan_id,
            "plannerVersion": "local-fixed-v2",
            "roots": [
                {
                    "rootID": root_id,
                    "order": 0,
                    "startSample": 0,
                    "endSample": total_samples,
                    "pcmSHA256": pcm_sha256,
                    "audioRelativePath": f"audio/{root_id}.wav",
                    "stateRelativePath": f"roots/{root_id}.json",
                    "initialChunks": [
                        {"nodeID": node_id, "startSample": start, "endSample": end}
                        for node_id, start, end in chunks
                    ],
                }
            ],
            "displayGroups": (
                display_groups
                if display_groups is not None
                else [{"groupID": "group-0", "startSample": 0, "endSample": total_samples}]
            ),
            "createdAt": "2026-12-08T00:00:00Z",
        }

        if silence_intervals is not None:
            silence_payload = {
                "schemaVersion": cp.SCHEMA_VERSION,
                "plannerVersion": "local-silence-v1",
                "enabled": True,
                "detector": "ffmpeg-silencedetect",
                "thresholds": {
                    "maximumRootSeconds": "1200.000000",
                    "outerSearchSeconds": "30.000000",
                    "displayGroupSeconds": "600.000000",
                    "displaySearchSeconds": "5.000000",
                    "chunkSeconds": "120.000000",
                    "innerSearchSeconds": "5.000000",
                    "minimumChildSeconds": "30.000000",
                    "maximumIntervalCount": 100000,
                    "noiseProfile": "-35dB",
                    "minimumSilenceDurationSeconds": "0.350000",
                    "recursiveSearchSeconds": "5.000000",
                },
                "coveredStartSample": 0,
                "coveredEndSample": total_samples,
                "sourceSHA256": "f" * 64,
                "scanPCMSHA256": pcm_sha256,
                "normalizationDigest": norm_digest,
                "scanCount": 1,
                "cacheHitCount": 0,
                "outerSilenceCuts": 0,
                "outerFallbacks": 0,
                "innerSilenceCuts": 0,
                "innerFallbacks": 0,
                "scannedAudioSeconds": "120.000000",
                "scanElapsedMilliseconds": "1.000000",
                "truncated": False,
                "intervals": [
                    {"startSample": start, "endSample": end}
                    for start, end in silence_intervals
                ],
            }
            silence_bytes = cp.canonical_dumps(silence_payload).encode("utf-8")
            cp.atomic_write_bytes(silence_bytes, v2 / "silence-plan.json")
            manifest["plannerVersion"] = "local-silence-v1"
            manifest["normalizedPCMSHA256"] = pcm_sha256
            manifest["silencePlanRelativePath"] = "silence-plan.json"
            manifest["silencePlanDigest"] = hashlib.sha256(silence_bytes).hexdigest()

        cp.atomic_write_bytes(
            cp.canonical_dumps(manifest).encode("utf-8"),
            v2 / "manifest.json",
        )

        request["checkpointV2"] = {
            "directory": str(v2),
            "rootID": root_id,
            "planID": plan_id,
            "identityDigest": identity_digest,
            "sampleRate": sample_rate,
            "audioStartSample": 0,
            "workStartSample": 0,
            "workEndSample": total_samples,
            "promptChannel": mlx_runner.PROMPT_CHANNEL_SYSTEM,
        }
        return request, v2 / f"roots/{root_id}.json", total_samples

    def test_v2_verified_silence_prompt_echo_leaf_completes_valid_transcript(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            leaf_samples = 40 * 16_000
            request, state_path, total_samples = self._build_v2_three_leaf_request(
                directory,
                silence_intervals=[(leaf_samples, 2 * leaf_samples)],
            )
            events: list[tuple[str, dict]] = []
            model = FakeModel(
                [
                    FakeResult("第一段正常語音。"),
                    FakeResult(self.prompt),
                    FakeResult("第三段正常語音。"),
                ],
                sample_rate=16_000,
            )

            self.run_with_fake_runtime(
                request,
                model,
                events,
                audio=FakeAudio(0, total_samples),
            )

            state = json.loads(state_path.read_text(encoding="utf-8"))
            by_id = {node["nodeID"]: node for node in state["nodes"]}
            self.assertEqual(by_id["node-1111111111111111"]["state"], cp.STATE_COMPLETED)
            self.assertEqual(
                by_id["node-2222222222222222"]["state"],
                cp.STATE_VERIFIED_SILENCE,
            )
            self.assertIsNotNone(
                by_id["node-2222222222222222"]["result"]["silenceEvidence"]
            )
            self.assertEqual(by_id["node-3333333333333333"]["state"], cp.STATE_COMPLETED)

            output = Path(request["outputPath"])
            self.assertTrue(output.is_file())
            self.assertEqual(
                output.read_text(encoding="utf-8"),
                "[00:00:00 - 00:02:00]\n\n第一段正常語音。第三段正常語音。",
            )
            self.assertFalse(output.with_name(f"{output.name}.partial.txt").exists())
            completed = [payload for kind, payload in events if kind == "completed"]
            self.assertEqual(len(completed), 1)
            self.assertFalse(completed[0]["containsSkippedAudio"])
            self.assertFalse(any(kind == "error" for kind, _ in events))

    def test_v2_unverified_prompt_echo_leaf_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            request, state_path, total_samples = self._build_v2_three_leaf_request(
                directory,
                silence_intervals=None,
            )
            events: list[tuple[str, dict]] = []
            model = FakeModel(
                [
                    FakeResult("第一段正常語音。"),
                    FakeResult(self.prompt),
                    FakeResult("第三段正常語音。"),
                ],
                sample_rate=16_000,
            )

            with self.assertRaises(cp.CheckpointContractError) as caught:
                self.run_with_fake_runtime(
                    request,
                    model,
                    events,
                    audio=FakeAudio(0, total_samples),
                )

            self.assertEqual(caught.exception.code, "local_empty_unverified")
            state = json.loads(state_path.read_text(encoding="utf-8"))
            by_id = {node["nodeID"]: node for node in state["nodes"]}
            self.assertEqual(by_id["node-1111111111111111"]["state"], cp.STATE_COMPLETED)
            self.assertEqual(by_id["node-2222222222222222"]["state"], cp.STATE_FAILED)
            output = Path(request["outputPath"])
            self.assertFalse(output.exists())
            partial = output.with_name(f"{output.name}.partial.txt")
            self.assertTrue(partial.is_file())
            self.assertIn("第一段正常語音。", partial.read_text(encoding="utf-8"))
            self.assertNotIn("completed", [kind for kind, _ in events])

    def test_v2_empty_final_text_with_non_silence_leaf_and_echo_only_emits_prompt_echo_only(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as directory:
            leaf_samples = 40 * 16_000
            request, _state_path, total_samples = self._build_v2_three_leaf_request(
                directory,
                silence_intervals=[(leaf_samples, 2 * leaf_samples)],
                display_groups=[],
            )
            events: list[tuple[str, dict]] = []
            model = FakeModel(
                [
                    FakeResult("第一段正常語音。"),
                    FakeResult(self.prompt),
                    FakeResult("第三段正常語音。"),
                ],
                sample_rate=16_000,
            )

            with self.assertRaises(SystemExit) as caught:
                self.run_with_fake_runtime(
                    request,
                    model,
                    events,
                    audio=FakeAudio(0, total_samples),
                )

            self.assertEqual(caught.exception.code, 2)
            self.assertFalse(Path(request["outputPath"]).exists())
            self.assertIn(
                (
                    "error",
                    {
                        "code": "prompt_echo_only",
                        "message": "模型只回吐了送入的 Prompt／詞庫，沒有產生可用逐字稿。",
                        "recoverable": True,
                    },
                ),
                events,
            )

    def test_release_mlx_transient_cache_prefers_mx_clear_cache_and_keeps_model_cache(
        self,
    ) -> None:
        calls: list[str] = []
        mlx_mod = types.ModuleType("mlx")
        mlx_core = types.ModuleType("mlx.core")
        mlx_metal = types.SimpleNamespace(
            clear_cache=lambda: calls.append("mx.metal.clear_cache")
        )
        mlx_core.clear_cache = lambda: calls.append("mx.clear_cache")
        mlx_core.metal = mlx_metal
        mlx_mod.core = mlx_core

        sentinel = ("model-id", "rev", object(), True, False)
        old_cache = mlx_runner._MODEL_CACHE
        try:
            mlx_runner._MODEL_CACHE = sentinel
            with patch.dict(
                sys.modules,
                {"mlx": mlx_mod, "mlx.core": mlx_core},
            ), patch.object(mlx_runner.gc, "collect") as gc_mock:
                mlx_runner.release_mlx_transient_cache()

            self.assertEqual(gc_mock.call_count, 1)
            self.assertEqual(calls, ["mx.clear_cache"])
            self.assertIs(mlx_runner._MODEL_CACHE, sentinel)
        finally:
            mlx_runner._MODEL_CACHE = old_cache

    def test_release_mlx_transient_cache_falls_back_to_mx_metal_clear_cache(
        self,
    ) -> None:
        calls: list[str] = []
        mlx_mod = types.ModuleType("mlx")
        mlx_core = types.ModuleType("mlx.core")
        mlx_core.metal = types.SimpleNamespace(
            clear_cache=lambda: calls.append("mx.metal.clear_cache")
        )
        mlx_mod.core = mlx_core

        sentinel = ("model-id", "rev", object(), True, False)
        old_cache = mlx_runner._MODEL_CACHE
        try:
            mlx_runner._MODEL_CACHE = sentinel
            with patch.dict(
                sys.modules,
                {"mlx": mlx_mod, "mlx.core": mlx_core},
            ), patch.object(mlx_runner.gc, "collect") as gc_mock:
                mlx_runner.release_mlx_transient_cache()

            self.assertEqual(gc_mock.call_count, 1)
            self.assertEqual(calls, ["mx.metal.clear_cache"])
            self.assertIs(mlx_runner._MODEL_CACHE, sentinel)
        finally:
            mlx_runner._MODEL_CACHE = old_cache

    def test_release_mlx_transient_cache_ignores_missing_mlx_or_clear_errors(
        self,
    ) -> None:
        def failing_clear() -> None:
            raise RuntimeError("metal unavailable")

        mlx_mod = types.ModuleType("mlx")
        mlx_core = types.ModuleType("mlx.core")
        mlx_core.clear_cache = failing_clear
        mlx_mod.core = mlx_core

        with patch.dict(
            sys.modules,
            {"mlx": mlx_mod, "mlx.core": mlx_core},
        ), patch.object(mlx_runner.gc, "collect") as gc_mock:
            mlx_runner.release_mlx_transient_cache()
        self.assertEqual(gc_mock.call_count, 1)

        with patch.dict(
            sys.modules,
            {"mlx": None, "mlx.core": None},
        ), patch.object(mlx_runner.gc, "collect") as gc_mock:
            mlx_runner.release_mlx_transient_cache()
        self.assertEqual(gc_mock.call_count, 1)

    def test_serve_releases_mlx_transient_cache_after_each_request_and_keeps_model_cache(
        self,
    ) -> None:
        clear_calls: list[str] = []
        handled_requests: list[str] = []
        mlx_mod = types.ModuleType("mlx")
        mlx_core = types.ModuleType("mlx.core")
        mlx_core.clear_cache = lambda: clear_calls.append("cleared")
        mlx_mod.core = mlx_core

        def fake_transcribe(request: dict[str, object]) -> None:
            job_id = str(request["jobID"])
            handled_requests.append(job_id)
            if job_id == "job-exit":
                raise SystemExit(2)

        stdin_lines = "\n".join(
            [
                json.dumps({"jobID": "job-1"}),
                "   ",
                json.dumps({"jobID": "job-2"}),
                json.dumps({"jobID": "job-exit"}),
            ]
        ) + "\n"

        sentinel = ("mlx-community/Qwen3-ASR-1.7B-8bit", "rev-1", object(), True, False)
        old_cache = mlx_runner._MODEL_CACHE
        try:
            mlx_runner._MODEL_CACHE = sentinel
            with patch.dict(
                sys.modules,
                {"mlx": mlx_mod, "mlx.core": mlx_core},
            ), patch.object(sys, "stdin", io.StringIO(stdin_lines)), patch.object(
                mlx_runner, "transcribe", side_effect=fake_transcribe
            ), patch.object(
                mlx_runner,
                "release_mlx_transient_cache",
                wraps=mlx_runner.release_mlx_transient_cache,
            ) as release_spy, patch.object(
                mlx_runner.gc, "collect"
            ) as gc_mock:
                exit_code = mlx_runner.serve()

            self.assertEqual(exit_code, 0)
            self.assertEqual(handled_requests, ["job-1", "job-2", "job-exit"])
            self.assertEqual(release_spy.call_count, 3)
            self.assertEqual(gc_mock.call_count, 3)
            self.assertEqual(len(clear_calls), 3)
            self.assertIs(mlx_runner._MODEL_CACHE, sentinel)
        finally:
            mlx_runner._MODEL_CACHE = old_cache


if __name__ == "__main__":
    unittest.main()
