#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TELEGRAF_CONF_SRC="${SCRIPT_DIR}/telegraf.conf"
TELEGRAF_CONF_DEST="/etc/telegraf/telegraf.conf"
TELEGRAF_DEFAULTS="/etc/default/telegraf"
TELEGRAF_DROPIN_SRC="${SCRIPT_DIR}/telegraf.d/docker.conf"
TELEGRAF_DROPIN_DIR="/etc/telegraf/telegraf.d"
TELEGRAF_DROPIN_DEST="${TELEGRAF_DROPIN_DIR}/docker.conf"
# smart-sudoers.sh's resolve_system_command uses the same list and must match it.
SYSTEM_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

die() {
    if [ -t 2 ]; then
        printf '\n\033[31m✗\033[0m %s\n' "$*" >&2
    else
        printf '\n✗ %s\n' "$*" >&2
    fi
    exit 1
}

success() {
    if [ -t 1 ]; then
        printf '\n\033[32m✓\033[0m %s\n' "$*"
    else
        printf '\n✓ %s\n' "$*"
    fi
}

info() {
    if [ -t 1 ]; then
        printf '\n\033[32m→\033[0m %s\n' "$*"
    else
        printf '\n→ %s\n' "$*"
    fi
}

# The telegraf SMART sudoers rule is built, validated with visudo and installed
# by smart-sudoers.sh on every run, so an installed rule that no longer passes
# visudo (for example after the host switched to sudo-rs) is replaced.
# shellcheck source-path=SCRIPTDIR source=smart-sudoers.sh
. "${SCRIPT_DIR}/smart-sudoers.sh"

# require_test_output_in_container stops a test run in a podman or docker
# container before it can start Telegraf with the production output.
# shellcheck source-path=SCRIPTDIR source=test-output-guard.sh
. "${SCRIPT_DIR}/test-output-guard.sh"

# service_older_than_config tells manage_service when the running service
# predates telegraf.conf or a drop-in, such as a host's own edited docker.conf.
# shellcheck source-path=SCRIPTDIR source=config-freshness.sh
. "${SCRIPT_DIR}/config-freshness.sh"

# Returns true (0) when running inside a Claude Code Bash-tool session.
# Claude Code sets CLAUDECODE=1 in every shell it spawns via the Bash tool;
# that value is inherited by subprocesses (e.g. git hooks).
# Source: https://docs.anthropic.com/en/docs/claude-code/settings#environment-variables
is_ai_agent() {
    [ "${CLAUDECODE:-}" = "1" ]
}

# Prints the primary key fingerprint of a key file, or nothing if the file is
# missing or unparsable.
key_fingerprint() {
    gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }'
}

