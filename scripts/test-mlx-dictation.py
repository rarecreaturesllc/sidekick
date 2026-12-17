"""Offline worker tests. Run using Sidekick's bundled python3 -IB."""
import base64
import io
import json
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np

script = Path(__file__).with_name("mlx-dictation.py")
worker = runpy.run_path(str(script))


def request(pcm, check=False):
    return json.dumps({"pcm": base64.b64encode(pcm.tobytes()).decode(), "check": check}) + "\n"


class TestWorker(unittest.TestCase):
    def test_unsupported_and_invalid_inputs(self):
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "config.json").write_text('{"model_type":"gemma4","audio_config":null}')
            data = "invalid\n" + request(np.zeros(16000, dtype="<f4"))
            lines = subprocess.check_output(
                [sys.executable, "-IB", str(script), root], input=data, text=True, timeout=20
            ).splitlines()
            self.assertEqual(len(lines), 2)
            for line in lines:
                self.assertEqual(json.loads(line).keys(), {"error"})

    def test_reuse_and_validation(self):
        from mlx_vlm.models.gemma4.audio_feature_extractor import Gemma4AudioFeatureExtractor

        audio = np.sin(np.arange(16000) * 0.025).astype("<f4")
        features = Gemma4AudioFeatureExtractor()([audio], sampling_rate=16000)
        self.assertGreater(np.asarray(features["input_features"]).size, 0)
        with tempfile.TemporaryDirectory() as root:
            path = Path(root)
            cfg = {"model_type": "gemma4", "audio_config": {"enabled": True}}
            (path / "config.json").write_text(json.dumps(cfg))
            answer = '{"transcript":"Click Save."}'
            chunks = [
                [SimpleNamespace(text=text, finish_reason=reason)] for text, reason in [
                    (answer, "stop"), ("<|channel>thought\n<channel|>" + answer, "stop"),
                    (answer, "length"), ('{"transcript":"<think>hidden</think>"}', "stop"),
                    ("Sure, I can do that.", "stop"),
                ]
            ]
            with (
                patch("mlx_vlm.load", return_value=(SimpleNamespace(config=cfg), object())) as load,
                patch("mlx_vlm.apply_chat_template", return_value="test") as template,
                patch("mlx_vlm.stream_generate", side_effect=chunks) as generate,
            ):
                out = io.StringIO()
                data = request(audio[:0]) + request(audio, True) + request(audio) * 4 + request(np.array([np.nan], dtype="<f4"))
                worker["serve"](path, io.StringIO(data), out)
                results = [json.loads(line) for line in out.getvalue().splitlines()]
                self.assertEqual(results.pop(0)["text"], "")
                self.assertEqual(len(results), 6)
                self.assertEqual(results[0]["text"], "Click Save.")
                self.assertEqual(results[0], results[1])
                self.assertIn("peakMB", results[0])
                for item in results[2:]:
                    self.assertEqual(item.keys(), {"error"})
                load.assert_called_once_with(root, trust_remote_code=False, local_files_only=True)
                self.assertEqual(template.call_args.kwargs["num_audios"], 1)
                self.assertEqual(generate.call_count, 5)
                np.testing.assert_array_equal(generate.call_args.kwargs["audio"][0], audio)


if __name__ == "__main__":
    unittest.main()
