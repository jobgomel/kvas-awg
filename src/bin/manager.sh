#!/bin/sh

# Изолированные базовые пути приложения
REPO="jobgomel/kvas-awg"
APP_NAME="kvas-awg"
APP_BASE="/opt/apps/${APP_NAME}"
ENV_CONFIG="${APP_BASE}/etc/conf/env.sh"
VERSION_FILE="${APP_BASE}/version"

# Определение текущей версии пакета
APP_VER="1.4.0"
if [ -f "$VERSION_FILE" ]; then
    APP_VER=$(cat "$VERSION_FILE" 2>/dev/null | tr -d '\r\n')
elif [ -f "$(dirname "$0")/../version" ]; then
    APP_VER=$(cat "$(dirname "$0")/../version" 2>/dev/null | tr -d '\r\n')
fi

# Импортируем конфигурацию проекта (env.sh автоматически подключает const.sh)
if [ -f "$ENV_CONFIG" ]; then
    # Очистка устаревших/поврежденных определений цветов из env.sh (вынесены в const.sh)
    if grep -q -E "^[[:space:]]*(RED|GREEN|YELLOW|BLUE|NC)=" "$ENV_CONFIG" 2>/dev/null; then
        sed -i -E "/^[[:space:]]*(RED|GREEN|YELLOW|BLUE|NC)=/d" "$ENV_CONFIG" 2>/dev/null || true
    fi
    . "$ENV_CONFIG"
elif [ "$1" = "-v" ] || [ "$1" = "--version" ] || [ "$1" = "-V" ] || [ "$1" = "version" ]; then
    : # Разрешаем вывод версии даже без основного файла конфигурации окружения
else
    echo "Критическая ошибка: Файл конфигурации среды $ENV_CONFIG не найден!"
    exit 1
fi

# Общие функции режима совместимости с WireGuard NDMS
VPN_LIB="${APP_BASE}/bin/vpn_lib.sh"
if [ -f "$VPN_LIB" ]; then
    . "$VPN_LIB"
elif [ -f "$(dirname "$0")/vpn_lib.sh" ]; then
    . "$(dirname "$0")/vpn_lib.sh"
fi

# Цвета по умолчанию (на случай вызова без файлов конфигурации)
RED=${RED:-'\033[0;31m'}
GREEN=${GREEN:-'\033[0;32m'}
YELLOW=${YELLOW:-'\033[0;33m'}
BLUE=${BLUE:-'\033[0;34m'}
NC=${NC:-'\033[0m'}

# Пути к компонентам приложения
BIN_PATH="${APP_BASE}/bin/wireproxy"
TEMPLATE_INIT="${APP_BASE}/etc/init.d/S99awg"
CHECK_SPACE_SCRIPT="${APP_BASE}/etc/ndm/check_space.sh"
TEST_SCRIPT="${APP_BASE}/etc/ndm/test_connection.sh"

# Глобальные системные пути Entware
FINAL_CONFIG_DIR="/opt/etc/awg"
FINAL_CONFIG_PATH="${FINAL_CONFIG_DIR}/awg.conf"
SYSTEM_INIT_PATH="/opt/etc/init.d/S99awg"
PIDFILE="/var/run/wireproxy.pid"
LOGFILE="/var/log/wireproxy.log"
PROXY_CONF="/opt/etc/awg/proxy.json"
LEGACY_PROXY_CONF="/opt/etc/awg/proxy.conf"
XRAY_PIDFILE="/var/run/kvas-awg-xray.pid"
XRAY_LOGFILE="/tmp/kvas-awg-xray.log"

detect_hardware() {
    [ -n "$TOTAL_MEM_MB" ] && [ -n "$CPUS" ] && return
    TOTAL_MEM_KB=$(grep -i '^MemTotal:' /proc/meminfo 2>/dev/null | awk '{print $2}')
    TOTAL_MEM_MB=$(( ${TOTAL_MEM_KB:-0} / 1024 ))
    CPUS=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
    [ -z "$CPUS" ] || [ "$CPUS" -lt 1 ] && CPUS=1
}

detect_optimal_profile() {
    detect_hardware

    # Skipper 4G, Extra, бюджетные роутеры (<= 256MB RAM или 1 ядро)
    if [ "$TOTAL_MEM_MB" -gt 0 ] && [ "$TOTAL_MEM_MB" -le 270 ] || [ "$CPUS" -le 1 ]; then
        echo "eco"
    # Флагманы: >= 700MB RAM и >= 3 ядра (Ultra ARM 1GB, Titan и т.д.)
    elif [ "$TOTAL_MEM_MB" -ge 700 ] && [ "$CPUS" -ge 3 ]; then
        echo "perf"
    # Оптимальный режим по умолчанию (Ultra MIPS 512MB, Speedster, Hopper и т.д.)
    else
        echo "balanced"
    fi
}

update_env_var() {
    VAR_NAME="$1"
    VAR_VAL="$2"
    if grep -q "^[[:space:]]*${VAR_NAME}=" "$ENV_CONFIG"; then
        esc_val=$(printf '%s\n' "$VAR_VAL" | sed -e 's/\\/\\\\/g' -e 's/[|&]/\\&/g')
        sed -i "s|^[[:space:]]*${VAR_NAME}=.*|${VAR_NAME}=${esc_val}|" "$ENV_CONFIG"
    else
        echo "${VAR_NAME}=${VAR_VAL}" >> "$ENV_CONFIG"
    fi
}

