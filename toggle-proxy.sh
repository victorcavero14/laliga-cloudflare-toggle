#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# toggle-proxy.sh
# Deshabilita/rehabilita el proxy CDN de Cloudflare automaticamente segun
# los bloqueos de LaLiga detectados por hayahora.futbol
#
# Disenado para ser crash-safe e idempotente:
# - State file se escribe incrementalmente (tras cada PATCH)
# - Lock file previene ejecuciones concurrentes
# - Re-ejecucion tras crash retoma donde se quedo
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Cargar configuracion ---------------------------------------------------

ENV_FILE="${SCRIPT_DIR}/.env"
if [[ -f "$ENV_FILE" ]]; then
    set -a
    source "$ENV_FILE"
    set +a
fi

# --- Valores por defecto ----------------------------------------------------

LOG_FILE="${LOG_FILE:-${SCRIPT_DIR}/logs/toggle-proxy.log}"
STATE_FILE="${STATE_FILE:-${SCRIPT_DIR}/state/proxy_disabled.json}"
LOCK_FILE="${SCRIPT_DIR}/state/toggle-proxy.lock"
DRY_RUN="${DRY_RUN:-false}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
HAYAHORA_API="https://hayahora.futbol/estado/data.json"
CF_API_BASE="https://api.cloudflare.com/client/v4"

# Dominios protegidos: NUNCA se les quita el proxy/CDN
# media.upload-post.com esta hardcodeado como proteccion extra
PROTECTED_DOMAINS="${PROTECTED_DOMAINS:-}"
PROTECTED_DOMAINS_BUILTIN="media.upload-post.com"

mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$STATE_FILE")"

# --- Funciones auxiliares ----------------------------------------------------

log() {
    local level="$1"
    shift
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] [$level] $*" | tee -a "$LOG_FILE"
}

notify_telegram() {
    local message="$1"
    if [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]]; then
        curl -s --max-time 10 \
            "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            -d chat_id="$TELEGRAM_CHAT_ID" \
            -d parse_mode="HTML" \
            --data-urlencode text="$message" >/dev/null 2>&1 || {
            log "WARN" "No se pudo enviar notificacion de Telegram"
        }
    fi
}

# Comprobar si un registro DNS pertenece a un dominio protegido
# Devuelve 0 (true) si el nombre coincide con un dominio protegido o es subdominio de el
is_protected_domain() {
    local record_name="$1"
    local all_protected="${PROTECTED_DOMAINS_BUILTIN}"
    if [[ -n "$PROTECTED_DOMAINS" ]]; then
        all_protected="${all_protected},${PROTECTED_DOMAINS}"
    fi

    IFS=',' read -ra prot_list <<< "$all_protected"
    for prot in "${prot_list[@]}"; do
        prot="$(echo "$prot" | xargs)"
        [[ -z "$prot" ]] && continue
        if [[ "$record_name" == "$prot" || "$record_name" == *".${prot}" ]]; then
            return 0
        fi
    done
    return 1
}

# Comprobar si una IP pertenece a los rangos de Cloudflare
# Usa los rangos publicados en cloudflare.com/ips
is_cloudflare_ip() {
    local ip="$1"

    # IPv6: comprobar prefijos conocidos de Cloudflare
    if [[ "$ip" == *:* ]]; then
        local cf6_prefixes="2400:cb00 2606:4700 2803:f800 2405:b500 2405:8100 2a06:98c 2c0f:f248"
        for prefix in $cf6_prefixes; do
            [[ "$ip" == ${prefix}* ]] && return 0
        done
        return 1
    fi

    # IPv4: extraer primer y segundo octeto y comprobar contra rangos CIDR conocidos
    local oct1 oct2 oct3
    IFS='.' read -r oct1 oct2 oct3 _ <<< "$ip"

    # Rangos Cloudflare IPv4 (de cloudflare.com/ips-v4):
    # 103.21.244.0/22, 103.22.200.0/22, 103.31.4.0/22
    # 104.16.0.0/13 (104.16-23.x.x), 104.24.0.0/14 (104.24-27.x.x)
    # 108.162.192.0/18
    # 131.0.72.0/22
    # 141.101.64.0/18
    # 162.158.0.0/15 (162.158-159.x.x)
    # 172.64.0.0/13 (172.64-71.x.x)
    # 173.245.48.0/20
    # 188.114.96.0/20 (188.114.96-111.x.x)
    # 190.93.240.0/20
    # 197.234.240.0/22
    # 198.41.128.0/17 (198.41.128-255.x.x)
    case "$oct1" in
        103) [[ "$oct2" -eq 21 || "$oct2" -eq 22 || "$oct2" -eq 31 ]] && return 0 ;;
        104) [[ "$oct2" -ge 16 && "$oct2" -le 27 ]] && return 0 ;;
        108) [[ "$oct2" -eq 162 ]] && return 0 ;;
        131) [[ "$oct2" -eq 0 && "$oct3" -ge 72 && "$oct3" -le 75 ]] && return 0 ;;
        141) [[ "$oct2" -eq 101 ]] && return 0 ;;
        162) [[ "$oct2" -ge 158 && "$oct2" -le 159 ]] && return 0 ;;
        172) [[ "$oct2" -ge 64 && "$oct2" -le 71 ]] && return 0 ;;
        173) [[ "$oct2" -eq 245 ]] && return 0 ;;
        188) [[ "$oct2" -eq 114 && "$oct3" -ge 96 && "$oct3" -le 111 ]] && return 0 ;;
        190) [[ "$oct2" -eq 93 ]] && return 0 ;;
        197) [[ "$oct2" -eq 234 ]] && return 0 ;;
        198) [[ "$oct2" -eq 41 && "$oct3" -ge 128 ]] && return 0 ;;
    esac
    return 1
}

