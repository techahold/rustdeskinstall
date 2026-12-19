#!/usr/bin/env bash
# Derived from techahold/rustdeskinstall (3b6abc1ce83c09a82e4bea88e94b61bfb37f1272).
# Copyright (c) 2022 dinger1986. Distributed under the MIT license (see LICENSE).
# Developed by Özgür Konstantin Kazanççı - ozgur@kazancci.com

set -Eeuo pipefail

BIN_DIR=/opt/rustdesk
DATA_DIR=/var/lib/rustdesk
UNIT_DIR=/etc/systemd/system
RELEASE_URL=https://github.com/rustdesk/rustdesk-server/releases/download
RELEASE_API=https://api.github.com/repos/rustdesk/rustdesk-server/releases
SIGNAL=rustdesksignal.service
RELAY=rustdeskrelay.service

note() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
Update an existing RustDesk Server OSS installation on Linux with systemd.

  sudo bash update.sh [options]

      --check           Verify and compare the release without installing it
      --version X.Y.Z   Select a stable release instead of the latest one
      --no-sudo         Require root privileges without invoking sudo
  -h, --help            Show this help

Updates preserve existing service definitions and the RustDesk key pair.
Changing the binaries briefly interrupts active relay connections.
The updater leaves HTTP services, firewall rules and network settings alone.
HELP
}

# Keep the release and recovery helpers in sync with install.sh.
# Each script supports the documented single-file download workflow.

detect_platform() {
    local file=${1:-/etc/os-release} ID='' ID_LIKE='' family
    [[ -r $file ]] || return 1
    # shellcheck disable=SC1090
    . "$file" || return 1
    local -a families
    [[ -n $ID || -n $ID_LIKE ]] || return 1
    read -r -a families <<< "${ID,,} ${ID_LIKE,,}"
    for family in "${families[@]}"; do
        case "$family" in
            debian|ubuntu) platform=debian; return 0 ;;
            rhel|centos|redhat|rocky|almalinux|ol|fedora) platform=rhel; return 0 ;;
            arch|archlinux) platform=arch; return 0 ;;
        esac
    done
    return 1
}

detect_architecture() {
    case "$1" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64v8 ;;
        armv7l|armv7|armv8l|armhf) arch=armv7 ;;
        *) die "No supported RustDesk Server package for $1." ;;
    esac
}

install_dependencies() {
    local py=python3 ip_pkg=iproute2 proc=procps-ng accounts=shadow-utils
    local no_login=util-linux ca_bundle=/etc/ssl/certs/ca-certificates.crt rpm_tool
    local -a missing=()
    case "$platform" in
        debian) proc=procps; accounts=passwd; no_login=login ;;
        arch) py=python; accounts=shadow ;;
        rhel)
            ip_pkg=iproute
            ca_bundle=/etc/pki/tls/certs/ca-bundle.crt
            if [[ -s /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem ]]; then
                ca_bundle=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
            fi ;;
        *) die 'Unsupported package manager.' ;;
    esac
    command -v curl >/dev/null || missing+=(curl)
    command -v cmp >/dev/null || missing+=(diffutils)
    command -v unzip >/dev/null || missing+=(unzip)
    command -v python3 >/dev/null || missing+=("$py")
    if ! command -v ip >/dev/null || ! command -v ss >/dev/null; then missing+=("$ip_pkg"); fi
    if (( tune )); then
        command -v sysctl >/dev/null || missing+=("$proc")
        command -v modprobe >/dev/null || missing+=(kmod)
    fi
    if [[ $updating_only != 1 ]]; then
        command -v useradd >/dev/null || missing+=("$accounts")
        command -v nologin >/dev/null || missing+=("$no_login")
    fi
    if ! command -v flock >/dev/null && [[ " ${missing[*]-} " != *' util-linux '* ]]; then
        missing+=(util-linux)
    fi
    [[ -s $ca_bundle ]] || missing+=(ca-certificates)
    (( ${#missing[@]} )) || return 0
    if (( check_only )); then die "Missing dependencies for --check: ${missing[*]}"; fi
    case "$platform" in
        debian)
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" ;;
        arch)
            # Use the local sync database. Refreshing it alone risks a partial upgrade.
            pacman -S --needed --noconfirm "${missing[@]}" ||
                die 'Check your Arch mirrors and complete a full system upgrade before retrying.' ;;
        rhel)
            if command -v dnf >/dev/null; then rpm_tool=dnf
            elif command -v yum >/dev/null; then rpm_tool=yum
            else die 'Install DNF or YUM to manage dependencies.'; fi
            "$rpm_tool" -y install "${missing[@]}" ;;
    esac
}

