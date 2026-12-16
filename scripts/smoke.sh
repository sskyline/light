#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="${ROOT}/release/macos/Light.app/Contents/MacOS/Light"
HOOK_BIN="${ROOT}/release/macos/Light.app/Contents/MacOS/light-hook"

MODE="--smoke-test"
READY="LIGHT_SMOKE_HEADLESS=1"
if [[ "$#" -eq 1 && "$1" == "--ui" ]]; then
  MODE="--smoke-ui"
  READY="LIGHT_SMOKE_UI_OK=1"
elif [[ "$#" -ne 0 ]]; then
  echo "Usage: $0 [--ui]" >&2
  exit 2
fi

# An older bundle treats --smoke-test as a visible UI test. Always build the current entry point.
"${ROOT}/scripts/build.sh" release

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/light-smoke.XXXXXX")"
OUT_LOG="${TMP_DIR}/stdout.log"
ERR_LOG="${TMP_DIR}/stderr.log"
APP_PID=""
SECOND_PID=""

cleanup() {
  for pid in "${SECOND_PID}" "${APP_PID}"; do
    if [[ -n "${pid}" ]]; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

export TMPDIR="$TMP_DIR" LIGHT_PORT=0 LIGHT_DATA_DIR="${TMP_DIR}/data" LIGHT_TEST_HOME="${TMP_DIR}/home"
if [[ "${MODE}" == "--smoke-ui" ]]; then
  echo "==> Running visible window checks. The test panels may take focus."
  export LIGHT_TEST_GROUP_PARENT="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  export LIGHT_TEST_GROUP_CHILD="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  export LIGHT_TEST_CODEX_PARENT="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  export LIGHT_TEST_CODEX_CHILD="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  mkdir -p "${LIGHT_TEST_HOME}/.gemini/antigravity" "${LIGHT_TEST_HOME}/.codex"
  sqlite3 "${LIGHT_TEST_HOME}/.gemini/antigravity/conversation_summaries.db" <<SQL
CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, parent_conversation_id TEXT);
INSERT INTO conversation_summaries VALUES ('${LIGHT_TEST_GROUP_PARENT}', '主对话', NULL),
                                          ('${LIGHT_TEST_GROUP_CHILD}', '追问', '${LIGHT_TEST_GROUP_PARENT}');
SQL
  sqlite3 "${LIGHT_TEST_HOME}/.codex/state_5.sqlite" <<SQL
CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT NOT NULL, title TEXT NOT NULL, agent_nickname TEXT, agent_role TEXT, agent_path TEXT, attached_thread_parent_id TEXT);
INSERT INTO threads VALUES ('${LIGHT_TEST_CODEX_PARENT}', 'cli', 'Codex 主任务', NULL, NULL, NULL, NULL),
                           ('${LIGHT_TEST_CODEX_CHILD}', '{"subagent":{"thread_spawn":{"parent_thread_id":"${LIGHT_TEST_CODEX_PARENT}","depth":1,"agent_nickname":"Euler","agent_role":"explorer"}}}', 'Explore', 'Euler', 'explorer', '/root/euler', NULL);
SQL
else
  echo "==> Testing the packaged service without windows..."
fi

"${APP_BIN}" "${MODE}" >"${OUT_LOG}" 2>"${ERR_LOG}" &
APP_PID=$!

PORT=""
READY_SEEN=""
# Visible checks include animated transitions. Both modes stop polling as soon as ready.
for _ in $(seq 1 150); do
  if ! kill -0 "${APP_PID}" 2>/dev/null; then
    echo "FAIL: Light exited prematurely" >&2
    cat "${ERR_LOG}" >&2
    exit 1
  fi
  if [[ -z "${PORT}" ]]; then
    PORT="$(sed -n 's/^LIGHT_TEST_PORT=//p' "${OUT_LOG}" | head -n 1 || true)"
  fi
  if [[ -n "${PORT}" ]] && grep -qx "${READY}" "${OUT_LOG}"; then
    READY_SEEN=1
    break
  fi
  sleep 0.1
done

if [[ -z "${READY_SEEN}" ]]; then
  echo "FAIL: timed out waiting for ${READY} and listener port" >&2
  cat "${OUT_LOG}" >&2
  cat "${ERR_LOG}" >&2
  exit 1
fi

sed -n 's/^LIGHT_SMOKE_WIDTHS=/Capsule widths (pt): /p' "${OUT_LOG}"
echo "==> Light listening on 127.0.0.1:${PORT} (${MODE})"

echo "==> Checking a second instance sharing the data directory..."
"${APP_BIN}" --smoke-test >"${TMP_DIR}/second.log" 2>&1 &
SECOND_PID=$!
for _ in $(seq 1 50); do
  if grep -qx 'LIGHT_TEST_READ_ONLY=1' "${TMP_DIR}/second.log"; then break; fi
  if ! kill -0 "${SECOND_PID}" 2>/dev/null; then break; fi
  sleep 0.1
done
if ! grep -qx 'LIGHT_SMOKE_HEADLESS=1' "${TMP_DIR}/second.log" ||
   ! grep -qx 'LIGHT_TEST_READ_ONLY=1' "${TMP_DIR}/second.log"; then
  echo "FAIL: second instance did not enter headless read-only mode" >&2
  cat "${TMP_DIR}/second.log" >&2
  exit 1
fi
kill "${SECOND_PID}"
wait "${SECOND_PID}" 2>/dev/null || true
SECOND_PID=""

echo "==> Checking /health..."
curl -sf "http://127.0.0.1:${PORT}/health" | grep -q '"ok":true'

echo "==> Sending event via bundled light-hook..."
printf '{"session_id":"99999999-2222-3333-4444-555555555555","prompt":"smoke test prompt","cwd":"/tmp"}\n' \
  | LIGHT_PORT="${PORT}" "${HOOK_BIN}" claude user_prompt

echo "==> Checking /state contains ingested session..."
curl -sf "http://127.0.0.1:${PORT}/state" | grep -q 'smoke test prompt'

echo "==> Measuring live memory footprint (PID ${APP_PID})..."
vmmap -summary "${APP_PID}" 2>/dev/null | grep -E "Physical footprint" || true

echo "==> Smoke test PASSED"