manage_mode() {
    TARGET_MODE="$1"

    if [ -z "$TARGET_MODE" ]; then
        detect_hardware
        SUGGESTED=$(detect_optimal_profile)

        echo "=== Управление профилями ресурсов wireproxy ==="
        echo -e "Характеристики роутера: ${YELLOW}${CPUS}${NC} vCPU / ядер, ${YELLOW}${TOTAL_MEM_MB}MB${NC} RAM"
        CURR_P="${RESOURCE_PROFILE:-custom}"
        case "$CURR_P" in
            eco)      echo -e "Текущий профиль: ${GREEN}eco (Экономичный)${NC}" ;;
            balanced) echo -e "Текущий профиль: ${GREEN}balanced (Сбалансированный)${NC}" ;;
            perf)     echo -e "Текущий профиль: ${GREEN}perf (Производительный)${NC}" ;;
            *)        echo -e "Текущий профиль: ${YELLOW}custom (Пользовательский)${NC}" ;;
        esac
        echo "  * GOMAXPROCS: ${GOMAXPROCS:-2}"
        echo "  * GOMEMLIMIT: ${GOMEMLIMIT:-24MiB}"
        echo "  * GOGC:       ${GOGC:-25}"
        echo "  * GODEBUG:    ${GODEBUG:-madvdontneed=1}"
        echo ""
        echo "Доступные профили:"
        echo -e "  ${BLUE}1. eco${NC}      - Экономичный: GOMAXPROCS=1, GOMEMLIMIT=16MiB, GOGC=20"
        echo "                Минимум потоков (до 4-5) и памяти (~12-16MB). Для роутеров 128-256MB RAM (Skipper, Extra)."
        echo -e "  ${BLUE}2. balanced${NC} - Сбалансированный (по умолчанию): GOMAXPROCS=2, GOMEMLIMIT=24MiB, GOGC=25"
        echo "                Оптимальный баланс для большинства роутеров (256-512MB RAM, MT7621/MT7981)."
        echo -e "  ${BLUE}3. perf${NC}     - Производительный: GOMAXPROCS=3, GOMEMLIMIT=48MiB, GOGC=65"
        echo "                Максимальная скорость для мощных роутеров с 512MB-1GB RAM (Ultra ARM, Titan)."
        echo -e "  ${BLUE}4. auto${NC}     - Автоопределение на основе железа (рекомендовано для вашей системы: ${GREEN}${SUGGESTED}${NC})"
        echo ""
        echo "Использование:"
        echo "  ${APP_NAME} mode <eco | balanced | perf | auto>"
        return 0
    fi

    case "$TARGET_MODE" in
        1|eco)
            NEW_PROFILE="eco"
            NEW_MAXPROCS=1
            NEW_MEMLIMIT="16MiB"
            NEW_GOGC=20
            PROFILE_TITLE="Экономичный (eco)"
            ;;
        2|balanced|default)
            NEW_PROFILE="balanced"
            NEW_MAXPROCS=2
            NEW_MEMLIMIT="24MiB"
            NEW_GOGC=25
            PROFILE_TITLE="Сбалансированный (balanced)"
            ;;
        3|perf|performance|max)
            NEW_PROFILE="perf"
            detect_hardware
            if [ "$CPUS" -le 2 ]; then
                NEW_MAXPROCS=2
            else
                NEW_MAXPROCS=3
            fi
            NEW_MEMLIMIT="48MiB"
            NEW_GOGC=65
            PROFILE_TITLE="Производительный (perf)"
            ;;
        auto)
            AUTO_PROFILE=$(detect_optimal_profile)
            echo -e "Автоопределение выбрало профиль: ${GREEN}${AUTO_PROFILE}${NC}"
            manage_mode "$AUTO_PROFILE"
            return $?
            ;;
        *)
            echo -e "${RED}Неизвестный профиль: '$TARGET_MODE'${NC}"
            echo "Допустимые значения: eco, balanced, perf, auto"
            return 1
            ;;
    esac

    update_env_var "RESOURCE_PROFILE" "\"$NEW_PROFILE\""
    update_env_var "GOMAXPROCS" "$NEW_MAXPROCS"
    update_env_var "GOMEMLIMIT" "\"$NEW_MEMLIMIT\""
    update_env_var "GOGC" "$NEW_GOGC"
    update_env_var "GODEBUG" "\"madvdontneed=1\""

    # Перезагружаем переменные окружения
    . "$ENV_CONFIG"

    echo -e "${GREEN}Профиль успешно установлен: ${PROFILE_TITLE}${NC}"
    echo "Параметры: GOMAXPROCS=$NEW_MAXPROCS, GOMEMLIMIT=$NEW_MEMLIMIT, GOGC=$NEW_GOGC, GODEBUG=madvdontneed=1"

    # Если служба активна, перезапускаем для немедленного применения настроек
    if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
        echo -e "${YELLOW}Перезапуск службы wireproxy для применения новых параметров...${NC}"
        "$SYSTEM_INIT_PATH" restart
    else
        echo "Параметры применятся при следующем запуске службы."
    fi
}

vpn_show_current() {
    _idx=$(vpn_current_mode)
    if [ "$_idx" = "0" ]; then
        echo "0:wireproxy"
    else
        echo "${_idx}:$(vpn_nwg_for_index "$_idx")"
    fi
}

vpn_cleanup_wireproxy_if_needed() {
    _free=$(df -m /opt 2>/dev/null | tail -n 1 | awk '{print $4}')
    case "$_free" in
        ''|*[!0-9]*) return 0 ;;
    esac
    _threshold="${COMPAT_KEEP_SPACE_MB:-100}"
    case "$_threshold" in
        ''|*[!0-9]*) _threshold=100 ;;
    esac
    if [ "$_free" -lt "$_threshold" ]; then
        if [ -f "$BIN_PATH" ] || [ -L /opt/bin/wireproxy ]; then
            rm -f "$BIN_PATH" /opt/bin/wireproxy
            echo -e "${YELLOW}Свободно ${_free}MB на /opt (порог ${_threshold}MB): бинарник wireproxy удалён для экономии места.${NC}"
        fi
    else
        echo "Свободно ${_free}MB на /opt (порог ${_threshold}MB): бинарник wireproxy сохранён."
    fi
}

vpn_switch() {
    _target=$(printf '%s' "$1" | tr -d ' \t\r')
    case "$_target" in
        ''|*[!0-9]*)
            echo -e "${RED}Ошибка: неверный номер режима '$_target'.${NC}"
            return 1
            ;;
    esac

    if [ "$_target" != "0" ]; then
        _line=$(vpn_get_iface "$_target")
        if [ -z "$_line" ]; then
            echo -e "${RED}Ошибка: WireGuard-подключение Wireguard${_target}/nwg${_target} не найдено.${NC}"
            return 1
        fi
        _server=$(printf '%s\n' "$_line" | cut -d'|' -f7)
        if [ "$_server" = "1" ]; then
            echo -e "${RED}Ошибка: Wireguard${_target} является серверным подключением, выбор недоступен.${NC}"
            return 1
        fi
        _ip=$(printf '%s\n' "$_line" | cut -d'|' -f4)
        if [ -z "$_ip" ]; then
            echo -e "${RED}Ошибка: у Wireguard${_target} нет IPv4-адреса.${NC}"
            return 1
        fi
        _state=$(printf '%s\n' "$_line" | cut -d'|' -f5)
        if [ "$_state" != "up" ]; then
            echo -e "${YELLOW}Предупреждение: Wireguard${_target} находится в состоянии '${_state:-unknown}'.${NC}"
        fi
        if [ ! -x "$XRAY_BIN" ] || ! "$XRAY_BIN" --version >/dev/null 2>&1; then
            echo -e "${RED}Ошибка: xray не установлен или не запускается ($XRAY_BIN --version).${NC}"
            echo -e "Установите пакет xray (kvas) и повторите переключение."
            return 1
        fi
        if ! vpn_generate_xray_config "$_target" "$PROXY_CONF"; then
            echo -e "${RED}Ошибка: не удалось сформировать $PROXY_CONF.${NC}"
            return 1
        fi
        echo -e "Сформирован конфиг: ${GREEN}${PROXY_CONF}${NC}"
        _xtest=$("$XRAY_BIN" run -test -c "$PROXY_CONF" 2>&1)
        if [ $? -ne 0 ]; then
            echo -e "${RED}Ошибка: xray отклонил конфиг $PROXY_CONF:${NC}"
            printf '%s\n' "$_xtest" | head -n 5
            return 1
        fi
        rm -f "$LEGACY_PROXY_CONF"

        if [ -f "$SYSTEM_INIT_PATH" ]; then
            "$SYSTEM_INIT_PATH" stop >/dev/null 2>&1 || true
        fi
        update_env_var "VPN_MODE" "$_target"
        . "$ENV_CONFIG"

        vpn_cleanup_wireproxy_if_needed

        if [ ! -f "$SYSTEM_INIT_PATH" ]; then
            echo -e "${RED}Ошибка: служба $SYSTEM_INIT_PATH не инициализирована.${NC}"
            return 1
        fi
        "$SYSTEM_INIT_PATH" start
        vpn_wait_ready 15 >/dev/null 2>&1 || true
        sleep 2
        vpn_sync_proxy42_mtu >/dev/null 2>&1 || true
        echo -e "${GREEN}Режим переключён на ${_target}:nwg${_target}.${NC}"
        if run_test; then
            return 0
        else
            echo -e "${YELLOW}Тест прокси не пройден. Режим сохранён; проверьте настройки и повторите '${APP_NAME} vpn set'.${NC}"
            return 1
        fi
    fi

    # Возврат на wireproxy (режим 0)
    if [ ! -x "$BIN_PATH" ]; then
        echo -e "${YELLOW}Бинарник wireproxy отсутствует, требуется установка...${NC}"
        KVAS_ASSUME_YES=1 install_wireproxy
    fi
    if [ -f "$SYSTEM_INIT_PATH" ]; then
        "$SYSTEM_INIT_PATH" stop >/dev/null 2>&1 || true
    fi
    update_env_var "VPN_MODE" "0"
    . "$ENV_CONFIG"
    if [ ! -f "$SYSTEM_INIT_PATH" ]; then
        echo -e "${RED}Ошибка: служба $SYSTEM_INIT_PATH не инициализирована.${NC}"
        return 1
    fi
    "$SYSTEM_INIT_PATH" start
    vpn_wait_ready 15 >/dev/null 2>&1 || true
    vpn_sync_proxy42_mtu >/dev/null 2>&1 || true
    echo -e "${GREEN}Режим переключён на 0:wireproxy.${NC}"
    if run_test; then
        return 0
    else
        echo -e "${YELLOW}Тест прокси не пройден. Режим сохранён; проверьте настройки и повторите '${APP_NAME} vpn set'.${NC}"
        return 1
    fi
}

