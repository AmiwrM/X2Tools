#!/usr/bin/env bash
# Persistent DNS, APT mirror and MTU settings for Ubuntu and Debian.

export LC_ALL=C SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0
shopt -s nullglob
X2_VERSION=1.4.0
X2_DOWNLOAD_URL=https://raw.githubusercontent.com/AmiwrM/X2Tools/main/x2tools.sh
X2_TEST_SECONDS=10

menu_header() {
    printf '\n+------------------------------------------+\n'
    printf '|%-42s|\n' '                 X2Tools' '     DNS  /  APT Mirrors  /  Network'
    printf '+------------------------------------------+\n'
}

format_speed() {
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        printf -v "$1" '\033[1;36m%.2f MiB/s\033[0m' "$2"
    else
        printf -v "$1" '%.2f MiB/s' "$2"
    fi
}

choose() {
    local title=$1 number=0 item
    shift
    printf '\n%s\n' "$title"
    for item in "$@"; do
        printf '  %d) %s\n' "$((++number))" "$item"
    done
    printf '  0) Back / Exit\n'
    while IFS= read -r -p 'Choice: ' choice; do
        [[ -z $choice || $choice == 0 ]] && return 1
        [[ $choice =~ ^[1-9][0-9]{0,2}$ ]] && ((choice <= number)) && return 0
        printf 'Enter a number from the menu.\n'
    done
    return 1
}

error() { printf 'Error: %s\n' "$*" >&2; return 1; }

install_missing() {
    local -a apt=(apt-get -o Acquire::Retries=0 -o Acquire::http::Timeout=8
        -o Acquire::https::Timeout=8 -o DPkg::Lock::Timeout=10)
    local -a install=(-y --no-install-recommends --no-remove install)
    printf 'Missing prerequisites: %s\n' "$*"
    if ! command -v apt-get >/dev/null || ! command -v timeout >/dev/null; then
        error 'Automatic installation requires apt-get and timeout.'
        return 1
    fi
    # Test the actual package sources before making any package changes.
    if ! timeout 90 "${apt[@]}" --download-only "${install[@]}" "$@" </dev/null; then
        printf 'Refreshing APT indexes and retrying once...\n'
        timeout 90 "${apt[@]}" update </dev/null || :
        timeout 90 "${apt[@]}" --download-only "${install[@]}" "$@" </dev/null ||
            { error "APT could not fetch $*. Check DNS, repository access and APT locks."; return 1; }
    fi
    DEBIAN_FRONTEND=noninteractive "${apt[@]}" --no-download "${install[@]}" "$@" </dev/null ||
        { error "APT could not install $*. See the package error above."; return 1; }
    hash -r
}

