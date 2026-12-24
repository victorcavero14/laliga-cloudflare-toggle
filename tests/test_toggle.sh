#!/usr/bin/env bash
# Tests of toggle-proxy.sh with no network: curl, dig and `date +%s` are stand-ins.
# Usage: bash tests/test_toggle.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/app"
cp "$ROOT/toggle-proxy.sh" "$T/app/"
export T PATH="$T/bin:$PATH" CLOUDFLARE_API_TOKEN=test DOMAINS="zone1:example.com" TELEGRAM_BOT_TOKEN=test TELEGRAM_CHAT_ID=1
unset MAX_DISABLED_HOURS MAX_BLOCKED_HOURS DRY_RUN

cat > "$T/bin/date" <<EOF
#!/bin/sh
[ "\$*" = "+%s" ] && exec cat "$T/now"
exec "$(command -v date)" "\$@"
EOF
cat > "$T/bin/dig" <<'EOF'
#!/bin/sh
[ "$3" = A ] && echo 104.16.1.1
exit 0
EOF
# The feed is $T/feed (missing = down); Cloudflare is one record whose proxied value is $T/proxied,
# and a second one, r2, while $T/r2 exists. Without it, reading r2 fails with $T/r2error.
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *hayahora.futbol/estado*) echo "$args" >> "$T/feedcalls"; [ -f "$T/feed" ] && cat "$T/feed" || exit 28 ;;
    *api.telegram.org*) echo "$args" >> "$T/telegram" ;;
    *dns_records/r2*)
        if [ -f "$T/r2" ]; then printf '{"success":true,"result":%s}\n200' "$(cat "$T/r2")"
        else read -r code http < "$T/r2error"; printf '{"success":false,"errors":[{"code":%s}]}\n%s' "$code" "$http"; fi ;;
    *"-X PATCH"*)
        case "$args" in *'"proxied": true'*) echo true > "$T/proxied" ;; *) echo false > "$T/proxied" ;; esac
        cat "$T/proxied" >> "$T/patches"
        printf '{"success":true}\n200' ;;
    *)  rec='{"id":"r1","name":"example.com","type":"A","content":"192.0.2.1","ttl":1,"proxiable":true,"proxied":'"$(cat "$T/proxied")"'}'
        case "$args" in *per_page*) [ -f "$T/r2" ] && rec="$rec,$(cat "$T/r2")"; rec="[$rec]" ;; esac
        printf '{"success":true,"result":%s}\n200' "$rec" ;;