manage_vpn() {
    _sub="$1"
    _arg="$2"
    case "$_sub" in
        "")
            vpn_show_current
            ;;
        set)
            if [ -n "$_arg" ]; then
                _arg=$(printf '%s' "$_arg" | tr -d ' \t\r')
                case "$_arg" in
                    q|Q) return 0 ;;
                esac
                vpn_switch "$_arg"
                return $?
            fi

            _cur=$(vpn_current_mode)
            _valid="0"
            _line_sep="--------------------------------------------------------------------"
            echo "$_line_sep"
            echo -e "${GREEN}Выберите VPN интерфейс для работы пакета ${APP_NAME}${NC}"
            echo "$_line_sep"

            # Строка 0: wireproxy
            _wplain="0. wireproxy [${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}]"
            if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
                _wst="В СЕТИ"; _wcol="$GREEN"
            else
                _wst="ОТКЛЮЧЕН"; _wcol="$RED"
            fi
            if [ "$_cur" = "0" ]; then
                _wplain="${_wplain} текущий"
                _wshown="${BLUE}${_wplain}${NC}"
            else
                _wshown="$_wplain"
            fi
            _plen=${#_wplain}; _slen=${#_wst}
            _pad=$((68 - _plen - _slen)); [ "$_pad" -lt 1 ] && _pad=1
            printf '%b' "$_wshown"
            printf "%${_pad}s" ""
            printf "%b%s%b\n" "$_wcol" "$_wst" "$NC"

            _scan=$(vpn_scan_interfaces)
            while IFS='|' read -r _idx _nwg _desc _ip _state _mtu _server _peers _mask; do
                [ -z "$_idx" ] && continue
                [ -z "$_desc" ] && _desc="Wireguard${_idx}"
                if [ "$_ip" != "" ]; then
                    _title="${_desc} [${_ip}]"
                else
                    _title="${_desc}"
                fi
                if [ "$_server" = "1" ] || [ "$_idx" = "0" ]; then
                    _plain="-  ${_title}"
                else
                    _plain="${_idx}. ${_title}"
                    [ "$_idx" != "0" ] && _valid="${_valid}, ${_idx}"
                fi
                if [ "$_state" = "up" ]; then
                    _st="В СЕТИ"; _col="$GREEN"
                else
                    _st="ОТКЛЮЧЕН"; _col="$RED"
                fi
                if [ "$_cur" != "0" ] && [ "$_idx" = "$_cur" ]; then
                    _plain="${_plain} текущий"
                    _shown="${BLUE}${_plain}${NC}"
                else
                    _shown="$_plain"
                fi
                _plen=${#_plain}; _slen=${#_st}
                _pad=$((68 - _plen - _slen)); [ "$_pad" -lt 1 ] && _pad=1
                printf '%b' "$_shown"
                printf "%${_pad}s" ""
                printf "%b%s%b\n" "$_col" "$_st" "$NC"
            done << EOF
$_scan
EOF

            while :; do
                echo "$_line_sep"
                printf "${BLUE}Выберите номер варианта VPN соединения (${_valid}) | Q-выход:${NC} "
                if ! read -r _choice; then
                    echo ""
                    return 0
                fi
                _choice=$(printf '%s' "$_choice" | tr -d ' \t\r')
                case "$_choice" in
                    q|Q)
                        echo ""
                        echo "$_line_sep"
                        echo -e "${RED}Процедура настройки прервана пользователем!${NC}"
                        echo "$_line_sep"
                        return 0
                        ;;
                esac
                case "$_choice" in
                    *[!0-9]*)
                        echo -e "${RED}Неверный выбор: '$_choice'${NC}"
                        continue
                        ;;
                esac
                if [ "$_choice" = "0" ]; then
                    vpn_switch 0
                    return $?
                fi
                _line=$(vpn_get_iface "$_choice")
                if [ -z "$_line" ]; then
                    echo -e "${RED}WireGuard-подключение с номером $_choice не найдено.${NC}"
                    continue
                fi
                _server=$(printf '%s\n' "$_line" | cut -d'|' -f7)
                if [ "$_server" = "1" ]; then
                    echo -e "${RED}Серверные подключения выбирать нельзя.${NC}"
                    continue
                fi
                _ip=$(printf '%s\n' "$_line" | cut -d'|' -f4)
                if [ -z "$_ip" ]; then
                    echo -e "${RED}У выбранного подключения нет IPv4-адреса.${NC}"
                    continue
                fi
                vpn_switch "$_choice"
                return $?
            done
            ;;
        *)
            echo "Использование: ${APP_NAME} vpn [set [0|N]]"
            return 1
            ;;
    esac
}

