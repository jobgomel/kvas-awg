#!/bin/sh
# Локальные статические тесты режима совместимости NDMS (vpn_lib.sh)
set -e

PASSED=0
FAILED=0

assert_eq() {
    expected="$1"
    actual="$2"
    test_name="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  [PASS] $test_name"
        PASSED=$((PASSED + 1))
    else
        echo "  [FAIL] $test_name"
        echo "    Expected: '$expected'"
        echo "    Actual:   '$actual'"
        FAILED=$((FAILED + 1))
    fi
}

assert_contains() {
    haystack="$1"
    needle="$2"
    test_name="$3"
    if printf '%s' "$haystack" | grep -F -q -- "$needle"; then
        echo "  [PASS] $test_name"
        PASSED=$((PASSED + 1))
    else
        echo "  [FAIL] $test_name"
        echo "    Pattern not found: '$needle'"
        FAILED=$((FAILED + 1))
    fi
}

assert_true() {
    if eval "$1" >/dev/null 2>&1; then
        echo "  [PASS] $2"
        PASSED=$((PASSED + 1))
    else
        echo "  [FAIL] $2"
        FAILED=$((FAILED + 1))
    fi
}

assert_false() {
    if ! eval "$1" >/dev/null 2>&1; then
        echo "  [PASS] $2"
        PASSED=$((PASSED + 1))
    else
        echo "  [FAIL] $2"
        FAILED=$((FAILED + 1))
    fi
}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIXTURE="$ROOT/tests/fixtures_rci.json"
TMP_DIR=$(mktemp -d /tmp/kvas-awg-vpn-tests.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

export INPACE_EQUALS="$TMP_DIR/inface_equals"
export KVAS_SYSFS_NET="$TMP_DIR/sysfs"
export AWG_CONF="$TMP_DIR/awg.conf"
export XRAY_CONF="$TMP_DIR/proxy.json"
export XRAY_LOGFILE="$TMP_DIR/xray.log"
export KVAS_RCI_URL="http://127.0.0.1:1/rci"
export XRAY_LISTEN_IP="127.0.0.1"
export PROXY_LOCAL_PORT_SOCKS="10818"
export VPN_MODE="0"

# shellcheck source=/dev/null
. "$ROOT/src/bin/vpn_lib.sh"

echo "=== Running kvas-awg VPN test suite ==="
echo "Test Group 1: RCI JSON parser"

SCAN=$(KVAS_AWG_RCI_JSON_FILE="$FIXTURE" vpn_scan_interfaces)
assert_eq "4" "$(printf '%s\n' "$SCAN" | wc -l | tr -d ' ')" "Parsed 4 WireGuard interfaces"
assert_contains "$SCAN" "1|nwg1|tester|10.8.1.8|up|1394|0|ihc-us (online)|255.255.255.255" "Wireguard1 parsed with online peer"
assert_contains "$SCAN" "2|nwg2|Wireguard VPN Server|172.16.6.1|up|1324|1|skipper (offline)|255.255.255.0" "Server-owned interface marked"
assert_contains "$SCAN" "4|nwg4|Tunnel LAN|172.16.82.1|up|1324|0|Keenetic (online), Laptop (offline)|255.255.255.0" "Multiple peers parsed"
assert_contains "$SCAN" "0|nwg0|awg-nl||down|1324|0|netcraze (offline)|" "Down interface parsed"

echo "Test Group 2: sysfs and inface_equals overlay"

mkdir -p "$KVAS_SYSFS_NET/nwg1"
printf '10.9.9.9\n' > "$KVAS_SYSFS_NET/nwg1/address"
printf '1400\n' > "$KVAS_SYSFS_NET/nwg1/mtu"
printf 'up\n' > "$KVAS_SYSFS_NET/nwg1/operstate"
cat > "$INPACE_EQUALS" << 'EOF'
Wireguard1|nwg1|tester
Wireguard2|nwg2|Wireguard VPN Server
EOF

SCAN2=$(KVAS_AWG_RCI_JSON_FILE="$FIXTURE" vpn_scan_interfaces)
assert_contains "$SCAN2" "1|nwg1|tester|10.9.9.9|up|1400|0|ihc-us (online)|255.255.255.255" "sysfs overrides IP and MTU"
assert_eq "1400" "$(vpn_get_nwg_mtu 1)" "vpn_get_nwg_mtu reads sysfs MTU"

echo "Test Group 3: fallback scan without RCI"

: > "$TMP_DIR/empty_rci.json"
mkdir -p "$KVAS_SYSFS_NET/nwg2"
printf '172.16.6.1\n' > "$KVAS_SYSFS_NET/nwg2/address"
printf '1324\n' > "$KVAS_SYSFS_NET/nwg2/mtu"
printf 'up\n' > "$KVAS_SYSFS_NET/nwg2/operstate"
SCAN_FB=$(KVAS_AWG_RCI_JSON_FILE="$TMP_DIR/empty_rci.json" vpn_scan_interfaces)
assert_contains "$SCAN_FB" "1|nwg1|tester|10.9.9.9|up|1400|0||" "Fallback reads inface_equals and sysfs"
assert_contains "$SCAN_FB" "2|nwg2|Wireguard VPN Server|172.16.6.1|up|1324|0||" "Fallback marks server unknown"

echo "Test Group 4: xray config generation"

assert_true "KVAS_AWG_RCI_JSON_FILE='$FIXTURE' vpn_generate_xray_config 1 '$TMP_DIR/proxy.json'" "Generate config for Wireguard1"
CONF_CONTENT=$(cat "$TMP_DIR/proxy.json")
assert_contains "$CONF_CONTENT" '"listen": "127.0.0.1"' "Default listen IP"
assert_contains "$CONF_CONTENT" '"port": 10818' "Socks port from env"
assert_contains "$CONF_CONTENT" '"sendThrough": "10.9.9.9"' "sendThrough from selected interface"
assert_contains "$CONF_CONTENT" '"tag": "awg-proxy-in"' "Inbound tag present"
assert_contains "$CONF_CONTENT" '"tag": "awg-out"' "Outbound tag present"
assert_contains "$CONF_CONTENT" '"error": "'"$TMP_DIR"'/xray.log"' "Log path present"

assert_true "KVAS_AWG_RCI_JSON_FILE='$FIXTURE' XRAY_LISTEN_IP='0.0.0.0' vpn_generate_xray_config 1 '$TMP_DIR/proxy_lan.conf'" "Generate LAN config"
assert_contains "$(cat "$TMP_DIR/proxy_lan.conf")" '"listen": "0.0.0.0"' "LAN listen IP configurable"

assert_false "KVAS_AWG_RCI_JSON_FILE='$FIXTURE' vpn_generate_xray_config 2 '$TMP_DIR/proxy_bad.conf'" "Server interface rejected"
assert_false "KVAS_AWG_RCI_JSON_FILE='$FIXTURE' vpn_generate_xray_config 99 '$TMP_DIR/proxy_bad.conf'" "Missing interface rejected"
assert_eq "0" "$(KVAS_AWG_RCI_JSON_FILE='$FIXTURE' vpn_current_mode 2>/dev/null; true)" "current_mode helper does not crash"

# Проверка режима и MTU
VPN_MODE="1"
assert_eq "1" "$(vpn_current_mode)" "VPN_MODE=1 returned"
assert_eq "1400" "$(vpn_get_nwg_mtu 1)" "MTU for mode 1 taken from nwg1"
VPN_MODE="bad"
assert_eq "0" "$(vpn_current_mode)" "Invalid VPN_MODE falls back to 0"
VPN_MODE="1"

echo "Test Group 5: awg.conf MTU and log rotation"

cat > "$AWG_CONF" << 'EOF'
[Interface]
MTU = 1376
EOF
assert_eq "1376" "$(vpn_awg_conf_mtu "$AWG_CONF")" "MTU parsed from awg.conf"

printf '%s\n' "line1" "line2" "line3" "line4" "line5" > "$TMP_DIR/rotate.log"
_i=0
while [ "$_i" -lt 50 ]; do
    printf 'padding padding padding padding padding padding\n' >> "$TMP_DIR/rotate.log"
    _i=$((_i + 1))
done
_before=$(wc -c < "$TMP_DIR/rotate.log" | tr -d ' ')
vpn_rotate_log "$TMP_DIR/rotate.log" 300
_after=$(wc -c < "$TMP_DIR/rotate.log" | tr -d ' ')
assert_true "[ '$_after' -lt '$_before' ]" "Log rotation reduces size"
assert_true "[ '$_after' -le 300 ]" "Rotated log bounded by MAX_LOG_SIZE"

echo ""
echo "=== Test Summary ==="
echo "Passed: $PASSED"
echo "Failed: $FAILED"

if [ "$FAILED" -eq 0 ]; then
    echo "ALL TESTS PASSED!"
    exit 0
else
    echo "SOME TESTS FAILED!"
    exit 1
fi
