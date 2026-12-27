#!/bin/sh
# Общие функции режима совместимости с WireGuard NDMS (kvas-awg vpn)

: "${KEENETIC_PROXY_NAME:=Proxy42}"
: "${PROXY_LOCAL_IP:=127.0.0.1}"
: "${PROXY_LOCAL_PORT_SOCKS:=10818}"
: "${XRAY_LISTEN_IP:=127.0.0.1}"
: "${COMPAT_KEEP_SPACE_MB:=100}"
: "${VPN_MODE:=0}"

XRAY_BIN="${XRAY_BIN:-/opt/sbin/xray}"
XRAY_CONF="${XRAY_CONF:-/opt/etc/awg/proxy.json}"
XRAY_PIDFILE="${XRAY_PIDFILE:-/var/run/kvas-awg-xray.pid}"
XRAY_LOGFILE="${XRAY_LOGFILE:-/tmp/kvas-awg-xray.log}"
WIREPROXY_PIDFILE="${WIREPROXY_PIDFILE:-/var/run/wireproxy.pid}"
AWG_CONF="${AWG_CONF:-/opt/etc/awg/awg.conf}"
INPACE_EQUALS="${INPACE_EQUALS:-/opt/etc/inface_equals}"
KVAS_RCI_URL="${KVAS_RCI_URL:-http://127.0.0.1:79/rci}"
KVAS_SYSFS_NET="${KVAS_SYSFS_NET:-/sys/class/net}"

# Текущий сохранённый режим (0 или номер WireguardN)
vpn_current_mode() {
    _m="${VPN_MODE:-0}"
    case "$_m" in
        ''|*[!0-9]*) _m=0 ;;
    esac
    printf '%s\n' "$_m"
}

# Имя ОС-интерфейса (nwgN) по индексу WireguardN
vpn_nwg_for_index() {
    _idx="$1"
    _nwg=""
    if [ -r "$INPACE_EQUALS" ]; then
        _nwg=$(grep -E "^Wireguard${_idx}\|" "$INPACE_EQUALS" 2>/dev/null | head -n 1 | cut -d'|' -f2)
    fi
    [ -z "$_nwg" ] && _nwg="nwg${_idx}"
    printf '%s\n' "$_nwg"
}

vpn_sysfs_ip() {
    _dev="$1"
    [ -r "$KVAS_SYSFS_NET/${_dev}/address" ] || return 0
    cat "$KVAS_SYSFS_NET/${_dev}/address" 2>/dev/null | tr -d '\r\n'
}

vpn_sysfs_mtu() {
    _dev="$1"
    [ -r "$KVAS_SYSFS_NET/${_dev}/mtu" ] || return 0
    cat "$KVAS_SYSFS_NET/${_dev}/mtu" 2>/dev/null | tr -d '\r\n'
}

vpn_sysfs_state() {
    _dev="$1"
    [ -r "$KVAS_SYSFS_NET/${_dev}/operstate" ] || return 0
    cat "$KVAS_SYSFS_NET/${_dev}/operstate" 2>/dev/null | tr -d '\r\n'
}