show_status() {
    echo "=== Менеджер Kvas-AmneziaWG (v${APP_VER}) ==="
    _vpn_mode=$(vpn_current_mode)
    if [ "$_vpn_mode" != "0" ]; then
        if [ -x "$XRAY_BIN" ]; then
            VERSION=$("$XRAY_BIN" --version 2>/dev/null | head -n 1)
            [ -z "$VERSION" ] && VERSION="Установлен"
            echo -e "Статус: ${GREEN}Установлен${NC} (xray: $VERSION)"
        else
            echo -e "Статус: ${RED}xray не установлен${NC} ($XRAY_BIN)"
        fi
    elif [ -f "$BIN_PATH" ]; then
        VERSION=$($BIN_PATH -v 2>/dev/null | head -n 1)
        [ -z "$VERSION" ] && VERSION=$($BIN_PATH --help 2>&1 | head -n 1)
        [ -z "$VERSION" ] && VERSION="Установлен"
        echo -e "Статус: ${GREEN}Установлен${NC} ($VERSION)"
    else
        echo -e "Статус: ${RED}Не установлен${NC}"
    fi

    # Профиль ресурсов
    CURR_P="${RESOURCE_PROFILE:-custom}"
    case "$CURR_P" in
        eco)      P_DESC="Экономичный (eco)" ;;
        balanced) P_DESC="Сбалансированный (balanced)" ;;
        perf)     P_DESC="Производительный (perf)" ;;
        *)        P_DESC="Пользовательский (${CURR_P})" ;;
    esac
    echo -e "Профиль ресурсов: ${BLUE}${P_DESC}${NC} [GOMAXPROCS=${GOMAXPROCS:-2}, GOMEMLIMIT=${GOMEMLIMIT:-24MiB}, GOGC=${GOGC:-25}]"

    _svc_pidfile="$PIDFILE"
    _svc_label="Служба"
    if [ "$_vpn_mode" != "0" ]; then
        _svc_pidfile="$XRAY_PIDFILE"
        _svc_label="Служба (xray)"
    fi
    if [ -f "$_svc_pidfile" ] && kill -0 "$(cat "$_svc_pidfile")" 2>/dev/null; then
        PID=$(cat "$_svc_pidfile")
        echo -e "${_svc_label}: ${GREEN}Запущена${NC} (PID: $PID)"
        if [ -r "/proc/$PID/status" ]; then
            TH_CNT=$(grep -i '^Threads:' "/proc/$PID/status" 2>/dev/null | awk '{print $2}')
            VM_RSS=$(grep -i '^VmRSS:' "/proc/$PID/status" 2>/dev/null | awk '{print $2, $3}')
            [ -n "$TH_CNT" ] && [ -n "$VM_RSS" ] && echo -e " -> Ресурсы процесса: ${TH_CNT} потоков, память (RSS): ${VM_RSS}"
        fi
    else
        echo -e "${_svc_label}: ${RED}Остановлена${NC}"
    fi

    if [ "$_vpn_mode" = "0" ]; then
        echo -e "Режим VPN: ${BLUE}0:wireproxy${NC}"
    else
        _vpn_line=$(vpn_get_iface "$_vpn_mode")
        _vpn_desc=$(printf '%s\n' "$_vpn_line" | cut -d'|' -f3)
        _vpn_ip=$(printf '%s\n' "$_vpn_line" | cut -d'|' -f4)
        _vpn_mtu=$(printf '%s\n' "$_vpn_line" | cut -d'|' -f6)
        _vpn_state=$(printf '%s\n' "$_vpn_line" | cut -d'|' -f5)
        echo -e "Режим VPN: ${BLUE}${_vpn_mode}:$(vpn_nwg_for_index "$_vpn_mode")${NC} (${_vpn_desc:-?}, ${_vpn_ip:-?}, MTU ${_vpn_mtu:-?}, ${_vpn_state:-?}) [xray]"
    fi

    if [ "$_vpn_mode" != "0" ] && [ -f "$PROXY_CONF" ]; then
        echo -e "Конфигурация: ${GREEN}Активна${NC} ($PROXY_CONF)"
        SEND_IP=$(grep -oE '"sendThrough"[[:space:]]*:[[:space:]]*"[^"]+"' "$PROXY_CONF" 2>/dev/null | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/')
        [ -n "$SEND_IP" ] && echo " -> sendThrough: $SEND_IP"
        echo " -> SOCKS5: ${XRAY_LISTEN_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}"
    elif [ -f "$FINAL_CONFIG_PATH" ]; then
        echo -e "Конфигурация: ${GREEN}Активна${NC} ($FINAL_CONFIG_PATH)"
        ENDPOINT=$(grep -i '^[[:space:]]*Endpoint' "$FINAL_CONFIG_PATH" | head -n 1 | awk -F'=' '{print $2}' | tr -d ' 
')
        CFG_MTU=$(grep -i '^[[:space:]]*MTU' "$FINAL_CONFIG_PATH" | head -n 1 | awk -F'=' '{print $2}' | tr -d ' \r\n\t')
        [ -n "$CFG_MTU" ] && echo " -> MTU туннеля: $CFG_MTU"
        DEV=$(grep -E "^${KEENETIC_PROXY_NAME}\|" /opt/etc/inface_equals 2>/dev/null | cut -d'|' -f2)
        [ -z "$DEV" ] && DEV=$(echo "${KEENETIC_PROXY_NAME}" | sed 's/Proxy/t2s/')
        IFACE_MTU=""
        [ -n "$DEV" ] && [ -r "/sys/class/net/$DEV/mtu" ] && IFACE_MTU=$(cat "/sys/class/net/$DEV/mtu" 2>/dev/null)
        [ -z "$IFACE_MTU" ] && IFACE_MTU=$(curl -4 -s "http://127.0.0.1:79/rci/show/interface/${KEENETIC_PROXY_NAME}" 2>/dev/null | grep -oE '"mtu": *[0-9]+' | head -n 1 | awk '{print $2}')
        [ -n "$IFACE_MTU" ] && echo " -> MTU интерфейса ${KEENETIC_PROXY_NAME} (${DEV}): $IFACE_MTU"
        AWG_PARAMS=$(grep -i -E '^[[:space:]]*(HeaderProtectionKey|ContentPaddingAddition|RandomTrailers|Jc|S1|H1)' "$FINAL_CONFIG_PATH" | tr -d ' ' | tr '\n' ', ' | sed 's/,$//')
        [ -n "$AWG_PARAMS" ] && echo " -> Параметры обфускации: $AWG_PARAMS"
    else
        echo -e "Конфигурация: ${YELLOW}Ожидает импорта ссылки или файла (add)${NC}"
    fi
    echo "----------------------------------------"
    echo "Использование:"
    echo "  ${APP_NAME} -v | --version   - Показать текущую версию пакета"
    echo "  ${APP_NAME} update [версия]  - Обновить пакет kvas-awg (latest/версия/ветка)"
    echo "  ${APP_NAME} install          - Скачать/обновить бинарный файл wireproxy-awg"
    echo "  ${APP_NAME} uninstall        - Полное удаление пакета и интеграции"
    echo -e "  ${APP_NAME} add ${BLUE}\"link\"${NC}       - Импорт 'vpn://...', 'awg://...', Base64 или файла"
    echo "  ${APP_NAME} mode [eco|...]   - Управление профилем ресурсов (ОЗУ/CPU)"
    echo "  ${APP_NAME} vpn              - Показать режим VPN (0:wireproxy | N:nwgN)"
    echo "  ${APP_NAME} vpn set [0|N]    - Переключить режим совместимости с NDMS"
    echo "  ${APP_NAME} test             - Экспресс-тест проксирования туннеля"
    echo "  ${APP_NAME} log              - Просмотр журнала работы демона"
    echo "  ${APP_NAME} start | stop | restart"
}

run_test() {
    if [ -f "$TEST_SCRIPT" ]; then
        "$TEST_SCRIPT"
    else
        return 1
    fi
}

install_wireproxy() {
    if [ -f "$CHECK_SPACE_SCRIPT" ]; then
        if ! "$CHECK_SPACE_SCRIPT"; then
            exit 1
        fi
    fi

    echo "Определение архитектуры процессора..."
    ARCH=$(uname -m)
    case "$ARCH" in
        *aarch64*|*arm64*)            BINARY_ARCH="arm64" ;;
        *armv7*|*armv6*|*arm*)        BINARY_ARCH="arm" ;;
        *mipsle*|*mipsel*)            BINARY_ARCH="mipsle" ;;
        *mips*)
            # Проверяем порядок байтов (ELF header: 5-й байт 01 = LSB/little-endian, 02 = MSB/big-endian)
            ENDIAN_BYTE=$(dd if=/bin/sh bs=1 count=1 skip=5 2>/dev/null | od -b 2>/dev/null | awk 'NR==1 {print $2}')
            if [ "$ENDIAN_BYTE" = "002" ] || [ "$ENDIAN_BYTE" = "2" ]; then
                BINARY_ARCH="mips"
            else
                BINARY_ARCH="mipsle"
            fi
            ;;
        *x86_64*|*amd64*)             BINARY_ARCH="amd64" ;;
        *i?86*|*x86*)                 BINARY_ARCH="386" ;;
        *)                            BINARY_ARCH="" ;;
    esac

    if [ -z "$BINARY_ARCH" ]; then
        echo -e "${RED}Ошибка: Не удалось определить архитектуру устройства ($ARCH).${NC}"
        exit 1
    fi

    echo "Запрос актуальной версии wireproxy-awg с GitHub..."
    LATEST_VERSION=$(curl -4 -sI --connect-timeout 10 https://github.com/artem-russkikh/wireproxy-awg/releases/latest 2>/dev/null | grep -i 'location:' | sed -E 's/.*\/tag\/([^[:space:]\r\n]+).*/\1/')

    if [ -z "$LATEST_VERSION" ] || echo "$LATEST_VERSION" | grep -q "{" ; then
        echo -e "${YELLOW}Предупреждение: Не удалось определить последний тег, используем стабильный v1.0.18${NC}"
        LATEST_VERSION="v1.0.18"
    fi

    TMP_DIR="/tmp/wireproxy_install_$$"
    TMP_ARCHIVE="${TMP_DIR}/wireproxy.tar.gz"
    mkdir -p "$TMP_DIR"

    DOWNLOAD_URL="https://github.com/artem-russkikh/wireproxy-awg/releases/download/${LATEST_VERSION}/wireproxy_linux_${BINARY_ARCH}.tar.gz"

    echo -e "Скачиваем ${BLUE}wireproxy-awg ${LATEST_VERSION}${NC} для ${YELLOW}${BINARY_ARCH}${NC}..."
    if ! curl -4 -L -f --connect-timeout 20 -o "$TMP_ARCHIVE" "$DOWNLOAD_URL"; then
        echo -e "${YELLOW}Прямая загрузка не удалась, пробуем через локальный SOCKS5 ${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}...${NC}"
        if ! curl -4 -L -f --connect-timeout 20 -x "socks5h://${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}" -o "$TMP_ARCHIVE" "$DOWNLOAD_URL"; then
            echo -e "${RED}Ошибка: Не удалось скачать архив с GitHub (${DOWNLOAD_URL}).${NC}"
            rm -rf "$TMP_DIR"
            exit 1
        fi
    fi

    echo "Распаковка архива..."
    if ! tar -xzf "$TMP_ARCHIVE" -C "$TMP_DIR"; then
        echo -e "${RED}Ошибка: Не удалось распаковать архив.${NC}"
        rm -rf "$TMP_DIR"
        exit 1
    fi

    TMP_BIN=$(find "$TMP_DIR" -type f -name "wireproxy" | head -n 1)

    if [ -z "$TMP_BIN" ] || [ ! -f "$TMP_BIN" ]; then
        echo -e "${RED}Ошибка: Бинарный файл wireproxy не найден внутри скачанного архива.${NC}"
        rm -rf "$TMP_DIR"
        exit 1
    fi

    chmod +x "$TMP_BIN"

    # Проверка совместимости бинарника с текущей системой
    IS_COMPATIBLE=0
    if "$TMP_BIN" --help >/dev/null 2>&1 || "$TMP_BIN" -h >/dev/null 2>&1; then
        IS_COMPATIBLE=1
    elif [ "$BINARY_ARCH" = "mipsle" ] || [ "$BINARY_ARCH" = "mips" ]; then
        # Если MIPS архитектура не подошла, пробуем альтернативный порядок байтов (mipsle <-> mips)
        ALT_ARCH="mips"
        [ "$BINARY_ARCH" = "mips" ] && ALT_ARCH="mipsle"

        echo -e "${YELLOW}Предупреждение: Сборка ${BINARY_ARCH} не подошла, пробуем альтернативную ${ALT_ARCH}...${NC}"
        ALT_URL="https://github.com/artem-russkikh/wireproxy-awg/releases/download/${LATEST_VERSION}/wireproxy_linux_${ALT_ARCH}.tar.gz"
        rm -rf "$TMP_DIR"/*
        if curl -4 -L -f --connect-timeout 20 -o "$TMP_ARCHIVE" "$ALT_URL" 2>/dev/null && tar -xzf "$TMP_ARCHIVE" -C "$TMP_DIR" 2>/dev/null; then
            ALT_BIN=$(find "$TMP_DIR" -type f -name "wireproxy" | head -n 1)
            if [ -n "$ALT_BIN" ] && [ -f "$ALT_BIN" ]; then
                chmod +x "$ALT_BIN"
                if "$ALT_BIN" --help >/dev/null 2>&1 || "$ALT_BIN" -h >/dev/null 2>&1; then
                    TMP_BIN="$ALT_BIN"
                    BINARY_ARCH="$ALT_ARCH"
                    IS_COMPATIBLE=1
                fi
            fi
        fi
    fi

    if [ "$IS_COMPATIBLE" -eq 1 ]; then
        echo -e "${GREEN}Бинарный файл wireproxy успешно проверен на совместимость (${BINARY_ARCH}).${NC}"
    else
        echo -e "${RED}Ошибка: Скачанный файл wireproxy не может быть запущен на этом ядре/архитектуре.${NC}"
        rm -rf "$TMP_DIR"
        exit 1
    fi

    # Проверка работы текущей службы
    WAS_RUNNING=0
    if [ -f "$SYSTEM_INIT_PATH" ] && [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
        WAS_RUNNING=1
        echo "Остановка текущей службы для обновления..."
        "$SYSTEM_INIT_PATH" stop
    fi

    # Установка бинарника в изолированную директорию приложения
    mkdir -p "${APP_BASE}/bin"
    mv "$TMP_BIN" "$BIN_PATH"
    chmod +x "$BIN_PATH"
    ln -sf "$BIN_PATH" /opt/bin/wireproxy
    rm -rf "$TMP_DIR"

    echo -e "${GREEN}Бинарный файл wireproxy-awg успешно установлен!${NC}"

    if [ "$WAS_RUNNING" -eq 1 ]; then
        echo "Перезапуск службы..."
        "$SYSTEM_INIT_PATH" start
        vpn_wait_ready 15 >/dev/null 2>&1 || true
        run_test
    else
        echo ""
        echo -e "${YELLOW}Для настройки подключения выполните:${NC}"
        echo -e "  ${BLUE}kvas-awg add \"vpn://W0ludGVyZmF...\"${NC}"
        echo -e "  или импортируйте файл: ${BLUE}kvas-awg add /opt/etc/awg/client.conf${NC}"
        echo -e "${RED}Важно:${NC} Ссылку обязательно оборачивать в двойные кавычки ${GREEN}\"\"${NC}!"
    fi
}

add_config() {
    INPUT="$1"

    # Безопасные права доступа (0600) при создании файлов с приватными ключами
    OLD_UMASK=$(umask)
    umask 077

    # 1. Если аргумент не передан или передан '-' — читаем через read / stdin
    # Это полностью обходит 512-байтный лимит интерактивной строки ash
    if [ -z "$INPUT" ] || [ "$INPUT" = "-" ]; then
        echo -e "${YELLOW}Вставьте ссылку (vpn://...), Base64 или путь к файлу и нажмите Enter:${NC}"
        read -r INPUT
    fi

    if [ -z "$INPUT" ]; then
        echo -e "${RED}Ошибка: Конфигурация или ссылка не указана!${NC}"
        exit 1
    fi

    TMP_DECODED="${APP_BASE}/etc/conf/decoded.tmp"
    rm -f "$TMP_DECODED"

    echo "Обработка конфигурации..."

    RAW_CONTENT=""

    # 2. Если передан путь к локальному файлу
    if [ -f "$INPUT" ]; then
        echo "Чтение из файла $INPUT..."
        RAW_CONTENT=$(cat "$INPUT")
    # 3. Если передана HTTP/HTTPS ссылка
    elif echo "$INPUT" | grep -q -E '^https?://'; then
        echo "Загрузка по веб-ссылке $INPUT..."
        RAW_CONTENT=$(curl -4 -sL --connect-timeout 15 "$INPUT")
    else
        RAW_CONTENT="$INPUT"
    fi

    # 4. Проверяем, сырой ли это INI-файл или Base64/vpn://
    if echo "$RAW_CONTENT" | grep -qi "\[Interface\]" && echo "$RAW_CONTENT" | grep -qi "\[Peer\]"; then
        echo "Использован готовый текст конфигурации."
        echo "$RAW_CONTENT" > "$TMP_DECODED"
    else
        # Очистка строки от пробелов, табуляций и переносов
        CLEAN_STR=$(echo "$RAW_CONTENT" | tr -d ' \t\r\n')

        # Удаление префиксов схем
        case "$CLEAN_STR" in
            vpn://*|awg://*|amnezia://*|wireguard://*)
                B64_PAYLOAD="${CLEAN_STR#*://}"
                ;;
            *)
                B64_PAYLOAD="$CLEAN_STR"
                ;;
        esac

        # 1. Нормализация URL-Safe Base64 в стандартный Base64:
        # заменяем '_' на '/' и '-' на '+'
        B64_PAYLOAD=$(echo "$B64_PAYLOAD" | tr '_-' '/+')

        # 2. Дополняем паддинг '=' до кратности 4, если генератор его опустил
        MOD=$((${#B64_PAYLOAD} % 4))
        if [ "$MOD" -eq 2 ]; then
            B64_PAYLOAD="${B64_PAYLOAD}=="
        elif [ "$MOD" -eq 3 ]; then
            B64_PAYLOAD="${B64_PAYLOAD}="
        fi

        # Декодирование Base64
        DECODED=$(echo "$B64_PAYLOAD" | base64 -d 2>/dev/null || true)

        if [ -n "$DECODED" ]; then
            echo "$DECODED" > "$TMP_DECODED"
        fi
    fi

	  # 5. Валидация структуры
    if [ ! -s "$TMP_DECODED" ] || ! grep -qi "\[Interface\]" "$TMP_DECODED"; then
        # Детектор сжатого JSON-контейнера Amnezia (zlib / qCompress)
        # Такие ссылки всегда начинаются с 'AA...' из-за 4-байтового заголовка длины
        if echo "$B64_PAYLOAD" | grep -qE '^AA' || echo "$RAW_CONTENT" | grep -qE '^(vpn|awg)://AA'; then
            echo ""
            echo -e "${RED}══════════════════════════════════════════════════════════════════════${NC}"
            echo -e "${RED}ОШИБКА: Обнаружен закрытый формат ссылки Amnezia VPN!${NC}"
            echo -e "${RED}══════════════════════════════════════════════════════════════════════${NC}"
            echo -e "Данная ссылка представляет собой сжатый Base64URL/zlib-архив"
            echo -e "с внутренней JSON-структурой клиента Amnezia."
            echo -e "Декодирование этого архива встроенными средствами BusyBox невозможно."
            echo ""
            echo -e "${YELLOW}Как получить рабочий файл:${NC}"
            echo -e " 1. Откройте приложение Amnezia VPN на ПК или смартфоне."
            echo -e " 2. Перейдите в 'Настройки' -> выберите сервер -> 'AmneziaWG'."
            echo -e " 3. Нажмите 'Поделиться' -> выберите ${GREEN}'Файл конфигурации'${NC} (.conf)"
            echo -e "    (для WireGuard / сторонних клиентов), а не 'Ссылка'."
            echo -e " 4. Сохраните файл на роутер и выполните импорт:"
            echo -e "    ${BLUE}kvas-awg add /opt/etc/awg/client.conf${NC}"
            echo -e "${RED}══════════════════════════════════════════════════════════════════════${NC}"
            echo ""
            rm -f "$TMP_DECODED"
            exit 1
        fi

        echo -e "${RED}Ошибка: Не удалось извлечь блок [Interface]. Проверьте правильность ссылки.${NC}"
        rm -f "$TMP_DECODED"
        exit 1
    fi

    if ! grep -qi "\[Peer\]" "$TMP_DECODED"; then
        echo -e "${RED}Ошибка: Блок [Peer] отсутствует или был обрезан терминалом!${NC}"
        echo -e "${YELLOW}Рекомендация: Запустите 'kvas-awg add' без аргументов и вставьте ссылку по запросу, либо передайте файл: 'kvas-awg add /path/to/file'.${NC}"
        rm -f "$TMP_DECODED"
        exit 1
    fi

    echo -e "${GREEN}Конфигурация AmneziaWG 3.1 успешно распознана!${NC}"

    mkdir -p "$FINAL_CONFIG_DIR"
    touch "$FINAL_CONFIG_PATH"
    chmod 600 "$FINAL_CONFIG_PATH"

    # 6. Удаляем существующие блоки [Socks5] / [Http], очищаем от CRLF (\r)
    tr -d '\r' < "$TMP_DECODED" | awk '
        BEGIN { skip=0 }
        tolower($0) ~ /^\[(socks5|http)\]/ { skip=1 }
        skip && /^\[/ && tolower($0) !~ /^\[(socks5|http)\]/ { skip=0 }
        !skip { print }
    ' > "$FINAL_CONFIG_PATH"

    rm -f "$TMP_DECODED"

    # 7. Дописываем секции встроенного прокси wireproxy
    cat << EOF >> "$FINAL_CONFIG_PATH"

[Socks5]
BindAddress = ${PROXY_LOCAL_IP}:${PROXY_LOCAL_PORT_SOCKS}
EOF

    chmod 600 "$FINAL_CONFIG_PATH"
    umask "$OLD_UMASK" 2>/dev/null || true
    echo -e "${GREEN}Рабочий файл конфигурации готов: $FINAL_CONFIG_PATH${NC}"

    # 8. Активация автозапуска службы
    ln -sf "$TEMPLATE_INIT" "$SYSTEM_INIT_PATH"
    chmod +x "$TEMPLATE_INIT" "$SYSTEM_INIT_PATH"

    _cfg_mode=$(vpn_current_mode)
    if [ "$_cfg_mode" = "0" ]; then
        echo "Перезапуск службы wireproxy-awg..."
        "$SYSTEM_INIT_PATH" restart
        vpn_wait_ready 15 >/dev/null 2>&1 || true
    else
        echo -e "${YELLOW}Режим совместимости NDMS активен (${_cfg_mode}:nwg${_cfg_mode}):${NC}"
        echo "Конфиг awg.conf обновлён, но xray не перезапускается. Изменения применятся при переключении на режим 0:wireproxy."
    fi

    # 9. Определение MTU для виртуального интерфейса KeeneticOS
    if [ "$_cfg_mode" != "0" ]; then
        TARGET_MTU=$(vpn_get_nwg_mtu "$_cfg_mode")
        if [ -n "$TARGET_MTU" ] && [ "$TARGET_MTU" -ge 576 ] 2>/dev/null && [ "$TARGET_MTU" -le 9000 ] 2>/dev/null; then
            echo -e "Определен MTU из nwg${_cfg_mode}: ${GREEN}${TARGET_MTU}${NC}"
        else
            TARGET_MTU="${DEFAULT_PROXY_MTU:-1376}"
        fi
    else
        PARSED_MTU=$(grep -Ei '^[[:space:]]*MTU[[:space:]]*=' "$FINAL_CONFIG_PATH" | head -n 1 | awk -F '=' '{print $2}' | tr -d ' \r\n\t')
        if [ -n "$PARSED_MTU" ] && [ "$PARSED_MTU" -ge 576 ] 2>/dev/null && [ "$PARSED_MTU" -le 9000 ] 2>/dev/null; then
            TARGET_MTU="$PARSED_MTU"
            echo -e "Определен MTU из конфигурации AWG: ${GREEN}${TARGET_MTU}${NC}"
        else
            TARGET_MTU="${DEFAULT_PROXY_MTU:-1376}"
            echo -e "MTU не указан в конфигурации AWG, используется значение по умолчанию: ${YELLOW}${TARGET_MTU}${NC}"
        fi
    fi

    # 10. Интеграция с KeeneticOS RCI API
    IFACE_INFO=$(curl -4 -s "http://127.0.0.1:79/rci/show/interface/${KEENETIC_PROXY_NAME}" 2>/dev/null)
    if echo "$IFACE_INFO" | grep -q "\"id\": \"${KEENETIC_PROXY_NAME}\""; then
        echo -e "${GREEN}Интерфейс '${KEENETIC_PROXY_DESC}' (${KEENETIC_PROXY_NAME}) уже существует в KeeneticOS (маршруты сохранены).${NC}"
        echo "Синхронизация MTU (${TARGET_MTU}) и включение интерфейса ${KEENETIC_PROXY_NAME}..."
        curl -4 -s -d '[{"interface": {"name": "'${KEENETIC_PROXY_NAME}'", "ip": {"mtu": '${TARGET_MTU}'}, "up": true}}, {"system": {"configuration": {"save": true}}}]' "http://127.0.0.1:79/rci/" > /dev/null 2>&1
    else
        echo "Интеграция с KeeneticOS API (регистрация интерфейса с MTU ${TARGET_MTU})..."
        API_DATA='[{
            "interface": {
                "name": "'${KEENETIC_PROXY_NAME}'",
                "description": "'${KEENETIC_PROXY_DESC}'",
                "ip": { "mtu": '${TARGET_MTU}' },
                "proxy": {
                    "protocol": { "proto": "'${PROXY_PROTO}'" },
                    "upstream": { "host": "'${PROXY_LOCAL_IP}'", "port": "'${PROXY_LOCAL_PORT_SOCKS}'" },
                    "socks5-udp": true
                }
            },
            "system": { "configuration": { "save": true } }
        }]'

        curl -4 -s -d "${API_DATA}" "http://127.0.0.1:79/rci/" > /dev/null 2>&1
        curl -4 -s -d '[{"interface": {"name": "'${KEENETIC_PROXY_NAME}'", "ip": {"mtu": '${TARGET_MTU}'}, "up": true}}, {"system": {"configuration": {"save": true}}}]' "http://127.0.0.1:79/rci/" > /dev/null 2>&1

        echo -e "${GREEN}Интерфейс '${KEENETIC_PROXY_DESC}' (${KEENETIC_PROXY_NAME}) успешно зарегистрирован в KeeneticOS (MTU: ${TARGET_MTU})!${NC}"
        echo -e "${YELLOW}Чтобы переключить маршруты Kvas на этот туннель, выполните:${NC}"
        echo -e "  ${BLUE}kvas vpn set${NC}"
        echo ""
    fi

    # Применение MTU интерфейса и TCPMSS clamp (с самовосстановлением хука)
    MTU_HOOK="/opt/apps/kvas-awg/etc/ndm/ifstatechanged.d/010-awg-mtu.sh"
    SYSTEM_HOOK="/opt/etc/ndm/ifstatechanged.d/010-awg-mtu.sh"
    if [ -f "$MTU_HOOK" ]; then
        chmod +x "$MTU_HOOK" 2>/dev/null || true
        if [ ! -L "$SYSTEM_HOOK" ] && [ ! -f "$SYSTEM_HOOK" ]; then
            mkdir -p /opt/etc/ndm/ifstatechanged.d 2>/dev/null || true
            ln -sf "$MTU_HOOK" "$SYSTEM_HOOK" 2>/dev/null || true
        fi
        "$MTU_HOOK" >/dev/null 2>&1 &
    fi

    run_test
}

uninstall_packet() {
    echo "Деактивация и остановка служб..."
    [ -f "$SYSTEM_INIT_PATH" ] && "$SYSTEM_INIT_PATH" stop

    echo "Удаление прокси-интерфейса из KeeneticOS..."
    curl -4 -s -d '[{"interface": { "name": "'${KEENETIC_PROXY_NAME}'","no": true },"system": {"configuration": {"save": true}}}]' "http://127.0.0.1:79/rci/" > /dev/null 2>&1

    echo "Удаление симлинков и файлов пакета..."
    rm -f /opt/bin/kvas-awg /opt/bin/wireproxy /opt/etc/ndm/ifstatechanged.d/010-awg-mtu.sh "$SYSTEM_INIT_PATH" "$PIDFILE" "$LOGFILE"
    rm -f "$PROXY_CONF" "$LEGACY_PROXY_CONF" "$XRAY_PIDFILE" "$XRAY_LOGFILE"
    rm -rf "$FINAL_CONFIG_DIR" "$APP_BASE"
    echo -e "${GREEN}Пакет kvas-awg успешно и полностью удален.${NC}"
}

update_packet() {
    TARGET=""
    FORCE=0

    # Проверка аргументов и флагов принудительного обновления (--force / -f)
    for arg in "$@"; do
        case "$arg" in
            -f|--force) FORCE=1 ;;
            *) [ -z "$TARGET" ] && [ -n "$arg" ] && TARGET="$arg" ;;
        esac
    done

    # Если запрошено обновление бинарника wireproxy
    if [ "$TARGET" = "wireproxy" ] || [ "$TARGET" = "bin" ]; then
        install_wireproxy
        return $?
    fi

    echo "=== Обновление пакета kvas-awg ==="

    # Проверка актуальности версии перед обновлением
    if [ "$FORCE" -eq 0 ]; then
        if [ -z "$TARGET" ] || [ "$TARGET" = "latest" ]; then
            echo "Проверка наличия обновлений на GitHub..."
            LATEST_TAG=$(curl -4 -sI --connect-timeout 10 "https://github.com/${REPO}/releases/latest" 2>/dev/null | \
                        tr -d '\r' | sed -n -E 's/^[Ll]ocation:.*\/tag\/([^[:space:]]+).*/\1/p' | head -n 1)

            if [ -z "$LATEST_TAG" ]; then
                LATEST_TAG=$(curl -4 -sL --connect-timeout 10 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null | \
                            grep -oE '"tag_name": *"[^"]+"' | head -n 1 | cut -d'"' -f4)
            fi

            CURRENT_CLEAN="${APP_VER#v}"
            LATEST_CLEAN="${LATEST_TAG#v}"

            if [ -n "$LATEST_CLEAN" ] && [ "$CURRENT_CLEAN" = "$LATEST_CLEAN" ]; then
                echo -e "${GREEN}У вас уже установлена актуальная версия: ${APP_VER} (latest).${NC}"
                echo "Обновление не требуется."
                echo -e "Для принудительной переустановки выполните: ${BLUE}kvas-awg update --force${NC}"
                return 0
            fi

            if [ -n "$LATEST_TAG" ]; then
                echo -e "Доступно обновление: ${YELLOW}${APP_VER}${NC} -> ${GREEN}${LATEST_TAG}${NC}"
            fi
        elif [ "${APP_VER#v}" = "${TARGET#v}" ]; then
            echo -e "${GREEN}Версия ${APP_VER} уже установлена.${NC}"
            echo -e "Для принудительной переустановки выполните: ${BLUE}kvas-awg update ${TARGET} --force${NC}"
            return 0
        fi
    fi

    REF="${TARGET:-main}"
    [ "$REF" = "latest" ] && REF="main"

    INSTALL_URL="https://raw.githubusercontent.com/${REPO}/${REF}/install.sh"
    API_URL="https://api.github.com/repos/${REPO}/contents/install.sh?ref=${REF}"
    TMP_INSTALLER="/tmp/kvas_install_$$.sh"

    echo "Загрузка актуального скрипта установки с GitHub (${REF})..."
    DOWNLOADED=0

    # 1. Прямая загрузка через IPv4 (для целевой ветки/релиза)
    if curl -4 -sL -f --connect-timeout 10 -o "$TMP_INSTALLER" "$INSTALL_URL" 2>/dev/null; then
        DOWNLOADED=1
    # 2. Резервный источник через GitHub API (raw-заголовок)
    elif curl -4 -sL -f --connect-timeout 10 -H "Accept: application/vnd.github.raw" -o "$TMP_INSTALLER" "$API_URL" 2>/dev/null; then
        DOWNLOADED=1
    # 3. Fallback на ветку main (если запрошенный тег/ветка не содержит отдельный install.sh)
    elif [ "$REF" != "main" ] && curl -4 -sL -f --connect-timeout 10 -o "$TMP_INSTALLER" "https://raw.githubusercontent.com/${REPO}/main/install.sh" 2>/dev/null; then
        DOWNLOADED=1
    # 4. Резерв через локальный туннель wireproxy (если служба активна)
    elif [ -n "${PROXY_LOCAL_PORT_SOCKS}" ] && curl -sL -f --connect-timeout 10 -x "socks5h://${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS}" -o "$TMP_INSTALLER" "$INSTALL_URL" 2>/dev/null; then
        DOWNLOADED=1
    fi

    if [ "$DOWNLOADED" -eq 0 ] || [ ! -s "$TMP_INSTALLER" ]; then
        echo -e "${RED}Ошибка: Не удалось скачать скрипт установки с ${INSTALL_URL}${NC}"
        echo "Проверьте доступность интернета."
        rm -f "$TMP_INSTALLER"
        return 1
    fi

    chmod +x "$TMP_INSTALLER"

    INSTALL_TARGET="${TARGET:-${LATEST_TAG:-latest}}"
    ARGS="$INSTALL_TARGET"
    [ "$FORCE" -eq 1 ] && ARGS="$ARGS --force"

    # shellcheck disable=SC2086
    FORCE="$FORCE" sh "$TMP_INSTALLER" $ARGS
    RET=$?

    rm -f "$TMP_INSTALLER"
    return "$RET"
}