setup_influxdata_apt_repo() {
    info "Adding InfluxData apt repository..."

    # The old install left this file behind; a repository still configured to
    # trust it fails apt-get update with NO_PUBKEY once InfluxData rotates keys.
    # Removed unconditionally (not just when telegraf is missing) so a host that
    # already has telegraf installed is repaired too, rather than left with a
    # sources entry pointing at a keyring file that no longer exists.
    sudo rm -f /etc/apt/trusted.gpg.d/influxdata-archive_compat.gpg

    # Verified directly against https://repos.influxdata.com/influxdata-archive.key
    # with `gpg --show-keys --with-colons`; this is the primary key fingerprint,
    # which stays constant when InfluxData rotates its signing subkeys, so pinning
    # it does not break the install each time a subkey changes.
    influxdata_key_fingerprint="24C975CBA61A024EE1B631787C3D57159FC2F927"
    keyring_path="/etc/apt/keyrings/influxdata-archive.gpg"
    sources_list="/etc/apt/sources.list.d/influxdata.list"
    sources_list_line="deb [arch=$(dpkg --print-architecture) signed-by=${keyring_path}] https://repos.influxdata.com/ubuntu stable main"
    export GNUPGHOME="${work_dir}/gnupg"
    mkdir -m 0700 "${GNUPGHOME}"

    # Skip the network fetch when the installed keyring is already the verified
    # key, so re-running this script on an already-repaired host is a no-op here.
    if [ "$(key_fingerprint "${keyring_path}")" != "${influxdata_key_fingerprint}" ]; then
        curl -fsSL https://repos.influxdata.com/influxdata-archive.key -o "${work_dir}/key.asc"

        actual_fingerprint=$(key_fingerprint "${work_dir}/key.asc")
        if [ "${actual_fingerprint}" != "${influxdata_key_fingerprint}" ]; then
            die "InfluxData signing key fingerprint mismatch: expected ${influxdata_key_fingerprint}, got ${actual_fingerprint:-<none>}"
        fi

        # Import then re-export by the verified fingerprint, rather than
        # dearmoring the downloaded file wholesale: this guarantees only the
        # pinned key's material reaches the trusted keyring even if the
        # response ever bundled the legitimate key alongside another one.
        gpg --quiet --import "${work_dir}/key.asc"
        gpg --yes --output "${work_dir}/key.gpg" --export "${influxdata_key_fingerprint}"

        sudo install -d -m 0755 /etc/apt/keyrings
        sudo install -m 0644 "${work_dir}/key.gpg" "${keyring_path}"
    fi

    if [ "$(cat "${sources_list}" 2>/dev/null)" != "${sources_list_line}" ]; then
        echo "${sources_list_line}" | sudo tee "${sources_list}" > /dev/null
    fi
}

apt_package_installed() {
    dpkg -l "$1" 2>/dev/null | grep -q '^ii'
}

# Package lists are refreshed only when a requested package is missing.
# The first argument is "with-recommends" or "without-recommends".
install_apt_packages() {
    recommends_mode="$1"
    shift

    for package in "$@"; do
        shift
        if apt_package_installed "${package}"; then
            info "${package} already installed, skipping package install."
        else
            set -- "$@" "${package}"
        fi
    done

    if [ "$#" -gt 0 ]; then
        if [ "${recommends_mode}" = "without-recommends" ]; then
            set -- --no-install-recommends "$@"
        fi
        sudo apt-get update -qq
        sudo apt-get install -y "$@"
    fi
}

install_pacman_packages() {
    for package in "$@"; do
        shift
        if pacman -Qi "${package}" > /dev/null 2>&1; then
            info "${package} already installed, skipping package install."
        else
            set -- "$@" "${package}"
        fi
    done

    if [ "$#" -gt 0 ]; then
        sudo pacman -Syu --needed --noconfirm "$@"
    fi
}

install_ubuntu() {
    info "Installing Telegraf and SMART tools on Ubuntu/Debian..."
    setup_influxdata_apt_repo
    # telegraf keeps its Recommends (influxdata-archive-keyring).
    install_apt_packages with-recommends telegraf
    # smartmontools Recommends a mailx, which pulls in an MTA (postfix, whose
    # debconf dialog stops the script, or exim4). Without an MTA smartd cannot
    # send its mail warnings, but it still logs them to the journal.
    install_apt_packages without-recommends smartmontools nvme-cli
}

install_arch() {
    info "Installing Telegraf and SMART tools on Arch Linux..."
    install_pacman_packages telegraf smartmontools nvme-cli
}

detect_and_install() {
    if command -v apt-get > /dev/null 2>&1; then
        install_ubuntu
    elif command -v pacman > /dev/null 2>&1; then
        install_arch
    else
        die "Unsupported package manager: only apt (Ubuntu/Debian) and pacman (Arch) are supported."
    fi
}

add_telegraf_to_docker_group() {
    info "Adding telegraf user to docker group for Docker stats collection..."
    if getent group docker > /dev/null 2>&1; then
        if ! id telegraf 2>/dev/null | grep -q '(docker)'; then
            sudo usermod -aG docker telegraf
            success "Added telegraf to docker group."
        else
            info "telegraf already in docker group, skipping."
        fi
    else
        info "docker group not found, skipping. Docker stats will not be available until Docker is installed and the group exists."
    fi
}

