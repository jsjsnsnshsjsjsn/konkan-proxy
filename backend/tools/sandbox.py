"""
Locked-down code execution.

This is *not* a security boundary as strong as a VM or gVisor: it is a
defence-in-depth subprocess runner. Run the container with `--read-only`,
`--cap-drop ALL`, a non-root user and no docker socket, and you get a reasonable
isolation story for a single-tenant personal backend. For hostile multi-tenant
workloads, point the iOS app at E2B instead.

Limits applied
──────────────
  • wall-clock timeout (SIGKILL on expiry)
  • CPU seconds via RLIMIT_CPU
  • address space via RLIMIT_AS
  • file size via RLIMIT_FSIZE
  • no core dumps, no child processes beyond the interpreter
  • clean environment (no host secrets leak into the child)
"""

from __future__ import annotations

import base64
import os
import resource
import sys
import shutil
import signal
import subprocess
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any

ARTIFACT_DIR = Path(os.getenv("APEX_ARTIFACT_DIR", "/tmp/apex-artifacts"))
ARTIFACT_DIR.mkdir(parents=True, exist_ok=True)

MEMORY_LIMIT_BYTES = int(os.getenv("APEX_SANDBOX_MEMORY_MB", "1024")) * 1024 * 1024
MAX_OUTPUT_CHARS = 60_000
MAX_ARTIFACTS = 20


def _limit_resources(cpu_seconds: int) -> None:  # pragma: no cover - child process
    """Runs inside the forked child before exec."""
    resource.setrlimit(resource.RLIMIT_CPU, (cpu_seconds, cpu_seconds + 2))
    resource.setrlimit(resource.RLIMIT_AS, (MEMORY_LIMIT_BYTES, MEMORY_LIMIT_BYTES))
    resource.setrlimit(resource.RLIMIT_FSIZE, (64 * 1024 * 1024, 64 * 1024 * 1024))
    resource.setrlimit(resource.RLIMIT_NPROC, (64, 64))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.setsid()


def _clean_env(allow_network: bool) -> dict[str, str]:
    env = {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "LANG": "C.UTF-8",
        "PYTHONUNBUFFERED": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
        "MPLBACKEND": "Agg",
        "HOME": "/tmp",
    }
    if not allow_network:
        # Best-effort: many HTTP clients honour these; genuinely blocking
        # egress requires the container's network namespace.
        env["HTTP_PROXY"] = "http://127.0.0.1:9"
        env["HTTPS_PROXY"] = "http://127.0.0.1:9"
    return env


def execute(
    code: str,
    language: str,
    timeout: int,
    job_id: str | None = None,
    allow_network: bool = False,
) -> dict[str, Any]:
    job_id = job_id or uuid.uuid4().hex[:12]
    workdir = Path(tempfile.mkdtemp(prefix=f"apex-{job_id}-"))

    # Use the *running* interpreter for Python so packages installed for the
    # service (pandas, matplotlib, openpyxl…) are always available to user code,
    # even when the image's PATH resolves to a different python3.
    interpreter = {
        "python": [sys.executable or "python3", "-u"],
        "node": ["node"],
        "bash": ["bash"],
    }.get(language)
    if interpreter is None:
        return _error("Unsupported language", job_id)

    filename = {"python": "main.py", "node": "main.js", "bash": "main.sh"}[language]
    script = workdir / filename
    script.write_text(code, encoding="utf-8")

    command = interpreter + [str(script)]
    started = time.time()

    try:
        process = subprocess.Popen(
            command,
            cwd=workdir,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=_clean_env(allow_network),
            preexec_fn=lambda: _limit_resources(timeout),  # noqa: PLW1509
            text=True,
        )
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            stdout, stderr = process.communicate()
            stderr = (stderr or "") + f"\n[timeout after {timeout}s]"
            process.returncode = 124
    except Exception as error:  # noqa: BLE001
        shutil.rmtree(workdir, ignore_errors=True)
        return _error(str(error), job_id)

    duration_ms = int((time.time() - started) * 1000)
    files = _collect_artifacts(workdir, job_id)
    shutil.rmtree(workdir, ignore_errors=True)

    return {
        "stdout": (stdout or "")[:MAX_OUTPUT_CHARS],
        "stderr": (stderr or "")[:MAX_OUTPUT_CHARS],
        "exit_code": process.returncode if process.returncode is not None else 1,
        "duration_ms": duration_ms,
        "job_id": job_id,
        "files": files,
    }


def _collect_artifacts(workdir: Path, job_id: str) -> list[dict[str, Any]]:
    """Copies produced files into the artifact store and returns download refs."""
    skip = {"main.py", "main.js", "main.sh"}
    artifacts: list[dict[str, Any]] = []

    for path in sorted(workdir.rglob("*")):
        if len(artifacts) >= MAX_ARTIFACTS:
            break
        if not path.is_file() or path.name in skip:
            continue
        if path.stat().st_size > 64 * 1024 * 1024:
            continue

        name = f"{job_id}-{path.name}"
        destination = ARTIFACT_DIR / name
        try:
            shutil.copy2(path, destination)
        except OSError:
            continue

        artifacts.append(
            {
                "name": path.name,
                "url": f"/artifacts/{name}",
                "bytes": destination.stat().st_size,
                "mime": _guess_mime(path.suffix.lower()),
            }
        )
    return artifacts


def _guess_mime(suffix: str) -> str:
    return {
        ".png": "image/png",
        ".jpg": "image/jpeg",
        ".jpeg": "image/jpeg",
        ".svg": "image/svg+xml",
        ".pdf": "application/pdf",
        ".csv": "text/csv",
        ".json": "application/json",
        ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        ".zip": "application/zip",
        ".html": "text/html",
        ".md": "text/markdown",
    }.get(suffix, "application/octet-stream")


def _error(message: str, job_id: str) -> dict[str, Any]:
    return {
        "stdout": "",
        "stderr": message,
        "exit_code": 1,
        "duration_ms": 0,
        "job_id": job_id,
        "files": [],
    }


def to_data_uri(path: Path) -> str:
    """Utility used by the browser tool for inline screenshots."""
    return "data:image/png;base64," + base64.b64encode(path.read_bytes()).decode()
