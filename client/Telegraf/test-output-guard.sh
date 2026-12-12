#!/bin/sh
# Sourced by install.sh: stops a test run of install.sh in a throwaway podman
# or docker container from starting Telegraf with the production output. Such
# a container's host name is its container ID, so its metrics would show up in
# VictoriaMetrics as a host that never existed. In a container, install.sh only
# runs when the defaults file the Telegraf unit reads sets TELEGRAF_OUTPUT_URL,
# which telegraf.conf uses in place of the production URL. The caller provides
# sudo, info and die.

# Files podman (/run/.containerenv) and docker (/.dockerenv) create in every
# container. LXC system containers have neither, so a host that is an LXC
# container is not treated as a test run.
CONTAINER_MARKERS="${CONTAINER_MARKERS:-/run/.containerenv /.dockerenv}"

in_test_container() {
    for marker in ${CONTAINER_MARKERS}; do
        if [ -e "${marker}" ]; then
            return 0
        fi
    done
    return 1
}

# Prints the TELEGRAF_OUTPUT_URL value the defaults file $1 sets, or nothing.
defaults_output_url() {
    if ! sudo test -e "$1"; then
        return 0
    fi
    defaults_content="$(sudo cat "$1")" || die "Failed to read $1"
    printf '%s\n' "${defaults_content}" \
        | sed -n -E 's/^[[:space:]]*(export[[:space:]]+)?TELEGRAF_OUTPUT_URL=["'"'"']?([^"'"'"'[:space:]]*).*/\2/p' \
        | tail -n 1
}

# Prints the production host from the ${TELEGRAF_OUTPUT_URL:-https://<host>}
# default of the output URL in the Telegraf config $1, or nothing.
production_output_host() {
    sed -n 's|.*TELEGRAF_OUTPUT_URL:-https\{0,1\}://\([^/"}]*\).*|\1|p' "$1" | head -n 1
}

# Dies in a podman or docker container unless the defaults file $1 sends the
# output somewhere other than the production host in the Telegraf config $2.
require_test_output_in_container() {
    if ! in_test_container; then
        return 0
    fi

    production_host="$(production_output_host "$2")"
    if [ -z "${production_host}" ]; then
        die "$2 does not take its output URL from TELEGRAF_OUTPUT_URL, so a test run in this container could not be kept away from production."
    fi

    output_url="$(defaults_output_url "$1")"
    case "${output_url}" in
        '')
            die "install.sh is running in a container, so this is a test run, and $1 does not set TELEGRAF_OUTPUT_URL: Telegraf would write this container's metrics to production. Set TELEGRAF_OUTPUT_URL in $1 to a test endpoint first (see 'Testing the client' in the README)."
            ;;
        *"${production_host}"*)
            die "install.sh is running in a container and TELEGRAF_OUTPUT_URL in $1 is the production output (${output_url}). Point it at a test endpoint."
            ;;
    esac
    info "Running in a container: Telegraf writes to the test endpoint ${output_url}."
}
