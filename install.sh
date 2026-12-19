#!/usr/bin/env bash
# Derived from techahold/rustdeskinstall (3b6abc1ce83c09a82e4bea88e94b61bfb37f1272).
# Copyright (c) 2022 dinger1986. Distributed under the MIT license (see LICENSE).
# Developed by Özgür Konstantin Kazanççı - ozgur@kazancci.com

set -Eeuo pipefail

BIN_DIR=/opt/rustdesk
DATA_DIR=/var/lib/rustdesk
UNIT_DIR=/etc/systemd/system
RUSTDESK_SYSCTL=/etc/sysctl.d/90-rustdesk-network.conf
RELEASE_URL=https://github.com/rustdesk/rustdesk-server/releases/download
RELEASE_API=https://api.github.com/repos/rustdesk/rustdesk-server/releases
SIGNAL=rustdesksignal.service
RELAY=rustdeskrelay.service

note() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
Install or update RustDesk Server OSS on Linux with systemd.
Supports Debian, Ubuntu, RHEL, CentOS, Arch Linux and compatible derivatives.
Use x86-64 or ARM64 for the full setup. ARMv7 installs the server only.

  sudo bash install.sh [options]

  -d, --resolvedns HOST   Set the DNS name or IP address used by clients
  -i, --resolveip         Get the public IPv4 address from api.ipify.org
      --version X.Y.Z     Select a stable server release
      --install-http      Serve client installers on TCP 8000 (systemd 236+)
  -n, --skip-http         Skip download page setup
      --no-tune-network   Skip host-wide network tuning
      --ufw               Add rules to an already active UFW firewall
      --no-sudo           Require root privileges without invoking sudo
  -h, --help              Show this help

In a terminal, the installer asks for any missing choices. For unattended
installations, specify a server address and opt in with --install-http.
HTTP is unencrypted. Use HTTPS or a trusted network to distribute installers.
HELP
}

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

choose_options() {
    local choice
    if [[ -z $endpoint ]] && (( ! auto_ip )) && [[ -t 0 ]]; then
        read -r -p 'Enter the server DNS name or IP, or press Enter to detect the public IPv4 address: ' endpoint ||
            die 'Could not read the server address.'
        if [[ -z $endpoint ]]; then auto_ip=1; fi
    fi
    if [[ $arch == armv7 ]]; then
        http=0
        note '32-bit ARM supports RustDesk Server only. Skipping client downloads.'
    elif (( http )) && systemctl is-active --quiet gohttpserver.service; then
        http=0
        note 'Keeping the existing gohttpserver on TCP 8000. Migrate it separately to change the page.'
    elif (( http && systemd_version < 236 )); then
        http=0
        note 'Client downloads require systemd 236 or later. Continuing with RustDesk Server only.'
    elif [[ -z $http_option && -t 0 ]]; then
        read -r -p 'Serve client installers over unencrypted HTTP on TCP 8000? [y/N] ' choice ||
            die 'Could not read the download option.'
        case $choice in
            [yY]|[yY][eE][sS]) http=1 ;;
            ''|[nN]|[nN][oO]) http=0 ;;
            *) die 'Enter yes or no.' ;;
        esac
    elif [[ -z $http_option ]]; then
        http=0
    fi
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

write_service() {
    local unit=$1 start=$2 dependencies=${3:-} preflight=${4:-}
    local storage="ProtectSystem=full"
    if (( systemd_version >= 235 )); then
        storage=$'StateDirectory=rustdesk\nStateDirectoryMode=0750\nProtectSystem=strict'
    fi
    cat >"$stage/$unit" <<UNIT
[Unit]
Description=$unit
Wants=network-online.target
After=network-online.target $dependencies
${dependencies:+Requires=$dependencies}

[Service]
User=rustdesk
Group=rustdesk
$storage
WorkingDirectory=$DATA_DIR
UMask=0077
$preflight
ExecStart=$start
Restart=on-failure
RestartSec=3s
LimitNOFILE=65536
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK

[Install]
WantedBy=multi-user.target
UNIT
    install -o root -g root -m 0644 -- "$stage/$unit" "$UNIT_DIR/$unit"
    restore_labels "$UNIT_DIR/$unit"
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
        if (( upgrading )); then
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
        else
            systemctl disable "$RELAY" "$SIGNAL" >/dev/null 2>&1
            rm -f -- "$UNIT_DIR/$SIGNAL" "$UNIT_DIR/$RELAY" "$BIN_DIR/hbbs" "$BIN_DIR/hbbr" "$BIN_DIR/rustdesk-utils"
            systemctl daemon-reload
            # A generated identity stays available for a retry, even after a failed start.
        fi
    fi
    if [[ -n ${stage:-} && -d $stage ]]; then rm -rf -- "$stage"; fi
    exit "$result"
}