# Парсер RCI show/interface (JSON) -> idx|desc|ip|state|mtu|server|peers|mask
vpn_parse_rci_json() {
    awk '
    function jval(line,   s) {
        s = line
        sub(/^[ \t]*"[^"]*"[ \t]*:[ \t]*/, "", s)
        sub(/,[ \t]*$/, "", s)
        if (s ~ /^".*"$/) {
            s = substr(s, 2, length(s) - 2)
        }
        gsub(/\\"/, "\"", s)
        gsub(/\\\\/, "\\", s)
        gsub(/\|/, "/", s)
        return s
    }
    function flush_peer() {
        if (peer_desc != "") {
            p = peer_desc
            if (peer_on == 1) {
                p = p " (online)"
            } else {
                p = p " (offline)"
            }
            if (peers != "") {
                peers = peers ", " p
            } else {
                peers = p
            }
        }
        peer_desc = ""
        peer_on = 0
    }
    function flush_iface() {
        flush_peer()
        printf "%s|%s|%s|%s|%s|%s|%s|%s\n", idx, desc, addr, state, mtu, server, peers, mask
    }
    BEGIN {
        in_wg = 0; idx = ""; desc = ""; addr = ""; mask = ""
        state = ""; mtu = ""; server = 0; peers = ""
        peer_desc = ""; peer_on = 0
    }
    /^  "Wireguard[0-9]+"[ \t]*:[ \t]*\{/ {
        if (in_wg == 1) {
            flush_iface()
        }
        in_wg = 1
        idx = $0
        sub(/^  "Wireguard/, "", idx)
        sub(/".*$/, "", idx)
        desc = ""; addr = ""; mask = ""; state = ""; mtu = ""
        server = 0; peers = ""; peer_desc = ""; peer_on = 0
        next
    }
    in_wg == 1 && /^  \},?[ \t]*$/ {
        flush_iface()
        in_wg = 0
        next
    }
    in_wg == 1 && /^    "description"[ \t]*:/ {
        desc = jval($0)
        next
    }
    in_wg == 1 && /^    "address"[ \t]*:/ {
        addr = jval($0)
        next
    }
    in_wg == 1 && /^    "mask"[ \t]*:/ {
        mask = jval($0)
        next
    }
    in_wg == 1 && /^    "state"[ \t]*:/ {
        state = jval($0)
        next
    }
    in_wg == 1 && /^    "mtu"[ \t]*:/ {
        mtu = jval($0)
        next
    }
    in_wg == 1 && /^      "server-owned"[ \t]*:/ {
        server = 1
        next
    }
    in_wg == 1 && /^        \{[ \t]*$/ {
        flush_peer()
        next
    }
    in_wg == 1 && /^          "description"[ \t]*:/ {
        peer_desc = jval($0)
        next
    }
    in_wg == 1 && /^          "online"[ \t]*:/ {
        if ($0 ~ /true/) {
            peer_on = 1
        } else {
            peer_on = 0
        }
        next
    }
    in_wg == 1 && /^        \},?[ \t]*$/ {
        flush_peer()
        next
    }
    '
}

# Сканирование WireGuard NDMS: idx|nwg|desc|ip|state|mtu|server|peers|mask
vpn_scan_interfaces() {
    _raw=""
    if [ -n "${KVAS_AWG_RCI_JSON_FILE:-}" ] && [ -r "$KVAS_AWG_RCI_JSON_FILE" ]; then
        _raw=$(cat "$KVAS_AWG_RCI_JSON_FILE" 2>/dev/null)
    elif [ -n "${KVAS_AWG_RCI_JSON:-}" ]; then
        _raw="$KVAS_AWG_RCI_JSON"
    else
        _raw=$(curl -4 -s --connect-timeout 3 "${KVAS_RCI_URL}/show/interface" 2>/dev/null)
    fi

    _parsed=""
    if [ -n "$_raw" ]; then
        _parsed=$(printf '%s\n' "$_raw" | vpn_parse_rci_json)
    fi

    if [ -n "$_parsed" ]; then
        printf '%s\n' "$_parsed" | while IFS='|' read -r _idx _desc _addr _state _mtu _server _peers _mask; do
            _nwg=$(vpn_nwg_for_index "$_idx")
            _s_ip=$(vpn_sysfs_ip "$_nwg")
            [ -n "$_s_ip" ] && _addr="$_s_ip"
            _s_state=$(vpn_sysfs_state "$_nwg")
            case "$_s_state" in
                up|down) _state="$_s_state" ;;
            esac
            _s_mtu=$(vpn_sysfs_mtu "$_nwg")
            [ -n "$_s_mtu" ] && _mtu="$_s_mtu"
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$_idx" "$_nwg" "$_desc" "$_addr" "$_state" "$_mtu" "$_server" "$_peers" "$_mask"
        done
        return 0
    fi

    # Fallback без RCI: inface_equals + sysfs
    _seen=""
    if [ -r "$INPACE_EQUALS" ]; then
        while IFS='|' read -r _wg _nwg _desc _rest; do
            case "$_wg" in
                Wireguard*) ;;
                *) continue ;;
            esac
            _idx="${_wg#Wireguard}"
            case "$_idx" in
                ''|*[!0-9]*) continue ;;
            esac
            [ -n "$_nwg" ] || _nwg="nwg${_idx}"
            _addr=$(vpn_sysfs_ip "$_nwg")
            _state=$(vpn_sysfs_state "$_nwg")
            _mtu=$(vpn_sysfs_mtu "$_nwg")
            printf '%s|%s|%s|%s|%s|%s|0||\n' "$_idx" "$_nwg" "$_desc" "$_addr" "$_state" "$_mtu"
            _seen="$_seen $_nwg"
        done < "$INPACE_EQUALS"
    fi

    for _path in "$KVAS_SYSFS_NET"/nwg*; do
        [ -d "$_path" ] || continue
        _nwg="${_path##*/}"
        case " $_seen " in
            *" $_nwg "*) continue ;;
        esac
        _idx="${_nwg#nwg}"
        case "$_idx" in
            ''|*[!0-9]*) continue ;;
        esac
        _addr=$(vpn_sysfs_ip "$_nwg")
        _state=$(vpn_sysfs_state "$_nwg")
        _mtu=$(vpn_sysfs_mtu "$_nwg")
        printf '%s|%s||%s|%s|%s|0||\n' "$_idx" "$_nwg" "$_addr" "$_state" "$_mtu"
    done
}