# Escritura atomica: escribe a tmp y luego mv (previene corrupcion por crash)
atomic_write() {
    local file="$1"
    local content="$2"
    echo "$content" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

# Leer state file de forma segura (devuelve [] si no existe o esta corrupto)
read_state() {
    if [[ -f "$STATE_FILE" ]] && [[ -s "$STATE_FILE" ]]; then
        jq '.' "$STATE_FILE" 2>/dev/null || echo '[]'
    else
        echo '[]'
    fi
}

cleanup() {
    rm -f "$LOCK_FILE"
}

# --- Lock file (prevenir ejecucion concurrente) -----------------------------

if [[ -f "$LOCK_FILE" ]]; then
    lock_pid="$(cat "$LOCK_FILE" 2>/dev/null || echo "")"
    if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
        log "WARN" "Otra instancia en ejecucion (PID $lock_pid). Saliendo."
        exit 0
    else
        log "WARN" "Lock file huerfano encontrado (PID $lock_pid ya no existe). Limpiando."
        rm -f "$LOCK_FILE"
    fi
fi

echo $$ > "$LOCK_FILE"
trap cleanup EXIT

# --- Verificar dependencias -------------------------------------------------

for cmd in curl jq dig; do
    if ! command -v "$cmd" &>/dev/null; then
        log "ERROR" "Comando requerido '$cmd' no encontrado. Instalalo y reintenta."
        exit 1
    fi
done

# En modo DRY_RUN solo se necesita DOMAINS
if [[ "$DRY_RUN" == "true" ]]; then
    log "INFO" "*** MODO DRY_RUN: solo deteccion, no se tocara Cloudflare ***"
    if [[ -z "${DOMAINS:-}" ]]; then
        log "ERROR" "Variable requerida DOMAINS no esta definida en .env"
        exit 1
    fi
else
    for var in CLOUDFLARE_API_TOKEN DOMAINS; do
        if [[ -z "${!var:-}" ]]; then
            log "ERROR" "Variable requerida $var no esta definida en .env"
            exit 1
        fi
    done
fi

# --- Helper API Cloudflare --------------------------------------------------

cf_api() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"

    local args=(
        -s -w "\n%{http_code}"
        -X "$method"
        -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}"
        -H "Content-Type: application/json"
        "${CF_API_BASE}${endpoint}"
    )

    if [[ -n "$data" ]]; then
        args+=(-d "$data")
    fi

    local response
    response="$(curl --max-time 30 "${args[@]}")"

    local http_code
    http_code="$(echo "$response" | tail -1)"
    local body
    body="$(echo "$response" | sed '$d')"

    if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
        log "ERROR" "Cloudflare API $method $endpoint -> HTTP $http_code"
        # 81044: ese registro DNS ya no existe
        if [[ "$http_code" == "404" ]] && echo "$body" | jq -e '.errors[]? | select(.code == 81044)' >/dev/null 2>&1; then return 44; fi
        return 1
    fi

    local success
    success="$(echo "$body" | jq -r '.success' 2>/dev/null || echo "false")"
    if [[ "$success" != "true" ]]; then
        log "ERROR" "Cloudflare API error: $(echo "$body" | jq -c '.errors' 2>/dev/null)"
        return 1
    fi

    echo "$body"
}

# =============================================================================
# PASO 1: Resolver IPs de nuestros dominios y comprobar contra hayahora.futbol
# =============================================================================

_all_prot="${PROTECTED_DOMAINS_BUILTIN}"
[[ -n "$PROTECTED_DOMAINS" ]] && _all_prot="${_all_prot},${PROTECTED_DOMAINS}"
log "INFO" "Dominios protegidos (nunca se quita CDN): ${_all_prot}"
log "INFO" "Comprobando estado de bloqueos LaLiga para nuestros dominios..."

