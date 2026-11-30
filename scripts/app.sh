#!/usr/bin/env bash
# Apka do codziennej nauki jednym poleceniem - to samo woła skrót Windows.
#
#   scripts/app.sh          start serwera (jeśli nie chodzi) i okno aplikacji
#   scripts/app.sh serve    to samo bez otwierania okna
#   scripts/app.sh stop     zatrzymanie serwera
#   scripts/app.sh status   czy serwer odpowiada
#
# Osobny port, a nie 8000 z `make run`: ten serwer chodzi w tle godzinami i nie
# ma okna, które przypominałoby, że żyje. Na 8000 blokowałby `make dev`
# komunikatem "address already in use" bez widocznego winowajcy.
#
# Skrypt nie polega na PATH: skrót Windows odpala powłokę nieinteraktywną,
# w której nie ma ani nvm, ani ~/.local/bin. Python idzie więc z .venv pełną
# ścieżką, a node jest szukany w katalogu nvm.
#
# Proces skryptu czeka na serwer do końca i to jest celowe: WSL gasi dystrybucję,
# gdy nie trzyma jej żaden proces odpalony z Windows, a usługi systemd jej przy
# życiu nie utrzymują. Dopóki ten skrypt żyje, żyje też serwer.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${ML_ROADMAP_PORT:-8765}"
URL="http://127.0.0.1:${PORT}"
LOG="${ML_ROADMAP_LOG:-$ROOT/data/app.log}"
PYTHON="$ROOT/.venv/bin/python"
DIST_INDEX="$ROOT/frontend/dist/index.html"
LOCK="${XDG_RUNTIME_DIR:-/tmp}/ml-roadmap-app-${PORT}.lock"

EDGE="/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe"
CHROME="/mnt/c/Program Files/Google/Chrome/Application/chrome.exe"
NOTEPAD="/mnt/c/Windows/System32/notepad.exe"

SERVER_PID=""

# ML_ROADMAP_HEADLESS wyłącza wszystko, co otwiera okna - dla testów i CI.
headless() { [[ -n "${ML_ROADMAP_HEADLESS:-}" ]]; }

fail() {
  mkdir -p "$(dirname "$LOG")"
  echo "BŁĄD: $*" | tee -a "$LOG" >&2
  # Ze skrótu nie ma terminala, więc błąd przepadłby bez śladu: kliknięcie
  # i nic. Notatnik z logiem jest brzydki, ale mówi, co się stało.
  if ! headless && [[ ! -t 2 && -e "$NOTEPAD" ]]; then
    "$NOTEPAD" "$(wslpath -w "$LOG")" >/dev/null 2>&1 &
  fi
  exit 1
}

is_up() {
  # /dev/tcp zamiast curla: zero zależności i zero startu interpretera przy
  # każdym odpytaniu. Sprawdzamy treść, nie sam otwarty port - na tym porcie
  # może siedzieć coś, co nie jest tą apką.
  local reply
  reply="$(timeout 2 bash -c '
    exec 3<>"/dev/tcp/127.0.0.1/$0" &&
    printf "GET /api/health HTTP/1.0\r\nHost: localhost\r\n\r\n" >&3 &&
    cat <&3' "$PORT" 2>/dev/null)" || return 1
  [[ "$reply" == *'"status":"ok"'* ]]
}

frontend_is_stale() {
  [[ -f "$DIST_INDEX" ]] || return 0
  local newer
  newer="$(find "$ROOT/frontend/src" "$ROOT/frontend/public" \
    "$ROOT/frontend/index.html" "$ROOT/frontend/package.json" \
    "$ROOT/frontend/vite.config.ts" -newer "$DIST_INDEX" -print -quit \
    2>/dev/null || true)"
  [[ -n "$newer" ]]
}

