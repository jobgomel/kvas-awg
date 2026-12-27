#!/bin/sh

# shellcheck source=/dev/null
if [ -f /opt/apps/kvas-awg/etc/conf/env.sh ]; then
    . /opt/apps/kvas-awg/etc/conf/env.sh
elif [ -f "$(dirname "$0")/../conf/env.sh" ]; then
    . "$(dirname "$0")/../conf/env.sh"
fi
if [ -f /opt/apps/kvas-awg/bin/vpn_lib.sh ]; then
    . /opt/apps/kvas-awg/bin/vpn_lib.sh
elif [ -f "$(dirname "$0")/../bin/vpn_lib.sh" ]; then
    . "$(dirname "$0")/../bin/vpn_lib.sh"
fi

MODE=$(vpn_current_mode 2>/dev/null || echo 0)
PIDFILE="/var/run/wireproxy.pid"
LOGFILE="/var/log/wireproxy.log"
PROC_LABEL="wireproxy"
if [ "$MODE" != "0" ]; then
    PIDFILE="${XRAY_PIDFILE:-/var/run/kvas-awg-xray.pid}"
    LOGFILE="${XRAY_LOGFILE:-/tmp/kvas-awg-xray.log}"
    PROC_LABEL="xray (nwg${MODE})"
fi
ACTIVE_FLAG="/var/run/wireproxy.active"
INIT_SCRIPT="/opt/etc/init.d/S99awg"
TEST_SCRIPT="/opt/apps/kvas-awg/etc/ndm/test_connection.sh"
[ ! -f "$TEST_SCRIPT" ] && [ -f "$(dirname "$0")/test_connection.sh" ] && TEST_SCRIPT="$(dirname "$0")/test_connection.sh"
INTERVAL="${WATCHDOG_INTERVAL:-30}"
MAX_LOG_SIZE="${MAX_LOG_SIZE:-262144}"

log_msg() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [watchdog] $1" >> "$LOGFILE"
}

rotate_log() {
    if [ -f "$LOGFILE" ]; then
        _size=$(wc -c < "$LOGFILE" 2>/dev/null || echo 0)
        if [ "$_size" -gt "$MAX_LOG_SIZE" ]; then
            tail -c "$MAX_LOG_SIZE" "$LOGFILE" > "${LOGFILE}.tmp" 2>/dev/null && \
            cat "${LOGFILE}.tmp" > "$LOGFILE" 2>/dev/null && \
            rm -f "${LOGFILE}.tmp"
        fi
    fi
}

check_internet() {
    ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 77.88.8.8 >/dev/null 2>&1
}

check_proxy() {
    curl -4 -f -s -I -m 5 --connect-timeout 4 -x "socks5h://${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}" "http://cp.cloudflare.com/generate_204" >/dev/null 2>&1 || \
    curl -4 -f -s -I -m 5 --connect-timeout 4 -x "socks5h://${PROXY_LOCAL_IP:-127.0.0.1}:${PROXY_LOCAL_PORT_SOCKS:-10818}" "http://connectivitycheck.gstatic.com/generate_204" >/dev/null 2>&1
}

log_msg "Служба мониторинга туннеля запущена (${PROC_LABEL})."

while [ -f "$ACTIVE_FLAG" ]; do
    sleep "$INTERVAL"

    [ ! -f "$ACTIVE_FLAG" ] && break

    rotate_log

    # 1. Проверка аварийного падения процесса
    NEED_RESTART=0
    if [ ! -f "$PIDFILE" ]; then
        NEED_RESTART=1
    elif ! kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
        NEED_RESTART=1
    fi

    if [ "$NEED_RESTART" -eq 1 ]; then
        log_msg "Процесс ${PROC_LABEL} упал. Перезапуск..."
        "$INIT_SCRIPT" restart
        continue
    fi

    # Синхронизация MTU Proxy42 с выбранным nwgN
    if [ "$MODE" != "0" ]; then
        vpn_sync_proxy42_mtu >/dev/null 2>&1 || true
    fi

    # 2. Если у роутера нет физического интернета (WAN упал), туннель не трогаем
    if ! check_internet; then
        continue
    fi

    # 3. Проверка доступности прокси-канала с защитой от единичной потери пакетов
    if ! check_proxy; then
        sleep 4
        if [ -f "$ACTIVE_FLAG" ]; then
            if ! check_proxy; then
                log_msg "Туннель AmneziaWG (${PROC_LABEL}) завис или разорван. Перезапуск службы..."
                "$INIT_SCRIPT" restart
                sleep 5
            fi
        fi
    fi
done

log_msg "Служба мониторинга туннеля остановлена."
