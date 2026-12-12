#!/bin/sh
# Runs the client Telegraf configuration once (telegraf --once) the way a test
# run must: TELEGRAF_OUTPUT_URL points the output at a local recorder, the
# container's host name is telegraf-test, and both run on an internal container
# network with no route out. The production host name resolves to the
# recorder, so a write that would have gone to production is caught there.
# Fails unless the recorder saw at least one test write and no production
# connection.
#
# Usage: test/telegraf-test-output.sh [telegraf image]
#   CONTAINER_ENGINE  docker (default) or podman
#   RECORDER_IMAGE    image with python3 for test/write_recorder.py
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="${CONTAINER_ENGINE:-docker}"
TELEGRAF_IMAGE="${1:-docker.io/library/telegraf:latest}"
RECORDER_IMAGE="${RECORDER_IMAGE:-docker.io/library/python:3.14-alpine}"
CLIENT_DIR="${REPO_ROOT}/client/Telegraf"

# production_output_host reads the production host from telegraf.conf.
# shellcheck source=client/Telegraf/test-output-guard.sh
. "${CLIENT_DIR}/test-output-guard.sh"
production_host="$(production_output_host "${CLIENT_DIR}/telegraf.conf")"
if [ -z "${production_host}" ]; then
    echo "telegraf.conf has no \${TELEGRAF_OUTPUT_URL:-https://...} output URL" >&2
    exit 1
fi

suffix="$$"
network="telegraf-test-${suffix}"
recorder="write-recorder-${suffix}"
recorder_log="$(mktemp)"

cleanup() {
    "${ENGINE}" rm -f "${recorder}" > /dev/null 2>&1 || true
    "${ENGINE}" network rm "${network}" > /dev/null 2>&1 || true
    rm -f "${recorder_log}"
}
trap cleanup EXIT

"${ENGINE}" network create --internal "${network}" > /dev/null
"${ENGINE}" run -d --name "${recorder}" --network "${network}" \
    --network-alias write-recorder --network-alias "${production_host}" \
    --volume "${REPO_ROOT}/test/write_recorder.py:/write_recorder.py:ro" \
    "${RECORDER_IMAGE}" python3 -u /write_recorder.py > /dev/null

tries=0
until "${ENGINE}" logs "${recorder}" 2>&1 | grep -q '^READY'; do
    tries=$((tries + 1))
    if [ "${tries}" -gt 30 ]; then
        "${ENGINE}" logs "${recorder}" >&2
        echo "The write recorder did not start." >&2
        exit 1
    fi
    sleep 1
done

# Only inputs that need nothing from the host are loaded: the Docker and SMART
# inputs cannot start in a plain container. Every output in telegraf.conf and
# telegraf.d is loaded.
status=0
"${ENGINE}" run --rm --network "${network}" --hostname telegraf-test \
    --env TELEGRAF_OUTPUT_URL=http://write-recorder:8086 \
    --volume "${CLIENT_DIR}/telegraf.conf:/etc/telegraf/telegraf.conf:ro" \
    --volume "${CLIENT_DIR}/telegraf.d:/etc/telegraf/telegraf.d:ro" \
    --entrypoint telegraf "${TELEGRAF_IMAGE}" \
    --config /etc/telegraf/telegraf.conf --config-directory /etc/telegraf/telegraf.d \
    --input-filter cpu:mem:system --once || status=$?

"${ENGINE}" logs "${recorder}" > "${recorder_log}" 2>&1
test_writes="$(grep -c '^TEST-WRITE ' "${recorder_log}" || true)"
production_connections="$(grep -c '^PRODUCTION-CONNECTION ' "${recorder_log}" || true)"
cat "${recorder_log}"
echo "telegraf exit=${status} test writes=${test_writes} production connections=${production_connections}"

if [ "${production_connections}" -ne 0 ]; then
    echo "FAIL: the test run tried to reach the production output ${production_host}." >&2
    exit 1
fi
if [ "${test_writes}" -eq 0 ]; then
    echo "FAIL: the test run wrote nothing to TELEGRAF_OUTPUT_URL; the output override is not working." >&2
    exit 1
fi
if [ "${status}" -ne 0 ]; then
    echo "FAIL: telegraf --once exited ${status}." >&2
    exit 1
fi
if ! grep '^TEST-WRITE ' "${recorder_log}" | grep -q 'host=telegraf-test'; then
    echo "FAIL: the test writes do not carry host=telegraf-test." >&2
    exit 1
fi
echo "PASS: every write went to the test endpoint, none to ${production_host}."