build_frontend() {
  # `npm` spod /mnt/c to windowsowy, widziany przez interop - na ścieżce WSL
  # wywala się błędem o UNC, więc traktujemy go jak brak npm.
  local npm_path node_bin
  npm_path="$(command -v npm || true)"
  if [[ -z "$npm_path" || "$npm_path" == /mnt/* ]]; then
    node_bin="$(ls -d "${NVM_DIR:-$HOME/.nvm}"/versions/node/*/bin 2>/dev/null |
      sort -V | tail -n 1 || true)"
    if [[ -z "$node_bin" ]]; then
      echo "Nie znalazłem node w ${NVM_DIR:-$HOME/.nvm}."
      return 1
    fi
    PATH="$node_bin:$PATH"
  fi
  npm --prefix "$ROOT/frontend" run build
}

ensure_frontend() {
  [[ -n "${ML_ROADMAP_SKIP_BUILD:-}" ]] && return 0
  frontend_is_stale || return 0
  if ! build_frontend >>"$LOG" 2>&1; then
    # Zepsute drzewo robocze nie ma prawa zablokować wieczornej sesji: jeśli
    # jest poprzedni build, serwujemy go i zostawiamy ślad w logu.
    [[ -f "$DIST_INDEX" ]] ||
      fail "Nie udało się zbudować frontendu, a wcześniejszego buildu nie ma."
    echo "UWAGA: build frontendu się nie udał - serwuję poprzedni." >>"$LOG"
  fi
}

start_server() {
  [[ -x "$PYTHON" ]] || fail "Brak $PYTHON - odpal najpierw 'make setup'."
  cd "$ROOT/backend"
  # 9>&-: serwer nie dziedziczy blokady startu, inaczej trzymałby ją do końca
  # życia i następne uruchomienie czekałoby w nieskończoność.
  "$PYTHON" -m uvicorn api.main:app --host 127.0.0.1 --port "$PORT" \
    >>"$LOG" 2>&1 9>&- &
  SERVER_PID=$!
  # Od tej chwili każde wyjście ze skryptu - sygnał, błąd, koniec czekania -
  # zabiera serwer ze sobą. Osierocony uvicorn bez okna to port zajęty na amen.
  trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT

  local _
  for _ in $(seq 1 150); do
    is_up && return 0
    kill -0 "$SERVER_PID" 2>/dev/null || fail "Serwer padł przy starcie."
    sleep 0.2
  done
  fail "Serwer nie wstał w 30 sekund."
}

open_window() {
  headless && return 0
  # Okno w trybie aplikacji (bez kart i paska adresu): wygląda jak program,
  # a nie jak kolejna karta, i nie zjada skrótów klawiszowych apki (Ctrl+K
  # w zwykłej karcie przechwytuje pasek adresu).
  local browser
  for browser in "$EDGE" "$CHROME"; do
    if [[ -e "$browser" ]]; then
      # Z /mnt/c, bo program Windows odpalony z katalogu WSL dziedziczy
      # ścieżkę UNC jako katalog roboczy.
      (cd /mnt/c 2>/dev/null && exec "$browser" "--app=$URL") >/dev/null 2>&1 &
      disown
      return 0
    fi
  done
  if command -v xdg-open >/dev/null; then
    xdg-open "$URL" >/dev/null 2>&1 &
    disown
  else
    echo "Apka czeka pod $URL"
  fi
}

run_app() {
  local mode="$1"
  mkdir -p "$(dirname "$LOG")"

  # Blokada na czas startu: niecierpliwe drugie kliknięcie ma poczekać, aż
  # pierwsze postawi serwer, a nie startować drugi na tym samym porcie.
  exec 9>"$LOCK"
  flock 9

  if is_up; then
    # Serwer trzyma już wcześniejsze uruchomienie - zostaje tylko okno.
    exec 9>&-
    if [[ "$mode" == open ]]; then open_window; fi
    return 0
  fi

  : >"$LOG"
  ensure_frontend
  start_server
  exec 9>&-

  if [[ "$mode" == open ]]; then open_window; fi
  wait "$SERVER_PID" || true
}

stop_server() {
  if pkill -f -- "-m uvicorn api\.main:app --host 127\.0\.0\.1 --port ${PORT}\$"; then
    echo "Zatrzymano serwer na porcie ${PORT}."
  else
    echo "Serwer na porcie ${PORT} nie chodził."
  fi
}

case "${1:-open}" in
  open | serve) run_app "${1:-open}" ;;
  stop) stop_server ;;
  status)
    if is_up; then
      echo "Apka działa: $URL"
    else
      echo "Apka nie działa (port ${PORT})."
      exit 1
    fi
    ;;
  *)
    echo "Użycie: $0 [open|serve|stop|status]" >&2
    exit 2
    ;;
esac