# Installs SOURCE as DEST with MODE when DEST differs (or is missing), and
# records that something changed in reliability_changed (and, for the telegraf
# drop-ins, in telegraf_restart_needed). Compared as root, so a root-only
# destination still compares correctly.
install_if_changed() {
    source_path="$1"
    dest_path="$2"
    mode="$3"
    if sudo cmp -s "${source_path}" "${dest_path}"; then
        return 1
    fi
    sudo install -o root -g root -m "${mode}" "${source_path}" "${dest_path}"
    info "Installed ${dest_path}."
    reliability_changed=1
    return 0
}

# The same telegraf reliability fixes credfeto-setup-arch-vm's roles/telegraf
# applies to the Arch fleet, from the copies in systemd/ next to this script:
# - 10-http1.conf: HTTP/1.1 for the outputs, so a connection a firewall or ISP
#   drop killed is replaced on the next write instead of failing for ~15 min;
# - hardening.conf: sandboxing directives that add no mount namespace, so the
#   disk input's series do not change;
# - telegraf-write-watchdog (+ .service, .timer): restarts telegraf when its
#   writes have failed for most of the last 5 minutes, rate-limited.
# Idempotent: files are copied only when they differ, systemd is reloaded only
# when something changed, and telegraf is restarted (by manage_service, once,
# together with any configuration change) only when a drop-in did.
install_telegraf_reliability() {
    if [ ! -d /run/systemd/system ]; then
        info "systemd is not running, skipping the telegraf reliability drop-ins and watchdog."
        return
    fi

    info "Installing telegraf reliability drop-ins and write watchdog..."
    systemd_source="${SCRIPT_DIR}/systemd"
    reliability_changed=0

    sudo install -d -o root -g root -m 0755 /etc/systemd/system/telegraf.service.d
    for drop_in in 10-http1.conf hardening.conf; do
        if install_if_changed "${systemd_source}/${drop_in}" "/etc/systemd/system/telegraf.service.d/${drop_in}" 0644; then
            telegraf_restart_needed=1
        fi
    done

    # The script goes in before the units that run it, so the timer never fires
    # with the script missing.
    sudo install -d -o root -g root -m 0755 /usr/local/libexec
    install_if_changed "${systemd_source}/telegraf-write-watchdog" /usr/local/libexec/telegraf-write-watchdog 0755 || true
    timer_changed=0
    install_if_changed "${systemd_source}/telegraf-write-watchdog.service" /etc/systemd/system/telegraf-write-watchdog.service 0644 || true
    if install_if_changed "${systemd_source}/telegraf-write-watchdog.timer" /etc/systemd/system/telegraf-write-watchdog.timer 0644; then
        timer_changed=1
    fi

    if [ "${reliability_changed}" -eq 1 ]; then
        sudo systemctl daemon-reload
    fi

    sudo systemctl enable --now telegraf-write-watchdog.timer > /dev/null 2>&1 \
        || die "Failed to enable telegraf-write-watchdog.timer."
    # A running timer keeps the schedule it was started with.
    if [ "${timer_changed}" -eq 1 ]; then
        sudo systemctl restart telegraf-write-watchdog.timer
    fi

    if [ "${reliability_changed}" -eq 1 ]; then
        success "telegraf reliability drop-ins and watchdog installed."
    else
        info "telegraf reliability drop-ins and watchdog already up to date, skipping."
    fi
}

# The configuration step (validate and deploy telegraf.conf, then start or
# restart the service only when something changed) runs at the end of every
# install, so one command brings a host fully up to date.
# The checks run with a fixed system PATH rather than the invoking user's, so
# a user-writable directory early in that PATH cannot change what is found.
run_with_system_path() (
    PATH="${SYSTEM_PATH}"
    "$@"
)