main() {
    local endpoint='' wanted='' start_hint='' socket_buffer='' platform='' arch='' detected=''
    local release_version='' release_digest='' file systemd_version login_shell
    local auto_ip=0 tune=1 http=1 http_option='' use_sudo=1 use_ufw=0 updating_only=0 check_only=0
    stage='' backup='' working=''
    upgrading=0 changed_binaries=0 transaction=0
    local -a args=("$@")
    while (( $# )); do
        case $1 in
            --help|-h) usage; return ;;
            --resolvedns|-d) [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Missing address for $1."; endpoint=$2; shift ;;
            --resolveip|-i) auto_ip=1 ;;
            --version) [[ $# -ge 2 && $2 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use the version format X.Y.Z.'; wanted=$2; shift ;;
            --skip-http|-n) [[ $http_option != install ]] || die 'Conflicting HTTP options.'; http_option=skip; http=0 ;;
            --install-http) [[ $http_option != skip ]] || die 'Conflicting HTTP options.'; http_option=install; http=1 ;;
            --no-sudo) use_sudo=0 ;;
            --ufw) use_ufw=1 ;;
            --no-tune-network) tune=0 ;;
            *) die "Unknown option $1." ;;
        esac
        shift
    done
    if [[ -n $endpoint ]]; then
        (( ! auto_ip )) || die 'Choose either --resolveip or --resolvedns.'
        [[ $endpoint =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ || $endpoint =~ ^::[A-Fa-f0-9:]*$ ]] || die 'Invalid address.'
    fi

    [[ $(uname -s) == Linux ]] && detect_platform || die 'Expected Debian, Ubuntu, RHEL, CentOS, Arch Linux or a compatible distribution.'
    detect_architecture "$(uname -m)"
    if [[ $arch == arm64v8 && $(getconf LONG_BIT) == 32 ]]; then arch=armv7; fi
    if [[ ${DEBUG:-false} == true ]]; then note "Package family $platform, server architecture $arch."; return 0; fi
    if (( EUID != 0 )); then
        if (( use_sudo )) && command -v sudo >/dev/null; then exec sudo -- /bin/bash "$0" ${args[@]+"${args[@]}"}; fi
        die 'Run this script as root or install sudo.'
    fi
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    [[ -d /run/systemd/system ]] || die 'This installer requires a running systemd system manager.'
    systemd_version=$(systemctl --version | awk 'NR==1 {print $2}')
    [[ $systemd_version =~ ^[0-9]+$ ]] || die 'Could not determine the systemd version.'
    choose_options
    install_dependencies
    exec 9>/run/rustdesk-install.lock
    flock -n 9 || die 'Another RustDesk installation or update is running.'
    if (( use_ufw )); then
        command -v ufw >/dev/null && LC_ALL=C ufw status | grep -Fx 'Status: active' >/dev/null || die 'Enable UFW before using --ufw.'
    fi

    if (( auto_ip )); then
        endpoint=$(curl -4 -fsS --proto '=https' --connect-timeout 5 --max-time 10 https://api.ipify.org)
    elif [[ -z $endpoint ]]; then
        detected=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}' | head -n 1) || true
        if [[ -n $detected ]] && python3 -c 'import ipaddress,sys; sys.exit(not ipaddress.ip_address(sys.argv[1]).is_global)' "$detected"; then endpoint=$detected; fi
    fi
    if [[ -n $endpoint ]]; then
        endpoint=$(python3 - "$endpoint" <<'PY'
import ipaddress
import re
import sys

value = sys.argv[1]
try:
    print(ipaddress.ip_address(value))
except ValueError:
    dns = value.rstrip(".").lower()
    if len(dns) > 253 or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", p) for p in dns.split(".")):
        sys.exit("Invalid DNS name or IP address.")
    print(dns)
PY
        ) || die 'Could not validate the server address.'
    fi
    if (( http )) && [[ -z $endpoint ]]; then die 'Set a reachable server address with --resolvedns to enable downloads.'; fi

    if [[ ! -e /opt && ! -L /opt ]]; then install -d -m 0755 /opt; fi
    trusted_directory /opt && trusted_directory "$UNIT_DIR" || die 'The installation directories must be controlled by root.'
    if [[ -e $UNIT_DIR/$SIGNAL || -e $UNIT_DIR/$RELAY || -e $BIN_DIR/hbbs || -e $BIN_DIR/hbbr ||
          -e $BIN_DIR/rustdesk-utils || -L $UNIT_DIR/$SIGNAL || -L $UNIT_DIR/$RELAY ||
          -L $BIN_DIR/hbbs || -L $BIN_DIR/hbbr || -L $BIN_DIR/rustdesk-utils ]]; then
        trusted_directory "$BIN_DIR" && recognized_existing ||
            die 'Unrecognized installation. Check service status, data paths and binary ownership.'
        upgrading=1
    else
        working=$DATA_DIR
        for file in 21115 21116 21117 21118 21119; do
            [[ -z $(ss -lnt "( sport = :$file )" | tail -n +2) ]] || die "TCP port $file is in use."
        done
        [[ -z $(ss -lnu '( sport = :21116 )' | tail -n +2) ]] || die 'UDP port 21116 is in use.'
        if [[ -e $BIN_DIR || -L $BIN_DIR ]]; then trusted_directory "$BIN_DIR" || die "$BIN_DIR must be controlled by root."; fi
        [[ ! -L $working ]] || die 'The data directory cannot be a symbolic link.'
    fi

    stage=$(mktemp -d /var/tmp/rustdesk-install-XXXXXXXX)
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    prepare_release "$wanted" "$arch" "$stage"
    note "Verified RustDesk Server $release_version ($arch)."
    if (( upgrading )); then
        check_installed_versions
    fi
    if (( tune )); then configure_network; fi
    if (( ! upgrading )) || ! cmp -s "$stage/hbbs" "$BIN_DIR/hbbs" ||
       ! cmp -s "$stage/hbbr" "$BIN_DIR/hbbr" || ! cmp -s "$stage/rustdesk-utils" "$BIN_DIR/rustdesk-utils"; then
        if (( upgrading )); then
            prepare_backup
            transaction=1
            systemctl stop "$RELAY" "$SIGNAL"
            backup_installation
        else
            login_shell=$(command -v nologin) || die 'The nologin shell is missing.'
            if ! getent passwd rustdesk >/dev/null; then
                useradd --system --user-group --no-create-home --home-dir "$DATA_DIR" --shell "$login_shell" rustdesk
            fi
            [[ $(getent passwd rustdesk | cut -d: -f6) == "$DATA_DIR" &&
                $(getent passwd rustdesk | cut -d: -f7) -ef $login_shell &&
                $(id -u rustdesk) != 0 && $(id -gn rustdesk) == rustdesk ]] ||
                die 'The existing rustdesk user does not match the expected service account.'
            install -d -o root -g root -m 0755 "$BIN_DIR"
            install -d -o rustdesk -g rustdesk -m 0750 "$DATA_DIR"
            restore_labels "$BIN_DIR" "$DATA_DIR"
            if [[ -n $endpoint ]]; then
                start_hint=$endpoint
                [[ $start_hint != *:* ]] || start_hint="[$start_hint]"
                start_hint=" -r $start_hint:21117"
            fi
            if (( tune )); then
                local rmem
                rmem=$(sysctl -n net.core.rmem_max 2>/dev/null) || rmem=0
                if [[ $rmem =~ ^[0-9]+$ ]] && (( rmem >= 2097152 )); then socket_buffer=' -M 2097152'; fi
            fi
            transaction=1
            write_service "$SIGNAL" "$BIN_DIR/hbbs$start_hint$socket_buffer"
            write_service "$RELAY" "$BIN_DIR/hbbr -k _" "$SIGNAL" \
                $'ExecStartPre=/usr/bin/test -s /var/lib/rustdesk/id_ed25519\nExecStartPre=/usr/bin/test -s /var/lib/rustdesk/id_ed25519.pub'
            systemctl daemon-reload
        fi
        activate_release
        if (( ! upgrading )); then systemctl enable "$SIGNAL" "$RELAY"; fi
        transaction=0
    else
        note 'All three binaries are current. RustDesk services are still running.'
    fi
    local public_key
    public_key=$(<"$working/id_ed25519.pub")
    if (( http )); then setup_download_page "$endpoint" "$public_key"; fi
    if (( use_ufw )); then
        ufw allow 21115:21117/tcp comment 'RustDesk native clients'
        ufw allow 21116/udp comment 'RustDesk device registration'
        if (( http )); then ufw allow 8000/tcp comment 'RustDesk client downloads'; fi
    fi
    note "ID server: ${endpoint:-Use the address of this server}"
    note "RustDesk public key: $public_key"
}

