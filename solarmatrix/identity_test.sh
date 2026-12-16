#!/bin/bash
# Tests for files/etc/init.d/solarmatrix-identity. Each case builds a sandbox
# with argv-capturing wrappers for every external command the script may run,
# a fake logger and jsonfilter, and a fake factory-secrets image, then runs the
# script's `start` through a minimal stand-in for /etc/rc.common.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/testlib.sh"
SCRIPT="$HERE/files/etc/init.d/solarmatrix-identity"
CONTROLLER_SCRIPT="$HERE/files/etc/init.d/solarmatrix"
LIBDIR="$HERE/files/lib/solarmatrix"

SERIAL='0b6f3c2e-6a51-4d0e-9c1a-2f4b8e7d9a10'
PAYLOAD='{"v":1,"serial":"'"$SERIAL"'","chip_id":"00112233445566778899aabbccddeeff","ssh_keys":["ssh-ed25519 AAAA unit-a"],"wifi":{"ssid":"SolarMatrix-1","key":"s3cret-wifi"},"nvme_key":"'"$(printf 'cd%.0s' $(seq 32))"'"}'

make_sandbox() {
    local t="$1" cmd real
    mkdir -p "$t/bin" "$t/run"
    : > "$t/logger.log"; : > "$t/argv.log"; : > "$t/mv-mode.log"
    make_empty_secrets "$t/secrets"

    # Every external command logs its argv first, so a test can prove no
    # secret was ever visible in ps. mv also records the mode of the file it
    # renames, at the moment of the rename.
    for cmd in sed tr wc head tail cut sha256sum cat rm mkdir chmod chown printf echo ls awk dirname; do
        real="$(command -v "$cmd")" || continue
        printf '#!/bin/sh\nprintf "%%s %%s\\n" "%s" "$*" >> "$ARGV_LOG"\nexec "%s" "$@"\n' "$cmd" "$real" > "$t/bin/$cmd"
    done
    real="$(command -v mv)"
    cat > "$t/bin/mv" <<MV
#!/bin/sh
printf 'mv %s\n' "\$*" >> "\$ARGV_LOG"
for a; do [ -f "\$a" ] && { ls -l "\$a" | cut -c1-10 >> "\$MV_MODE_LOG"; break; }; done
exec "$real" "\$@"
MV
    printf '#!/bin/sh\nprintf "logger %%s\\n" "$*" >> "$ARGV_LOG"\nprintf "%%s\\n" "$*" >> "$LOGGER_LOG"\n' > "$t/bin/logger"

    install_fake_jsonfilter "$t/bin"
    mv "$t/bin/jsonfilter" "$t/bin/jsonfilter.real"
    # Real jsonfilter reads stdin when given neither -s nor -i, prints
    # booleans as true/false and prints a value's type for -t; the shared
    # fake does neither of the last two, so they are handled here.
    cat > "$t/bin/jsonfilter" <<'JF'
#!/bin/sh
printf 'jsonfilter %s\n' "$*" >> "$ARGV_LOG"
real="$(dirname "$0")/jsonfilter.real"
case " $* " in *" -s "*|*" -i "*) exec "$real" "$@" ;; esac
exec python3 - "$real" "$(cat)" "$@" <<'PY'
import json, subprocess, sys
real, src, args = sys.argv[1], sys.argv[2], sys.argv[3:]
mode, expr = args[0], args[1]
try:
    node = json.loads(src)
    for part in [p for p in expr[2:].split('.') if p]:
        node = node[part]
except Exception:
    sys.exit(1)
if node is None:
    sys.exit(1)
if mode == '-t':
    names = {bool: 'boolean', int: 'int', float: 'double', str: 'string', list: 'array', dict: 'object'}
    print(names[type(node)])
elif isinstance(node, bool):
    print('true' if node else 'false')
else:
    sys.exit(subprocess.run([real, '-s', src, '-e', expr]).returncode)
PY
JF
    # The OpenWrt rc.common, reduced to what a procd one-shot script uses.
    cat > "$t/rc.common" <<'RC'
