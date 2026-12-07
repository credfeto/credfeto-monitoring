#!/bin/sh
# Sourced by install.sh and configure.sh: builds, validates and installs
# /etc/sudoers.d/telegraf-smart, the rule that lets telegraf run the read-only
# smartctl queries inputs.smart needs. The caller provides die, info, success
# and work_dir (a private temporary directory).

# Only plain absolute paths are allowed into the sudoers rule: whitespace,
# commas, wildcards, colons, backslashes and similar are sudoers syntax and
# could widen the rule beyond the single binary intended.
require_sudoers_safe_path() {
    case "$1" in
        /*) ;;
        *) die "Refusing to add non-absolute path to sudoers: $1" ;;
    esac
    case "$1" in
        *[!/._+0-9A-Za-z-]*) die "Refusing to add path with unsafe characters to sudoers: $1" ;;
    esac
}

# A NOPASSWD rule is only as safe as the file it names: anyone who can replace
# that file, or any directory above it, gains root on the next Telegraf poll
# (on Debian, for example, the staff group can write /usr/local/sbin). So the
# file and every directory up to / must be owned by root and writable by
# nobody else. A symlink's own mode is always 777 and is never used, so only
# its owner is checked; collect_smartctl_paths adds its canonical target too, so
# that target's own chain is checked as well.
require_root_controlled_path() {
    checked_path="$1"
    while :; do
        owner_and_mode=$(stat -c '%u %a' "${checked_path}") || die "Cannot read the owner and mode of ${checked_path}."
        if [ "${owner_and_mode%% *}" != "0" ]; then
            die "Refusing to add $1 to sudoers: ${checked_path} is not owned by root."
        fi
        if [ ! -L "${checked_path}" ] && [ $((0${owner_and_mode#* } & 022)) -ne 0 ]; then
            die "Refusing to add $1 to sudoers: ${checked_path} is writable by its group or by others."
        fi
        if [ "${checked_path}" = "/" ]; then
            return 0
        fi
        checked_path=$(dirname "${checked_path}")
    done
}

# Resolved against a fixed system PATH rather than the caller's, so a
# user-writable directory early in the caller's PATH cannot end up trusted.
# configure.sh's SYSTEM_PATH is the same list and must be kept matching it.
resolve_system_command() (
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    command -v "$1"
)

# Adds a path to smartctl_paths once, after the sudoers safety checks.
add_smartctl_path() {
    require_sudoers_safe_path "$1"
    require_root_controlled_path "$1"
    case " ${smartctl_paths} " in
        *" $1 "*) ;;
        *) smartctl_paths="${smartctl_paths:+${smartctl_paths} }$1" ;;
    esac
}

# Telegraf runs `sudo -n` with the smartctl its own service PATH finds, which
# can differ from the one resolved here (on merged-sbin systems such as Arch,
# /usr/sbin is a symlink to /usr/bin, so either may be found). Classic sudo
# matches by inode, but sudo-rs or stricter matching may compare the path, so
# the rule lists every path that reaches the same binary: the resolved one,
# its canonical target, and /usr/bin and /usr/sbin when they lead to it.
collect_smartctl_paths() {
    smartctl_paths=""
    resolved_path=$(resolve_system_command smartctl) || die "smartctl not found after installing smartmontools."
    canonical_path=$(readlink -f "${resolved_path}") || die "Cannot resolve the real path of ${resolved_path}."
    add_smartctl_path "${resolved_path}"
    add_smartctl_path "${canonical_path}"
    for alternative_path in /usr/bin/smartctl /usr/sbin/smartctl; do
        if [ -e "${alternative_path}" ] && [ "$(readlink -f "${alternative_path}")" = "${canonical_path}" ]; then
            add_smartctl_path "${alternative_path}"
        fi
    done
}

# Prints one Cmnd_Alias entry, preceded by the comma and line continuation
# that end the previous entry, and counts it.
append_sudoers_command() {
    if [ "${command_count}" -gt 0 ]; then
        printf ', \\\n    '
    fi
    printf '%s' "$1"
    command_count=$((command_count + 1))
}

# sudo-rs (Ubuntu 26.04's default sudo) prints "sudo-rs <version>" as the first
# line of --version. The sudo binary is checked too, because the version string
# alone has missed it: Ubuntu points the sudo alternative at
# /usr/lib/cargo/bin/sudo, and other packagings name the binary sudo-rs.
# Anything else is treated as classic sudo, whose sudoers syntax is the
# superset. This only picks the first candidate: the rule is always validated
# with visudo before it is installed.
is_sudo_rs() {
    case "$(sudo --version 2>/dev/null | head -n 1)" in
        sudo-rs*) return 0 ;;
    esac
    sudo_binary=$(resolve_system_command sudo) || return 1
    case "$(readlink -f "${sudo_binary}")" in
        *sudo-rs* | */cargo/bin/sudo) return 0 ;;
        *) return 1 ;;
    esac
}

