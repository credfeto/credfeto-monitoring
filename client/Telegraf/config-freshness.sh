#!/bin/sh
# Sourced by install.sh: decides whether the running Telegraf service started
# before its configuration last changed, so a host's own drop-in edited outside
# install.sh is picked up on the next run. Nothing is stored between runs: the
# service's start time is compared with the files' modification times. The
# caller provides sudo and systemctl.

# Prints the start time of the active service $1 in seconds since the epoch, or
# nothing when systemd cannot say. TZ=UTC makes systemctl print the time in a
# zone date -d always understands, whatever the host's own zone is called.
service_start_epoch() {
    start_timestamp="$(TZ=UTC systemctl show "$1" --property=ActiveEnterTimestamp --value 2> /dev/null)" || return 0
    case "${start_timestamp}" in
        '' | n/a) return 0 ;;
    esac
    date -d "${start_timestamp}" +%s 2> /dev/null || true
}

# Prints "<seconds since the epoch> <path>" for the newest of the config file
# $1 and every *.conf directly in the directory $2. Listed as root, in case the
# directory is not readable by the invoking user.
newest_config_file() {
    sudo find "$1" "$2" -maxdepth 1 -type f \( -path "$1" -o -name '*.conf' \) -printf '%Ts %p\n' 2> /dev/null \
        | sort -n -k1,1 \
        | tail -n 1
}

# Succeeds, printing the reason, when the running service $1 started before the
# newest of the config file $2 and the drop-ins in directory $3 was last
# modified, so it is running an older configuration than the one on disk. A
# file modified in the same second the service started counts as loaded, so a
# deploy followed straight away by a restart is not restarted again next run.
# When the start time cannot be read, a restart is asked for, because nothing
# shows the configuration on disk was loaded.
service_older_than_config() {
    service_name="$1"
    config_file="$2"
    config_directory="$3"

    newest="$(newest_config_file "${config_file}" "${config_directory}")"
    if [ -z "${newest}" ]; then
        return 1
    fi
    newest_epoch="${newest%% *}"
    newest_path="${newest#* }"

    started_epoch="$(service_start_epoch "${service_name}")"
    if [ -z "${started_epoch}" ]; then
        printf 'could not read when %s started, so %s may not be loaded\n' "${service_name}" "${newest_path}"
        return 0
    fi

    if [ "${newest_epoch}" -gt "${started_epoch}" ]; then
        printf '%s changed after %s started\n' "${newest_path}" "${service_name}"
        return 0
    fi
    return 1
}