trusted_directory() {
    local owner mode
    [[ -d $1 && ! -L $1 ]] || return 1
    read -r owner mode < <(stat -c '%u %a' -- "$1")
    [[ $owner == 0 && $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 ))
}

trusted_binary() {
    local owner mode
    [[ -f $1 && -x $1 && ! -L $1 ]] || return 1
    read -r owner mode < <(stat -c '%u %a' -- "$1")
    [[ $owner == 0 && $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 ))
}

download() {
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 \
        --max-time 120 --retry 2 --output "$2" "$1"
}

prepare_release() {
    local wanted=$1 arch=$2 stage=$3 api=$RELEASE_API file probe
    local release_data
    if [[ -n $wanted ]]; then api+=/tags/$wanted; else api+=/latest; fi
    file=rustdesk-server-linux-$arch.zip
    download "$api" "$stage/release.json"
    release_data=$(python3 - "$stage/release.json" "$file" "$wanted" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    release = json.load(source)
tag = release["tag_name"]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag) or release["draft"] or release["prerelease"]:
    sys.exit("Expected a stable RustDesk Server release.")
if sys.argv[3] and tag != sys.argv[3]:
    sys.exit("The release returned by GitHub does not match the requested version.")
assets = [a for a in release["assets"] if a["name"] == sys.argv[2]]
if len(assets) != 1 or not re.fullmatch(r"sha256:[a-f0-9]{64}", assets[0].get("digest") or ""):
    sys.exit("No official package with a SHA-256 digest was found for this architecture.")
print(tag, assets[0]["digest"][7:])
PY
    ) || die 'Could not verify official release metadata.'
    read -r release_version release_digest <<< "$release_data"
    download "$RELEASE_URL/$release_version/$file" "$stage/release.zip"
    (cd "$stage" && printf '%s  release.zip\n' "$release_digest" | sha256sum -c -) ||
        die 'The server archive failed SHA-256 verification.'
    for probe in hbbs hbbr rustdesk-utils; do
        unzip -p "$stage/release.zip" "$arch/$probe" >"$stage/$probe"
        [[ -s $stage/$probe ]] || die "Missing or empty archive member $probe."
        chmod 0755 "$stage/$probe"
    done
}

unit_property() {
    # Older systemctl versions do not support --value.
    systemctl show -p "$2" "$1" | sed -n "s/^$2=//p"
}

release_allowed() {
    python3 - "$1" "$2" <<'PY'
import sys
requested, installed = (tuple(map(int, arg.split("."))) for arg in sys.argv[1:])
sys.exit(requested < installed)
PY
}

restore_labels() {
    if [[ -e /sys/fs/selinux/enforce ]] && command -v restorecon >/dev/null; then
        restorecon -- "$@"
    fi
}

port_open_by() {
    local unit=$1 protocol=$2 port=$3 pid flag=-lntp
    [[ $protocol != udp ]] || flag=-lnup
    pid=$(unit_property "$unit" MainPID) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss "$flag" "( sport = :$port )" | grep -F "pid=$pid," >/dev/null
}