. "$1"
start() { start_service; }
shift
"$@"
RC
    chmod 755 "$t"/bin/*
}

# run_start DIR [COMMAND-PREFIX...]: runs the script's `start`; output goes to
# DIR/out. The directory owner it demands is the test's own uid, not root.
run_start() {
    local t="$1"; shift
    ( umask 022
    env PATH="$t/bin:$PATH" LOGGER_LOG="$t/logger.log" ARGV_LOG="$t/argv.log" \
        MV_MODE_LOG="$t/mv-mode.log" SOLARMATRIX_LIB="$LIBDIR" \
        SOLARMATRIX_SECRETS_DEV="$t/secrets" \
        SOLARMATRIX_IDENTITY="$t/run/solarmatrix/identity.json" \
        SOLARMATRIX_IDENTITY_UID="$(id -u)" \
        "$@" sh "$t/rc.common" "$SCRIPT" start ) > "$t/out" 2>&1
}

identity() { cat "$1/run/solarmatrix/identity.json" 2>/dev/null; }

# canonical JSON: sorted keys, so field order and spacing do not matter.
canon() { python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))' 2>/dev/null; }

file_mode() { ls -l "$1" 2>/dev/null | cut -c1-10; }

old_identity() {
    mkdir -p "$1/run/solarmatrix"
    printf '{"serial":"OLD","lan_wifi":{"ssid":"old","key":"old-key"},"dev":false}' > "$1/run/solarmatrix/identity.json"
}

# --- Case 1: valid secrets: exactly the three fields, mode 0600 ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
RC=0; run_start "$T" || RC=$?
assert_eq 0 "$RC" "case 1: exits 0"
assert_eq '-rw-------' "$(file_mode "$T/run/solarmatrix/identity.json")" "case 1: mode 0600"
assert_eq '{"dev": false, "lan_wifi": {"key": "s3cret-wifi", "ssid": "SolarMatrix-1"}, "serial": "'"$SERIAL"'"}' \
    "$(identity "$T" | canon)" "case 1: exactly serial, lan_wifi, dev"
rm -rf "$T"

# --- Case 2: dev follows the payload's boolean ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"k3y-k3y-k3y"},"dev":true}'
run_start "$T" || true
assert_eq 'True' "$(identity "$T" | python3 -c 'import json,sys; print(json.load(sys.stdin)["dev"])' 2>/dev/null)" "case 2: dev true"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"k3y-k3y-k3y"},"dev":false}'
run_start "$T" || true
assert_eq 'False' "$(identity "$T" | python3 -c 'import json,sys; print(json.load(sys.stdin)["dev"])' 2>/dev/null)" "case 2: dev false"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"k3y-k3y-k3y"},"dev":"true"}'
run_start "$T" || true
assert_eq 'False' "$(identity "$T" | python3 -c 'import json,sys; print(json.load(sys.stdin)["dev"])' 2>/dev/null)" "case 2: string \"true\" is not dev"
rm -rf "$T"

# --- Case 3: empty secrets: no file, an old one removed ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; old_identity "$T"
RC=0; run_start "$T" || RC=$?
assert_eq 0 "$RC" "case 3: exits 0"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 3: no identity file"
assert_not_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 3: empty is not critical"
rm -rf "$T"

# --- Case 4: corrupt secrets: no file, an old one removed, daemon.crit ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"; old_identity "$T"
printf 'X' | dd of="$T/secrets" bs=1 seek=100 conv=notrunc 2>/dev/null
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 4: exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 4: no identity file"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 4: logged at daemon.crit"
rm -rf "$T"
T=$(mktemp -d); make_sandbox "$T"; old_identity "$T"; rm -f "$T/secrets"
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 4: missing partition exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 4: missing partition leaves no file"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 4: missing partition logged at daemon.crit"
rm -rf "$T"

# --- Case 5: a valid image without the fields is treated as corrupt ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; old_identity "$T"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"N"}}'
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 5: exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 5: no identity file"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 5: logged at daemon.crit"
make_secrets "$T/secrets" 'not json at all'
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 5: unparsable payload exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 5: unparsable payload leaves no file"
rm -rf "$T"

# --- Case 6: the WiFi key never in argv, the log or the output ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
run_start "$T" || true
assert_contains 's3cret-wifi' "$(identity "$T")" "case 6: key written"
assert_contains 'jsonfilter' "$(cat "$T/argv.log")" "case 6: argv was captured"
assert_not_contains 's3cret-wifi' "$(cat "$T/argv.log")" "case 6: key never in argv"
assert_not_contains 's3cret-wifi' "$(cat "$T/logger.log")" "case 6: key never logged"
assert_not_contains 's3cret-wifi' "$(cat "$T/out")" "case 6: key never printed"
rm -rf "$T"

# --- Case 7: written through a 0600 temp file and renamed ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
mkdir -p "$T/run/solarmatrix"
# A stale world-readable temp file must not lend the new one its mode.
printf 'stale' > "$T/run/solarmatrix/identity.json.new"; chmod 644 "$T/run/solarmatrix/identity.json.new"
run_start "$T" || true
assert_eq '-rw-------' "$(cat "$T/mv-mode.log")" "case 7: renamed from a 0600 temp file"
assert_contains 'identity.json.new' "$(grep '^mv ' "$T/argv.log")" "case 7: temp file renamed into place"
assert_eq 'identity.json' "$(ls -A "$T/run/solarmatrix")" "case 7: no temp file left behind"
rm -rf "$T"

# --- Case 8: starts before the controller ---
CASES=$((CASES + 1))
OWN="$(sed -n 's/^START=//p' "$SCRIPT" 2>/dev/null)"
CTRL="$(sed -n 's/^START=//p' "$CONTROLLER_SCRIPT")"
if [ -n "$OWN" ] && [ -n "$CTRL" ] && [ "$OWN" -lt "$CTRL" ]; then :; else
    echo "FAIL: case 8: START ($OWN) not lower than solarmatrix's ($CTRL)"; FAIL=$((FAIL + 1)); fi
assert_contains 'USE_PROCD=1' "$(cat "$SCRIPT" 2>/dev/null)" "case 8: procd init script"
assert_eq '#!/bin/sh /etc/rc.common' "$(head -n 1 "$SCRIPT" 2>/dev/null)" "case 8: rc.common shebang"

# --- Case 9: quotes and backslashes stay JSON-safe and exact ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"
make_secrets "$T/secrets" '{"v":1,"serial":"S\\1","wifi":{"ssid":"Jo\"s \\Solar","key":"a\"b\\c'"'"'d-key"}}'
RC=0; run_start "$T" || RC=$?
assert_eq 0 "$RC" "case 9: exits 0"
assert_eq '{"dev": false, "lan_wifi": {"key": "a\"b\\c'"'"'d-key", "ssid": "Jo\"s \\Solar"}, "serial": "S\\1"}' \
    "$(identity "$T" | canon)" "case 9: valid JSON with the exact values"
rm -rf "$T"

# --- Case 10: control bytes, which would need JSON escapes, are refused ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; old_identity "$T"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"a\tb","key":"k3y-k3y-k3y"}}'
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 10: exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 10: no identity file"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 10: logged at daemon.crit"
rm -rf "$T"

# refused_payload NAME JSON: a valid image with this payload leaves no file
# (an old one removed), exits non-zero and logs daemon.crit.
refused_payload() {
    local name="$1" t
    t=$(mktemp -d); make_sandbox "$t"; old_identity "$t"; make_secrets "$t/secrets" "$2"
    RC=0; run_start "$t" || RC=$?
    assert_nonzero "$RC" "$name: exits non-zero"
    assert_eq '' "$(ls -A "$t/run/solarmatrix" 2>/dev/null)" "$name: no identity file"
    assert_contains 'daemon.crit' "$(cat "$t/logger.log")" "$name: logged at daemon.crit"
    rm -rf "$t"
}

# --- Case 11: a trailing newline is refused, never stripped ---
CASES=$((CASES + 1))
refused_payload 'case 11: key ending in \n' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"k3y-k3y-k3y\n"}}'
refused_payload 'case 11: ssid ending in \n' '{"v":1,"serial":"S","wifi":{"ssid":"N\n","key":"k3y-k3y-k3y"}}'
refused_payload 'case 11: serial ending in \n' '{"v":1,"serial":"S\n","wifi":{"ssid":"N","key":"k3y-k3y-k3y"}}'

# --- Case 12: only JSON strings are accepted ---
CASES=$((CASES + 1))
refused_payload 'case 12: serial as a number' '{"v":1,"serial":12345,"wifi":{"ssid":"N","key":"k3y-k3y-k3y"}}'
refused_payload 'case 12: key as an array' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":["k3y-k3y-k3y"]}}'
refused_payload 'case 12: key as an object' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":{"k":"k3y-k3y-k3y"}}}'
refused_payload 'case 12: ssid as a boolean' '{"v":1,"serial":"S","wifi":{"ssid":true,"key":"k3y-k3y-k3y"}}'

# --- Case 13: empty strings are refused ---
CASES=$((CASES + 1))
refused_payload 'case 13: empty serial' '{"v":1,"serial":"","wifi":{"ssid":"N","key":"k3y-k3y-k3y"}}'
refused_payload 'case 13: empty ssid' '{"v":1,"serial":"S","wifi":{"ssid":"","key":"k3y-k3y-k3y"}}'
refused_payload 'case 13: empty key' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":""}}'

# --- Case 14: SSID and key lengths follow the hardening's rules ---
CASES=$((CASES + 1))
SSID33="$(printf 'a%.0s' $(seq 33))"
refused_payload 'case 14: ssid of 33 bytes' '{"v":1,"serial":"S","wifi":{"ssid":"'"$SSID33"'","key":"k3y-k3y-k3y"}}'
refused_payload 'case 14: key of 7 chars' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"k3y-k3y"}}'
refused_payload 'case 14: 64-char key that is not hex' '{"v":1,"serial":"S","wifi":{"ssid":"N","key":"'"$(printf 'z%.0s' $(seq 64))"'"}}'
T=$(mktemp -d); make_sandbox "$T"
HEX64="$(printf 'aB%.0s' $(seq 32))"
SSID32="$(printf 'b%.0s' $(seq 32))"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"'"$SSID32"'","key":"'"$HEX64"'"}}'
RC=0; run_start "$T" || RC=$?
assert_eq 0 "$RC" "case 14: 32-byte ssid and 64-hex key accepted"
assert_contains '"key":"'"$HEX64"'"' "$(identity "$T")" "case 14: 64-hex key written"
rm -rf "$T"

# --- Case 15: a UTF-8 SSID passes byte for byte ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"
make_secrets "$T/secrets" '{"v":1,"serial":"S","wifi":{"ssid":"Sonnenhaus Müller","key":"k3y-k3y-k3y"}}'
RC=0; run_start "$T" || RC=$?
assert_eq 0 "$RC" "case 15: exits 0"
assert_contains '"ssid":"Sonnenhaus Müller"' "$(identity "$T")" "case 15: SSID bytes unchanged"
assert_contains '"lan_wifi"' "$(identity "$T" | canon)" "case 15: output is valid JSON"
rm -rf "$T"

# --- Case 16: the directory must be a real one owned by root ---
CASES=$((CASES + 1)); T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
mkdir -p "$T/elsewhere"; ln -s "$T/elsewhere" "$T/run/solarmatrix"
RC=0; run_start "$T" || RC=$?
assert_nonzero "$RC" "case 16: symlinked directory exits non-zero"
assert_eq '' "$(ls -A "$T/elsewhere")" "case 16: nothing written through the symlink"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 16: symlink logged at daemon.crit"
rm -rf "$T"
T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
RC=0; run_start "$T" env SOLARMATRIX_IDENTITY_UID=$(( $(id -u) + 1 )) || RC=$?
assert_nonzero "$RC" "case 16: foreign owner exits non-zero"
assert_eq '' "$(ls -A "$T/run/solarmatrix" 2>/dev/null)" "case 16: nothing written under a foreign owner"
assert_contains 'daemon.crit' "$(cat "$T/logger.log")" "case 16: foreign owner logged at daemon.crit"
rm -rf "$T"
T=$(mktemp -d); make_sandbox "$T"; make_secrets "$T/secrets" "$PAYLOAD"
run_start "$T" || true
assert_eq 'drwx------' "$(ls -ld "$T/run/solarmatrix" | cut -c1-10)" "case 16: directory created 0700"
rm -rf "$T"

finish