rustdesk_sysctl_configured() {
    local key=$1 file pattern
    shift
    for file in "$@"; do
        [[ -f "$file" && -r "$file" ]] || continue
        while IFS= read -r pattern; do
            # systemd-sysctl allows shell-style key patterns and slash separators.
            # shellcheck disable=SC2053
            [[ $key == $pattern ]] && return 0
        done < <(awk '
            /^[[:space:]]*([#;]|$)/ { next }
            {
                if (!index($0, "=") && $0 !~ /^[[:space:]]*-/) next
                sub(/=.*/, "")
                sub(/^[[:space:]]*-?[[:space:]]*/, "")
                sub(/[[:space:]]*$/, "")
                gsub(/\//, ".")
                if (length($0)) print
            }
        ' "$file")
    done
    return 1
}

rustdesk_sysctl_set() {
    local key=$1 value=$2 actual
    sysctl -q -w "$key=$value" >/dev/null 2>&1 &&
        actual=$(sysctl -n "$key" 2>/dev/null) &&
        [[ $actual == "$value" ]]
}

configure_network() {
    local config=${RUSTDESK_SYSCTL:-/etc/sysctl.d/90-rustdesk-network.conf}
    local marker='# Managed by the RustDesk installer.'
    local rmem_key=net.core.rmem_max rmem_floor=4194304
    local qdisc_key=net.core.default_qdisc cc_key=net.ipv4.tcp_congestion_control
    local file temporary original_rmem original_qdisc original_cc available
    local manage_rmem=0 manage_bbr=0
    local changed_rmem=0 changed_qdisc=0 changed_cc=0
    local -a other_configs=()
    local -a settings=("$marker")

    command -v sysctl >/dev/null 2>&1 || return 0
    if command -v systemd-detect-virt >/dev/null 2>&1 &&
        systemd-detect-virt --quiet --container; then
        note 'Skipping network tuning inside a container.'
        return 0
    fi
    if [[ -L "$config" ]] || { [[ -e "$config" ]] &&
        { [[ ! -f "$config" ]] || ! grep -Fxq -- "$marker" "$config"; }; }; then
        note "Preserved the existing network configuration in $config."
        return 0
    fi
    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf \
        /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /lib/sysctl.d/*.conf; do
        [[ -f "$file" && "$file" != "$config" ]] && other_configs+=("$file")
    done

    if original_rmem=$(sysctl -n "$rmem_key" 2>/dev/null) &&
        [[ $original_rmem =~ ^[0-9]+$ ]] &&
        ! rustdesk_sysctl_configured "$rmem_key" "${other_configs[@]}"; then
        if (( original_rmem < rmem_floor )); then
            manage_rmem=1
        elif (( original_rmem == rmem_floor )) &&
            rustdesk_sysctl_configured "$rmem_key" "$config"; then
            manage_rmem=1
        fi
    fi

    if ! rustdesk_sysctl_configured "$qdisc_key" "${other_configs[@]}" &&
        ! rustdesk_sysctl_configured "$cc_key" "${other_configs[@]}" &&
        original_qdisc=$(sysctl -n "$qdisc_key" 2>/dev/null) &&
        original_cc=$(sysctl -n "$cc_key" 2>/dev/null); then
        available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) || available=
        if [[ " $available " != *" bbr "* ]] && command -v modprobe >/dev/null 2>&1; then
            modprobe -q tcp_bbr >/dev/null 2>&1 || true
            available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) || available=
        fi
        if [[ " $available " == *" bbr "* ]]; then
            if [[ $original_qdisc != fq || $original_cc != bbr ]] ||
                rustdesk_sysctl_configured "$cc_key" "$config"; then
                manage_bbr=1
            fi
        fi
    fi
    if (( ! manage_rmem && ! manage_bbr )) && [[ ! -f "$config" ]]; then
        return 0
    fi
    if ! temporary=$(mktemp -- "${config}.XXXXXX"); then
        note "Could not save network settings to $config."
        return 0
    fi

    if (( manage_rmem )) && [[ $original_rmem != "$rmem_floor" ]]; then
        if rustdesk_sysctl_set "$rmem_key" "$rmem_floor"; then
            changed_rmem=1
        else
            manage_rmem=0
        fi
    fi
    if (( manage_bbr )); then
        if [[ $original_qdisc != fq ]]; then
            if rustdesk_sysctl_set "$qdisc_key" fq; then
                changed_qdisc=1
            else
                manage_bbr=0
            fi
        fi
        if (( manage_bbr )) && [[ $original_cc != bbr ]]; then
            if rustdesk_sysctl_set "$cc_key" bbr; then
                changed_cc=1
            else
                manage_bbr=0
                if (( changed_qdisc )); then
                    rustdesk_sysctl_set "$qdisc_key" "$original_qdisc" || true
                    changed_qdisc=0
                fi
            fi
        fi
    fi

    if (( manage_rmem )); then settings+=("$rmem_key = $rmem_floor"); fi
    if (( manage_bbr )); then settings+=("$qdisc_key = fq" "$cc_key = bbr"); fi
    if ! printf '%s\n' "${settings[@]}" >"$temporary" ||
        ! chmod 0644 "$temporary" || ! mv -fT -- "$temporary" "$config"; then
        rm -f -- "$temporary" || true
        if (( changed_cc )); then rustdesk_sysctl_set "$cc_key" "$original_cc" || true; fi
        if (( changed_qdisc )); then rustdesk_sysctl_set "$qdisc_key" "$original_qdisc" || true; fi
        if (( changed_rmem )); then rustdesk_sysctl_set "$rmem_key" "$original_rmem" || true; fi
        note "Could not save network settings to $config."
        return 0
    fi

    if (( manage_rmem )); then note 'The UDP receive buffer limit is at least 4 MiB.'; fi
    if (( manage_bbr )); then note 'Enabled BBR for new TCP connections and fq for new queues.'; fi
    return 0
}

# Generate self-hosted client installers. Client release pinned to official 1.5.5.
generate_client_installers() {
    local staged_dir=$1 endpoint=$2 public_key=$3 config
    [[ -d $staged_dir && $endpoint =~ ^[][a-zA-Z0-9.:-]+$ &&
        $public_key =~ ^[a-zA-Z0-9+/]{43}=$ ]] || return 1
    # RustDesk --config consumes reversed URL-safe Base64 JSON without padding.
    config=$(printf '{"host":"%s","key":"%s"}' "$endpoint" "$public_key" |
        base64 | tr -d '\n=' | tr -- '+/' '-_' |
        awk '{ for (i=length($0); i>0; i--) printf "%s", substr($0,i,1) }') || return 1
    {
        printf '#!/bin/bash\n# Developed by Özgür Konstantin Kazanççı - ozgur@kazancci.com\nrustdesk_config=%s\nrustdesk_endpoint='\''%s'\''\n' "$config" "$endpoint"
        cat <<'CLIENT_MAC'
set -euo pipefail

if [[ $(uname -s) != Darwin || $EUID -eq 0 ]]; then
    printf '%s\n' 'Run this script with Bash in your own Terminal session on the Mac. It uses sudo when needed.' >&2
    exit 1
fi
if [[ $(stat -f '%u' /dev/console) != "$UID" ]]; then
    printf '%s\n' 'Run this script from Terminal as the user signed in to the Mac desktop.' >&2
    exit 1
fi

app=/Applications/RustDesk.app
binary=$app/Contents/MacOS/RustDesk

open_privacy_pane() {
    local pane=$1
    if ! /usr/bin/open "x-apple.systempreferences:com.apple.preference.security?Privacy_$pane"; then
        printf '%s\n' 'Open Privacy & Security in System Settings, or Security & Privacy > Privacy in System Preferences.' >&2
        /usr/bin/open 'x-apple.systempreferences:com.apple.preference.security' 2>/dev/null || true
    fi
}

guide_permissions() {
    # Only RustDesk itself can request these permissions for its own process.
    printf '%s\n' 'Incoming control requires Screen Recording and Accessibility for RustDesk.' \
        'macOS requires your approval. Leave permissions that are already enabled unchanged.'
    if [[ ! -t 0 || ! -t 1 ]]; then
        printf '%s\n' 'To open the privacy settings, run bash install-macos.sh --permissions-only in Terminal.'
        return 0
    fi
    printf '%s\n' '1. Enable RustDesk under Screen & System Audio Recording (Screen Recording on older Macs).' \
        'If RustDesk is missing, use Configure in RustDesk or add /Applications/RustDesk.app with the + button.' \
        'Choose Quit & Reopen if macOS prompts you.'
    open_privacy_pane ScreenCapture
    if ! read -r -p 'Return to Terminal and press Return to open Accessibility, or press Ctrl-D to stop here. ' _; then
        printf '\n%s\n' 'To resume later, run bash install-macos.sh --permissions-only.'
        return 0
    fi
    printf '%s\n' '2. Enable RustDesk under Accessibility to allow keyboard and mouse control.' \
        'If needed, add /Applications/RustDesk.app with the + button.' \
        'Check the Permissions section in RustDesk for any remaining steps.'
    open_privacy_pane Accessibility
}

verify_app() {
    if [[ ! -x $binary || -L $app ]]; then
        printf '%s\n' 'Expected a RustDesk installation at /Applications/RustDesk.app.' >&2
        exit 1
    fi
    /usr/bin/codesign --verify --deep --strict "$app"
    /usr/sbin/spctl --assess --type execute "$app"
}

if [[ $# -eq 1 && $1 == --permissions-only ]]; then
    verify_app
    /usr/bin/open "$app"
    guide_permissions
    exit 0
elif (( $# )); then
    printf '%s\n' 'Usage: bash install-macos.sh [--permissions-only]' >&2
    exit 2
fi

release=1.5.5
if [[ $(sysctl -in hw.optional.arm64) == 1 ]]; then
    asset_arch=aarch64
    digest=9ba7e31579d205f8e45aa2701f476f0bd42800f816a98167adec51202c98eb0a
elif [[ $(uname -m) == x86_64 ]]; then
    asset_arch=x86_64
    digest=394f9951c073bc5c6e26a99fe91da84f97287fb4ba933f626bd1afeb90a0120c
else
    printf '%s\n' 'This Mac architecture is unsupported.' >&2
    exit 1
fi

if [[ ! -e $app && ! -L $app ]]; then
    work=$(mktemp -d "${TMPDIR:-/tmp}/rustdesk-client.XXXXXXXX")
    mount_point=$work/volume
    image=$work/rustdesk.dmg
    root_stage=
    mounted=false
    cleanup() {
        if $mounted; then
            hdiutil detach "$mount_point" >/dev/null 2>&1 || return
        fi
        if [[ $root_stage == /Applications/.rustdesk-client.* ]]; then
            sudo /bin/rm -rf -- "$root_stage"
        fi
        rm -f -- "$image"
        rmdir "$mount_point" "$work" 2>/dev/null || true
    }
    trap cleanup EXIT
    mkdir "$mount_point"
    url="https://github.com/rustdesk/rustdesk/releases/download/$release/rustdesk-$release-$asset_arch.dmg"
    curl --proto '=https' --proto-redir '=https' -fL --retry 2 --connect-timeout 15 --max-time 600 -o "$image" "$url"
    printf '%s  %s\n' "$digest" "$image" | /usr/bin/shasum -a 256 -c -
    hdiutil attach -nobrowse -readonly -mountpoint "$mount_point" "$image" >/dev/null
    mounted=true
    /usr/bin/codesign --verify --deep --strict "$mount_point/RustDesk.app"
    /usr/sbin/spctl --assess --type execute "$mount_point/RustDesk.app"
    root_stage=$(sudo /usr/bin/mktemp -d /Applications/.rustdesk-client.XXXXXXXX)
    sudo /usr/bin/ditto "$mount_point/RustDesk.app" "$root_stage/RustDesk.app"
    if [[ -e $app || -L $app ]]; then
        printf '%s\n' 'RustDesk appeared in Applications during setup. Run the script again.' >&2
        exit 1
    fi
    sudo /bin/mv "$root_stage/RustDesk.app" "$app"
    sudo /bin/rmdir "$root_stage"
    root_stage=
else
    printf '%s\n' 'Using the existing RustDesk installation.'
fi

verify_app
sudo -v

configure_user() (
    # In the official client, root --config routes to this user's --server IPC.
    user_socket=/tmp/RustDesk-$UID/ipc
    helper_pid=
    stop_helper() {
        if [[ -n $helper_pid ]]; then
            kill "$helper_pid" 2>/dev/null || true
            wait "$helper_pid" 2>/dev/null || true
        fi
    }
    trap stop_helper EXIT
    if ! pgrep -u "$UID" -f -x "$binary --server" >/dev/null; then
        "$binary" --server >/dev/null 2>&1 &
        helper_pid=$!
    fi
    for ((attempt=0; attempt < 15; attempt++)); do
        [[ -S $user_socket ]] && break
        sleep 1
    done
    if [[ ! -S $user_socket ]]; then
        printf '%s\n' 'The RustDesk user process did not become ready.' >&2
        exit 1
    fi
    sudo "$binary" --config "$rustdesk_config"
    if [[ $(sudo "$binary" --option custom-rendezvous-server) != "$rustdesk_endpoint" ]]; then
        printf '%s\n' 'Could not verify the RustDesk network setting. Run the script again.' >&2
        exit 1
    fi
)

configure_user
/usr/bin/open "$app"
printf 'RustDesk server: %s\n' "$rustdesk_endpoint"
guide_permissions
CLIENT_MAC
    } > "$staged_dir/install-macos.sh" || return 1

    {
        printf '#!/bin/bash\n# Developed by Özgür Konstantin Kazanççı - ozgur@kazancci.com\nrustdesk_config=%s\nrustdesk_endpoint='\''%s'\''\n' "$config" "$endpoint"
        printf '# shellcheck disable=SC1090\n'
        declare -f detect_platform || return 1
        cat <<'CLIENT_LINUX'
set -euo pipefail

if [[ $(uname -s) != Linux ]] || ! detect_platform; then
    printf '%s\n' 'This installer supports Debian, Ubuntu, RHEL, CentOS, Arch Linux and compatible distributions.' >&2
    exit 1
fi

elevate=()
if (( EUID != 0 )); then
    command -v sudo >/dev/null || { printf '%s\n' 'Install sudo or run this script as root.' >&2; exit 1; }
    elevate=(sudo)
fi

release=1.5.5
install_client() {
    local machine file digest
    machine=$(uname -m)
    if [[ $platform == debian ]]; then machine=$(dpkg --print-architecture); fi
    case "$platform:$machine" in
        debian:amd64)
            file=rustdesk-$release-x86_64.deb
            digest=351ad84e10042e061170287ef5332c9fd8d2c8a41596441ea1fefbc452f4f26f ;;
        debian:arm64)
            file=rustdesk-$release-aarch64.deb
            digest=3d9e5f106b7844a306f6b7041075c47510693b62b3aff3b37d69edb99e5d2520 ;;
        debian:riscv64)
            file=rustdesk-$release-riscv64.deb
            digest=5f0ca27c99ce0832e4fa0ea1953eeadaa48a79ab92f605857244ebd352e4e1a0 ;;
        arch:x86_64)
            file=rustdesk-$release-0-x86_64.pkg.tar.zst
            digest=f77ae8e958b41cc395b74c5f64536761e961cb19c421642fae3fd443045a3501 ;;
        rhel:x86_64)
            file=rustdesk-$release-0.x86_64.rpm
            digest=0173b9749837c4a8cd6cf76de70788702d190189fbbb14b88cdcaf9ab3a5ca0e ;;
        rhel:aarch64)
            file=rustdesk-$release-0.aarch64.rpm
            digest=f2795deb6851b77a5df725252b938e71d3fed99d381772a8ddc0c56151acebb1 ;;
        *) printf 'No supported RustDesk client package for %s on %s.\n' "$platform" "$machine" >&2; exit 1 ;;
    esac
    command -v curl >/dev/null || { printf '%s\n' 'Install curl before downloading RustDesk.' >&2; exit 1; }
    work=$(mktemp -d /tmp/rustdesk-client.XXXXXXXX)
    package=$work/$file
    trap 'rm -f -- "$package"; rmdir "$work"' EXIT
    curl --proto '=https' --proto-redir '=https' -fL --retry 2 --connect-timeout 15 --max-time 600 \
        -o "$package" "https://github.com/rustdesk/rustdesk/releases/download/$release/$file"
    printf '%s  %s\n' "$digest" "$package" | sha256sum -c -
    case "$platform" in
        debian) "${elevate[@]}" apt-get install "$package" ;;
        arch) "${elevate[@]}" pacman -U --needed "$package" ;;
        rhel)
            if command -v dnf >/dev/null; then
                "${elevate[@]}" dnf install desktop-file-utils "$package"
            else
                "${elevate[@]}" yum install desktop-file-utils "$package"
            fi ;;
    esac
}

if [[ -x /usr/bin/rustdesk ]]; then
    printf '%s\n' 'Using the existing RustDesk installation.'
else
    install_client
    [[ -x /usr/bin/rustdesk ]] || { printf '%s\n' 'RustDesk installation did not finish.' >&2; exit 1; }
fi
"${elevate[@]}" /usr/bin/rustdesk --config "$rustdesk_config"
if [[ $("${elevate[@]}" /usr/bin/rustdesk --option custom-rendezvous-server) != "$rustdesk_endpoint" ]]; then
    printf '%s\n' 'Could not verify the RustDesk network setting. Open RustDesk and run the script again.' >&2
    exit 1
fi
printf 'RustDesk server: %s\n' "$rustdesk_endpoint"
CLIENT_LINUX
    } > "$staged_dir/install-linux.sh" || return 1

    {
        # Windows PowerShell 5 decodes script text as UTF-8 when a BOM is present.
        printf '\357\273\277# Developed by Özgür Konstantin Kazanççı - ozgur@kazancci.com\n$RustDeskConfig = '\''%s'\''\n$RustDeskEndpoint = '\''%s'\''\n' "$config" "$endpoint"
        cat <<'CLIENT_WIN'
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script in an elevated PowerShell session.'
}

$release = '1.5.5'
$processor = (Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture
switch ($processor) {
    9 { $assetArch = 'x86_64'; $digest = '24102101febd3cecd44a31b015c36221bb21bd5369a580435252b43353888cd9' }
    12 { $assetArch = 'aarch64'; $digest = '3fd8478ef23f6f017ebdd96cb1f3914f63c3330b5ea608f0f8649b64f0568166' }
    default { throw 'This Windows architecture is unsupported.' }
}

$programDirectories = @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
    Where-Object { $_ } | Select-Object -Unique
$installed = $programDirectories | ForEach-Object { Join-Path $_ 'RustDesk\rustdesk.exe' } |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $installed) {
    $installer = Join-Path ([IO.Path]::GetTempPath()) ('rustdesk-' + [Guid]::NewGuid().ToString('N') + '.exe')
    try {
        $url = "https://github.com/rustdesk/rustdesk/releases/download/$release/rustdesk-$release-$assetArch.exe"
        & curl.exe --proto '=https' --proto-redir '=https' -fL --retry 2 --connect-timeout 15 --max-time 600 -o $installer $url
        if ($LASTEXITCODE -ne 0) { throw 'Could not download RustDesk.' }
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $digest) {
            throw 'The RustDesk installer SHA-256 checksum did not match.'
        }
        if ((Get-AuthenticodeSignature -FilePath $installer).Status -ne 'Valid') {
            throw 'Could not verify the Windows signature of the RustDesk installer.'
        }
        $process = Start-Process -FilePath $installer -ArgumentList @('--silent-install') -Wait -PassThru -WindowStyle Hidden
        if ($process.ExitCode -ne 0) { throw "RustDesk installation failed with exit code $($process.ExitCode)." }
        for ($attempt = 0; $attempt -lt 30 -and -not $installed; $attempt++) {
            $installed = $programDirectories | ForEach-Object { Join-Path $_ 'RustDesk\rustdesk.exe' } |
                Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
            if (-not $installed) { Start-Sleep -Seconds 1 }
        }
        if (-not $installed) { throw 'Could not find the installed RustDesk application.' }
    } finally {
        if (Test-Path -LiteralPath $installer -PathType Leaf) { Remove-Item -LiteralPath $installer }
    }
} else {
    Write-Host 'Using the existing RustDesk installation.'
}

if ((Get-AuthenticodeSignature -FilePath $installed).Status -ne 'Valid') {
    throw 'Could not verify the Windows signature of the installed RustDesk application.'
}
$process = Start-Process -FilePath $installed -ArgumentList @('--config', $RustDeskConfig) -Wait -PassThru -WindowStyle Hidden
if ($process.ExitCode -ne 0) { throw 'Could not apply the RustDesk server setting.' }
$setting = (& $installed --option custom-rendezvous-server | Out-String).Trim()
if ($setting -ne $RustDeskEndpoint) {
    throw 'Could not verify the RustDesk network setting. Open RustDesk and run the script again.'
}
Write-Host "RustDesk server: $RustDeskEndpoint"
CLIENT_WIN
    } > "$staged_dir/install-windows.ps1" || return 1
    chmod 0644 "$staged_dir/install-macos.sh" "$staged_dir/install-linux.sh" "$staged_dir/install-windows.ps1"
}

rustdesk_download_health() {
    /usr/bin/python3 - "$1" <<'RUSTDESK_HEALTH'
import base64
import http.client
import sys
import urllib.error
import urllib.request
from pathlib import Path

url = "http://127.0.0.1:8000/"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
try:
    with opener.open(url, timeout=1):
        raise SystemExit(1)
except urllib.error.HTTPError as error:
    if error.code != 401:
        raise SystemExit(1)
    error.close()
except (OSError, http.client.HTTPException):
    raise SystemExit(1)

try:
    credential = Path(sys.argv[1]).read_bytes().strip()
    authorization = "Basic " + base64.b64encode(credential).decode("ascii")
    request = urllib.request.Request(url, headers={"Authorization": authorization})
    with opener.open(request, timeout=1) as response:
        valid = response.status == 200 and b'id="rustdesk-client-downloads"' in response.read(65536)
except (OSError, http.client.HTTPException):
    valid = False
raise SystemExit(0 if valid else 1)
RUSTDESK_HEALTH
}

setup_download_page() (
    page_endpoint=$1
    page_key=$2
    page_dir=/var/lib/rustdesk-client-downloads
    page_unit_name=rustdesk-client-downloads.service
    page_unit=/etc/systemd/system/$page_unit_name
    page_credential=/etc/rustdesk-client-downloads.credential
    page_marker='# Managed by the RustDesk installer.'
    page_old_target=
    page_staged_dir=
    page_staged_unit=
    page_unit_backup=
    page_staged_link=
    page_staged_credential=
    page_switched=0
    page_unit_changed=0
    page_handler_changed=0
    page_credential_created=0
    page_enable_attempted=0
    page_start_attempted=0
    page_restart_attempted=0
    page_was_active=0
    page_was_enabled=0
    page_complete=0
    page_files=(install-windows.ps1 install-linux.sh install-macos.sh index.html download-server.py)

    if systemctl is-active --quiet gohttpserver.service; then
        note 'The existing gohttpserver is using TCP 8000. Keep it with --skip-http or migrate it first.'
        exit 1
    fi
    if [[ -L "$page_unit" ]] || { [[ -e "$page_unit" ]] &&
        { [[ ! -f "$page_unit" ]] || ! grep -Fxq -- "$page_marker" "$page_unit"; }; }; then
        note "Preserved the unmanaged service file at $page_unit."
        exit 1
    fi
    if [[ -L "$page_credential" ]] ||
        { [[ -e "$page_credential" ]] &&
            { [[ ! -f "$page_credential" ]] ||
                [[ $(stat -c '%u:%g:%a:%h' -- "$page_credential") != 0:0:600:1 ]] ||
                ! grep -Eq '^admin:[A-Za-z0-9_-]{24,}$' -- "$page_credential"; }; }; then
        note "Preserved the existing credentials at $page_credential. Check ownership, permissions and format."
        exit 1
    fi
    page_fragment=$(unit_property "$page_unit_name" FragmentPath 2>/dev/null) ||
        page_fragment=
    if [[ -n "$page_fragment" && "$page_fragment" != "$page_unit" ]]; then
        note "Preserved the existing download service at $page_fragment."
        exit 1
    fi
    if [[ -L "$page_dir" ]]; then
        page_old_target=$(readlink -- "$page_dir") || exit 1
        if [[ ! "$page_old_target" =~ ^\.rustdesk-client-downloads\.[[:alnum:]]{8}$ ]] ||
            [[ ! -d /var/lib/"$page_old_target" || -L /var/lib/"$page_old_target" ]]; then
            note "Preserved the existing download directory at $page_dir."
            exit 1
        fi
    elif [[ -e "$page_dir" ]]; then
        note "Preserved the existing download directory at $page_dir."
        exit 1
    fi

    systemctl is-active --quiet "$page_unit_name" && page_was_active=1
    systemctl is-enabled --quiet "$page_unit_name" && page_was_enabled=1
    page_listeners=$(ss -ltnp 'sport = :8000' | tail -n +2) || exit 1
    if [[ -n "$page_listeners" ]]; then
        page_pid=$(unit_property "$page_unit_name" MainPID 2>/dev/null) ||
            page_pid=
        if (( ! page_was_active )) || [[ ! -f "$page_unit" || ! "$page_pid" =~ ^[1-9][0-9]*$ ]] ||
            grep -Fvq -- "pid=$page_pid," <<<"$page_listeners"; then
            note 'Another service is using TCP 8000. Free the port or use --skip-http.'
            exit 1
        fi
    fi

    cleanup_download_page() {
        local page_cleanup_dir page_name
        if (( ! page_complete )); then
            if (( page_start_attempted && ! page_was_active )); then
                systemctl stop "$page_unit_name" >/dev/null 2>&1 || true
            fi
            if (( page_enable_attempted && ! page_was_enabled )); then
                systemctl disable "$page_unit_name" >/dev/null 2>&1 || true
            fi
            if (( page_switched )); then
                if [[ -n "$page_old_target" ]]; then
                    ln -s -- "$page_old_target" "$page_staged_link" &&
                        mv -fT -- "$page_staged_link" "$page_dir" ||
                        note "Could not restore the previous download page at $page_dir."
                else
                    rm -f -- "$page_dir" || true
                fi
            fi
            if (( page_unit_changed )); then
                if [[ -n "$page_unit_backup" ]]; then
                    mv -fT -- "$page_unit_backup" "$page_unit" ||
                        note "Could not restore the previous unit from $page_unit_backup."
                    page_unit_backup=
                else
                    rm -f -- "$page_unit" || true
                fi
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            if (( page_was_active && (page_unit_changed || page_restart_attempted) )); then
                systemctl restart "$page_unit_name" >/dev/null 2>&1 ||
                    note "Could not restart the previous service $page_unit_name."
            fi
            if (( page_credential_created )); then rm -f -- "$page_credential" || true; fi
        fi
        if [[ -n "$page_staged_link" ]]; then rm -f -- "$page_staged_link" || true; fi
        if [[ -n "$page_staged_unit" ]]; then rm -f -- "$page_staged_unit" || true; fi
        if [[ -n "$page_unit_backup" ]]; then rm -f -- "$page_unit_backup" || true; fi
        if [[ -n "$page_staged_credential" ]]; then rm -f -- "$page_staged_credential" || true; fi
        if (( page_complete )) && [[ -n "$page_old_target" ]]; then
            page_cleanup_dir=/var/lib/$page_old_target
        elif (( ! page_complete )); then
            page_cleanup_dir=$page_staged_dir
        else
            page_cleanup_dir=
        fi
        if [[ -n "$page_cleanup_dir" && -d "$page_cleanup_dir" && ! -L "$page_cleanup_dir" ]] &&
            [[ $(readlink -- "$page_dir" 2>/dev/null) != "${page_cleanup_dir##*/}" ]]; then
            for page_name in "${page_files[@]}"; do
                rm -f -- "$page_cleanup_dir/$page_name" || true
            done
            rmdir -- "$page_cleanup_dir" 2>/dev/null || true
        fi
    }
    trap cleanup_download_page EXIT

    page_staged_dir=$(mktemp -d /var/lib/.rustdesk-client-downloads.XXXXXXXX) || exit 1
    page_staged_link=$page_staged_dir.link
    generate_client_installers "$page_staged_dir" "$page_endpoint" "$page_key" || exit 1
    cat >"$page_staged_dir/index.html" <<'RUSTDESK_PAGE' || exit 1
<!doctype html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="robots" content="noindex, nofollow">
    <title>RustDesk client setup</title>
    <style>
        :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
        body { max-width: 42rem; margin: 3rem auto; padding: 0 1.25rem; line-height: 1.55; }
        h1 { line-height: 1.2; }
        li { margin: 1rem 0; }
        code { overflow-wrap: anywhere; }
    </style>
</head>
<body>
    <main id="rustdesk-client-downloads">
        <h1>RustDesk client setup</h1>
        <p>Choose your operating system. Each script installs RustDesk if needed and configures it to use this server.</p>
        <p>Only run scripts obtained over HTTPS or a trusted network.</p>
        <ul>
            <li><a href="install-windows.ps1" download>Download for Windows</a> and run the script in PowerShell as Administrator.</li>
            <li><a href="install-linux.sh" download>Download for Linux</a> and run <code>bash install-linux.sh</code>.</li>
            <li><a href="install-macos.sh" download>Download for macOS</a> and run <code>bash install-macos.sh</code> in Terminal as the signed-in user.</li>
        </ul>
    </main>
</body>
</html>
RUSTDESK_PAGE
    cat >"$page_staged_dir/download-server.py" <<'RUSTDESK_DOWNLOAD_SERVER' || exit 1
import base64
import hmac
import os
import sys
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import ThreadingMixIn

DIRECTORY = "/var/lib/rustdesk-client-downloads"
FILES = {
    "/index.html",
    "/install-windows.ps1",
    "/install-linux.sh",
    "/install-macos.sh",
}
if "CREDENTIALS_DIRECTORY" in os.environ:
    CREDENTIAL = Path(os.environ["CREDENTIALS_DIRECTORY"], "download-auth").read_bytes().strip()
else:
    # systemd 236-246 supplies a root-opened file descriptor.
    CREDENTIAL = sys.stdin.buffer.read(128).strip()
    sys.stdin.close()
if not CREDENTIAL.startswith(b"admin:") or len(CREDENTIAL) < 30 or b"\n" in CREDENTIAL:
    raise SystemExit("Invalid download credential.")
EXPECTED = base64.b64encode(CREDENTIAL)


class DownloadHandler(BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.serve(False)

    def do_GET(self):
        self.serve(True)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        super().end_headers()

    def serve(self, send_body):
        scheme, _, token = self.headers.get("Authorization", "").partition(" ")
        try:
            supplied = token.encode("ascii")
        except UnicodeEncodeError:
            supplied = b""
        if not hmac.compare_digest(supplied, EXPECTED) or scheme.lower() != "basic":
            self.send_response(HTTPStatus.UNAUTHORIZED)
            self.send_header("WWW-Authenticate", 'Basic realm="RustDesk client downloads"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return None

        path = self.path.partition("?")[0]
        if path == "/":
            path = "/index.html"
        if path not in FILES:
            self.send_error(HTTPStatus.NOT_FOUND)
            return None
        name = path[1:]
        try:
            data = Path(DIRECTORY, name).read_bytes()
        except OSError:
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        self.send_response(HTTPStatus.OK)
        if name == "index.html":
            self.send_header("Content-Type", "text/html; charset=utf-8")
        else:
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="{}"'.format(name))
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if send_body:
            self.wfile.write(data)


class DownloadServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True

    def get_request(self):
        client, address = super().get_request()
        client.settimeout(10)
        return client, address


with DownloadServer(("0.0.0.0", 8000), DownloadHandler) as server:
    server.serve_forever()
RUSTDESK_DOWNLOAD_SERVER
    shopt -s nullglob dotglob
    page_entries=("$page_staged_dir"/*)
    [[ ${#page_entries[@]} -eq ${#page_files[@]} ]] || exit 1
    for page_name in "${page_files[@]}"; do
        page_file=$page_staged_dir/$page_name
        [[ -f "$page_file" && ! -L "$page_file" && -s "$page_file" ]] || exit 1
        chown root:root -- "$page_file" && chmod 0644 -- "$page_file" || exit 1
    done
    chmod 0755 -- "$page_staged_dir" || exit 1
    restore_labels "$page_staged_dir" "$page_staged_dir"/* || exit 1
    if ! cmp -s -- "$page_staged_dir/download-server.py" "$page_dir/download-server.py"; then
        page_handler_changed=1
    fi
    ln -s -- "${page_staged_dir##*/}" "$page_staged_link" || exit 1

    if [[ ! -f "$page_credential" ]]; then
        page_staged_credential=$(mktemp /etc/.rustdesk-client-downloads.credential.XXXXXXXX) ||
            exit 1
        /usr/bin/python3 -c 'import base64,os; print("admin:" + base64.urlsafe_b64encode(os.urandom(24)).decode("ascii"))' \
            >"$page_staged_credential" || exit 1
        chmod 0600 -- "$page_staged_credential" || exit 1
        mv -fT -- "$page_staged_credential" "$page_credential" || exit 1
        page_credential_created=1
        restore_labels "$page_credential" || exit 1
    fi

    page_staged_unit=$(mktemp /etc/systemd/system/.rustdesk-client-downloads.service.XXXXXXXX) ||
        exit 1
    printf '%s\n' "$page_marker" >"$page_staged_unit" || exit 1
    if (( systemd_version >= 247 )); then
        page_auth="LoadCredential=download-auth:$page_credential"
    else
        page_auth="StandardInput=file:$page_credential"
    fi
    cat >>"$page_staged_unit" <<RUSTDESK_DOWNLOAD_UNIT || exit 1
[Unit]
Description=RustDesk client downloads
After=network.target

[Service]
ExecStart=/usr/bin/python3 /var/lib/rustdesk-client-downloads/download-server.py
$page_auth
DynamicUser=yes
Environment=PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1
WorkingDirectory=/
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_UNIX
RestrictSUIDSGID=yes
LockPersonality=yes
CapabilityBoundingSet=
TasksMax=64
MemoryMax=128M
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200
Restart=on-failure
RestartSec=3s
TimeoutStopSec=5s

[Install]
WantedBy=multi-user.target
RUSTDESK_DOWNLOAD_UNIT
    chmod 0644 -- "$page_staged_unit" || exit 1
    if ! cmp -s -- "$page_staged_unit" "$page_unit"; then
        if [[ -f "$page_unit" ]]; then
            page_unit_backup=$(mktemp /etc/systemd/system/.rustdesk-client-downloads.backup.XXXXXXXX) ||
                exit 1
            cp -a -- "$page_unit" "$page_unit_backup" || exit 1
        fi
        mv -fT -- "$page_staged_unit" "$page_unit" || exit 1
        page_unit_changed=1
        restore_labels "$page_unit" || exit 1
        systemctl daemon-reload || exit 1
    fi
    mv -fT -- "$page_staged_link" "$page_dir" || exit 1
    page_switched=1

    if (( ! page_was_active )); then
        page_start_attempted=1
        systemctl start "$page_unit_name" || exit 1
    elif (( page_unit_changed || page_handler_changed )); then
        page_restart_attempted=1
        systemctl restart "$page_unit_name" || exit 1
    fi

    for ((page_attempt=0; page_attempt<15; page_attempt++)); do
        if rustdesk_download_health "$page_credential" &&
            systemctl is-active --quiet "$page_unit_name"; then
            if (( ! page_was_enabled )); then
                page_enable_attempted=1
                systemctl enable "$page_unit_name" || exit 1
            fi
            page_complete=1
            if [[ $page_endpoint == *:* ]]; then
                note 'Use the IPv4 address of this server on TCP 8000 to open the download page.'
            else
                note "Download the client installers at http://$page_endpoint:8000/"
            fi
            note 'HTTP is unencrypted. Use HTTPS or a trusted network to distribute these scripts.'
            note "Read the login credentials on the server with sudo cat $page_credential"
            exit 0
        fi
        sleep 1
    done
    note 'Could not verify the RustDesk download page on TCP 8000.'
    exit 1
)

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
