#!/bin/sh
# Run the scripted A2UI A2A agent (no API key needed) and check the
# Emacs client against it.  Requires the a2ui repository checked out
# at $A2UI_UPSTREAM with its venv built, e.g.
# `uv sync --package a2ui-e2e-agent`, and a vui.el checkout at
# $VUI_DIR (default /tmp/vui-el).  Set PORT to move off 10010.
# Exits 2 when the venv or vui.el is absent, 1 when the server does not
# start.
set -eu
cd "$(dirname "$0")/../.."

UPSTREAM="${A2UI_UPSTREAM:-/tmp/a2ui-upstream}"
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
PORT="${PORT:-10010}"
PYTHON="$UPSTREAM/.venv/bin/python"

if [ ! -x "$PYTHON" ]; then
  echo "SKIP: scripted agent venv not found at $PYTHON" >&2
  exit 2
fi

if [ ! -f "$VUI_DIR/vui.el" ]; then
  echo "SKIP: vui.el not found in $VUI_DIR (set VUI_DIR to your vui.el checkout)" >&2
  exit 2
fi

rm -f test/e2e/tmp/a2a.log
mkdir -p test/e2e/tmp

NO_PROXY=localhost,127.0.0.1 no_proxy=localhost,127.0.0.1 \
  "$PYTHON" -m a2ui_e2e_agent --port "$PORT" --format direct_json \
  >test/e2e/tmp/a2a.log 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT

for _ in $(seq 1 40); do
  if curl -s "http://localhost:$PORT/.well-known/agent-card.json" >/dev/null; then
    break
  fi
  sleep 0.5
done

curl -s "http://localhost:$PORT/.well-known/agent-card.json" >/dev/null || {
  echo "FAIL: server did not start" >&2
  cat test/e2e/tmp/a2a.log >&2
  exit 1
}

NO_PROXY=localhost,127.0.0.1 no_proxy=localhost,127.0.0.1 \
emacs --batch -Q -L . -L "$VUI_DIR" -l test/e2e/a2a-check.el \
  --eval "(a2ui-e2e-check \"http://localhost:$PORT\" \"Show a login form with an email field, a password field, and a \\\"Sign In\\\" button.\")"