# Si ya deshabilitamos el proxy, dig devuelve las IPs de origen (no las de Cloudflare).
# En ese caso, usar las IPs de Cloudflare guardadas en el state file.
existing_state="$(read_state)"
existing_state_len="$(echo "$existing_state" | jq 'length')"

CF_IPS_FILE="${STATE_FILE%.json}_ips.json"
if [[ "$existing_state_len" -gt 0 ]] && [[ -f "$CF_IPS_FILE" ]] && [[ -s "$CF_IPS_FILE" ]]; then
    # Proxy deshabilitado: usar las IPs de Cloudflare guardadas (no las de origen)
    our_ips=()
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && our_ips+=("$ip")
    done < <(jq -r '.[]' "$CF_IPS_FILE" 2>/dev/null)
    log "INFO" "Usando IPs de Cloudflare guardadas (proxy deshabilitado)"
elif [[ "$existing_state_len" -gt 0 ]]; then
    # State file existe pero NO hay archivo de IPs (script antiguo).
    # dig devolveria IPs de origen, no las de Cloudflare -> no fiable.
    # Fallback: comprobar si hay CUALQUIER bloqueo de Cloudflare activo.
    log "WARN" "State file sin IPs guardadas (version antigua). Usando check amplio de Cloudflare."
    our_ips=("__CHECK_ALL_CLOUDFLARE__")