system_command_exists() {
    run_with_system_path command -v "$1" >/dev/null 2>&1
}

# install_telegraf_smart_sudoers has run by now, so smartctl and a rule that
# passed visudo are in place; inputs.smart fails the config check without them.
require_smart_prerequisites() {
    if ! system_command_exists smartctl; then
        die "smartctl not found after installing smartmontools."
    fi
    if ! sudo test -f /etc/sudoers.d/telegraf-smart; then
        die "/etc/sudoers.d/telegraf-smart was not installed."
    fi
}

# Copies the drop-ins Telegraf will load after this run into a directory the
# invoking user can read: every host *.conf as it is, plus the repo docker.conf
# only when the host has none, because deploy_docker_dropin never replaces a
# host's own copy.
stage_config_directory() {
    staged_dir="$1"
    mkdir -m 0700 "${staged_dir}"

    for host_conf in "${TELEGRAF_DROPIN_DIR}"/*.conf; do
        if [ -f "${host_conf}" ]; then
            host_conf_content="$(sudo cat "${host_conf}")" || die "Failed to read ${host_conf}"
            printf '%s\n' "${host_conf_content}" > "${staged_dir}/${host_conf##*/}"
        fi
    done

    # Checked as root as well, in case the directory is not readable by the
    # invoking user and the loop above could not list it.
    if [ ! -e "${staged_dir}/docker.conf" ]; then
        if sudo test -e "${TELEGRAF_DROPIN_DEST}"; then
            host_conf_content="$(sudo cat "${TELEGRAF_DROPIN_DEST}")" || die "Failed to read ${TELEGRAF_DROPIN_DEST}"
            printf '%s\n' "${host_conf_content}" > "${staged_dir}/docker.conf"
        else
            cp "${TELEGRAF_DROPIN_SRC}" "${staged_dir}/docker.conf"
        fi
    fi
}

validate_config() {
    info "Validating Telegraf configuration..."

    if [ ! -f "${TELEGRAF_CONF_SRC}" ]; then
        die "telegraf.conf not found at ${TELEGRAF_CONF_SRC}"
    fi

    if [ ! -f "${TELEGRAF_DROPIN_SRC}" ]; then
        die "docker.conf not found at ${TELEGRAF_DROPIN_SRC}"
    fi

    if ! system_command_exists telegraf; then
        die "telegraf not found after installing it."
    fi

    require_smart_prerequisites

    staged_dropin_dir="${work_dir}/telegraf.d"
    stage_config_directory "${staged_dropin_dir}"

    if ! check_output="$(run_with_system_path telegraf config check --config "${TELEGRAF_CONF_SRC}" --config-directory "${staged_dropin_dir}" 2>&1)"; then
        die "Telegraf rejected ${TELEGRAF_CONF_SRC} with the drop-ins for ${TELEGRAF_DROPIN_DIR}:
${check_output}"
    fi

    success "Configuration is valid."
}

# Matches the flag in either spelling Telegraf accepts (-config-directory or
# --config-directory), followed by a space or "=" and the drop-in directory.
config_directory_flag_present() {
    grep -Eq -e "-{1,2}config-directory([[:space:]]+|=)[\"']?/etc/telegraf/telegraf\\.d/?([\"'[:space:]]|\$)"
}

defaults_file_opts_load_config_directory() {
    if ! printf '%s\n' "$1" | grep -q "EnvironmentFile=-*${TELEGRAF_DEFAULTS}"; then
        return 1
    fi
    if ! sudo test -e "${TELEGRAF_DEFAULTS}"; then
        return 1
    fi
    defaults_content="$(sudo cat "${TELEGRAF_DEFAULTS}")" || die "Failed to read ${TELEGRAF_DEFAULTS}"
    printf '%s\n' "${defaults_content}" \
        | grep -E '^[[:space:]]*(export[[:space:]]+)?TELEGRAF_OPTS=' \
        | config_directory_flag_present
}