wait_for_signal() {
    local attempt
    for ((attempt = 0; attempt < 20; attempt++)); do
        if systemctl is-active --quiet "$SIGNAL" &&
           port_open_by "$SIGNAL" tcp 21115 && port_open_by "$SIGNAL" tcp 21116 &&
           port_open_by "$SIGNAL" udp 21116 && [[ -s $working/id_ed25519 && -s $working/id_ed25519.pub ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

wait_for_relay() {
    local attempt
    for ((attempt = 0; attempt < 20; attempt++)); do
        if systemctl is-active --quiet "$RELAY" && port_open_by "$RELAY" tcp 21117; then
            return 0
        fi
        sleep 1
    done
    return 1
}

put_binary() {
    local source=$1 dest=$2 candidate
    candidate=$(mktemp "$BIN_DIR/.install-XXXXXXXX")
    if ! install -o root -g root -m 0755 -- "$source" "$candidate" || ! mv -fT -- "$candidate" "$dest"; then
        rm -f -- "$candidate"
        return 1
    fi
    restore_labels "$dest"
}

recognized_existing() {
    local unit program command fragment
    for unit in "$SIGNAL" "$RELAY"; do
        program=hbbs
        [[ $unit != "$RELAY" ]] || program=hbbr
        command=$(unit_property "$unit" ExecStart) || return 1
        fragment=$(unit_property "$unit" FragmentPath) || return 1
        [[ $fragment == "$UNIT_DIR/$unit" && $command == *"path=$BIN_DIR/$program ;"* ]] || return 1
        [[ $command != *' --config '* && $command != *' -c '* && $command != *' --config='* ]] || return 1
        trusted_binary "$BIN_DIR/$program" || return 1
    done
    working=$(unit_property "$SIGNAL" WorkingDirectory) || return 1
    [[ $working == "$BIN_DIR" || $working == "$DATA_DIR" ]] || return 1
    [[ $(unit_property "$RELAY" WorkingDirectory) == "$working" && ! -L $working ]] || return 1
    local configs
    configs=$(systemctl show -p Environment -p EnvironmentFiles "$SIGNAL") || return 1
    [[ $configs != *DB_URL=* && $configs != *' (ignore_errors='* ]] || return 1
    [[ ! -e $working/.env ]] || return 1
    [[ -s $working/id_ed25519 && -s $working/id_ed25519.pub ]] || return 1
    for program in id_ed25519 id_ed25519.pub db_v2.sqlite3 db_v2.sqlite3-wal db_v2.sqlite3-shm; do
        [[ ! -L $working/$program && ( ! -e $working/$program || -f $working/$program ) ]] || return 1
    done
    [[ ! -L $BIN_DIR/rustdesk-utils && ( ! -e $BIN_DIR/rustdesk-utils || -f $BIN_DIR/rustdesk-utils ) ]] || return 1
    systemctl is-active --quiet "$SIGNAL" && systemctl is-active --quiet "$RELAY" &&
        port_open_by "$SIGNAL" tcp 21116 && port_open_by "$RELAY" tcp 21117
}

check_installed_versions() {
    local program current
    for program in hbbs hbbr; do
        current=$("$BIN_DIR/$program" --version | awk 'NR==1 {print $NF}')
        [[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not determine the installed $program version."
        release_allowed "$release_version" "$current" ||
            die "Refusing to downgrade $program from $current to $release_version."
    done
}

prepare_backup() {
    if [[ ! -e /var/backups && ! -L /var/backups ]]; then install -d -m 0755 /var/backups; fi
    trusted_directory /var/backups || die 'Backup storage must be controlled by root.'
    backup=$(mktemp -d /var/backups/rustdesk-XXXXXXXX)
    note "Saving the current installation in $backup."
}

backup_installation() {
    local file
    install -d -m 0700 "$backup/bin" "$backup/state"
    for file in hbbs hbbr rustdesk-utils; do
        if [[ -f $BIN_DIR/$file ]]; then cp -a -- "$BIN_DIR/$file" "$backup/bin/"; fi
    done
    for file in id_ed25519 id_ed25519.pub db_v2.sqlite3 db_v2.sqlite3-wal db_v2.sqlite3-shm; do
        if [[ -e $working/$file ]]; then cp -a -- "$working/$file" "$backup/state/"; fi
    done
}

activate_release() {
    local file
    changed_binaries=1
    for file in hbbs hbbr rustdesk-utils; do put_binary "$stage/$file" "$BIN_DIR/$file"; done
    systemctl start "$SIGNAL"
    wait_for_signal || die 'The ID service did not become ready on the expected ports.'
    systemctl start "$RELAY"
    wait_for_relay || die 'The relay did not become ready on TCP 21117.'
    if (( upgrading )); then
        cmp -s "$working/id_ed25519" "$backup/state/id_ed25519" &&
            cmp -s "$working/id_ed25519.pub" "$backup/state/id_ed25519.pub" ||
            die 'The RustDesk server key pair changed during the upgrade.'
    fi
}

cleanup() {
    local result=$? file
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if (( result != 0 && transaction )); then
        note 'The operation failed. Restoring the previous service state.'
        if ! systemctl stop "$RELAY" "$SIGNAL"; then
            note "Could not stop both services safely. Check the services before recovery. Backup location: ${backup:-none}."
            if [[ -n ${stage:-} && -d $stage ]]; then rm -rf -- "$stage"; fi
            exit "$result"
        fi
        if (( changed_binaries )); then
            for file in hbbs hbbr rustdesk-utils; do
                if [[ -f $backup/bin/$file ]]; then put_binary "$backup/bin/$file" "$BIN_DIR/$file"
                else rm -f -- "$BIN_DIR/$file"; fi
            done
            for file in id_ed25519 id_ed25519.pub db_v2.sqlite3 db_v2.sqlite3-wal db_v2.sqlite3-shm; do
                if [[ -e $backup/state/$file ]]; then cp -aT -- "$backup/state/$file" "$working/$file"
                else rm -f -- "$working/$file"; fi
            done
        fi
        systemctl start "$SIGNAL" && wait_for_signal && systemctl start "$RELAY" && wait_for_relay ||
            note "Recovery needs manual attention. Check both services and the backup at $backup."
    fi
    if [[ -n ${stage:-} && -d $stage ]]; then rm -rf -- "$stage"; fi
    exit "$result"
}

main() {
    local wanted='' platform='' arch='' release_version='' release_digest=''
    local use_sudo=1 tune=0 updating_only=1 check_only=0
    local -a args=("$@")
    stage='' backup='' working=''
    upgrading=1 changed_binaries=0 transaction=0
    while (( $# )); do
        case $1 in
            --help|-h) usage; return ;;
            --check) check_only=1 ;;
            --version)
                [[ $# -ge 2 && $2 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use the version format X.Y.Z.'
                wanted=$2; shift ;;
            --no-sudo) use_sudo=0 ;;
            *) die "Unknown option $1." ;;
        esac
        shift
    done
    [[ $(uname -s) == Linux ]] && detect_platform ||
        die 'Expected Debian, Ubuntu, RHEL, CentOS, Arch Linux or a compatible distribution.'
    detect_architecture "$(uname -m)"
    if [[ $arch == arm64v8 && $(getconf LONG_BIT) == 32 ]]; then arch=armv7; fi
    if [[ ${DEBUG:-false} == true ]]; then note "Package family $platform, server architecture $arch."; return 0; fi
    if (( EUID != 0 )); then
        if (( use_sudo )) && command -v sudo >/dev/null; then exec sudo -- /bin/bash "$0" ${args[@]+"${args[@]}"}; fi
        die 'Run this script as root or install sudo.'
    fi
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    [[ -d /run/systemd/system ]] || die 'This updater requires a running systemd system manager.'
    trusted_directory /opt && trusted_directory "$UNIT_DIR" && trusted_directory "$BIN_DIR" ||
        die 'No root-controlled RustDesk installation was found at /opt/rustdesk.'
    install_dependencies
    exec 9>/run/rustdesk-install.lock
    flock -n 9 || die 'Another RustDesk installation or update is running.'
    recognized_existing || die 'Unrecognized installation. Check service status, data paths and binary ownership.'

    stage=$(mktemp -d /var/tmp/rustdesk-update-XXXXXXXX)
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    prepare_release "$wanted" "$arch" "$stage"
    note "Verified RustDesk Server $release_version ($arch)."
    check_installed_versions
    if cmp -s "$stage/hbbs" "$BIN_DIR/hbbs" && cmp -s "$stage/hbbr" "$BIN_DIR/hbbr" &&
       cmp -s "$stage/rustdesk-utils" "$BIN_DIR/rustdesk-utils"; then
        note 'All three binaries are current. RustDesk services are still running.'
        return 0
    fi
    if (( check_only )); then
        note "The installed files differ from RustDesk Server $release_version. No changes were applied."
        return 0
    fi

    prepare_backup
    transaction=1
    systemctl stop "$RELAY" "$SIGNAL"
    backup_installation
    activate_release
    transaction=0
    note "RustDesk Server $release_version is ready. The previous files are in $backup."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