# Получить строку интерфейса по индексу WireguardN
vpn_get_iface() {
    _need="$1"
    case "$_need" in
        ''|*[!0-9]*) return 0 ;;
    esac
    vpn_scan_interfaces | awk -F'|' -v n="$_need" '$1 == n { print; exit }'
}

vpn_awg_conf_mtu() {
    _conf="${1:-$AWG_CONF}"
    [ -r "$_conf" ] || return 0
    awk -F '=' '
        tolower($1) ~ /^[[:space:]]*mtu[[:space:]]*$/ {
            gsub(/[[:space:]]/, "", $2)
            print $2
            exit
        }
    ' "$_conf" 2>/dev/null
}

vpn_get_nwg_mtu() {
    _idx="$1"
    _nwg=$(vpn_nwg_for_index "$_idx")
    _mtu=$(vpn_sysfs_mtu "$_nwg")
    if [ -z "$_mtu" ]; then
        _line=$(vpn_get_iface "$_idx")
        _mtu=$(printf '%s\n' "$_line" | cut -d'|' -f6)
    fi
    printf '%s\n' "$_mtu"
}

vpn_proxy42_dev() {
    _dev=""
    if [ -r "$INPACE_EQUALS" ]; then
        _dev=$(grep -E "^${KEENETIC_PROXY_NAME}\|" "$INPACE_EQUALS" 2>/dev/null | head -n 1 | cut -d'|' -f2)
    fi
    [ -z "$_dev" ] && _dev=$(printf '%s' "$KEENETIC_PROXY_NAME" | sed 's/Proxy/t2s/')
    printf '%s\n' "$_dev"
}

vpn_apply_proxy42_mtu() {
    _mtu="$1"
    case "$_mtu" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_mtu" -ge 576 ] && [ "$_mtu" -le 9000 ] || return 1
    curl -4 -s -d '[{"interface": {"name": "'"${KEENETIC_PROXY_NAME}"'", "ip": {"mtu": '"${_mtu}"'}, "up": true}}, {"system": {"configuration": {"save": true}}}]' "${KVAS_RCI_URL}/" > /dev/null 2>&1
}

# Синхронизировать MTU Proxy42 с текущим режимом
vpn_sync_proxy42_mtu() {
    _mode=$(vpn_current_mode)
    if [ "$_mode" = "0" ]; then
        _desired=$(vpn_awg_conf_mtu "$AWG_CONF")
        case "$_desired" in
            ''|*[!0-9]*) _desired="${DEFAULT_PROXY_MTU:-1376}" ;;
        esac
    else
        _desired=$(vpn_get_nwg_mtu "$_mode")
        case "$_desired" in
            ''|*[!0-9]*) return 1 ;;
        esac
    fi
    _dev=$(vpn_proxy42_dev)
    if [ -r "$KVAS_SYSFS_NET/${_dev}/mtu" ]; then
        _cur=$(cat "$KVAS_SYSFS_NET/${_dev}/mtu" 2>/dev/null | tr -d '\r\n')
        [ "$_cur" = "$_desired" ] && return 0
    fi
    vpn_apply_proxy42_mtu "$_desired"
}