# Without the config directory the Docker input, which now lives only in
# docker.conf, would vanish at the next restart with no error, so this stops
# before anything under /etc/telegraf is changed. The unit is not rewritten:
# on Arch it is owned by credfeto-setup-arch-vm's telegraf role.
require_unit_loads_config_directory() {
    if [ ! -d /run/systemd/system ]; then
        info "systemd is not running, skipping the Telegraf unit config directory check."
        return 0
    fi

    unit_file="$(systemctl show --property=FragmentPath --value telegraf)"
    if [ -z "${unit_file}" ]; then
        die "No telegraf systemd unit found after installing Telegraf."
    fi

    unit_content="$(systemctl cat telegraf 2>/dev/null)" || die "Failed to read the Telegraf unit ${unit_file}"
    exec_start="$(printf '%s\n' "${unit_content}" | grep -E '^[[:space:]]*ExecStart=' || true)"

    if printf '%s\n' "${exec_start}" | config_directory_flag_present; then
        return 0
    fi

    if printf '%s\n' "${exec_start}" | grep -q 'TELEGRAF_OPTS' \
        && defaults_file_opts_load_config_directory "${unit_content}"; then
        return 0
    fi

    die "The Telegraf unit ${unit_file} does not load ${TELEGRAF_DROPIN_DIR}: its ExecStart must pass --config-directory ${TELEGRAF_DROPIN_DIR} (or TELEGRAF_OPTS in ${TELEGRAF_DEFAULTS} must supply it), or the Docker input in ${TELEGRAF_DROPIN_DEST} is never loaded."
}

deploy_config() {
    info "Deploying Telegraf configuration..."

    if cmp -s "${TELEGRAF_CONF_SRC}" "${TELEGRAF_CONF_DEST}" 2>/dev/null; then
        info "Configuration unchanged, skipping deploy."
        return 0
    fi

    sudo install -o root -g root -m 0644 "${TELEGRAF_CONF_SRC}" "${TELEGRAF_CONF_DEST}" || die "Failed to deploy configuration to ${TELEGRAF_CONF_DEST}"
    success "Configuration deployed to ${TELEGRAF_CONF_DEST}"
    return 1
}

# A host's own docker.conf is never replaced, so it survives every re-run.
deploy_docker_dropin() {
    info "Deploying the Docker input drop-in..."

    if ! sudo test -d "${TELEGRAF_DROPIN_DIR}"; then
        sudo install -d -o root -g root -m 0755 "${TELEGRAF_DROPIN_DIR}" || die "Failed to create ${TELEGRAF_DROPIN_DIR}"
    fi

    if sudo test -e "${TELEGRAF_DROPIN_DEST}"; then
        info "${TELEGRAF_DROPIN_DEST} already exists, leaving the host's copy unchanged."
        return 0
    fi

    sudo install -o root -g root -m 0644 "${TELEGRAF_DROPIN_SRC}" "${TELEGRAF_DROPIN_DEST}" || die "Failed to deploy ${TELEGRAF_DROPIN_DEST}"
    success "Docker input drop-in deployed to ${TELEGRAF_DROPIN_DEST}"
    return 1
}

# These run as if conditions, where set -e is suspended, so a failed sudo read
# must die explicitly rather than be mistaken for a negative answer.
defaults_file_defines_opts() {
    defaults_content="$(sudo cat "${TELEGRAF_DEFAULTS}")" || die "Failed to read ${TELEGRAF_DEFAULTS}"
    printf '%s\n' "${defaults_content}" | grep -Eq '^[[:space:]]*(export[[:space:]]+)?TELEGRAF_OPTS='
}

defaults_file_lacks_trailing_newline() {
    last_char="$(sudo tail -c 1 "${TELEGRAF_DEFAULTS}")" || die "Failed to read ${TELEGRAF_DEFAULTS}"
    [ -n "${last_char}" ]
}