require_tools() {
    local item package
    local -a missing=()
    for item in "$@"; do
        if ! command -v "${item%%:*}" >/dev/null; then
            package=${item#*:}
            [[ " ${missing[*]} " == *" $package "* ]] || missing+=("$package")
        fi
    done
    ((${#missing[@]})) || return 0
    install_missing "${missing[@]}" || return 1
    for item in "$@"; do
        command -v "${item%%:*}" >/dev/null ||
            { error "Still missing: ${item%%:*}"; return 1; }
    done
}

ensure_resolved() {
    local answer state
    [[ -d /run/systemd/system ]] ||
        { error 'systemd is not running. Cannot start the linked DNS resolver.'; return 1; }
    require_tools systemctl:systemd || return 1
    systemctl is-active --quiet systemd-resolved && return 0
    state=$(systemctl show -p LoadState systemd-resolved.service) || return 1
    case $state in
        LoadState=not-found)
            # Older distributions bundle resolved with systemd.
            if ((systemd_version >= 251)); then
                install_missing systemd-resolved || return 1
            else
                install_missing systemd || return 1
            fi ;;
        LoadState=loaded) ;;
        *) error "Cannot start systemd-resolved: $state"; return 1 ;;
    esac
    systemctl is-active --quiet systemd-resolved && return 0
    read -r -p 'Enable and start the inactive systemd-resolved service? [y/N]: ' answer || return 1
    [[ $answer == [yY] || ${answer,,} == yes ]] || return 1
    if ! systemctl enable --now systemd-resolved || ! systemctl is-active --quiet systemd-resolved; then
        error 'Could not start systemd-resolved. Check systemctl status systemd-resolved.'
        return 1
    fi
}

backup_dir() {
    (umask 077; mkdir -p /var/backups/x2tools) || return 1
    mktemp -d "/var/backups/x2tools/$(date +%Y%m%d-%H%M%S)-XXXXXXXX"
}

atomic_copy() {
    local source=$1 destination=$2 metadata=$3 temporary mode=${4:-644}
    temporary=$(mktemp "${destination%/*}/.x2tools-XXXXXXXX") || return 1
    if cat -- "$source" > "$temporary" &&
        if [[ -n $metadata ]]; then
            chown --reference="$metadata" "$temporary" && chmod --reference="$metadata" "$temporary"
        else
            chmod "$mode" "$temporary"
        fi &&
        mv -fT -- "$temporary" "$destination"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}

install_command() (
    local target=/usr/local/bin/x2tools source=${BASH_SOURCE[0]} staging
    require_tools mktemp:coreutils grep:grep || return 1
    if [[ -L $target || ( -e $target && ! -f $target ) ]] ||
        { [[ -f $target ]] && ! grep -Fxq "X2_DOWNLOAD_URL=$X2_DOWNLOAD_URL" "$target"; }; then
        error "There is already a different command at $target."
        return 1
    fi
    staging=$(mktemp -d) || return 1
    trap 'rm -rf -- "$staging"' EXIT
    if [[ -f $source ]]; then
        cp -- "$source" "$staging/x2tools" || return 1
    else
        # A script opened with Bash process substitution cannot be read a second time.
        require_tools curl:curl || return 1
        curl -qfsSL --proto '=https' --proto-redir '=https' --max-time 30 \
            "$X2_DOWNLOAD_URL" -o "$staging/x2tools" || return 1
    fi
    if ! bash -n "$staging/x2tools" ||
        ! grep -Fxq "X2_DOWNLOAD_URL=$X2_DOWNLOAD_URL" "$staging/x2tools"; then
        error 'Could not validate the downloaded X2Tools script.'
        return 1
    fi
    mkdir -p -- "${target%/*}" &&
        atomic_copy "$staging/x2tools" "$target" '' 755 || return 1
    printf 'Installed %s. Run x2tools to open the menu.\n' "$target"
)

network_version() {
    local version
    version=$(systemctl --version | awk 'NR == 1 {print $2}')
    [[ $version =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$version"
}

select_network() {
    local device profile i
    local -a profiles=() labels=()
    require_tools systemctl:systemd networkctl:systemd ip:iproute2 sed:sed || return 1
    systemctl is-active --quiet systemd-networkd ||
        { error 'This option requires an active systemd-networkd service.'; return 1; }
    interfaces=()
    for device in /sys/class/net/*; do
        device=${device##*/}
        [[ $device == lo ]] && continue
        profile=$(networkctl --no-pager status -- "$device" 2>/dev/null |
            sed -n 's/^[[:space:]]*Network File:[[:space:]]*\(\/[^[:space:]]*\.network\)[[:space:]]*$/\1/p')
        [[ -n $profile ]] || continue
        for ((i=0; i<${#profiles[@]}; i++)); do
            [[ ${profiles[i]} == "$profile" ]] && break
        done
        profiles[i]=$profile
        interfaces[i]="${interfaces[i]:+${interfaces[i]} }$device"
    done
    ((${#profiles[@]})) || { error 'No managed networkd interface was found.'; return 1; }
    for ((i=0; i<${#profiles[@]}; i++)); do
        labels+=("${interfaces[i]} — ${profiles[i]##*/}")
    done
    choose 'Network profile (all matching interfaces are affected):' "${labels[@]}" || return 1
    profile=${profiles[choice-1]}
    case $profile in
        /run/systemd/network/10-netplan-*.network) ;;
        /run/*) error "Cannot guarantee persistence for runtime profile: $profile"; return 1 ;;
    esac
    network_file=$profile
    network_dir="/etc/systemd/network/${profile##*/}.d"
    read -r -a network_devices <<< "${interfaces[choice-1]}"
}

reload_network() {
    if [[ $kind == resolved ]]; then
        systemctl restart systemd-resolved
    elif ((systemd_version >= 244)); then
        networkctl reload
    else
        systemctl restart systemd-networkd
    fi
}

normalize_ip() {
    local address=${1,,} v4 part group left right index zeros
    local -a octets=() first=() last=() groups=()
    if [[ $address == *.* ]]; then
        v4=${address##*:}
        [[ $v4 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
        IFS=. read -r -a octets <<< "$v4"
        for part in "${octets[@]}"; do
            ((part <= 255)) || return 1
        done
        if [[ $address != *:* ]]; then
            printf '%s\n' "$v4"
            return 0
        fi
        printf -v group '%x:%x' "$((octets[0]*256+octets[1]))" "$((octets[2]*256+octets[3]))"
        address="${address%:*}:$group"
    fi
    if [[ $address == *::* ]]; then
        left=${address%%::*}
        right=${address#*::}
        [[ $left != :* && $left != *: && $right != :* && $right != *: && $right != *::* ]] || return 1
        IFS=: read -r -a first <<< "$left"
        IFS=: read -r -a last <<< "$right"
        zeros=$((8-${#first[@]}-${#last[@]}))
        ((zeros > 0)) || return 1
        groups=("${first[@]}")
        for ((index=0; index<zeros; index++)); do groups+=(0); done
        groups+=("${last[@]}")
    else
        [[ $address != :* && $address != *: ]] || return 1
        IFS=: read -r -a groups <<< "$address"
        ((${#groups[@]} == 8)) || return 1
    fi
    for group in "${groups[@]}"; do
        [[ $group =~ ^[0-9a-f]{1,4}$ ]] || return 1
    done
    printf -v address '%04x:' "${groups[@]/#/0x}"
    printf '%s\n' "${address%:}"
}

network_matches() {
    local device active actual server normalized
    local -a listed=() configured=() devices=("${network_devices[@]}")
    if [[ $kind == resolved ]]; then devices=(global); fi
    for device in "${devices[@]}"; do
        if [[ $kind == mtu ]]; then
            IFS= read -r actual < "/sys/class/net/$device/mtu" || return 1
            [[ $actual == "$mtu" ]] || return 1
        else
            if [[ $kind == resolved ]]; then
                active=$(resolvectl dns) || return 1
                active=$(awk '/^Global:/ {sub(/^Global:/,""); print}' <<< "$active")
            elif command -v resolvectl >/dev/null; then
                active=$(resolvectl dns "$device") || return 1
                active=${active#*:}
            else
                active=$(networkctl --no-pager status -- "$device" |
                    awk '/^[[:space:]]*DNS: / {column=match($0,/DNS:/)+5; print substr($0,column); next}
                         column && match($0,/[^[:space:]]/) != column {exit}
                         column {print}')
            fi
            read -r -a listed <<< "${active//$'\n'/ }"
            configured=()
            for actual in "${listed[@]}"; do
                normalized=$(normalize_ip "$actual") || continue
                configured+=("$normalized")
            done
            for server in "${servers[@]}"; do
                normalized=$(normalize_ip "$server") || return 1
                [[ " ${configured[*]} " == *" $normalized "* ]] || return 1
            done
        fi
    done
}

save_network() (
    local kind=$1 content=$2 target="$network_dir/zz-x2tools-$1.conf"
    local backup original='' staging mode attempt device index metadata=''
    local interrupted=0
    if [[ $kind == resolved ]]; then
        target=/etc/systemd/resolved.conf.d/zz-x2tools-dns.conf
    elif ((systemd_version < 232)); then
        target="/etc/systemd/network/${network_file##*/}"
    fi
    printf '\nPersistent configuration: %s\n' "$target"
    choose 'When should network changes take effect?' 'Save for next reboot' \
        'Save and apply now (may disconnect SSH)' || return 0
    mode=$choice
    if [[ -L $target || ( -e $target && ! -f $target ) ]]; then
        error "Not a regular file: $target"
        return 1
    fi
    backup=$(backup_dir) || return 1
    staging=$(mktemp -d) || return 1
    trap 'rm -rf -- "$staging"' EXIT
    trap 'interrupted=1' INT TERM
    if [[ $kind != resolved ]] && ((systemd_version < 232)); then
        # Older networkd reads no .network.d files; preserve the base profile.
        local begin="# BEGIN X2Tools $kind" end="# END X2Tools $kind"
        awk -v begin="$begin" -v end="$end" '
            $0 == begin {skip=1; next} $0 == end {skip=0; next} !skip {print}
        ' "$network_file" > "$staging/new" || return 1
        printf '\n%s\n%s\n%s\n' "$begin" "$content" "$end" >> "$staging/new" || return 1
        metadata=$network_file
    else
        printf '%s\n' "$content" > "$staging/new" || return 1
    fi
    if [[ -e $target ]]; then
        original="$backup/${target#/}"
        mkdir -p -- "${original%/*}" && cp -p -- "$target" "$original" || return 1
        metadata=$original
    fi
    mkdir -p -- "${target%/*}" && atomic_copy "$staging/new" "$target" "$metadata" || return 1
    printf 'Backup directory: %s\n' "$backup"
    if ((mode == 1 && !interrupted)); then
        printf 'Saved for the next reboot.\n'
        return 0
    fi
    if ((!interrupted)) && reload_network; then
        for ((attempt=0; attempt<12; attempt++)); do
            ((interrupted)) && break
            if network_matches; then
                printf 'Saved and applied.\n'
                return 0
            fi
            sleep 1
        done
    fi
    if ! cmp -s -- "$staging/new" "$target"; then
        error "Configuration changed concurrently. Backup: $backup"
        return 1
    fi
    if [[ -n $original ]]; then
        atomic_copy "$original" "$target" "$original" || return 1
    else
        rm -- "$target" || return 1
    fi
    reload_network || return 1
    if [[ $kind == mtu ]]; then
        for index in "${!network_devices[@]}"; do
            device=${network_devices[index]}
            ip link set dev "$device" mtu "${previous_mtu[index]}" || return 1
        done
    fi
    error 'Could not verify the live settings. Previous configuration restored.'
)

save_file_dns() (
    local target=$1 method=$2 backup staging answer original='' hook='' hook_written=0
    if [[ -L $target || ( -e $target && ! -f $target ) ]]; then
        error "Not a regular DNS configuration file: $target"
        return 1
    fi
    if [[ $method == static ]]; then
        if mountpoint -q -- "$target"; then
            error "$target is a mount point. Set persistent DNS through the VPS or container configuration."
            return 1
        fi
        if systemctl is-active --quiet NetworkManager 2>/dev/null ||
            pgrep -x 'dhcpcd|udhcpc' >/dev/null ||
            grep -Eiq '(generated|managed) by (NetworkManager|dhcpcd|resolvconf|cloud-init)' "$target" 2>/dev/null; then
            error "$target is managed by another service. Configure DNS in that service to keep changes after reboot."
            return 1
        fi
        if command -v dhclient >/dev/null && [[ -d /etc/dhcp/dhclient-enter-hooks.d ]]; then
            hook=/etc/dhcp/dhclient-enter-hooks.d/x2tools-dns
            if [[ -e $hook || -L $hook ]]; then
                if [[ ! -f $hook || -L $hook ]] || ! grep -Fxq '# Managed by X2Tools' "$hook"; then
                    error "Existing DHCP hook is not managed by X2Tools: $hook"
                    return 1
                fi
                hook=''
            fi
        elif pgrep -x dhclient >/dev/null; then
            error 'dhclient could overwrite DNS and its persistent hook directory is unavailable.'
            return 1
        fi
    fi
    if ((${#servers[@]} > 3)); then
        error 'The system resolver uses at most three nameservers. Select up to three.'
        return 1
    fi
    printf 'DNS configuration: %s\n' "$target"
    [[ -z $hook ]] || printf 'A DHCP hook will keep dhclient from overwriting this file.\n'
    read -r -p 'Save and apply these DNS servers now? [y/N]: ' answer || return 0
    [[ $answer == [yY] || ${answer,,} == yes ]] || return 0
    backup=$(backup_dir) || return 1
    staging=$(mktemp -d) || return 1
    trap 'rm -rf -- "$staging"' EXIT

    if [[ -f $target ]]; then
        original="$backup/${target#/}"
        mkdir -p -- "${original%/*}" && cp -p -- "$target" "$original" || return 1
    fi
    {
        printf 'nameserver %s\n' "${servers[@]}"
        if [[ -n $original ]]; then
            awk '$1 != "nameserver"' "$original"
        fi
    } > "$staging/new" || return 1
    if [[ -n $hook ]]; then
        cat > "$staging/hook" <<'EOF' || return 1
#!/bin/sh
# Managed by X2Tools
# Do not let ISC dhclient replace the administrator's static resolv.conf.
if [ -f /etc/resolv.conf ] && [ ! -L /etc/resolv.conf ]; then
    make_resolv_conf() { :; }
fi
EOF
        atomic_copy "$staging/hook" "$hook" '' 755 || return 1
        hook_written=1
    fi
    if [[ -L $target ]] ||
        { [[ -n $original ]] && ! cmp -s -- "$original" "$target"; } ||
        { [[ -z $original ]] && [[ -e $target ]]; } ||
        ! atomic_copy "$staging/new" "$target" "$original"; then
        ((hook_written == 0)) || rm -- "$hook"
        error "Could not safely write DNS configuration. Backup: $backup"
        return 1
    fi
    if [[ $method == resolvconf ]] && ! resolvconf -u; then
        if cmp -s -- "$staging/new" "$target" && [[ ! -L $target ]]; then
            if [[ -n $original ]]; then atomic_copy "$original" "$target" "$original" || return 1
            else rm -- "$target" || return 1
            fi
            resolvconf -u || :
        fi
        error "Could not update resolvconf. Backup: $backup"
        return 1
    fi
    printf 'DNS saved and applied. Backup directory: %s\n' "$backup"
)

dns_menu() {
    local resolver version_section content address input
    local -a servers presets=(
        '1.1.1.1 1.0.0.1' '8.8.8.8 8.8.4.4' '9.9.9.9 149.112.112.112'
        '178.22.122.100 185.51.200.2' '10.202.10.10 10.202.10.11'
    )
    choose 'DNS servers:' 'Enter IPv4 / IPv6 addresses' \
        "Cloudflare (${presets[0]})" "Google (${presets[1]})" "Quad9 (${presets[2]})" \
        "Shecan (${presets[3]})" "Radar Game (${presets[4]})" || return 0
    if ((choice == 1)); then
        read -r -p 'DNS addresses (space or comma separated): ' input || return 0
    else
        input=${presets[choice-2]}
    fi
    read -r -a servers <<< "${input//,/ }"
    ((${#servers[@]})) || return 0
    for address in "${servers[@]}"; do
        if ! normalize_ip "$address" >/dev/null; then
            error "Invalid IP address: $address"
            return 1
        fi
    done
    if [[ ! -L /etc/resolv.conf ]]; then
        require_tools mountpoint:util-linux pgrep:procps || return 1
        save_file_dns /etc/resolv.conf static
        return $?
    fi
    resolver=$(realpath -m /etc/resolv.conf) || return 1
    case $resolver in
        /run/systemd/resolve/stub-resolv.conf|/run/systemd/resolve/resolv.conf|/usr/lib/systemd/resolv.conf)
            ensure_resolved || return 1
            if ! systemctl is-active --quiet systemd-networkd && command -v resolvectl >/dev/null; then
                printf 'Using global systemd-resolved settings. Specific per-link DNS routes still take priority.\n'
                printf -v content '[Resolve]\nDNS=\nDNS=%s\nDomains=~.' "${servers[*]}"
                save_network resolved "$content"
                return $?
            fi
            select_network || return 0 ;;
        /run/resolvconf/resolv.conf)
            require_tools resolvconf:resolvconf || return 1
            if [[ -d /etc/resolvconf/resolv.conf.d ]]; then
                save_file_dns /etc/resolvconf/resolv.conf.d/head resolvconf
                return $?
            fi
            error 'This resolvconf provider does not expose a supported persistent DNS configuration.'
            return 1 ;;
        *) error "Unsupported DNS manager: /etc/resolv.conf points to $resolver"; return 1 ;;
    esac
    version_section=DHCP
    ((systemd_version >= 249)) && version_section=DHCPv4
    printf -v content '[Network]\nDNS=\nDNS=%s\nDomains=~.\n\n[%s]\nUseDNS=no' "${servers[*]}" "$version_section"
    if ((systemd_version >= 232)); then
        content+=$'\n\n[IPv6AcceptRA]\nUseDNS=no'
    fi
    if ((systemd_version >= 245)); then
        content+=$'\n\n[DHCPv6]\nUseDNS=no'
    fi
    save_network dns "$content"
}

mtu_menu() {
    local device value mtu version_section content limits lower upper minimum=1280 maximum=65535
    local -a previous_mtu=()
    select_network || return 0
    for device in "${network_devices[@]}"; do
        IFS= read -r value < "/sys/class/net/$device/mtu" || return 1
        previous_mtu+=("$value")
        printf 'Current MTU (%s): %s\n' "$device" "$value"
        limits=$(ip -details link show dev "$device" | awk '
            {for (i=1;i<NF;i++) {
                if ($i=="minmtu") lower=$(i+1)
                if ($i=="maxmtu") upper=$(i+1)
            }}
            END {print lower+0, upper+0}')
        read -r lower upper <<< "$limits"
        if ((lower > minimum)); then minimum=$lower; fi
        if ((upper > 0 && upper < maximum)); then maximum=$upper; fi
    done
    if ((minimum > maximum)); then
        error 'The interfaces have no common MTU that supports IPv6.'
        return 1
    fi
    read -r -p "New MTU ($minimum-$maximum; blank to go back): " value || return 0
    [[ -n $value ]] || return 0
    if [[ ! $value =~ ^[0-9]{4,5}$ ]] || ((10#$value < minimum || 10#$value > maximum)); then
        error 'MTU is out of range.'
        return 1
    fi
    mtu=$((10#$value))
    version_section=DHCP
    ((systemd_version >= 249)) && version_section=DHCPv4
    printf -v content '[Link]\nMTUBytes=%s\n\n[%s]\nUseMTU=no' "$mtu" "$version_section"
    save_network mtu "$content"
}

measure_mirror() (
    local base=$1 sample start end size format status magic total=0 seconds remaining
    local limit=67108864
    local duration=$((X2_TEST_SECONDS * 1000000000))
    sample=$(mktemp) || return 1
    trap 'rm -f -- "$sample"' EXIT
    start=$(date +%s%N)
    for format in xz gz; do
        # Repeat short indexes instead of ranking a single small transfer.
        while :; do
            end=$(date +%s%N)
            remaining=$(((duration-end+start)/1000000))
            ((remaining > 0)) || break
            printf -v seconds '%d.%03d' "$((remaining/1000))" "$((remaining%1000))"
            curl -qfsL --proto '=https' --proto-redir '=https' --connect-timeout "$seconds" --max-time "$seconds" \
                --range "0-$((limit-1))" "$base/dists/$codename/main/binary-$arch/Packages.$format" |
                head -c "$limit" > "$sample"
            status=${PIPESTATUS[0]}
            end=$(date +%s%N)
            # A different compression format cannot fix DNS, TLS or connection failures.
            case $status in 5|6|7|35|51|60) break 2 ;; esac
            size=$(wc -c < "$sample")
            if ((status == 28 && size == 0)); then break 2; fi
            ((size >= 65536 && (status == 0 || status == 28 || size == limit))) || break
            magic=$(od -An -tx1 -N6 "$sample" | tr -d ' \n')
            case "$format:$magic" in xz:fd377a585a00|gz:1f8b*) ;; *) break ;; esac
            total=$((total+size))
            ((status != 28)) || break
        done
        ((total == 0)) || break
    done
    ((total > 0)) || return 1
    awk -v size="$total" -v start="$start" -v end="$end" \
        'BEGIN {elapsed=(end-start)/1000000000; if (elapsed>0) printf "%.4f %.0f %.2f\n", size/1048576/elapsed, size/1024, elapsed; else exit 1}'
)

# Only archive URIs and this release's normal APT suites are replaced.
rewrite_sources() {
    awk -v distro="$distro" -v suite="$codename" -v mirror="$1" -v mode="$2" -v catalog="${urls[*]}" '
        BEGIN {
            n=split(catalog,entries," ")
            for (i=1;i<=n;i++) {sub(/^https?:\/\//,"",entries[i]); known[entries[i]]=1}
        }
        function eligible(s) {
            return s == suite || s == suite "-updates" || s == suite "-backports" ||
                   s == suite "-proposed" || s == suite "-proposed-updates"
        }
        function replacement(uri, base, tail) {
            if (uri !~ /^https?:\/\//) return uri
            base=uri; sub(/^https?:\/\//, "", base); tail=(base ~ /\/$/ ? "/" : ""); sub(/\/$/, "", base)
            if (base in known) return mirror tail
            if (distro == "ubuntu" &&
                (base ~ /^(archive\.ubuntu\.com|[a-zA-Z0-9.-]+\.archive\.ubuntu\.com|mirrors\.edge\.kernel\.org|old-releases\.ubuntu\.com|mirror\.iranserver\.com|mirror\.arvancloud\.ir)\/ubuntu$/ ||
                 base ~ /^(ports\.ubuntu\.com|mirrors\.ocf\.berkeley\.edu)\/ubuntu-ports$/)) return mirror tail
            if (distro == "debian" &&
                base ~ /^(deb\.debian\.org|ftp\.debian\.org|ftp\.[a-zA-Z0-9]+\.debian\.org|archive\.debian\.org|mirror\.iranserver\.com|mirror\.arvancloud\.ir)\/debian$/) return mirror tail
            return uri
        }
        function rewrite_uris(s, result, word) {
            result=""
            while (match(s, /[^ \t\r]+/)) {
                word=substr(s,RSTART,RLENGTH)
                result=result substr(s,1,RSTART-1) replacement(word)
                s=substr(s,RSTART+RLENGTH)
            }
            return result s
        }
        function flush( i,j,n,list,field,normal,other,enabled,v,changed,heading) {
            field=""; normal=""; other=""; enabled="yes"; changed=0
            for (i=1;i<=count;i++) {
                v=lines[i]; sub(/\r$/, "", v)
                if (v ~ /^#/) continue
                if (v !~ /^[ \t]/) {
                    if (v !~ /^[^:]+:/) {field=""; continue}
                    field=tolower(substr(v,1,index(v,":")-1))
                    v=substr(v,index(v,":")+1)
                }
                gsub(/^[ \t]+|[ \t]+$/, "", v)
                if (field == "enabled" && length(v)) enabled=tolower(v)
                if (field == "suites") {
                    n=split(v,list,/[ \t]+/)
                    for (j=1;j<=n;j++) {
                        if (eligible(list[j])) normal=normal " " list[j]
                        else if (length(list[j])) other=other " " list[j]
                    }
                }
                if (field == "uris" && rewrite_uris(v) != v) changed=1
            }
            if (enabled == "no" || !changed || !length(normal)) {
                for (i=1;i<=count;i++) print lines[i]
            } else {
                field=""
                for (i=1;i<=count;i++) {
                    v=lines[i]
                    if (v ~ /^#/) {print v; continue}
                    heading=(v !~ /^[ \t]/)
                    if (heading) field=tolower(substr(v,1,index(v,":")-1))
                    if (field == "suites" && length(other)) {
                        if (heading) print "Suites:" normal
                    } else if (field == "uris") {
                        if (heading) print substr(v,1,index(v,":")) rewrite_uris(substr(v,index(v,":")+1))
                        else print rewrite_uris(v)
                    } else print v
                }
                if (length(other)) {
                    print ""; field=""
                    for (i=1;i<=count;i++) {
                        v=lines[i]
                        if (v ~ /^#/) {print v; continue}
                        heading=(v !~ /^[ \t]/)
                        if (heading) field=tolower(substr(v,1,index(v,":")-1))
                        if (field != "suites") print v
                        else if (heading) print "Suites:" other
                    }
                }
            }
            count=0
        }
        mode == "list" {
            if (match($0,/^[ \t]*deb(-src)?[ \t]+(\[[^]]*\][ \t]+)?/)) {
                prefix=substr($0,1,RLENGTH); body=substr($0,RLENGTH+1)
                if (match(body,/^[^ \t]+[ \t]+[^ \t\r]+/)) {
                    split(substr(body,1,RLENGTH),parts,/[ \t]+/)
                    if (eligible(parts[2])) {
                        uri=replacement(parts[1])
                        if (uri != parts[1]) $0=prefix uri substr(body,length(parts[1])+1)
                    }
                }
            }
            print; next
        }
        /^[ \t\r]*$/ {flush(); print; next}
        {lines[++count]=$0}
        END {if (mode != "list") flush()}
    ' "$3"
}

apply_mirror() (
    local mirror=$1 path index backup staging status=0 answer interrupted=0
    local -a paths=() written=()
    staging=$(mktemp -d) || return 1
    trap 'rm -rf -- "$staging"' EXIT
    trap 'interrupted=1' INT TERM
    for path in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -f $path ]] || continue
        [[ ${path##*/} =~ ^[a-zA-Z0-9_.-]+\.(list|sources)$ ]] || continue
        index=${#paths[@]}
        # Compare normalized AWK output on both sides so a missing final newline
        # does not make an otherwise untouched file look like a changed source.
        rewrite_sources "$mirror" "${path##*.}" "$path" > "$staging/new-$index" || return 1
        awk '{print}' "$path" > "$staging/check" || return 1
        if ! cmp -s "$staging/check" "$staging/new-$index"; then
            [[ ! -L $path ]] || { error "Not a regular file: $path"; return 1; }
            cp -p -- "$path" "$staging/original-$index" || return 1
            paths+=("$path")
        fi
    done
    if ((${#paths[@]} == 0)); then
        printf 'No matching archive source needs to be changed.\n'
        return 0
    fi
    printf '\nSelected mirror: %s\nFiles:\n' "$mirror"
    printf '  %s\n' "${paths[@]}"
    read -r -p 'Change the mirror and run apt-get update? [y/N]: ' answer || return 0
    [[ $answer == [yY] || ${answer,,} == yes ]] || return 0
    backup=$(backup_dir) || return 1
    for index in "${!paths[@]}"; do
        path=${paths[index]}
        mkdir -p -- "$backup${path%/*}" && cp -p -- "$staging/original-$index" "$backup$path" || return 1
    done
    printf 'Backup directory: %s\n' "$backup"
    for index in "${!paths[@]}"; do
        path=${paths[index]}
        if ((interrupted)) || [[ -L $path ]] || ! cmp -s -- "$path" "$staging/original-$index" ||
            ! atomic_copy "$staging/new-$index" "$path" "$backup$path"; then
            status=1
            break
        fi
        written+=("$index")
    done
    if ((status == 0)); then
        timeout 300 apt-get -o APT::Update::Error-Mode=any -o APT::Get::List-Cleanup=false \
            -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=0 \
            update 2>&1 | tee "$staging/update.log"
        status=${PIPESTATUS[0]}
        # Older APT versions can return 0 even when a download failed.
        if grep -Eq '^(W: (Failed to fetch|Some index files failed)|Err:)' "$staging/update.log"; then
            status=1
        fi
    fi
    ((interrupted)) && status=1
    if ((status == 0)); then
        printf 'Mirror saved and package lists updated.\n'
        return 0
    fi
    for index in "${written[@]}"; do
        path=${paths[index]}
        if [[ -L $path ]] || ! cmp -s -- "$path" "$staging/new-$index" ||
            ! atomic_copy "$backup$path" "$path" "$backup$path"; then
            printf 'Could not restore %s; backup: %s\n' "$path" "$backup$path" >&2
        fi
    done
    error "APT update or configuration write failed. Previous sources were restored where possible. Backup: $backup"
)

install_from_mirror() (
    local mirror=$1 work key components=main security=$1 answer status
    local -a packages apt
    choose 'Install from the distribution archive:' \
        'Python 3 + pip + venv' 'Docker Engine (docker.io)' 'Docker Compose' \
        'Node.js + npm' 'Go' 'Git + build tools' || return 0
    case $choice in
        1) packages=(python3 python3-pip python3-venv) ;;
        2) packages=(docker.io) ;;
        3) packages=(docker-compose) ;;
        4) packages=(nodejs npm) ;;
        5) packages=(golang-go) ;;
        6) packages=(git build-essential) ;;
    esac
    key="/usr/share/keyrings/$distro-archive-keyring.gpg"
    [[ -s $key ]] || install_missing "$distro-archive-keyring" || return 1
    [[ -s $key ]] || { error "Missing distribution keyring: $key"; return 1; }
    if [[ $distro == ubuntu ]]; then
        components='main universe'
    else
        security="${mirror%/debian}/debian-security"
    fi
    printf 'Temporary APT source: %s (%s + updates + security)\n' "$mirror" "$codename"
    printf 'System sources will not be edited. APT will verify the distribution signatures.\n'
    read -r -p 'Fetch package lists and review the installation? [y/N]: ' answer || return 0
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    work=$(mktemp -d /var/tmp/x2tools-apt-XXXXXXXX) || return 1
    trap 'rm -rf -- "$work"' EXIT
    mkdir "$work/lists" || return 1
    chmod 755 "$work" "$work/lists" || return 1
    {
        printf 'deb [signed-by=%s] %s %s %s\n' "$key" "$mirror" "$codename" "$components"
        printf 'deb [signed-by=%s] %s %s-updates %s\n' "$key" "$mirror" "$codename" "$components"
        printf 'deb [signed-by=%s] %s %s-security %s\n' "$key" "$security" "$codename" "$components"
    } > "$work/archive.list" || return 1
    chmod 644 "$work/archive.list" || return 1
    apt=(-o "Dir::Etc::sourcelist=$work/archive.list" -o Dir::Etc::sourceparts=-
        -o "Dir::State::lists=$work/lists/" -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=
        -o Acquire::Languages=none -o Acquire::Retries=0 -o Acquire::https::Timeout=15
        -o Acquire::AllowInsecureRepositories=false -o APT::Get::AllowUnauthenticated=false)
    timeout 300 apt-get "${apt[@]}" -o APT::Update::Error-Mode=any update 2>&1 | tee "$work/update.log"
    status=${PIPESTATUS[0]}
    if ((status != 0)) || grep -Eq '^(W: (Failed to fetch|Some index files failed)|Err:)' "$work/update.log"; then
        error 'Could not refresh all signed indexes. Try another mirror.'
        return 1
    fi
    if [[ ${packages[0]} == docker-compose ]] &&
        apt-cache "${apt[@]}" show docker-compose-v2 2>/dev/null | grep -q '^Package: docker-compose-v2$'; then
        packages=(docker-compose-v2)
    fi
    apt-get "${apt[@]}" --no-remove -s install "${packages[@]}" || return 1
    read -r -p "Install ${packages[*]}? [y/N]: " answer || return 0
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    apt-get "${apt[@]}" --no-remove -y install "${packages[@]}"
)

probe_archive() {
    local base=$1 suite=$2 marker
    marker=$(curl -qfsL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 5 \
        --range 0-127 "$base/dists/$suite/InRelease" | head -c 64)
    [[ $marker == '-----BEGIN PGP SIGNED MESSAGE-----'* ]] && return 0
    # Older releases sometimes use a detached Release.gpg signature.
    marker=$(curl -qfsL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 5 \
        --range 0-255 "$base/dists/$suite/Release" | head -c 256)
    [[ $marker == *'Origin: Ubuntu'* || $marker == *'Origin: Debian'* ]]
}

probe_install_mirror() {
    local base=$1 security=$1
    [[ $distro == debian ]] && security="$base-security"
    probe_archive "$base" "$codename" &&
        probe_archive "$base" "$codename-updates" &&
        probe_archive "$security" "$codename-security"
}

mirror_menu() {
    local arch root selected index start end measurement speed size elapsed url iran_count speed_label
    local -a names urls results=() sorted=() mirrors=() labels=() install_urls=() probes=()
    require_tools curl:curl dpkg:dpkg apt-get:apt tee:coreutils || return 1
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || install_missing ca-certificates || return 1
    [[ -x /usr/lib/apt/methods/https ]] || install_missing apt-transport-https || return 1
    arch=$(dpkg --print-architecture) || return 1
    [[ $codename =~ ^[a-z0-9-]+$ && $arch =~ ^[a-z0-9-]+$ ]] ||
        { error 'The distribution codename or APT architecture is unknown.'; return 1; }
    root=$distro
    names=(ArvanCloud IranServer 'IUT / Isfahan')
    urls=("https://mirror.arvancloud.ir/$root" "https://mirror.iranserver.com/$root" "https://repo.iut.ac.ir/$root")
    if [[ $distro == ubuntu ]]; then
        names+=(Sindad Pars.host Dimit 'Ubuntu Iran')
        urls+=('https://ir.ubuntu.sindad.cloud/ubuntu' 'https://ubuntu.pars.host/ubuntu'
            'https://mirrors.ubuntu.dimit.cloud/ubuntu' 'https://ir.archive.ubuntu.com/ubuntu')
    else
        names+=(Shatel)
        urls+=('https://mirror.shatel.ir/debian')
    fi
    names+=(FamaServer)
    urls+=("https://mirror.famaserver.com/$root")
    if [[ $distro == ubuntu ]]; then
        names+=(LinuxMirrors Petiak HostIran PardisCo '0-1 Cloud' Shatel Faraso)
        urls+=('https://repo.linuxmirrors.ir/ubuntu' 'https://archive.ubuntu.petiak.ir/ubuntu'
            'https://ubuntu.hostiran.ir/ubuntuarchive' 'https://mirrors.pardisco.co/ubuntu'
            'https://mirror.0-1.cloud/ubuntu' 'https://ubuntu.shatel.ir/ubuntu' 'https://mirror.faraso.org/ubuntu')
    fi
    iran_count=${#urls[@]}
    if [[ $distro == debian ]]; then
        names+=('Debian CDN' 'Debian Archive CDN' 'Debian Old Releases')
        urls+=('https://deb.debian.org/debian' 'https://ftp.debian.org/debian' 'https://archive.debian.org/debian')
    elif [[ $arch == amd64 || $arch == i386 ]]; then
        names+=('Ubuntu Archive' 'Kernel.org' 'Ubuntu Old Releases')
        urls+=('https://archive.ubuntu.com/ubuntu' 'https://mirrors.edge.kernel.org/ubuntu' 'https://old-releases.ubuntu.com/ubuntu')
    else
        names+=('Ubuntu Ports' 'Ubuntu Ports / Berkeley')
        urls+=('https://ports.ubuntu.com/ubuntu-ports' 'https://mirrors.ocf.berkeley.edu/ubuntu-ports')
    fi
    choose 'Mirrors and packages:' 'Benchmark Iran' 'Benchmark international' 'Compare all mirrors' \
        'Install tools via an Iranian mirror (Python, Docker, Node.js, Go, Git)' || return 0
    selected=$choice
    if ((selected == 4)); then
        printf 'Checking archive, updates and security indexes for %s...\n' "$codename"
        for ((index=0; index<iran_count; index++)); do
            probe_install_mirror "${urls[index]}" &
            probes+=("$!")
        done
        for ((index=0; index<iran_count; index++)); do
            wait "${probes[index]}" || continue
            install_urls+=("${urls[index]}")
            labels+=("${names[index]} - ${urls[index]}")
        done
        ((${#install_urls[@]})) || { error "No Iranian mirror returned all required indexes for $codename."; return 1; }
        choose 'Temporary installation mirror:' "${labels[@]}" || return 0
        install_from_mirror "${install_urls[choice-1]}"
        return $?
    fi
    start=0 end=${#urls[@]}
    [[ $selected == 1 ]] && end=$iran_count
    [[ $selected == 2 ]] && start=$iran_count
    printf '\nDownloading indexes for %s / %s (up to %s seconds per mirror):\n' "$codename" "$arch" "$X2_TEST_SECONDS"
    for ((index=start; index<end; index++)); do
        url=${urls[index]}
        printf '  %s — %s\n' "${names[index]}" "$url"
        if measurement=$(measure_mirror "$url"); then
            read -r speed size elapsed <<< "$measurement"
            format_speed speed_label "$speed"
            printf '    %s | %s KiB | %s s\n' "$speed_label" "$size" "$elapsed"
            results+=("$speed $index")
        else
            printf '    No valid package index downloaded.\n'
        fi
    done
    ((${#results[@]})) || return 0
    mapfile -t sorted < <(printf '%s\n' "${results[@]}" | sort -nr)
    for measurement in "${sorted[@]}"; do
        read -r speed index <<< "$measurement"
        mirrors+=("${urls[index]}")
        format_speed speed_label "$speed"
        labels+=("${names[index]} — $speed_label")
    done
    choose 'Select a mirror (fastest first):' "${labels[@]}" || return 0
    apply_mirror "${mirrors[choice-1]}"
}

main() {
    local choice distro codename systemd_version version_id
    local network_dir network_file
    local -a network_devices interfaces
    if [[ ${1:-} == --version ]]; then
        printf 'X2Tools %s\n' "$X2_VERSION"
        return 0
    fi
    if [[ ${1:-} == --help || ${1:-} == -h ]]; then
        printf 'X2Tools: persistent DNS, APT mirror and MTU settings for Ubuntu and Debian.\nUsage: sudo x2tools [--version]\nInstall the command: sudo bash x2tools.sh --install\n'
        return 0
    fi
    [[ $(uname -s) == Linux && $EUID == 0 ]] || { error 'Run with sudo on Ubuntu or Debian.'; return 1; }
    [[ -r /etc/os-release ]] || { error 'Cannot identify the operating system.'; return 1; }
    # shellcheck disable=SC1091
    . /etc/os-release
    distro=${ID:-}
    codename=${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}
    if [[ $distro != debian && $distro != ubuntu ]]; then
        error 'This script supports Ubuntu and Debian.'
        return 1
    fi
    if [[ ${1:-} == --install ]]; then
        install_command
        return $?
    fi
    if [[ -z $codename ]]; then
        version_id=${VERSION_ID:-}
        case "$distro:$version_id" in
            debian:8) codename=jessie ;;
            debian:9) codename=stretch ;;
            debian:10) codename=buster ;;
            ubuntu:14.04) codename=trusty ;;
            ubuntu:16.04) codename=xenial ;;
        esac
    fi
    require_tools flock:util-linux awk:mawk cmp:diffutils grep:grep mktemp:coreutils || return 1
    systemd_version=$(network_version 2>/dev/null) || systemd_version=0
    exec 9>/run/lock/x2tools.lock || return 1
    flock -n 9 || { error 'X2Tools is already running.'; return 1; }
    while :; do
        menu_header
        choose "X2Tools $X2_VERSION | $distro ${codename:-${VERSION_ID:-}}" \
            'Change DNS (preset or manual)' 'APT mirrors and software installation' \
            'Change network MTU' 'Install the x2tools command' || break
        case $choice in
            1) dns_menu ;;
            2) mirror_menu ;;
            3) mtu_menu ;;
            4) install_command ;;
        esac
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
