#!/usr/bin/env bats
# Tests the restart decision install.sh's manage_service takes when it changed
# nothing itself: restart only when telegraf.conf or a drop-in is newer than the
# running service. systemctl and sudo are replaced with shell functions, and
# file times are set with touch -d.

setup() {
    # shellcheck source=client/Telegraf/config-freshness.sh
    . "${BATS_TEST_DIRNAME}/../client/Telegraf/config-freshness.sh"

    config_root="${BATS_TEST_TMPDIR}/etc-telegraf"
    config_file="${config_root}/telegraf.conf"
    dropin_dir="${config_root}/telegraf.d"
    mkdir -p "${dropin_dir}"
    touch -d '2026-12-11 18:30:00 UTC' "${config_file}"
    touch -d '2026-12-11 18:30:00 UTC' "${dropin_dir}/docker.conf"

    # The service became active at 18:32:00 UTC unless a test says otherwise.
    SERVICE_STARTED='Fri 2026-12-11 18:32:00 UTC'
    SYSTEMCTL_CALLS="${BATS_TEST_TMPDIR}/systemctl-calls"
}

sudo() {
    "$@"
}

# Records how it was called and answers `systemctl show ... --value` with
# SERVICE_STARTED, as systemd does for ActiveEnterTimestamp.
systemctl() {
    printf 'TZ=%s %s\n' "${TZ:-}" "$*" >> "${SYSTEMCTL_CALLS}"
    printf '%s\n' "${SERVICE_STARTED}"
}

@test "no restart when every config file is older than the service" {
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "restart when a host drop-in changed after the service started" {
    touch -d '2026-12-11 18:38:00 UTC' "${dropin_dir}/docker.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 0 ]
    [ "$output" = "${dropin_dir}/docker.conf changed after telegraf started" ]
}

@test "restart names the newest file when several changed" {
    touch -d '2026-12-11 18:35:00 UTC' "${dropin_dir}/docker.conf"
    touch -d '2026-12-11 18:40:00 UTC' "${dropin_dir}/zz-host.conf"
    touch -d '2026-12-11 18:33:00 UTC' "${config_file}"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 0 ]
    [ "$output" = "${dropin_dir}/zz-host.conf changed after telegraf started" ]
}

@test "restart when telegraf.conf changed after the service started" {
    touch -d '2026-12-11 18:40:00 UTC' "${config_file}"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 0 ]
    [ "$output" = "${config_file} changed after telegraf started" ]
}

@test "a file modified in the second the service started counts as loaded" {
    touch -d '2026-12-11 18:32:00.900 UTC' "${dropin_dir}/docker.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 1 ]
}

@test "newer files that are not drop-ins are ignored" {
    touch -d '2026-12-11 18:40:00 UTC' "${dropin_dir}/docker.conf.bak"
    touch -d '2026-12-11 18:40:00 UTC' "${config_root}/other.conf"
    mkdir -p "${dropin_dir}/old.conf"
    touch -d '2026-12-11 18:40:00 UTC' "${dropin_dir}/old.conf/inner.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 1 ]
}

@test "a start time in another zone is compared correctly" {
    SERVICE_STARTED='Fri 2026-12-11 19:32:00 CET'
    touch -d '2026-12-11 18:31:00 UTC' "${dropin_dir}/docker.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 1 ]
    touch -d '2026-12-11 18:33:00 UTC' "${dropin_dir}/docker.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 0 ]
}

@test "the start time is read from ActiveEnterTimestamp in UTC" {
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    grep -qx 'TZ=UTC show telegraf --property=ActiveEnterTimestamp --value' "${SYSTEMCTL_CALLS}"
}

@test "restart when the start time cannot be read" {
    SERVICE_STARTED='n/a'
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 0 ]
    [[ "$output" == "could not read when telegraf started"* ]]
}

@test "no restart when there are no config files" {
    rm -f "${config_file}" "${dropin_dir}/docker.conf"
    run service_older_than_config telegraf "${config_file}" "${dropin_dir}"
    [ "$status" -eq 1 ]
}