create_empty_defaults_file() {
    info "Creating ${TELEGRAF_DEFAULTS}..."
    sudo install -o root -g root -m 0644 /dev/null "${TELEGRAF_DEFAULTS}" || die "Failed to create ${TELEGRAF_DEFAULTS}"
}

# Appending via tee -a keeps the existing file's ownership and permissions.
append_opts_to_defaults_file() {
    info "Adding TELEGRAF_OPTS to ${TELEGRAF_DEFAULTS}..."
    if defaults_file_lacks_trailing_newline; then
        printf '\n' | sudo tee -a "${TELEGRAF_DEFAULTS}" > /dev/null || die "Failed to update ${TELEGRAF_DEFAULTS}"
    fi
    printf 'TELEGRAF_OPTS=""\n' | sudo tee -a "${TELEGRAF_DEFAULTS}" > /dev/null || die "Failed to update ${TELEGRAF_DEFAULTS}"
    success "Added TELEGRAF_OPTS to ${TELEGRAF_DEFAULTS}"
}

# The InfluxData package unit expands $TELEGRAF_OPTS from this file and systemd
# warns on every start when it is undefined; the Arch unit references neither.
ensure_defaults_file() {
    if ! systemctl cat telegraf 2>/dev/null | grep -q "EnvironmentFile=-*${TELEGRAF_DEFAULTS}"; then
        info "Telegraf unit does not read ${TELEGRAF_DEFAULTS}, skipping defaults file."
        return 0
    fi

    if [ ! -e "${TELEGRAF_DEFAULTS}" ]; then
        create_empty_defaults_file
    elif defaults_file_defines_opts; then
        info "${TELEGRAF_DEFAULTS} already defines TELEGRAF_OPTS, leaving it unchanged."
        return 0
    fi

    append_opts_to_defaults_file
    return 1
}

# Restarts Telegraf when install.sh changed its configuration or systemd
# drop-ins, or when the running service started before telegraf.conf or a
# drop-in was last modified (a host's own drop-in edited outside this script).
manage_service() {
    config_changed="$1"

    if [ ! -d /run/systemd/system ]; then
        info "systemd is not running, skipping the Telegraf service step."
        return 0
    fi

    info "Enabling Telegraf service..."
    sudo systemctl enable telegraf

    if [ "${config_changed}" = "1" ] || [ "${telegraf_restart_needed}" = "1" ]; then
        info "Configuration or systemd drop-ins changed, restarting Telegraf..."
        sudo systemctl restart telegraf
    elif ! sudo systemctl is-active --quiet telegraf; then
        info "Telegraf not running, starting..."
        sudo systemctl start telegraf
    elif restart_reason="$(service_older_than_config telegraf "${TELEGRAF_CONF_DEST}" "${TELEGRAF_DROPIN_DIR}")"; then
        # validate_config has already checked every host drop-in, so a broken
        # one stopped the script before this restart.
        info "${restart_reason}, restarting Telegraf..."
        sudo systemctl restart telegraf
    else
        info "Telegraf already running with unchanged config, skipping restart."
    fi

    success "Telegraf service is active."
}

main() {
    # A single EXIT trap covers every temporary file, because POSIX sh keeps
    # only one handler per condition and a later trap would replace this one.
    work_dir=$(mktemp -d)
    trap 'rm -rf "${work_dir}"' EXIT

    telegraf_restart_needed=0
    config_changed=0

    require_test_output_in_container "${TELEGRAF_DEFAULTS}" "${TELEGRAF_CONF_SRC}"
    detect_and_install
    install_telegraf_smart_sudoers
    add_telegraf_to_docker_group
    install_telegraf_reliability

    validate_config
    require_unit_loads_config_directory
    # set -e is suspended inside a function called on the left of ||, so the
    # writes in these functions fail explicitly with || die.
    deploy_config || config_changed=1
    deploy_docker_dropin || config_changed=1
    ensure_defaults_file || config_changed=1
    manage_service "${config_changed}"
    success "Telegraf installation and configuration complete."
}

main