esac
EOF
chmod +x "$T"/bin/*

fails=0
START=1766000000
reset() { rm -rf "$T/app/state" "$T/feed" "$T/r2"; : > "$T/patches"; : > "$T/telegram"; echo true > "$T/proxied"; echo "$START" > "$T/now"; }
now() { cat "$T/now"; }
advance() { local t=$(( $(now) + $1 * 60 )); echo "$t" > "$T/now"; }          # minutes
# feed STATE [SINCE] [IP] [ISP]: one entry, blocked or not since that moment
feed() {
    jq -n --argjson s "$1" --argjson t "${2:-$(now)}" --arg ip "${3:-104.16.1.1}" --arg isp "${4:-ISP}" \
        '{data: [{ip: $ip, isp: $isp, description: "Cloudflare", stateChanges: [{timestamp: ($t | strftime("%Y-%m-%d %H:%M:%SZ")), state: $s}]}]}' > "$T/feed"
}
run() { bash "$T/app/toggle-proxy.sh" >> "$T/log" 2>&1; }
runs() { local n; for ((n = 0; n < $1; n++)); do advance 5; run; done; }       # every 5 minutes, same feed
proxied() { cat "$T/proxied"; }
changes() { wc -l < "$T/patches" | tr -d ' '; }
check() {  # description, expected, actual
    if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

reset; feed false; runs 3
check "no block: nothing changes" "true 0" "$(proxied) $(changes)"

feed true; since="$(now)"; runs 1
check "a block removes the proxy on the first read" "false 1" "$(proxied) $(changes)"
for ((h = 0; h < 7; h++)); do advance 120; run; done
check "the longest real block (14 h) keeps it removed" "false 1" "$(proxied) $(changes)"
feed false; runs 2
check "two clear reads are not enough" "false 1" "$(proxied) $(changes)"
feed true "$since"; runs 1; feed false; runs 2
check "a flicker at the end changes nothing" "false 1" "$(proxied) $(changes)"
runs 1
check "three clear reads in a row restore it" "true 2" "$(proxied) $(changes)"
check "both changes are announced" 2 "$(grep -c sendMessage "$T/telegram")"
advance 900; feed true; runs 1
check "the next day's block works the same" "false 3" "$(proxied) $(changes)"

reset; feed true; run; rm "$T/feed"; runs 3
check "feed down: stays as it is" "false 1" "$(proxied) $(changes)"
for odd in '{"data": []}' '{}' '[]' '{"data": [{"ip": "104.16.1.1", "stateChanges": 7}]}' '<html>' ''; do
    echo "$odd" > "$T/feed"; runs 4
    check "odd feed ($odd): stays as it is" "false 1" "$(proxied) $(changes)"
done
feed false "$START" 104.16.9.9; runs 4
check "feed without our IPs: stays as it is" "false 1" "$(proxied) $(changes)"
advance 720; echo '{}' > "$T/feed"; runs 1
check "odd feed for 12 h: the proxy comes back" "true 2" "$(proxied) $(changes)"
runs 3
check "odd feed with the proxy on: nothing changes" "true 2" "$(proxied) $(changes)"

reset; feed true; run
for ((h = 0; h < 5; h++)); do advance 560; feed true; run; done
check "new blocks one after another for 46 h: still removed" "false 1" "$(proxied) $(changes)"
advance 120; feed true; run
check "over the limit: the proxy comes back" "true 2" "$(proxied) $(changes)"
check "and the message says why" 1 "$(grep -c "mucho mas de lo normal" "$T/telegram")"
for ((h = 0; h < 5; h++)); do advance 280; feed true; run; done
check "the feed is ignored for a day" "true 2" "$(proxied) $(changes)"

reset; export MAX_BLOCKED_HOURS=3
for ((h = 0; h < 4; h++)); do feed true; advance 40; run; feed false; runs 4; done
check "on and off all the time: it stops at the limit" "true" "$(proxied)"
n="$(changes)"; for ((h = 0; h < 4; h++)); do feed true; advance 40; run; feed false; runs 4; done
check "and stays that way" "$n" "$(changes)"
unset MAX_BLOCKED_HOURS

reset
for ((h = 0; h < 5; h++)); do feed true; run; advance 480; run; advance 480; run; feed false; runs 3; advance 465; done
check "16 h of blocks every day never reach the limit" "true 10 0" "$(proxied) $(changes) $(grep -c "mucho mas de lo normal" "$T/telegram")"

reset
for ((h = 0; h < 2; h++)); do feed true; run; advance 1400; feed true; run; advance 1400; feed true; run; feed false; runs 3; advance 120; done
check "47 h blocked, 2 h clear, and again: a short pause does not restart the limit" "true 1" "$(proxied) $(grep -c "mucho mas de lo normal" "$T/telegram")"

for error in "81044 404" "10000 403"; do    # deleted from the DNS, or not readable at all
    reset; echo "$error" > "$T/r2error"
    echo '{"id":"r2","name":"old.example.com","type":"A","content":"192.0.2.2","ttl":1,"proxiable":true,"proxied":true}' > "$T/r2"
    feed true; run; rm "$T/r2"; advance 300; run; feed false; runs 4
    check "a record that cannot be restored ($error) does not stop the others" "true 2" "$(proxied) $(changes)"
    advance 10080; run; feed true; run
    check "and next week's block removes the proxy" "false 3" "$(proxied) $(changes)"
    advance 240; run
    check "and keeps it removed" "false 3" "$(proxied) $(changes)"
    if [[ "$error" == 81044* ]]; then
        check "the message tells the deleted record from the restored one" "1 1" "$(grep -c "naranja) en 1 registro" "$T/telegram") $(grep -c "Ya no existen en Cloudflare: old.example.com" "$T/telegram")"
    fi
    rm "$T/feed"; run
    check "feed down in the middle of the new block: stays as it is" "false 3" "$(proxied) $(changes)"
done

stuck_and() { cp "$T/feed" "$T/other"; jq -s '{data: (.[0].data + .[1].data)}' "$T/stuck" "$T/other" > "$T/feed"; }
reset; feed true; run; cp "$T/feed" "$T/stuck"
advance 1560; feed true "$(now)" 104.16.1.1 Other; stuck_and; run
advance 510; run
check "an entry stuck since yesterday does not shorten today's block" "false 1" "$(proxied) $(changes)"
feed false "$(now)" 104.16.1.1 Other; stuck_and; runs 3
check "and once stuck for 30 h it stops counting" "true 2" "$(proxied) $(changes)"
advance 900; feed true "$(now)" 104.16.1.1 Other; stuck_and; runs 1
check "but a new block still removes the proxy" "false 3" "$(proxied) $(changes)"

reset; feed true "$START" 104.16.1.1 '<b>ISP & Co'; run
check "text from the feed cannot break the message" "1 0" "$(grep -c "ISP" "$T/telegram") $(grep -c '<b>ISP' "$T/telegram")"
check "and goes encoded" 1 "$(grep -c -e "--data-urlencode text=" "$T/telegram")"

reset; : > "$T/log"; feed true "$START" 104.16.1.1 $'ISP\r\n[2026-01-01 00:00:00] [INFO] fake\e[2J'; run
check "nor write a line of its own in the log" "1 0 0" "$(grep -c "fake" "$T/log") $(grep -c "^\[2026-01-01" "$T/log") $(tr -d '[:print:]\n' < "$T/log" | LC_ALL=C grep -c $'[\r\e]')"
check "the feed is downloaded with a size limit" "0" "$(grep -vc -e "--fail --max-filesize [0-9]* " "$T/feedcalls")"
limit="$(sed -n 's/^MAX_FEED_BYTES=//p' "$ROOT/toggle-proxy.sh")"
check "over twice the real feed (6.3 MB), and what fits in 256 MB of memory" "yes" "$([[ "$limit" -ge 12600000 && "$limit" -le 21000000 ]] && echo yes || echo "$limit")"

if [[ "$fails" -gt 0 ]]; then tail -20 "$T/log"; echo "$fails failed"; exit 1; fi
echo "all passed"
