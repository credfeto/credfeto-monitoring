#!/usr/bin/env bats
# Tests the guard install.sh runs first: in a podman or docker container it
# stops unless the Telegraf defaults file points TELEGRAF_OUTPUT_URL away from
# the production host. The container marker files and the defaults file are
# temporary files, and sudo, info and die are shell functions.

setup() {
    # shellcheck source=client/Telegraf/test-output-guard.sh
    . "${BATS_TEST_DIRNAME}/../client/Telegraf/test-output-guard.sh"

    marker="${BATS_TEST_TMPDIR}/containerenv"
    CONTAINER_MARKERS="${marker} ${BATS_TEST_TMPDIR}/dockerenv"
    defaults_file="${BATS_TEST_TMPDIR}/default-telegraf"
    telegraf_conf="${BATS_TEST_DIRNAME}/../client/Telegraf/telegraf.conf"
}

sudo() {
    "$@"
}

info() {
    printf 'info: %s\n' "$*"
}

die() {
    printf 'die: %s\n' "$*"
    exit 1
}

@test "the production host is read from telegraf.conf" {
    run production_output_host "${telegraf_conf}"
    [ "$status" -eq 0 ]
    [ "$output" = "monitoring.markridgwell.com" ]
}

@test "not in a container: runs without TELEGRAF_OUTPUT_URL" {
    run require_test_output_in_container "${defaults_file}" "${telegraf_conf}"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "in a podman container with no defaults file: stops" {
    touch "${marker}"
    run require_test_output_in_container "${defaults_file}" "${telegraf_conf}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not set TELEGRAF_OUTPUT_URL"* ]]
}

@test "in a docker container with TELEGRAF_OPTS only: stops" {
    touch "${BATS_TEST_TMPDIR}/dockerenv"
    printf 'TELEGRAF_OPTS=""\n' > "${defaults_file}"
    run require_test_output_in_container "${defaults_file}" "${telegraf_conf}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not set TELEGRAF_OUTPUT_URL"* ]]
}

@test "in a container with TELEGRAF_OUTPUT_URL at production: stops" {
    touch "${marker}"
    printf 'TELEGRAF_OUTPUT_URL="https://monitoring.markridgwell.com"\n' > "${defaults_file}"
    run require_test_output_in_container "${defaults_file}" "${telegraf_conf}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is the production output"* ]]
}

@test "in a container with TELEGRAF_OUTPUT_URL at a test endpoint: runs" {
    touch "${marker}"
    printf 'TELEGRAF_OPTS=""\nexport TELEGRAF_OUTPUT_URL=http://127.0.0.1:8086\n' > "${defaults_file}"
    run require_test_output_in_container "${defaults_file}" "${telegraf_conf}"
    [ "$status" -eq 0 ]
    [ "$output" = "info: Running in a container: Telegraf writes to the test endpoint http://127.0.0.1:8086." ]
}

@test "in a container with a config that ignores TELEGRAF_OUTPUT_URL: stops" {
    touch "${marker}"
    printf 'TELEGRAF_OUTPUT_URL=http://127.0.0.1:8086\n' > "${defaults_file}"
    printf '[[outputs.influxdb]]\n  urls = ["https://monitoring.markridgwell.com"]\n' > "${BATS_TEST_TMPDIR}/telegraf.conf"
    run require_test_output_in_container "${defaults_file}" "${BATS_TEST_TMPDIR}/telegraf.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not take its output URL from TELEGRAF_OUTPUT_URL"* ]]
}
