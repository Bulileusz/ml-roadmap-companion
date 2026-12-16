"""Skrypt startowy `scripts/app.sh` - ten sam, który woła skrót Windows.

Testy odpalają go naprawdę, bo cała jego wartość siedzi w sklejeniu procesów:
start serwera, czekanie na gotowość, drugie uruchomienie, zatrzymanie. Każdy
przebieg dostaje jednorazową bazę i wolny port - `ML_ROADMAP_DB` celuje
w tmp_path, więc prawdziwa historia nauki nie jest tu w zasięgu, a
`ML_ROADMAP_HEADLESS` gwarantuje, że nie otworzy się żadne okno.
"""

import json
import os
import signal
import socket
import subprocess
import time
import urllib.request
from collections.abc import Iterator
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "app.sh"

START_TIMEOUT_S = 40
STOP_TIMEOUT_S = 15


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _run(env: dict[str, str], *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(SCRIPT), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=START_TIMEOUT_S,
    )


@pytest.fixture
def launcher_env(tmp_path: Path) -> dict[str, str]:
    return os.environ | {
        "ML_ROADMAP_PORT": str(_free_port()),
        "ML_ROADMAP_DB": str(tmp_path / "roadmap.db"),
        "ML_ROADMAP_LOG": str(tmp_path / "app.log"),
        "ML_ROADMAP_HEADLESS": "1",
        # Backendowe CI nie ma node_modules, a ten test sprawdza procesy,
        # nie build - serwer bez frontend/dist i tak wystawia /api/health.
        "ML_ROADMAP_SKIP_BUILD": "1",
    }


@pytest.fixture
def running_app(launcher_env: dict[str, str]) -> Iterator[subprocess.Popen[bytes]]:
    # Własna grupa procesów: sprzątanie ma zabrać i skrypt, i uvicorna, nawet
    # gdy test padnie w połowie.
    proc = subprocess.Popen(
        [str(SCRIPT), "serve"],
        env=launcher_env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    try:
        # Odpytywanie `status`, a nie drugie `serve`: tuż po starcie oba biegłyby
        # do blokady łeb w łeb i to drugie mogłoby postawić serwer zamiast czekać.
        deadline = time.monotonic() + START_TIMEOUT_S
        while _run(launcher_env, "status").returncode != 0:
            assert proc.poll() is None, "skrypt startowy zakończył się przed startem"
            assert time.monotonic() < deadline, "serwer nie wstał w czasie"
            time.sleep(0.1)
        yield proc
    finally:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        proc.wait(timeout=STOP_TIMEOUT_S)


def test_script_is_executable() -> None:
    # Skrót Windows woła plik wprost, bez `bash` przed nim.
    assert os.access(SCRIPT, os.X_OK)


def test_status_fails_when_nothing_listens(launcher_env: dict[str, str]) -> None:
    result = _run(launcher_env, "status")
    assert result.returncode == 1
    assert launcher_env["ML_ROADMAP_PORT"] in result.stdout


def test_unknown_command_is_rejected(launcher_env: dict[str, str]) -> None:
    assert _run(launcher_env, "frobnicate").returncode == 2


def test_serve_starts_app_on_the_requested_db_and_port(
    launcher_env: dict[str, str], running_app: subprocess.Popen[bytes]
) -> None:
    port = launcher_env["ML_ROADMAP_PORT"]
    with urllib.request.urlopen(
        f"http://127.0.0.1:{port}/api/health", timeout=5
    ) as response:
        assert json.load(response) == {"status": "ok"}

    assert _run(launcher_env, "status").returncode == 0
    # Baza powstała tam, gdzie kazała zmienna - czyli nie w data/roadmap.db.
    assert Path(launcher_env["ML_ROADMAP_DB"]).is_file()
    assert "Application startup complete" in Path(
        launcher_env["ML_ROADMAP_LOG"]
    ).read_text(encoding="utf-8")


def test_second_launch_reuses_the_running_server(
    launcher_env: dict[str, str], running_app: subprocess.Popen[bytes]
) -> None:
    # Drugie kliknięcie w skrót: ma wrócić od razu i nie stawiać drugiego
    # serwera, który i tak wywaliłby się na zajętym porcie.
    assert _run(launcher_env, "serve").returncode == 0

    assert running_app.poll() is None
    servers = subprocess.run(
        ["pgrep", "-fc", "--", f"--port {launcher_env['ML_ROADMAP_PORT']}$"],
        capture_output=True,
        text=True,
    )
    assert servers.stdout.strip() == "1"


def test_stop_takes_down_server_and_launcher(
    launcher_env: dict[str, str], running_app: subprocess.Popen[bytes]
) -> None:
    result = _run(launcher_env, "stop")
    assert result.returncode == 0
    assert "Zatrzymano" in result.stdout

    # Skrypt czeka na serwer, więc kończy się razem z nim - na tym stoi
    # trzymanie sesji WSL przy życiu i jej zwalnianie po zatrzymaniu.
    running_app.wait(timeout=STOP_TIMEOUT_S)
    assert _run(launcher_env, "status").returncode == 1
