#!/usr/bin/env bash
set -euo pipefail

# Nada de esto necesita root. El volumen de state puede venir de una version que corria como
# root: primero se le pasa al usuario app. Si no se puede, se sigue como root, que es mejor
# que quedarse parado.
if [[ "$(id -u)" == "0" ]] && chown -R app:app /app/state /app/logs && su-exec app true; then
    exec su-exec app "$0"
fi

echo "========================================"
echo " laliga-cloudflare-toggle"
echo "========================================"
echo " Interval:  ${CHECK_INTERVAL:-300}s"
echo " Domains:   $(echo "${DOMAINS:-none}" | tr ',' '\n' | cut -d: -f2 | tr '\n' ' ')"
echo " DRY_RUN:   ${DRY_RUN:-false}"
echo " Telegram:  $([ -n "${TELEGRAM_BOT_TOKEN:-}" ] && echo "on" || echo "off")"
echo " Timeout:   ${MAX_DISABLED_HOURS:-12}h (feed caido), ${MAX_BLOCKED_HOURS:-48}h (feed con bloqueo)"
echo "========================================"

while true; do
    # Latido para el HEALTHCHECK: si el bucle se cuelga deja de tocarse
    touch /tmp/heartbeat
    /app/toggle-proxy.sh || true
    sleep "${CHECK_INTERVAL:-300}"
done