else
    # Sin state file: resolver IPs frescas con dig y filtrar solo Cloudflare
    IFS=',' read -ra DOMAIN_LIST <<< "$DOMAINS"
    our_ips=()

    for entry in "${DOMAIN_LIST[@]}"; do
        entry="$(echo "$entry" | xargs)"
        domain="${entry#*:}"
        if [[ -z "$domain" ]]; then continue; fi

        while IFS= read -r ip; do
            if [[ -n "$ip" ]] && is_cloudflare_ip "$ip"; then
                our_ips+=("$ip")
            fi
        done < <(dig +short "$domain" A 2>/dev/null)
        while IFS= read -r ip; do
            if [[ -n "$ip" ]] && is_cloudflare_ip "$ip"; then
                our_ips+=("$ip")
            fi
        done < <(dig +short "$domain" AAAA 2>/dev/null)
    done

    if [[ ${#our_ips[@]} -eq 0 ]]; then
        log "WARN" "Ninguna IP resuelta es de Cloudflare. El proxy podria estar desactivado manualmente."
        log "INFO" "Abortando. Si el proxy esta activo, comprueba la configuracion de DNS."
        exit 0
    fi
fi

# Eliminar duplicados (compatible bash 3)
our_ips_dedup=()
while IFS= read -r ip; do
    [[ -n "$ip" ]] && our_ips_dedup+=("$ip")
done < <(printf '%s\n' "${our_ips[@]}" | sort -u)
our_ips=("${our_ips_dedup[@]}")

if [[ ${#our_ips[@]} -eq 0 ]]; then
    log "ERROR" "No se pudieron resolver IPs para ningun dominio. Abortando."
    exit 1
fi

log "INFO" "IPs a comprobar: ${our_ips[*]}"

now_epoch="$(date +%s)"
MAX_DISABLED_SECONDS="${MAX_DISABLED_HOURS:-12}"
MAX_DISABLED_SECONDS=$((MAX_DISABLED_SECONDS * 3600))
# Tope aunque hayahora siga diciendo que hay bloqueo. Medido en su historico (oct-dic 2026):
# el bloqueo mas largo de nuestras IPs duro 11 h, y 14 h contando todo Cloudflare.
MAX_BLOCKED_SECONDS=$(( ${MAX_BLOCKED_HOURS:-48} * 3600 ))
# Una entrada bloqueada desde hace mas de 30 h se quedo colgada (alguna, una semana): no cuenta.
# Menos que el tope, para que una colgada no se lo coma al bloqueo real del dia siguiente.
STUCK_SECONDS=108000
HOLD_SECONDS=86400          # tras el tope, tiempo sin hacer caso a los bloqueos del feed
CLEAR_READS_NEEDED=3        # lecturas seguidas "sin bloqueo" antes de volver a poner el proxy

# El feed pesa 6,3 MB (dic 2026) y pasarse cuenta como feed caido. Leer 20 MB gasta 233 MB de
# memoria (80 MB con el de hoy): no lo subas sin subir tambien la del contenedor, 256 MB, porque
# entonces el sistema mata el script entero y no llega a restaurar el proxy por tiempo.
MAX_FEED_BYTES=20971520

hayahora_ok=true
hayahora_data="$(curl -s --fail --max-filesize "$MAX_FEED_BYTES" --max-time 15 "$HAYAHORA_API")" || hayahora_ok=false

if [[ "$hayahora_ok" == "true" ]] && ! echo "$hayahora_data" | jq empty 2>/dev/null; then
    hayahora_ok=false
fi

# Contar nuestras IPs en el feed y cuantas siguen bloqueadas
our_ips_json="$(printf '%s\n' "${our_ips[@]}" | jq -R . | jq -s .)"
JQ_DEFS='
    def ours: if $ours == ["__CHECK_ALL_CLOUDFLARE__"]
        then (.description // "" | test("^Cloudflare"))
        else (.ip as $ip | $ours | index($ip) != null) end;
    def blocked: (.stateChanges | length > 0) and .stateChanges[-1].state == true
        and (.stateChanges[-1].timestamp | try (sub(" "; "T") | fromdateiso8601) catch $now) > $now - $stuck;
'
feed_query() {
    echo "$hayahora_data" | jq -r --argjson ours "$our_ips_json" --argjson now "$now_epoch" \
        --argjson stuck "$STUCK_SECONDS" "${JQ_DEFS} $1"
}

if [[ "$hayahora_ok" == "true" ]]; then
    known_count="" blocked_count=""
    counts="$(feed_query '[.data[] | select(ours)] | "\(length) \(map(select(blocked)) | length)"' 2>/dev/null)" || counts=""
    read -r known_count blocked_count <<< "$counts" || true
    if [[ -z "$blocked_count" ]]; then
        log "WARN" "El feed ha cambiado de formato o viene incompleto. Se trata como caido."
        hayahora_ok=false
    elif [[ "$existing_state_len" -gt 0 && "$known_count" -eq 0 ]]; then
        log "WARN" "El feed no trae ninguna de nuestras IPs: no dice si el bloqueo ha terminado. Se trata como caido."
        hayahora_ok=false
    fi
fi

if [[ "$hayahora_ok" == "false" ]]; then
    log "WARN" "No se pudo obtener datos de $HAYAHORA_API"

    # Comprobar si hay state file con registros deshabilitados hace mas de MAX_DISABLED_HOURS
    current_state="$(read_state)"
    state_len="$(echo "$current_state" | jq 'length')"

    if [[ "$state_len" -eq 0 ]]; then
        log "INFO" "Sin state file activo. Abortando sin cambios (fail-safe)."
        exit 0
    fi

    # Antiguedad del ultimo registro deshabilitado: el primero puede ser uno de otro bloqueo que
    # no se pudo restaurar
    disabled_ts="$(echo "$current_state" | jq -r '.[-1].disabled_at')"
    # disabled_at puede ser epoch (numerico) o ISO 8601 (legacy)
    if [[ "$disabled_ts" =~ ^[0-9]+$ ]]; then
        disabled_epoch="$disabled_ts"
    else
        disabled_epoch="$(date -d "$disabled_ts" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "$disabled_ts" +%s 2>/dev/null || echo "")"
    fi
    # Si no se pudo parsear, no asumir timeout -- esperar
    if [[ -z "$disabled_epoch" || "$disabled_epoch" == "0" ]]; then
        log "WARN" "No se pudo parsear disabled_at='$disabled_ts'. Esperando sin cambios."
        exit 0
    fi
    elapsed=$(( now_epoch - disabled_epoch ))

    if [[ "$elapsed" -ge "$MAX_DISABLED_SECONDS" ]]; then
        log "WARN" "Proxy deshabilitado hace $(( elapsed / 3600 ))h. Superado limite de ${MAX_DISABLED_HOURS:-12}h. Rehabilitando."
        blocking_active=false
        blocked_details="(hayahora caida, timeout ${MAX_DISABLED_HOURS:-12}h alcanzado)"
    else
        remaining_h=$(( (MAX_DISABLED_SECONDS - elapsed) / 3600 ))
        log "INFO" "Proxy deshabilitado hace $(( elapsed / 3600 ))h. Quedan ~${remaining_h}h hasta rehabilitar por timeout. Esperando."
        exit 0
    fi
else
    # Hayahora funciona: comprobar bloqueo
    if [[ "${our_ips[0]}" == "__CHECK_ALL_CLOUDFLARE__" ]]; then
        # Fallback: sin IPs guardadas, comprobar CUALQUIER bloqueo de Cloudflare
        if [[ "$blocked_count" -gt 0 ]]; then
            blocking_active=true
            blocked_details="(check amplio: $blocked_count IPs de Cloudflare bloqueadas)"
            log "WARN" "BLOQUEO CLOUDFLARE ACTIVO ($blocked_count IPs bloqueadas). Manteniendo proxy deshabilitado."
        else
            blocking_active=false
            log "INFO" "No hay bloqueos de Cloudflare activos. Se puede rehabilitar."
        fi
    else
        if [[ "$blocked_count" -gt 0 ]]; then
            blocking_active=true

            # Texto de un tercero: sin marcas ni caracteres de control y recortado, para que el aviso
            # de Telegram siempre salga y cada entrada del log sea una sola linea
            blocked_details="$(feed_query '[.data[] | select(ours) | select(blocked) | "\(.isp) bloqueando \(.ip)"]
                | join("; ") | .[0:600] | gsub("[<>&\\p{C}]"; " ")')"

            log "WARN" "BLOQUEO DE NUESTRAS IPs ($blocked_count entradas): $blocked_details"
        else
            blocking_active=false
            log "INFO" "Nuestras IPs NO estan bloqueadas"
        fi
    fi
fi

# =============================================================================
# PASO 2: Leer estado actual y decidir accion
# =============================================================================

current_state="$(read_state)"
state_count="$(echo "$current_state" | jq 'length')"
script_disabled_proxy=false
if [[ "$state_count" -gt 0 ]]; then
    script_disabled_proxy=true
fi

# Memoria entre ejecuciones: desde cuando dura el bloqueo, lecturas seguidas sin bloqueo y
# hasta cuando se ignora el feed.
GUARD_FILE="${STATE_FILE%.json}_guard.json"
guard="$(jq -c 'objects' "$GUARD_FILE" 2>/dev/null || true)"
[[ -n "$guard" ]] || guard='{}'
guard_get() { echo "$guard" | jq -r --arg k "$1" '(.[$k] | numbers) // 0'; }
blocked_since="$(guard_get blocked_since)"
last_blocked="$(guard_get last_blocked)"
clear_reads="$(guard_get clear_reads)"
hold_until="$(guard_get hold_until)"
enable_reason="El bloqueo de LaLiga ha terminado."
wait_for_clear=false

if [[ "$blocking_active" == "true" ]]; then
    # El bloqueo anterior acabo si el proxy volvio o si, aun quedando algun registro por
    # restaurar, hubo ya 3 lecturas seguidas sin bloqueo
    ended=false
    if [[ "$script_disabled_proxy" == "false" || "$clear_reads" -ge "$CLEAR_READS_NEEDED" ]]; then ended=true; fi
    clear_reads=0
    if [[ "$now_epoch" -lt "$hold_until" ]]; then
        log "WARN" "hayahora sigue indicando bloqueo, pero ya se supero el tope. Se ignora $(( (hold_until - now_epoch) / 60 )) min mas."
        blocking_active=false
    else
        # Dos bloqueos separados por menos de 2 h cuentan como uno. Si pasa mas tiempo, cada hora
        # libre descuenta dos del tope: lo real (11 h al dia como mucho) empieza siempre de cero.
        gap=$((now_epoch - last_blocked))
        if [[ "$blocked_since" -eq 0 ]]; then
            blocked_since="$now_epoch"
        elif [[ "$ended" == "true" && "$gap" -gt 7200 ]]; then
            blocked_since=$((blocked_since + 3 * gap))
            if [[ "$blocked_since" -gt "$now_epoch" ]]; then blocked_since="$now_epoch"; fi
        fi
        last_blocked="$now_epoch"
        if [[ $((now_epoch - blocked_since)) -ge "$MAX_BLOCKED_SECONDS" ]]; then
            log "WARN" "hayahora indica bloqueo desde hace $(( (now_epoch - blocked_since) / 3600 ))h. Superado el tope de ${MAX_BLOCKED_HOURS:-48}h. Rehabilitando."
            enable_reason="hayahora.futbol lleva $(( (now_epoch - blocked_since) / 3600 )) h indicando bloqueo casi sin pausas, mucho mas de lo normal (maximo visto: 14 h). No se le hara caso durante $((HOLD_SECONDS / 3600)) h. Si el bloqueo es real, borra $(basename "$GUARD_FILE")."
            blocking_active=false
            blocked_since=0
            hold_until=$((now_epoch + HOLD_SECONDS))
        fi
    fi
elif [[ "$script_disabled_proxy" == "true" && "$hayahora_ok" == "true" && "$now_epoch" -ge "$hold_until" ]]; then
    # Al final de cada jornada el feed parpadea: esperar a que se asiente evita ir y volver
    clear_reads=$((clear_reads + 1))
    if [[ "$clear_reads" -lt "$CLEAR_READS_NEEDED" ]]; then wait_for_clear=true; fi
fi

atomic_write "$GUARD_FILE" "$(jq -nc --argjson s "$blocked_since" --argjson l "$last_blocked" --argjson c "$clear_reads" --argjson h "$hold_until" \
    '{blocked_since: $s, last_blocked: $l, clear_reads: $c, hold_until: $h}')" || log "WARN" "No se pudo guardar $GUARD_FILE"

if [[ "$wait_for_clear" == "true" ]]; then
    log "INFO" "Sin bloqueo ($clear_reads de $CLEAR_READS_NEEDED lecturas seguidas). Se espera a confirmarlo."
    exit 0
fi

# Matriz de decision:
#   blocking=true  + state=false → DISABLE (primer bloqueo)
#   blocking=true  + state=true  → DISABLE (retomar tras crash, saltara los ya hechos)
#   blocking=false + state=true  → ENABLE (tras 3 lecturas seguidas sin bloqueo)
#   mas de MAX_BLOCKED_HOURS con bloqueo → ENABLE y no hacer caso al feed durante 24 h
#   blocking=false + state=false → nada
if [[ "$blocking_active" == "true" ]]; then
    action="disable"
elif [[ "$blocking_active" == "false" && "$script_disabled_proxy" == "true" ]]; then
    action="enable"
else
    log "INFO" "Sin bloqueo y proxy activo. Sin accion."
    exit 0
fi

# En modo DRY_RUN: solo informar y salir
if [[ "$DRY_RUN" == "true" ]]; then
    if [[ "$action" == "disable" ]]; then
        # Mostrar dominios protegidos que se saltarian
        IFS=',' read -ra _dry_domains <<< "$DOMAINS"
        _dry_skip=""
        for _de in "${_dry_domains[@]}"; do
            _dd="${_de#*:}"
            if is_protected_domain "$_dd"; then
                _dry_skip="${_dry_skip}${_dd}, "
            fi
        done
        if [[ -n "$_dry_skip" ]]; then
            log "DRY_RUN" "Dominios PROTEGIDOS (no se tocaran): ${_dry_skip%, }"
        fi

        if [[ "$script_disabled_proxy" == "true" ]]; then
            log "DRY_RUN" "Bloqueo activo. Ya hay $state_count registro(s) deshabilitado(s). Se comprobarian los restantes."
        else
            log "DRY_RUN" "ACCION NECESARIA: Hay bloqueo activo. Se DESHABILITARIA el proxy para: $(echo "$DOMAINS" | tr ',' '\n' | cut -d: -f2 | tr '\n' ', ')"
        fi
    else
        log "DRY_RUN" "ACCION NECESARIA: Bloqueo terminado. Se REHABILITARIA el proxy en $state_count registro(s)."
    fi
    log "DRY_RUN" "No se ha modificado nada en Cloudflare (modo prueba)"
    exit 0
fi

# =============================================================================
# PASO 3: Ejecutar accion
# =============================================================================

IFS=',' read -ra DOMAIN_LIST <<< "$DOMAINS"

if [[ "$action" == "disable" ]]; then
    # -----------------------------------------------------------------
    # DESHABILITAR PROXY
    # -----------------------------------------------------------------
    log "INFO" "=== DESHABILITANDO proxy de Cloudflare ==="

    # Guardar las IPs de Cloudflare actuales (antes de cambiar el proxy)
    # Se usaran en siguientes ejecuciones para comprobar si el bloqueo sigue
    our_ips_save="$(printf '%s\n' "${our_ips[@]}" | jq -R . | jq -s .)"
    atomic_write "${STATE_FILE%.json}_ips.json" "$our_ips_save"

    # Inicializar state file si no existe
    if [[ ! -f "$STATE_FILE" ]] || [[ ! -s "$STATE_FILE" ]]; then
        atomic_write "$STATE_FILE" '[]'
    fi

    any_error=false
    total_disabled=0
    total_reapplied=0
    reapplied_names=""

    for entry in "${DOMAIN_LIST[@]}"; do
        entry="$(echo "$entry" | xargs)"
        zone_id="${entry%%:*}"
        domain="${entry#*:}"

        if [[ -z "$zone_id" || -z "$domain" ]]; then
            log "ERROR" "Entrada mal formada en DOMAINS: '$entry'. Formato: ZONE_ID:DOMINIO"
            any_error=true
            continue
        fi

        log "INFO" "Procesando dominio: $domain (zona: ${zone_id:0:8}...)"

        records_json="$(cf_api GET "/zones/${zone_id}/dns_records?per_page=100")" || {
            log "ERROR" "No se pudieron obtener registros DNS para $domain. Saltando."
            any_error=true
            continue
        }

        # Solo registros proxied del dominio y subdominios
        target_records="$(echo "$records_json" | jq -c --arg domain "$domain" '
            [.result[]
             | select(.type == "A" or .type == "AAAA" or .type == "CNAME")
             | select(.name == $domain or (.name | endswith("." + $domain)))
             | select(.proxiable == true)
             | select(.proxied == true)
             | {id, name, type, content, ttl}
            ]
        ')"

        record_count="$(echo "$target_records" | jq 'length')"

        if [[ "$record_count" -eq 0 ]]; then
            log "INFO" "  No hay registros proxied para $domain."
            continue
        fi

        log "INFO" "  $record_count registro(s) proxied encontrado(s)"

        for i in $(seq 0 $((record_count - 1))); do
            record="$(echo "$target_records" | jq -c ".[$i]")"
            record_id="$(echo "$record" | jq -r '.id')"
            record_name="$(echo "$record" | jq -r '.name')"
            record_type="$(echo "$record" | jq -r '.type')"
            record_content="$(echo "$record" | jq -r '.content')"
            record_ttl="$(echo "$record" | jq '.ttl')"

            # PROTECCION: nunca deshabilitar proxy en dominios protegidos
            if is_protected_domain "$record_name"; then
                log "WARN" "  [PROTEGIDO] $record_name esta en la lista de dominios protegidos. NO se tocara."
                continue
            fi

            # Si ya esta en state file pero vuelve a estar proxied, alguien (o algo)
            # ha reactivado la nube naranja durante el bloqueo: hay que volver a
            # quitarla. Antes se saltaba y la web se quedaba caida todo el partido.
            if jq -e --arg id "$record_id" '.[] | select(.record_id == $id)' "$STATE_FILE" >/dev/null 2>&1; then
                reapply_body="$(jq -n \
                    --arg name "$record_name" \
                    --arg type "$record_type" \
                    --arg content "$record_content" \
                    --argjson ttl "$record_ttl" \
                    '{name: $name, type: $type, content: $content, ttl: $ttl, proxied: false}'
                )"
                if cf_api PATCH "/zones/${zone_id}/dns_records/${record_id}" "$reapply_body" >/dev/null; then
                    log "WARN" "  [REAPLICADO] $record_name estaba en state file pero alguien reactivo el proxy. Quitado de nuevo."
                    total_reapplied=$((total_reapplied + 1))
                    reapplied_names="${reapplied_names}  - ${record_name}"$'\n'
                else
                    log "ERROR" "  [FAIL] No se pudo volver a deshabilitar proxy para $record_type $record_name"
                    any_error=true
                fi
                continue
            fi

            patch_body="$(jq -n \
                --arg name "$record_name" \
                --arg type "$record_type" \
                --arg content "$record_content" \
                --argjson ttl "$record_ttl" \
                '{name: $name, type: $type, content: $content, ttl: $ttl, proxied: false}'
            )"

            if cf_api PATCH "/zones/${zone_id}/dns_records/${record_id}" "$patch_body" >/dev/null; then
                log "INFO" "  [OK] Proxy deshabilitado: $record_type $record_name -> $record_content"
                total_disabled=$((total_disabled + 1))

                # Guardar en state file INMEDIATAMENTE tras cada PATCH exitoso
                new_state="$(jq \
                    --arg zid "$zone_id" \
                    --arg id "$record_id" \
                    --arg name "$record_name" \
                    --arg type "$record_type" \
                    --arg content "$record_content" \
                    --argjson ts "$(date +%s)" \
                    '. + [{zone_id: $zid, record_id: $id, name: $name, type: $type, content: $content, disabled_at: $ts}]' \
                    "$STATE_FILE" 2>/dev/null)" && atomic_write "$STATE_FILE" "$new_state" || {
                    log "ERROR" "  No se pudo actualizar state file para $record_name"
                    any_error=true
                }
            else
                log "ERROR" "  [FAIL] No se pudo deshabilitar proxy para $record_type $record_name"
                any_error=true
            fi
        done
    done

    final_count="$(jq 'length' "$STATE_FILE" 2>/dev/null || echo 0)"
    log "INFO" "Total en state file: $final_count registro(s) ($total_disabled nuevos en esta ejecucion)"

    # Notificar por Telegram solo si hubo cambios nuevos
    if [[ "$total_disabled" -gt 0 ]]; then
        records_list="$(jq -r '.[] | "  - \(.type) \(.name) → \(.content)"' "$STATE_FILE" 2>/dev/null)"
        notify_telegram "$(cat <<EOF
🔴 <b>Proxy Cloudflare DESHABILITADO</b>

LaLiga ha activado bloqueos. Se ha quitado el proxy (nube naranja → gris) en $final_count registro(s):

<code>$records_list</code>

Motivo: $blocked_details
EOF
)"
    fi

    if [[ "$total_reapplied" -gt 0 ]]; then
        notify_telegram "$(cat <<EOF
⚠️ <b>Alguien reactivo el proxy de Cloudflare durante el bloqueo</b>

Se ha vuelto a quitar (naranja → gris) en $total_reapplied registro(s):

<code>${reapplied_names}</code>
EOF
)"
    fi

    if [[ "$any_error" == "true" ]]; then
        log "WARN" "Algunos registros fallaron. Se reintentara en la proxima ejecucion."
    fi

elif [[ "$action" == "enable" ]]; then
    # -----------------------------------------------------------------
    # REHABILITAR PROXY
    # -----------------------------------------------------------------
    log "INFO" "=== REHABILITANDO proxy de Cloudflare ==="

    state_records="$(read_state)"
    record_count="$(echo "$state_records" | jq 'length')"

    if [[ "$record_count" -eq 0 ]]; then
        log "INFO" "State file vacio. Nada que rehabilitar."
        rm -f "$STATE_FILE" "${STATE_FILE%.json}_ips.json"
        exit 0
    fi

    log "INFO" "Restaurando $record_count registro(s) deshabilitado(s) previamente"

    any_error=false
    total_enabled=0
    total_restored=0
    restored_list=""
    gone_names=""

    for i in $(seq 0 $((record_count - 1))); do
        zone_id="$(echo "$state_records" | jq -r ".[$i].zone_id")"
        record_id="$(echo "$state_records" | jq -r ".[$i].record_id")"
        record_name="$(echo "$state_records" | jq -r ".[$i].name")"

        # Obtener estado actual del registro en Cloudflare
        cf_status=0
        current="$(cf_api GET "/zones/${zone_id}/dns_records/${record_id}")" || cf_status=$?
        if [[ "$cf_status" -ne 0 && "$cf_status" -ne 44 ]]; then
            log "ERROR" "  No se pudo obtener registro $record_id ($record_name). Saltando."
            any_error=true
            continue
        fi

        if [[ "$cf_status" -eq 44 ]]; then
            log "WARN" "  [BORRADO] $record_name ya no existe en Cloudflare. Nada que restaurar."
            gone_names="${gone_names}${record_name} "
        elif [[ "$(echo "$current" | jq '.result.proxied')" == "true" ]]; then
            log "INFO" "  [SKIP] $record_name ya tiene proxy activo"
        else
            record_type="$(echo "$current" | jq -r '.result.type')"
            record_content="$(echo "$current" | jq -r '.result.content')"
            record_ttl="$(echo "$current" | jq '.result.ttl')"

            patch_body="$(jq -n \
                --arg name "$record_name" \
                --arg type "$record_type" \
                --arg content "$record_content" \
                --argjson ttl "$record_ttl" \
                '{name: $name, type: $type, content: $content, ttl: $ttl, proxied: true}'
            )"

            if cf_api PATCH "/zones/${zone_id}/dns_records/${record_id}" "$patch_body" >/dev/null; then
                log "INFO" "  [OK] Proxy rehabilitado: $record_type $record_name"
                total_enabled=$((total_enabled + 1))
            else
                log "ERROR" "  [FAIL] No se pudo rehabilitar proxy para $record_name"
                any_error=true
                continue  # No eliminar del state file si fallo
            fi
        fi

        if [[ "$cf_status" -eq 0 ]]; then
            total_restored=$((total_restored + 1))
            restored_list="${restored_list}  - $(echo "$state_records" | jq -r ".[$i].type") ${record_name}"$'\n'
        fi

        # Eliminar este registro del state file INMEDIATAMENTE (crash-safe)
        new_state="$(jq --arg id "$record_id" 'map(select(.record_id != $id))' "$STATE_FILE" 2>/dev/null)" \
            && atomic_write "$STATE_FILE" "$new_state" || {
            log "ERROR" "  No se pudo actualizar state file tras rehabilitar $record_name"
            any_error=true
        }
    done

    # Si el state file quedo vacio, eliminarlo
    remaining="$(jq 'length' "$STATE_FILE" 2>/dev/null || echo 0)"
    if [[ "$remaining" -eq 0 ]]; then
        rm -f "$STATE_FILE" "${STATE_FILE%.json}_ips.json"
        log "INFO" "Todos los registros restaurados. State file eliminado."

        gone_note=""
        if [[ -n "$gone_names" ]]; then gone_note="Ya no existen en Cloudflare: $gone_names"; fi
        notify_telegram "$(cat <<EOF
🟢 <b>Proxy Cloudflare REHABILITADO</b>

$enable_reason Se ha restaurado el proxy (nube gris → naranja) en $total_restored registro(s):

<code>${restored_list}</code>
$gone_note
EOF
)"
    else
        log "WARN" "$remaining registro(s) no se pudieron rehabilitar. Se reintentara en la proxima ejecucion."
    fi
fi

log "INFO" "Hecho."
