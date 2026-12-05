"""
FFmpeg / ffprobe media inspection used for large videos.

The iOS app never decodes a long video: it either streams it to the Gemini File
API or POSTs it here, where ffmpeg samples keyframes and (optionally) Whisper
transcribes the audio. Everything is written to a temp dir and cleaned up.
"""

from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Any


def probe(path: Path, frames: int = 8, transcribe: bool = False) -> dict[str, Any]:
    info = _ffprobe(path)
    duration = float(info.get("duration") or 0.0)

    frame_images = _keyframes(path, frames=frames, duration=duration)
    result: dict[str, Any] = {
        "duration": duration,
        "width": info.get("width"),
        "height": info.get("height"),
        "fps": info.get("fps"),
        "has_audio": info.get("has_audio", False),
        "frames": frame_images,
    }

    if transcribe and info.get("has_audio"):
        transcript = _whisper(path)
        if transcript:
            result["transcript"] = transcript

    return result


# ─────────────────────────────────────────────────────────────────────── ffprobe ──


def _ffprobe(path: Path) -> dict[str, Any]:
    if not shutil.which("ffprobe"):
        return {}

    result = subprocess.run(
        [
            "ffprobe", "-v", "error", "-print_format", "json",
            "-show_format", "-show_streams", str(path),
        ],
        capture_output=True, text=True, timeout=120, check=False,
    )
    if result.returncode != 0:
        return {}

    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError:
        return {}

    streams = payload.get("streams", [])
    video = next((s for s in streams if s.get("codec_type") == "video"), {})
    audio = next((s for s in streams if s.get("codec_type") == "audio"), None)

    fps = 0.0
    rate = video.get("avg_frame_rate") or "0/1"
    try:
        numerator, denominator = rate.split("/")
        fps = float(numerator) / float(denominator) if float(denominator) else 0.0
    except (ValueError, ZeroDivisionError):
        fps = 0.0

    return {
        "duration": payload.get("format", {}).get("duration"),
        "width": video.get("width"),
        "height": video.get("height"),
        "fps": round(fps, 2),
        "has_audio": audio is not None,
    }


# ───────────────────────────────────────────────────────────────────── keyframes ──


def _keyframes(path: Path, frames: int, duration: float) -> list[str]:
    """Extracts evenly spaced JPEGs as base64 data strings."""
    if not shutil.which("ffmpeg"):
        return []

    frames = max(1, min(frames, 24))
    with tempfile.TemporaryDirectory(prefix="apex-frames-") as directory:
        pattern = str(Path(directory) / "frame-%03d.jpg")

        if duration > 1:
            # One frame every duration/frames seconds, scaled to 1024px wide.
            interval = max(0.5, duration / frames)
            command = [
                "ffmpeg", "-hide_banner", "-loglevel", "error",
                "-i", str(path),
                "-vf", f"fps=1/{interval:.3f},scale='min(1024,iw)':-2",
                "-frames:v", str(frames),
                "-q:v", "4",
                pattern,
            ]
        else:
            command = [
                "ffmpeg", "-hide_banner", "-loglevel", "error",
                "-i", str(path), "-vf", "scale='min(1024,iw)':-2",
                "-frames:v", "1", "-q:v", "4", pattern,
            ]

        subprocess.run(command, capture_output=True, timeout=300, check=False)

        output: list[str] = []
        for file in sorted(Path(directory).glob("frame-*.jpg"))[:frames]:
            data = file.read_bytes()
            if len(data) < 200_000:
                output.append(base64.b64encode(data).decode())
        return output


# ─────────────────────────────────────────────────────────────────────── whisper ──


def _whisper(path: Path) -> str | None:
    """faster-whisper if installed, else the whisper CLI, else nothing."""
    try:
        from faster_whisper import WhisperModel

        model = WhisperModel(
            os.getenv("APEX_WHISPER_MODEL", "base"),
            device="cpu",
            compute_type="int8",
        )
        segments, _ = model.transcribe(str(path), beam_size=1, vad_filter=True)
        text = " ".join(segment.text.strip() for segment in segments)
        return text[:80_000] if text.strip() else None
    except Exception:  # noqa: BLE001
        pass

    if not shutil.which("whisper"):
        return None

    with tempfile.TemporaryDirectory(prefix="apex-whisper-") as directory:
        result = subprocess.run(
            ["whisper", str(path), "--model", "base", "--output_format", "txt",
             "--output_dir", directory],
            capture_output=True, text=True, timeout=900, check=False,
        )
        if result.returncode != 0:
            return None
        files = list(Path(directory).glob("*.txt"))
        if not files:
            return None
        return files[0].read_text(errors="ignore")[:80_000]