show_version() {
    echo "kvas-awg version ${APP_VER}"
    if [ -f "$BIN_PATH" ]; then
        BIN_VER=$($BIN_PATH -v 2>/dev/null | head -n 1)
        [ -n "$BIN_VER" ] && echo "$BIN_VER"
    fi
}

show_log() {
    _mode=$(vpn_current_mode)
    if [ "$_mode" = "0" ]; then
        _log="$LOGFILE"
    else
        _log="$XRAY_LOGFILE"
    fi
    if [ -f "$_log" ]; then
        echo "=== Журнал $_log (последние 40 строк) ==="
        tail -n 40 "$_log"
    else
        echo "Журнал $_log пуст или не создан."
    fi
}

case "$1" in
    -v|--version|-V|version) show_version ;;
    update|upgrade) shift; update_packet "$@" ;;
    install)       install_wireproxy ;;
    uninstall)     uninstall_packet ;;
    add)           add_config "$2" ;;
    mode|profile)  manage_mode "$2" ;;
    vpn)           manage_vpn "$2" "$3" ;;
    test)          run_test ;;
    log)           show_log ;;
    start|restart)
        if [ -f "$SYSTEM_INIT_PATH" ]; then
            "$SYSTEM_INIT_PATH" "$1"
            vpn_wait_ready 15 >/dev/null 2>&1 || true
            run_test
        else
            echo -e "${RED}Ошибка: Служба не инициализирована. Сначала выполните: kvas-awg add \"vpn://...\"${NC}"
        fi
        ;;
    stop)
        if [ -f "$SYSTEM_INIT_PATH" ]; then
            "$SYSTEM_INIT_PATH" "stop"
        else
            echo -e "${RED}Ошибка: Служба не инициализирована.${NC}"
        fi
        ;;
    *)
        show_status
        ;;
esac
