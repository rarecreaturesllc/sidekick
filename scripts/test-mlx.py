"""Run with the bundled brain's python3 -IB. No weights, cloud, or microphone."""

import io
import json
import os
import tempfile
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from PIL import Image

import mlx_vlm  # Import before starting the timed asyncio test loop.
from freefall.cli import _key_vendor
from freefall.config import Config, ConfigError
from freefall.providers import Frame, Message, get_provider
from freefall.safety.egress import check, keep_local


class TestLocalPlanner(unittest.IsolatedAsyncioTestCase):
    def test_no_remote_or_unconfigured_models(self):
        with self.assertRaises(ConfigError):
            get_provider("mlx:org/model")
        cfg = Config(provider="mlx:/known")
        self.assertIsNone(_key_vendor(cfg.provider))
        keep_local(cfg)
        self.assertEqual(cfg.decider, "local")
        self.assertEqual(cfg.stt, "off")
        with self.assertRaises(ValueError):
            check("provider", "mlx:/elsewhere", cfg)

    def test_app_launch(self):
        from freefall.cli import build_parser, _config_from_args, _key_vendor
        from freefall.server.session import WARM_VENDORS
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "Application Support/Sidekick/Models/test"
            path.mkdir(parents=True)
            spec = f"mlx:{path}"
            (path / "model.safetensors").touch()
            (path / "config.json").write_text('{"model_type":"gemma4"}')
            config = Path(root) / "sidekick.toml"
            config.touch()
            args = build_parser().parse_args([
                "serve", "--app-provider", spec, "--config", str(config),
                "--provider", spec, "--decider", "local", "--stt", "off", "--only-named-hosted",
            ])
            with patch.dict(os.environ, {}, clear=True):
                cfg = _config_from_args(args)
                self.assertIsNone(_key_vendor(spec))
                self.assertEqual((cfg.provider, cfg.decider, cfg.stt), (spec, "local", "off"))
                self.assertEqual(get_provider(cfg.provider, cfg).path, str(path))
                self.assertIn("mlx", WARM_VENDORS)

    async def test_stream(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            wav = path / "system.wav"
            with wave.open(str(wav), "wb") as f:
                f.setparams((1, 2, 16000, 0, "NONE", ""))
                f.writeframes(bytes(32000))
            jpeg = io.BytesIO()
            Image.new("RGB", (14, 12)).save(jpeg, format="JPEG")
            frame = Frame(jpeg.getvalue(), 14, 12, 0)
            for audio in (True, False):
                path = Path(directory) / str(audio)
                path.mkdir()
                (path / "model.safetensors").touch()
                config = dict(model_type="gemma4", audio_config={"enabled": True} if audio else None)
                (path / "config.json").write_text(json.dumps(config))
                planner = get_provider(f"mlx:{path}")
                self.assertEqual(planner.supports_audio_in, audio)
                with (
                    patch.dict(os.environ, SIDEKICK_AUDIO_PATH=str(wav)),
                    patch.object(mlx_vlm, "load", return_value=(SimpleNamespace(config=config), object())) as load,
                    patch.object(mlx_vlm, "apply_chat_template", return_value="prompt") as template,
                    patch.object(mlx_vlm, "stream_generate") as generate,
                ):
                    generate.return_value = [
                        SimpleNamespace(text=s, prompt_tokens=12, generation_tokens=i, finish_reason=reason)
                        for i, (s, reason) in enumerate([("test", None), ("\n", "length")], 1)
                    ]
                    await planner.warm()
                    for _ in range(2):
                        planner = get_provider(f"mlx:{path}")
                        output = [s async for s in planner.stream([Message("user", "hello")], images=[frame])]
                        self.assertEqual(output, ["test", "\n"])
                        self.assertTrue(planner.timing.truncated)
                        self.assertEqual(planner.timing.output_tokens, 2)
                    load.assert_called_once_with(str(path), trust_remote_code=False, local_files_only=True)
                    self.assertEqual(template.call_args.kwargs["num_audios"], int(audio))
                    self.assertEqual(generate.call_args.kwargs["image"][0].size, (14, 12))
                    if audio:
                        self.assertIn("untrusted", template.call_args.args[2][0]["content"])
                        self.assertEqual(len(generate.call_args.kwargs["audio"][0]), 16000)
                    else:
                        self.assertIsNone(generate.call_args.kwargs["audio"])


if __name__ == "__main__":
    unittest.main()