# Сгенерировать /opt/etc/awg/proxy.json для выбранного индекса NDMS
vpn_generate_xray_config() {
    _idx="$1"
    _out="${2:-$XRAY_CONF}"
    _line=$(vpn_get_iface "$_idx")
    if [ -z "$_line" ]; then
        echo "Интерфейс Wireguard${_idx} не найден." >&2
        return 1
    fi
    _server=$(printf '%s\n' "$_line" | cut -d'|' -f7)
    if [ "$_server" = "1" ]; then
        echo "Интерфейс Wireguard${_idx} является серверным и не может использоваться." >&2
        return 1
    fi
    _ip=$(printf '%s\n' "$_line" | cut -d'|' -f4)
    case "$_ip" in
        ''|*[!0-9.]*|*.*.*.*.*) echo "У интерфейса Wireguard${_idx} нет корректного IPv4-адреса." >&2; return 1 ;;
    esac
    case "$_ip" in
        *.*.*.*) ;;
        *) echo "У интерфейса Wireguard${_idx} нет корректного IPv4-адреса." >&2; return 1 ;;
    esac
    _listen="${XRAY_LISTEN_IP:-127.0.0.1}"
    _port="${PROXY_LOCAL_PORT_SOCKS:-10818}"
    _dir=$(dirname "$_out")
    mkdir -p "$_dir" 2>/dev/null || true
    _tmp="${_out}.tmp.$$"
    _old_umask=$(umask)
    umask 077
    cat > "$_tmp" << EOF
{
  "log": {
    "access": "/dev/null",
    "error": "${XRAY_LOGFILE:-/tmp/kvas-awg-xray.log}",
    "loglevel": "error"
  },
  "routing": {
    "rules": [
      {
        "type": "field",
        "inboundTag": ["awg-proxy-in"],
        "outboundTag": "awg-out"
      }
    ],
    "domainStrategy": "AsIs"
  },
  "inbounds": [
    {
      "listen": "${_listen}",
      "port": ${_port},
      "protocol": "socks",
      "settings": {
        "udp": true
      },
      "tag": "awg-proxy-in",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "awg-out",
      "sendThrough": "${_ip}"
    }
  ]
}
EOF
    if [ ! -s "$_tmp" ]; then
        rm -f "$_tmp"
        umask "$_old_umask"
        return 1
    fi
    mv -f "$_tmp" "$_out"
    chmod 600 "$_out" 2>/dev/null || true
    umask "$_old_umask"
    return 0
}

vpn_rotate_log() {
    _file="${1:-$XRAY_LOGFILE}"
    _max="${2:-262144}"
    [ -f "$_file" ] || return 0
    _size=$(wc -c < "$_file" 2>/dev/null || echo 0)
    if [ "$_size" -gt "$_max" ] 2>/dev/null; then
        tail -c "$_max" "$_file" > "${_file}.tmp" 2>/dev/null && \
        cat "${_file}.tmp" > "$_file" 2>/dev/null
        rm -f "${_file}.tmp"
    fi
}

# Проверить, что порт SOCKS5 уже слушается
vpn_port_listening() {
    _port="${PROXY_LOCAL_PORT_SOCKS:-10818}"
    if ! command -v netstat >/dev/null 2>&1; then
        return 0
    fi
    netstat -lnt 2>/dev/null | grep -qE "[:.]${_port}[[:space:]].*LISTEN"
}

# Дождаться запуска процесса и открытия порта SOCKS5
vpn_wait_ready() {
    _max="${1:-15}"
    _i=0
    _mode=$(vpn_current_mode)
    if [ "$_mode" = "0" ]; then
        _pf="${WIREPROXY_PIDFILE:-/var/run/wireproxy.pid}"
    else
        _pf="${XRAY_PIDFILE:-/var/run/kvas-awg-xray.pid}"
    fi
    while [ "$_i" -lt "$_max" ]; do
        if [ -f "$_pf" ] && kill -0 "$(cat "$_pf")" 2>/dev/null; then
            if vpn_port_listening; then
                return 0
            fi
        fi
        sleep 1
        _i=$((_i + 1))
    done
    return 1
}