# Writes the rule for smartctl_paths to the file $1 and counts its commands in
# command_count. $2 is "with-defaults" to add the classic-sudo Defaults! line,
# or "without-defaults" to leave it out.
write_smart_sudoers_candidate() {
    command_count=0
    {
        printf '%s\n' "# Installed by credfeto-monitoring client/Telegraf/install.sh: read-only"
        printf '%s\n' "# smartctl queries for Telegraf's inputs.smart (use_sudo = true)."
        printf '%s' "Cmnd_Alias TELEGRAF_SMARTCTL = "
        for smartctl_path in ${smartctl_paths}; do
            smartctl_query="${smartctl_path} --info --health --attributes --tolerance\\=verypermissive -n standby --format\\=brief"
            append_sudoers_command "${smartctl_path} --scan"
            append_sudoers_command "${smartctl_path} --scan --device\\=nvme"
            for letter in a b c d e f g h i j k l m n o p q r s t u v w x y z; do
                append_sudoers_command "${smartctl_query} /dev/sd${letter}"
            done
            nvme_index=0
            while [ "${nvme_index}" -le 15 ]; do
                append_sudoers_command "${smartctl_query} /dev/nvme${nvme_index}"
                nvme_index=$((nvme_index + 1))
            done
        done
        printf '\n%s\n' "telegraf ALL=(root) NOPASSWD: TELEGRAF_SMARTCTL"
        if [ "$2" = "with-defaults" ]; then
            printf '%s\n' "Defaults!TELEGRAF_SMARTCTL !logfile, !syslog, !pam_session"
        fi
    } > "$1"
}

install_telegraf_smart_sudoers() {
    info "Granting telegraf passwordless sudo for read-only smartctl queries..."

    sudoers_path="/etc/sudoers.d/telegraf-smart"
    collect_smartctl_paths

    # Each entry is the exact argv Telegraf's inputs.smart runs (`sudo -n` plus
    # the scans and the per-device query), so telegraf cannot use sudo to run
    # smartctl self-tests or --set, or nvme-cli's format/sanitize/write.
    # - nvme is left out: inputs.smart only runs it when enable_extensions is
    #   set, which telegraf.conf does not do.
    # - Every device is listed by exact path, with no `*`, `?` or bracket
    #   class: classic sudo wildcards match across spaces (so `/dev/*` would
    #   also allow extra options after the device path), and sudo-rs compares
    #   bracket classes literally, so they would never match a real disk.
    # - Line breaks come only after a comma, because sudo-rs 0.2.13 cannot
    #   continue a line in the middle of one command's arguments.
    # - `=` must be escaped in sudoers command arguments.
    # - The Defaults! line stops sudo writing a log entry and a PAM session
    #   for every poll, as the inputs.smart README recommends. It is left out
    #   under sudo-rs, which has none of these settings and fails visudo -c on
    #   them (so does any host it is wrongly written for, so a rejected
    #   candidate is regenerated without it); sudo-rs has no equivalent until
    #   0.2.15's !log_allowed.
    # - sudo-rs refuses a list of more than 127 items, so under sudo-rs the
    #   entry count is checked below: each smartctl path adds 44 (2 scans +
    #   26 sd + 16 nvme), and the usual one or two paths stay well under it.
    #   Classic sudo has no such limit, so the check is skipped there.
    candidate="${work_dir:?the caller sets work_dir}/telegraf-smart.sudoers"
    if is_sudo_rs; then
        defaults_mode="without-defaults"
    else
        defaults_mode="with-defaults"
    fi
    write_smart_sudoers_candidate "${candidate}" "${defaults_mode}"

    # A host whose sudo was not recognised as sudo-rs gets the Defaults! line,
    # which sudo-rs's visudo rejects, so a rejected candidate is regenerated
    # without it and validated again. Only a candidate that passes is installed.
    if ! sudo visudo -cf "${candidate}" > /dev/null 2>&1 && [ "${defaults_mode}" = "with-defaults" ]; then
        info "visudo rejected the sudo log and PAM settings line (as sudo-rs does), regenerating without it..."
        defaults_mode="without-defaults"
        write_smart_sudoers_candidate "${candidate}" "${defaults_mode}"
    fi

    if [ "${command_count}" -gt 127 ] && [ "${defaults_mode}" = "without-defaults" ]; then
        die "Generated sudoers rule has ${command_count} commands, over sudo-rs's 127-item limit (smartctl paths: ${smartctl_paths})."
    fi

    sudo visudo -cf "${candidate}" > /dev/null || die "Generated sudoers rule failed visudo validation."

    # The installed file is readable by root only, so the comparison runs as root.
    if sudo cmp -s "${candidate}" "${sudoers_path}"; then
        info "telegraf SMART sudoers rule already up to date, skipping."
        return
    fi

    sudo install -o root -g root -m 0440 "${candidate}" "${sudoers_path}"
    success "Installed ${sudoers_path}."
}
