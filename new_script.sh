#!/bin/bash
set -o pipefail

# ══════════════════════════════════════════════════════════════
#  AWGWARP Manager v0.2
#  Cloudflare WARP внутри Docker-контейнера AmneziaWG
# ══════════════════════════════════════════════════════════════

WARP_VERSION="0.2"
WARP_DIR="/etc/awgwarp-manager"
WARP_CONF="$WARP_DIR/config"
WARP_LOG="/var/log/awgwarp-manager.log"

WGCF_VERSION="2.2.32"
WGCF_BIN="/root/wgcf"
WGCF_ACCOUNT="/root/wgcf-account.toml"
WGCF_PROFILE="/root/wgcf-profile.conf"

AWG_WARP_DIR="/opt/warp"
AWG_WARP_CONF="$AWG_WARP_DIR/warp.conf"
AWG_WARP_CLIENTS="$AWG_WARP_DIR/clients.list"
AWG_MARKER_BEGIN="# --- AWGWARP-MANAGER BEGIN ---"
AWG_MARKER_END="# --- AWGWARP-MANAGER END ---"

# Soul Transfer: второй интерфейс warp2 с отдельным аккаунтом wgcf,
# таблицей маршрутизации 101 и собственным списком клиентов.
ST_IF="warp2"
ST_TABLE=101
ST_PRIO_BASE=1000
AWG_WARP2_CONF="$AWG_WARP_DIR/warp2.conf"
AWG_WARP2_CLIENTS="$AWG_WARP_DIR/clients2.list"
WGCF2_DIR="/root/wgcf2"
WGCF2_ACCOUNT="$WGCF2_DIR/wgcf-account.toml"
WGCF2_PROFILE="$WGCF2_DIR/wgcf-profile.conf"

# systemd-юнит UDP-relay на хосте (socat): пересылает UDP с IPv4-адреса,
# видимого контейнеру, на IPv6-endpoint второго интерфейса.
ST_RELAY_UNIT="awgwarp-st-relay"
ST_RELAY_SERVICE_FILE="/etc/systemd/system/${ST_RELAY_UNIT}.service"

# Relay основного интерфейса из прежних версий (нужен только для очистки).
AWG_RELAY_UNIT="awgwarp-ipv6-relay"
AWG_RELAY_SERVICE_FILE="/etc/systemd/system/${AWG_RELAY_UNIT}.service"


RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
YELLOW='\033[1;33m'; MAGENTA='\033[0;35m'; WHITE='\033[1;37m'
BLUE='\033[1;34m'; DIM='\033[2m'; NC='\033[0m'

MY_IP=""

CONTAINER=""
AWG_VPN_CONF=""
AWG_VPN_IF=""
AWG_VPN_QUICK_CMD=""
AWG_CLIENTS_TABLE=""
AWG_START_SH=""
AWG_SUBNET=""
AWG_WARP_EXIT_IP=""
declare -a AWG_SELECTED_IPS=()
declare -a AWG_SELECTED_IPS2=()
declare -a AWG_CLIENT_IPS=()
declare -A AWG_CLIENT_NAMES=()

# ═══════════════════════════════════════════════════════════════
#  CONFIG
# ═══════════════════════════════════════════════════════════════

init_config() {
    mkdir -p "$WARP_DIR"
    if [ ! -f "$WARP_CONF" ]; then
        cat > "$WARP_CONF" <<'CONF'
CONTAINER=""
WARP_LICENSE_KEY=""
WARP_PLAN="free"
WGCF_ORIGINAL_LICENSE=""
WARP_LICENSE_ASKED="0"
WARP_ENDPOINT_OVERRIDE=""
ST_ENDPOINT_OVERRIDE=""
ST_RELAY_ENABLED="0"
ST_ENDPOINT_REAL=""
ST_RELAY_PORT=""
ST_RELAY_GATEWAY=""
CONF
    fi
    source "$WARP_CONF"
}

save_config_val() {
    local key="$1" value="$2"
    if grep -q "^${key}=" "$WARP_CONF" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=\"${value}\"|" "$WARP_CONF"
    else
        echo "${key}=\"${value}\"" >> "$WARP_CONF"
    fi
    source "$WARP_CONF"
}

# ═══════════════════════════════════════════════════════════════
#  LOGGING / SYSTEM
# ═══════════════════════════════════════════════════════════════

log_action() { :; }

check_root() {
    [ "$EUID" -ne 0 ] && { echo -e "${RED}[ERROR] Запустите от root!${NC}"; exit 1; }
}

check_deps() {
    for cmd in jq curl; do
        if ! command -v "$cmd" &>/dev/null; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y > /dev/null 2>&1
            apt-get install -y jq curl > /dev/null 2>&1
            break
        fi
    done
}

get_my_ip() {
    MY_IP=$(curl -s4 --max-time 5 ifconfig.me 2>/dev/null || echo "N/A")
}

# ═══════════════════════════════════════════════════════════════
#  AMNEZIA BACKEND — WARP via wgcf (WireGuard inside Docker)
# ═══════════════════════════════════════════════════════════════

awg_pick_container() {
    if [ -n "${CONTAINER:-}" ]; then
        docker exec "$CONTAINER" sh -c "true" 2>/dev/null && return 0
        CONTAINER=""
    fi

    local -a containers=()
    mapfile -t containers < <(docker ps --format '{{.Names}}' | grep -E '^amnezia-awg2$|^amnezia-awg$' 2>/dev/null || true)

    if [ ${#containers[@]} -eq 0 ]; then
        mapfile -t containers < <(docker ps --format '{{.Names}}' 2>/dev/null | grep -i "amnezia" || true)
    fi

    if [ ${#containers[@]} -eq 0 ]; then
        echo -e "${RED}Контейнеры amnezia-awg / amnezia-awg2 не найдены.${NC}"
        echo -e "${WHITE}Убедитесь, что AmneziaWG запущен через Docker.${NC}"
        return 1
    elif [ ${#containers[@]} -eq 1 ]; then
        CONTAINER="${containers[0]}"
    else
        echo -e "\n${CYAN}Доступные контейнеры:${NC}"
        local i=1
        for c in "${containers[@]}"; do echo -e "  ${GREEN}$i)${NC} $c"; ((i++)); done
        echo -e "  ${DIM}0) Отмена${NC}"
        while true; do
            read -p "Выберите контейнер: " ch
            [ "$ch" = "0" ] && return 1
            [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#containers[@]} )) && { CONTAINER="${containers[$((ch-1))]}"; break; }
        done
    fi
    save_config_val "CONTAINER" "$CONTAINER"
    return 0
}

awg_load_container_data() {
    if [ "$CONTAINER" = "amnezia-awg2" ]; then
        AWG_VPN_CONF="/opt/amnezia/awg/awg0.conf"
        AWG_VPN_IF="awg0"
        AWG_VPN_QUICK_CMD="awg-quick"
    else
        AWG_VPN_CONF="/opt/amnezia/awg/wg0.conf"
        AWG_VPN_IF="wg0"
        AWG_VPN_QUICK_CMD="wg-quick"
    fi

    AWG_CLIENTS_TABLE="/opt/amnezia/awg/clientsTable"
    AWG_START_SH="/opt/amnezia/start.sh"

    docker exec "$CONTAINER" sh -c "[ -f '$AWG_VPN_CONF' ]" 2>/dev/null || {
        for f in /opt/amnezia/awg/wg0.conf /opt/amnezia/awg/awg0.conf /etc/wireguard/wg0.conf; do
            if docker exec "$CONTAINER" sh -c "[ -f '$f' ]" 2>/dev/null; then
                AWG_VPN_CONF="$f"
                break
            fi
        done
    }

    docker exec "$CONTAINER" sh -c "[ -f '$AWG_VPN_CONF' ]" 2>/dev/null || {
        echo -e "${RED}Не найден конфиг VPN в контейнере: $AWG_VPN_CONF${NC}"
        return 1
    }

    AWG_SUBNET=$(docker exec "$CONTAINER" sh -c "sed -n 's/^Address = \(.*\)$/\1/p' '$AWG_VPN_CONF' | head -n1 | cut -d',' -f1" 2>/dev/null | tr -d '\r')
    return 0
}

# Выводит внешний IP, который видит интерфейс $1 (по умолчанию warp).
awg_exit_ip() {
    local ifc="${1:-warp}"
    docker exec "$CONTAINER" sh -c "ip addr show $ifc >/dev/null 2>&1" 2>/dev/null || return 0
    docker exec "$CONTAINER" sh -c \
        "curl -s --interface $ifc --connect-timeout 3 https://ifconfig.me 2>/dev/null || true" | tr -d '\r\n'
}

awg_detect_warp_exit_ip() {
    AWG_WARP_EXIT_IP=$(awg_exit_ip warp)
}

is_warp_installed_awg() {
    docker exec "$CONTAINER" sh -c "[ -f '$AWG_WARP_CONF' ]" 2>/dev/null
}

is_warp_running_awg() {
    docker exec "$CONTAINER" sh -c "ip addr show warp >/dev/null 2>&1" 2>/dev/null
}

is_warp2_installed() {
    docker exec "$CONTAINER" sh -c "[ -f '$AWG_WARP2_CONF' ]" 2>/dev/null
}

is_warp2_running() {
    docker exec "$CONTAINER" sh -c "ip addr show $ST_IF >/dev/null 2>&1" 2>/dev/null
}

get_warp_status_awg() {
    if ! is_warp_installed_awg; then echo "Не установлен"; return; fi
    local base; is_warp_running_awg && base="Подключён" || base="Отключён"
    local plan_label="Free"
    if [ -n "${WARP_LICENSE_KEY:-}" ]; then
        if [ "${WARP_PLAN:-free}" = "plus" ]; then
            plan_label="WARP+"
        else
            plan_label="WARP+?"
        fi
    fi
    echo "${base} (${plan_label})"
}

awg_backup() {
    local ts; ts=$(date +%Y%m%d-%H%M%S)
    docker exec "$CONTAINER" sh -c "
        [ -f '$AWG_VPN_CONF' ] && cp '$AWG_VPN_CONF' '${AWG_VPN_CONF}.bak-${ts}'
        [ -f '$AWG_CLIENTS_TABLE' ] && cp '$AWG_CLIENTS_TABLE' '${AWG_CLIENTS_TABLE}.bak-${ts}'
        [ -f '$AWG_START_SH' ] && cp '$AWG_START_SH' '${AWG_START_SH}.bak-${ts}'
        [ -f '$AWG_START_SH' ] && [ ! -f /opt/amnezia/start.sh.final-backup ] && cp '$AWG_START_SH' /opt/amnezia/start.sh.final-backup
    " >/dev/null 2>&1
    log_action "AWG BACKUP: $ts"
}

# Скачивает файл по IPv4 через curl (фолбэк — wget), с ретраями.
robust_download() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -4 -fsSL --connect-timeout 10 --retry 2 --retry-delay 2 -o "$out" "$url" 2>/dev/null && return 0
    fi
    wget -4 -q --timeout=15 --tries=2 -O "$out" "$url" 2>/dev/null && return 0
    return 1
}

awg_install_wgcf() {
    if [ -x "$WGCF_BIN" ]; then return 0; fi
    local arch; arch=$(uname -m)
    local wa=""
    case "$arch" in
        x86_64) wa="amd64" ;; aarch64) wa="arm64" ;; armv7l) wa="armv7" ;;
        *) echo -e "${RED}Архитектура не поддерживается: $arch${NC}"; return 1 ;;
    esac
    local url="https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}/wgcf_${WGCF_VERSION}_linux_${wa}"
    if ! robust_download "$url" "$WGCF_BIN"; then
        rm -f "$WGCF_BIN"
        echo -e "${RED}Не удалось скачать wgcf (v${WGCF_VERSION}).${NC}"
        echo -e "${YELLOW}URL: ${url}${NC}"
        echo -e "${YELLOW}Похоже на проблему с сетью сервера: нерабочий IPv6 (уже пробовали -4),${NC}"
        echo -e "${YELLOW}блокировка objects.githubusercontent.com файрволом/провайдером, либо DNS.${NC}"
        echo -e "${YELLOW}Проверьте вручную: curl -4 -v -o /dev/null \"${url}\"${NC}"
        return 1
    fi
    chmod +x "$WGCF_BIN"
}

awg_ensure_account() {
    local fresh=0
    if [ ! -f "$WGCF_ACCOUNT" ]; then
        echo -e "${YELLOW}Регистрация WARP через wgcf...${NC}"
        (cd /root && yes | ./wgcf register 2>/dev/null)
        fresh=1
    fi
    [ -f "$WGCF_ACCOUNT" ] || { echo -e "${RED}Не создан $WGCF_ACCOUNT${NC}"; return 1; }

    # Сохраняет исходный license_key аккаунта в WGCF_ORIGINAL_LICENSE
    # (используется при откате на Free).
    if [ "$fresh" -eq 1 ] || [ -z "${WGCF_ORIGINAL_LICENSE:-}" ]; then
        if [ "$fresh" -eq 1 ] || [ "${WARP_PLAN:-free}" != "plus" ]; then
            local lic; lic=$(awg_get_current_license)
            [ -n "$lic" ] && save_config_val "WGCF_ORIGINAL_LICENSE" "$lic"
        fi
    fi
    return 0
}

# ── WARP+ License helpers ────────────────────────────────────────

awg_get_current_license() {
    [ -f "$WGCF_ACCOUNT" ] || return 1
    sed -n "s/^license_key[[:space:]]*=[[:space:]]*['\"]\\(.*\\)['\"].*/\\1/p" "$WGCF_ACCOUNT" 2>/dev/null | head -1
}

awg_set_license_key() {
    local key="$1"
    [ -f "$WGCF_ACCOUNT" ] || return 1
    if grep -qE "^license_key" "$WGCF_ACCOUNT" 2>/dev/null; then
        sed -i "s|^license_key.*|license_key = '${key}'|" "$WGCF_ACCOUNT"
    else
        echo "license_key = '${key}'" >> "$WGCF_ACCOUNT"
    fi
}

awg_wgcf_update() {
    (cd /root && yes | ./wgcf update 2>&1)
}

# Выводит trace Cloudflare, полученный через интерфейс $1 (по умолчанию warp).
awg_trace() {
    docker exec "$CONTAINER" sh -c "curl -s --interface ${1:-warp} --connect-timeout 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null"
}

awg_detect_warp_plan() {
    [ -z "${CONTAINER:-}" ] && { echo "unknown"; return; }
    local trace
    trace=$(awg_trace "${1:-warp}")
    if echo "$trace" | grep -q "warp=plus"; then echo "plus"
    elif echo "$trace" | grep -q "warp=on"; then echo "free"
    else echo "unknown"; fi
}

# Выводит код страны выхода (поле loc из trace) для интерфейса $1.
awg_detect_warp_loc() {
    awg_trace "${1:-warp}" | tr -d '\r' | sed -n 's/^loc=//p' | head -1
}

# Проверяет, что интерфейс $2 (по умолчанию warp) получает ответ от
# Cloudflare (до $1 попыток, по умолчанию 3). Выводит "plus"/"free";
# если связи нет — "unknown" и код возврата 1.
awg_wait_warp_connectivity() {
    local tries="${1:-3}" ifc="${2:-warp}" i plan
    for ((i = 1; i <= tries; i++)); do
        plan=$(awg_detect_warp_plan "$ifc")
        if [ "$plan" != "unknown" ]; then
            echo "$plan"
            return 0
        fi
        [ "$i" -lt "$tries" ] && sleep 2
    done
    echo "unknown"
    return 1
}

# Полная настройка WARP: пересоздаёт аккаунт wgcf (при $2=1 или непустом
# License Key), привязывает License Key, генерирует профиль и warp.conf,
# поднимает интерфейс, определяет план, применяет правила клиентов.
# Если Cloudflare отклонил лицензию — откат на Free (awg_fallback_to_free).
#   $1 — License Key ("" = Free)
#   $2 — "1" = принудительно пересоздать аккаунт wgcf
awg_do_provision() {
    local lic_key="$1" force_fresh="${2:-0}"

    if [ "$force_fresh" = "1" ] || [ -n "$lic_key" ]; then
        docker exec "$CONTAINER" sh -c "wg-quick down '$AWG_WARP_CONF' 2>/dev/null || true" 2>/dev/null
        rm -f "$WGCF_ACCOUNT"
        save_config_val "WGCF_ORIGINAL_LICENSE" ""
    fi

    awg_ensure_account || return 1

    if [ -n "$lic_key" ]; then
        echo -e "${YELLOW}  [*]${NC} Привязка License Key (до первого подключения)..."
        awg_set_license_key "$lic_key"
        local out; out=$(awg_wgcf_update)
        if echo "$out" | grep -qiE "error|invalid|fail|not[[:space:]]*found|unauthorized"; then
            echo -e "${RED}    ✗ Cloudflare отклонил лицензию (ошибка API), откат на Free.${NC}"
            awg_fallback_to_free
            return 1
        fi
        echo -e "${GREEN}    ✓ Ключ принят Cloudflare${NC}"
    fi

    awg_generate_profile || return 1
    local ep; ep=$(awg_resolve_endpoint) || return 1
    awg_build_warp_conf "$ep"
    awg_warp_up || return 1

    local plan="free"
    if [ -n "$lic_key" ]; then
        plan=$(awg_wait_warp_connectivity 3)
        if [ "$plan" != "plus" ]; then
            echo -e "${YELLOW}  ⚠ Лицензия принята Cloudflare, но trace пока показывает «${plan:-unknown}».${NC}"
            echo -e "${YELLOW}    Конфигурация с лицензией сохранена как есть — статус можно перепроверить позже (меню License → «Перепроверить статус»).${NC}"
        fi
    fi

    WARP_PLAN="$plan"; save_config_val "WARP_PLAN" "$plan"
    awg_apply_rules
    awg_patch_start_sh
    awg_detect_warp_exit_ip
    log_action "AWG PROVISION: plan=${WARP_PLAN}, license_key_set=$([ -n "$lic_key" ] && echo 1 || echo 0), ip=${AWG_WARP_EXIT_IP:-N/A}"
    return 0
}

# Откат на Free: восстанавливает исходный license_key аккаунта,
# пересобирает профиль и warp.conf, поднимает интерфейс.
awg_fallback_to_free() {
    echo -e "${YELLOW}  [*] Откат на бесплатный WARP (Free)...${NC}"
    if [ -f "$WGCF_ACCOUNT" ]; then
        local orig="${WGCF_ORIGINAL_LICENSE:-}"
        if [ -n "$orig" ]; then
            awg_set_license_key "$orig"
            awg_wgcf_update >/dev/null 2>&1
        fi
        awg_generate_profile >/dev/null 2>&1
        local ep; ep=$(awg_resolve_endpoint 2>/dev/null)
        if [ -n "$ep" ]; then
            awg_build_warp_conf "$ep"
            awg_warp_up >/dev/null 2>&1
        fi
    fi
    WARP_PLAN="free"; save_config_val "WARP_PLAN" "free"
    awg_detect_warp_exit_ip
    log_action "AWG LICENSE: fallback to Free, ip=${AWG_WARP_EXIT_IP:-N/A}"
    echo -e "${GREEN}    ✓ Free активен.${NC}"
}

awg_generate_profile() {
    (cd /root && yes | ./wgcf generate 2>/dev/null)
    [ -f "$WGCF_PROFILE" ] || { echo -e "${RED}Не создан профиль.${NC}"; return 1; }
}

# Выводит endpoint: заданный вручную ($1, по умолчанию WARP_ENDPOINT_OVERRIDE)
# или автоматический (DNS engage.cloudflareclient.com).
awg_resolve_endpoint() {
    local ov="${1-${WARP_ENDPOINT_OVERRIDE:-}}"
    if [ -n "$ov" ]; then
        echo "$ov"
        return 0
    fi
    local ep; ep=$(getent ahostsv4 engage.cloudflareclient.com 2>/dev/null | awk 'NR==1{print $1}')
    [ -z "$ep" ] && { echo -e "${RED}Не удалось определить IP endpoint.${NC}"; return 1; }
    echo "${ep}:2408"
}

# Выводит endpoint из конфига интерфейса ($1 — путь, по умолчанию warp.conf).
awg_get_active_endpoint() {
    local conf="${1:-$AWG_WARP_CONF}"
    docker exec "$CONTAINER" sh -c "awk -F' = ' '/^Endpoint/{print \$2}' '$conf'" 2>/dev/null
}

# Проверяет формат endpoint: IPv4:PORT или [IPv6]:PORT, порт 1-65535.
awg_is_valid_endpoint() {
    local val="$1" port
    if [[ "$val" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
        port="${BASH_REMATCH[2]}"
    elif [[ "$val" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}):([0-9]{1,5})$ ]]; then
        port="${BASH_REMATCH[3]}"
    else
        return 1
    fi
    (( port >= 1 && port <= 65535 ))
}

# Меняет endpoint и перезапускает контейнер. После рестарта
# проверяется реальный handshake; если endpoint не отвечает — автооткат
# на предыдущий рабочий. Рестарт на пару секунд обрывает ВСЕ VPN-соединения.
#   $1 — "ip:port" / "[ipv6]:port" или "" (автоматический, DNS engage.cloudflareclient.com)
awg_set_endpoint() {
    local val="$1"
    local prev_val="${WARP_ENDPOINT_OVERRIDE:-}"

    is_warp_installed_awg || { save_config_val "WARP_ENDPOINT_OVERRIDE" "$val"; return 0; }

    save_config_val "WARP_ENDPOINT_OVERRIDE" "$val"
    local ep; ep=$(awg_resolve_endpoint) || { save_config_val "WARP_ENDPOINT_OVERRIDE" "$prev_val"; return 1; }
    awg_build_warp_conf "$ep"
    awg_reload_warp_interface || { save_config_val "WARP_ENDPOINT_OVERRIDE" "$prev_val"; return 1; }

    echo -e "${YELLOW}  [*]${NC} Проверка реальной связи через новый endpoint..."
    local plan; plan=$(awg_wait_warp_connectivity 3)
    if [ "$plan" = "unknown" ]; then
        echo -e "${RED}    ✗ Endpoint не отвечает. Откатываюсь на предыдущий (${prev_val:-автоматический}).${NC}"
        save_config_val "WARP_ENDPOINT_OVERRIDE" "$prev_val"
        local ep2; ep2=$(awg_resolve_endpoint 2>/dev/null)
        if [ -n "$ep2" ]; then
            awg_build_warp_conf "$ep2"
            awg_reload_warp_interface >/dev/null 2>&1
        fi
        awg_apply_rules
        awg_patch_start_sh
        awg_detect_warp_exit_ip
        log_action "AWG ENDPOINT: ${val:-auto} FAILED (no handshake), rolled back to ${prev_val:-auto}"
        return 1
    fi
    echo -e "${GREEN}    ✓ Endpoint рабочий (статус: $([ "$plan" = "plus" ] && echo WARP+ || echo Free))${NC}"
    local loc; loc=$(awg_detect_warp_loc)
    [ -n "$loc" ] && echo -e "      ${WHITE}Страна выхода: ${CYAN}${loc}${NC}"

    WARP_PLAN="$plan"; save_config_val "WARP_PLAN" "$plan"
    awg_apply_rules
    awg_patch_start_sh
    awg_detect_warp_exit_ip
    log_action "AWG ENDPOINT: set to ${val:-auto} (resolved: ${ep}), connectivity=ok"
    return 0
}

# ── IPv6-endpoint Soul Transfer через локальный UDP-relay (socat) ────────
# В warp2.conf прописывается IPv4 gateway контейнера; systemd-сервис на
# хосте пересылает UDP с этого адреса на IPv6-endpoint через socat.

# Выводит IPv4 default gateway контейнера.
awg_get_container_gateway() {
    docker exec "$CONTAINER" sh -c "ip route show default 2>/dev/null | awk '/default/ {print \$3; exit}'" 2>/dev/null
}

# Выводит первый свободный UDP-порт на хосте начиная с 62408.
awg_find_free_udp_port() {
    local port=62408
    while ss -uln 2>/dev/null | awk '{print $5}' | grep -q ":${port}\$"; do
        port=$((port + 1))
        [ "$port" -gt 65535 ] && return 1
    done
    echo "$port"
}

awg2_relay_is_active() {
    systemctl is-active --quiet "$ST_RELAY_UNIT" 2>/dev/null
}

# Проверяет наличие socat; если его нет — предлагает установить.
# Возвращает 1, если пользователь отказался или установка не удалась.
awg_ensure_socat() {
    command -v socat &>/dev/null && return 0
    echo -e "\n${YELLOW}Для IPv6-endpoint нужен пакет 'socat' (локальный UDP-relay) — сейчас он не установлен.${NC}"
    read -p "  Установить socat? (y/n): " ans
    if [[ "$ans" != "y" ]]; then
        echo -e "${RED}Отменено — socat не установлен, endpoint не изменён.${NC}"
        return 1
    fi
    echo -e "${CYAN}Устанавливаю socat...${NC}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1
    apt-get install -y socat >/dev/null 2>&1
    if ! command -v socat &>/dev/null; then
        echo -e "${RED}Не удалось установить socat. Endpoint не изменён.${NC}"
        return 1
    fi
    echo -e "${GREEN}socat установлен.${NC}"
    return 0
}

# Создаёт/обновляет systemd-relay: слушает на gateway контейнера и
# пересылает UDP на IPv6-адрес $1 ("[ipv6]:port"). При успехе выводит
# "gateway:port", при ошибке возвращает 1 без вывода.
awg2_setup_relay() {
    local target="$1"
    local gw port

    gw=$(awg_get_container_gateway)
    if [ -z "$gw" ]; then
        echo -e "${RED}Не удалось определить gateway контейнера (docker network) — relay не создан.${NC}" >&2
        return 1
    fi

    # Если relay уже настроен на этот gateway — использует прежний порт.
    if [ "${ST_RELAY_ENABLED:-0}" = "1" ] && [ "${ST_RELAY_GATEWAY:-}" = "$gw" ] && [ -n "${ST_RELAY_PORT:-}" ]; then
        port="$ST_RELAY_PORT"
    else
        port=$(awg_find_free_udp_port)
        if [ -z "$port" ]; then
            echo -e "${RED}Не нашёл свободный UDP-порт для relay.${NC}" >&2
            return 1
        fi
    fi

    cat > "$ST_RELAY_SERVICE_FILE" <<EOF
[Unit]
Description=AWGWARP Soul Transfer relay: ${gw}:${port} (IPv4, docker) -> ${target} (IPv6)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/socat -T60 UDP4-LISTEN:${port},bind=${gw},reuseaddr,fork UDP6:${target}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "$ST_RELAY_UNIT" >/dev/null 2>&1
    systemctl restart "$ST_RELAY_UNIT" >/dev/null 2>&1
    sleep 1

    if ! awg2_relay_is_active; then
        echo -e "${RED}Relay-сервис не запустился (journalctl -u ${ST_RELAY_UNIT} для деталей).${NC}" >&2
        return 1
    fi
    if ! ss -uln 2>/dev/null | grep -q "${gw}:${port}"; then
        echo -e "${RED}Relay запущен, но не слушает ${gw}:${port} — что-то не так.${NC}" >&2
        return 1
    fi

    save_config_val "ST_RELAY_ENABLED" "1"
    save_config_val "ST_RELAY_PORT" "$port"
    save_config_val "ST_RELAY_GATEWAY" "$gw"
    save_config_val "ST_ENDPOINT_REAL" "$target"

    echo "${gw}:${port}"
    return 0
}

# Останавливает и удаляет systemd-relay, очищает связанные поля конфига.
awg2_teardown_relay() {
    systemctl disable --now "$ST_RELAY_UNIT" >/dev/null 2>&1
    rm -f "$ST_RELAY_SERVICE_FILE"
    systemctl daemon-reload >/dev/null 2>&1
    save_config_val "ST_RELAY_ENABLED" "0"
    save_config_val "ST_ENDPOINT_REAL" ""
    save_config_val "ST_RELAY_PORT" ""
    save_config_val "ST_RELAY_GATEWAY" ""
}

# Relay основного интерфейса из прежних версий: проверка и очистка.
awg_relay_is_active() {
    systemctl is-active --quiet "$AWG_RELAY_UNIT" 2>/dev/null
}

awg_teardown_legacy_relay() {
    systemctl disable --now "$AWG_RELAY_UNIT" >/dev/null 2>&1
    rm -f "$AWG_RELAY_SERVICE_FILE"
    systemctl daemon-reload >/dev/null 2>&1
    save_config_val "WARP_RELAY_ENABLED" "0"
    save_config_val "WARP_ENDPOINT_REAL" ""
    save_config_val "WARP_RELAY_PORT" ""
    save_config_val "WARP_RELAY_GATEWAY" ""
}

# Записывает WireGuard-конфиг интерфейса в контейнер.
#   $1 — endpoint
#   $2 — профиль wgcf на хосте (по умолчанию основной)
#   $3 — путь конфига в контейнере (по умолчанию warp.conf)
#   $4 — имя копии профиля в контейнере
awg_build_warp_conf() {
    local endpoint="$1" profile="${2:-$WGCF_PROFILE}" conf="${3:-$AWG_WARP_CONF}" cpname="${4:-wgcf-profile.conf}"
    local pk pub addr
    pk=$(awk -F' = ' '/^PrivateKey = /{print $2}' "$profile")
    pub=$(awk -F' = ' '/^PublicKey = /{print $2}' "$profile")
    addr=$(awk -F' = ' '/^Address = /{print $2}' "$profile" | cut -d',' -f1)

    docker exec "$CONTAINER" sh -c "mkdir -p '$AWG_WARP_DIR'"
    docker cp "$profile" "${CONTAINER}:${AWG_WARP_DIR}/${cpname}" 2>/dev/null
    docker exec "$CONTAINER" sh -c "cat > '$conf' <<'WARPEOF'
[Interface]
PrivateKey = ${pk}
Address = ${addr}
MTU = 1280
Table = off

[Peer]
PublicKey = ${pub}
AllowedIPs = 0.0.0.0/0
Endpoint = ${endpoint}
PersistentKeepalive = 25
WARPEOF
chmod 600 '$conf'"
}

# Поднимает интерфейс: $1 — конфиг (по умолчанию warp.conf), $2 — имя интерфейса.
awg_warp_up() {
    local conf="${1:-$AWG_WARP_CONF}" ifc="${2:-warp}"
    docker exec "$CONTAINER" sh -c "wg-quick down '$conf' >/dev/null 2>&1 || true"
    docker exec "$CONTAINER" sh -c "wg-quick up '$conf'" || { echo -e "${RED}wg-quick up не удался.${NC}"; return 1; }
    docker exec "$CONTAINER" sh -c "ip addr show $ifc >/dev/null 2>&1" || { echo -e "${RED}Интерфейс $ifc не поднялся.${NC}"; return 1; }
}

# Перезапускает контейнер и ждёт, пока он начнёт отвечать (до 15 с).
awg_reload_warp_interface() {
    docker restart "$CONTAINER" >/dev/null 2>&1
    local a=0
    while [ "$a" -lt 15 ]; do
        docker exec "$CONTAINER" sh -c "true" 2>/dev/null && return 0
        sleep 1; ((a++))
    done
    if docker exec "$CONTAINER" sh -c "true" 2>/dev/null; then
        return 0
    fi
    echo -e "${RED}Контейнер не отвечает после рестарта.${NC}"
    return 1
}

install_warp_awg() {
    clear; echo -e "\n${CYAN}━━━ Установка WARP (AmneziaWG) ━━━${NC}\n"
    if is_warp_installed_awg && is_warp_running_awg; then
        echo -e "${YELLOW}WARP уже установлен и работает.${NC}"; read -p "Enter..."; return
    fi
    if is_warp_installed_awg && ! is_warp_running_awg; then
        echo -e "${YELLOW}[*] WARP установлен, поднимаю интерфейс...${NC}"
        awg_warp_up && echo -e "${GREEN}  ✓ warp поднят${NC}" || echo -e "${RED}  Ошибка${NC}"
        read -p "Enter..."; return
    fi

    echo -e "${YELLOW}[1/4]${NC} Бэкап контейнера..."
    awg_backup; echo -e "${GREEN}  ✓${NC}"

    echo -e "${YELLOW}[2/4]${NC} Скачиваю wgcf..."
    awg_install_wgcf || { read -p "Enter..."; return; }; echo -e "${GREEN}  ✓${NC}"

    # Запрос WARP+ License Key (один раз, до регистрации аккаунта).
    # В конфиг ключ сохраняется только после принятия Cloudflare.
    local lic_key="${WARP_LICENSE_KEY:-}"
    if [ -z "$lic_key" ] && [ "${WARP_LICENSE_ASKED:-0}" != "1" ]; then
        save_config_val "WARP_LICENSE_ASKED" "1"
        echo ""
        read -p "$(echo -e "${CYAN}Есть лицензионный ключ WARP+? (y/n): ${NC}")" has_lic
        if [[ "$has_lic" == "y" ]]; then
            read -p "Введите WARP+ License Key: " lic_key
            lic_key=$(echo "$lic_key" | xargs)
        fi
    fi

    echo -e "${YELLOW}[3/4]${NC} Регистрация аккаунта, привязка лицензии и подключение..."
    if awg_do_provision "$lic_key" 0; then
        if [ -z "$lic_key" ]; then
            echo -e "${GREEN}  ✓ Free активен${NC}"
        else
            save_config_val "WARP_LICENSE_KEY" "$lic_key"
            if [ "${WARP_PLAN:-free}" = "plus" ]; then
                echo -e "${GREEN}  ✓ WARP+ активирован и подтверждён${NC}"
            else
                echo -e "${YELLOW}  ⚠ Лицензия принята Cloudflare, но статус пока показывает Free — перепроверьте позже через «Настройки WARP»${NC}"
            fi
        fi
    else
        save_config_val "WARP_LICENSE_KEY" ""
        echo -e "${RED}  ✗ Cloudflare отклонил ключ — он НЕ сохранён, работает Free. Введите ключ заново через «Настройки WARP»${NC}"
    fi

    echo -e "${YELLOW}[4/4]${NC} Готово."
    awg_detect_warp_exit_ip
    [ -n "$AWG_WARP_EXIT_IP" ] && echo -e "\n  ${WHITE}WARP IP: ${GREEN}${AWG_WARP_EXIT_IP}${NC}"

    echo -e "\n${GREEN}WARP установлен! Управление клиентами — п.7.${NC}"
    log_action "AWG INSTALL: warp_ip=${AWG_WARP_EXIT_IP}, plan=${WARP_PLAN:-free}"
    read -p "Enter..."
}

start_warp_awg() {
    is_warp_installed_awg || { echo -e "\n${RED}WARP не установлен (п.1).${NC}"; read -p "Enter..."; return; }
    is_warp_running_awg && { echo -e "\n${YELLOW}Уже работает.${NC}"; read -p "Enter..."; return; }
    echo -e "\n${YELLOW}Поднимаю warp...${NC}"
    if awg_warp_up; then
        echo -e "${GREEN}[OK] WARP подключён.${NC}"; log_action "AWG START"
    else
        echo -e "${RED}Ошибка.${NC}"
    fi
    read -p "Enter..."
}

stop_warp_awg() {
    is_warp_running_awg || { echo -e "\n${YELLOW}Уже остановлен.${NC}"; read -p "Enter..."; return; }
    docker exec "$CONTAINER" sh -c "wg-quick down '$AWG_WARP_CONF' 2>/dev/null || true"
    echo -e "${GREEN}[OK] WARP остановлен.${NC}"; log_action "AWG STOP"
    read -p "Enter..."
}

rekey_warp_awg() {
    is_warp_installed_awg || { echo -e "\n${RED}WARP не установлен.${NC}"; read -p "Enter..."; return; }
    echo -e "\n${CYAN}━━━ Перевыпуск ключа WARP (AmneziaWG) ━━━${NC}\n"
    echo -e "${WHITE}Это создаст НОВЫЙ аккаунт wgcf (текущий wgcf-account.toml будет заменён).${NC}"
    read -p "Продолжить? (y/n): " c; [[ "$c" != "y" ]] && return

    echo -e "\n${YELLOW}[*]${NC} Пересоздаю аккаунт, подключаю, восстанавливаю лицензию..."
    if awg_do_provision "${WARP_LICENSE_KEY:-}" 1; then
        if [ -z "${WARP_LICENSE_KEY:-}" ]; then
            echo -e "${GREEN}  ✓ Free (лицензия не задана)${NC}"
        elif [ "${WARP_PLAN:-free}" = "plus" ]; then
            echo -e "${GREEN}  ✓ WARP+ переприменён и подтверждён${NC}"
        else
            echo -e "${YELLOW}  ⚠ Лицензия переприменена, но статус пока показывает Free — перепроверьте позже через «Настройки WARP»${NC}"
        fi
    else
        echo -e "${RED}  ✗ Cloudflare отклонил ключ, остаётся Free${NC}"
    fi

    echo -e "${GREEN}  ✓ Готово!${NC}"
    [ -n "$AWG_WARP_EXIT_IP" ] && echo -e "  ${WHITE}Новый WARP IP: ${GREEN}${AWG_WARP_EXIT_IP}${NC}"
    read -p "Enter..."
}

show_status_awg() {
    clear; echo -e "\n${CYAN}━━━ Статус WARP (AmneziaWG) ━━━${NC}\n"
    echo -e "  ${WHITE}Контейнер: ${CYAN}${CONTAINER}${NC}"
    echo -e "  ${WHITE}Подсеть:   ${CYAN}${AWG_SUBNET:-N/A}${NC}"
    local st; st=$(get_warp_status_awg)
    local sc="$RED"; [[ "$st" == "Подключён"* ]] && sc="$GREEN"; [[ "$st" == "Отключён"* ]] && sc="$YELLOW"
    echo -e "  ${WHITE}WARP:      ${sc}${st}${NC}"
    local plan_label="${YELLOW}Free${NC}"
    if [ -n "${WARP_LICENSE_KEY:-}" ]; then
        if [ "${WARP_PLAN:-free}" = "plus" ]; then
            plan_label="${GREEN}WARP+${NC}"
        else
            plan_label="${YELLOW}Лицензия применена, Cloudflare пока сообщает Free${NC}"
        fi
    fi
    echo -e "  ${WHITE}План:      $(echo -e "$plan_label")"
    if [ -n "${WARP_LICENSE_KEY:-}" ]; then
        echo -e "  ${WHITE}License:   ${CYAN}${WARP_LICENSE_KEY:0:4}****${WARP_LICENSE_KEY: -4}${NC}"
    fi
    echo -e "  ${WHITE}Реальный IP: ${GREEN}${MY_IP}${NC}"
    awg_detect_warp_exit_ip
    [ -n "$AWG_WARP_EXIT_IP" ] && echo -e "  ${WHITE}WARP IP:   ${GREEN}${AWG_WARP_EXIT_IP}${NC}"
    if is_warp_running_awg; then
        local loc; loc=$(awg_detect_warp_loc)
        [ -n "$loc" ] && echo -e "  ${WHITE}Страна:    ${GREEN}${loc}${NC}"
    fi

    awg_load_clients
    echo -e "\n  ${WHITE}Клиентов в WARP: ${CYAN}${#AWG_SELECTED_IPS[@]}${NC}"
    if [ ${#AWG_SELECTED_IPS[@]} -gt 0 ]; then
        awg_parse_clients_table
        for ip in "${AWG_SELECTED_IPS[@]}"; do
            echo -e "    ${GREEN}●${NC} $(awg_format_label "$ip")"
        done
    fi

    if is_warp2_installed; then
        local st2_label="${YELLOW}Отключён${NC}" st2_loc=""
        if is_warp2_running; then
            st2_label="${GREEN}Подключён${NC}"
            st2_loc=$(awg_detect_warp_loc "$ST_IF")
        fi
        echo -e "\n  ${WHITE}Soul Transfer: $(echo -e "$st2_label")${WHITE}${st2_loc:+, страна: ${CYAN}${st2_loc}${WHITE}}, клиентов: ${CYAN}${#AWG_SELECTED_IPS2[@]}${NC}"
        if [ ${#AWG_SELECTED_IPS2[@]} -gt 0 ]; then
            awg_parse_clients_table
            for ip in "${AWG_SELECTED_IPS2[@]}"; do
                echo -e "    ${BLUE}●${NC} $(awg_format_label "$ip")"
            done
        fi
    fi

    if is_warp_running_awg; then
        echo -e "\n  ${CYAN}── wg show warp ──${NC}"
        docker exec "$CONTAINER" sh -c "wg show warp 2>/dev/null" | while IFS= read -r l; do echo -e "  ${WHITE}$l${NC}"; done
    fi
    echo ""; read -p "Enter..."
}

uninstall_awg() {
    echo -e "\n${YELLOW}Удаление WARP (AmneziaWG)...${NC}\n"

    if is_warp2_installed; then
        awg2_remove 1
        echo -e "  ${GREEN}✓${NC}  Soul Transfer удалён"
    fi
    rm -rf "$WGCF2_DIR" "${WGCF2_DIR}.new"

    awg_cleanup_rules
    docker exec "$CONTAINER" sh -c "
        wg-quick down '$AWG_WARP_CONF' 2>/dev/null || true
        ip link del warp 2>/dev/null || true
        rm -rf '$AWG_WARP_DIR'
    " >/dev/null 2>&1
    echo -e "  ${GREEN}✓${NC}  WARP удалён из контейнера"

    awg_remove_from_start_sh
    if docker exec "$CONTAINER" sh -c '[ -f /opt/amnezia/start.sh.final-backup ]' 2>/dev/null; then
        docker exec "$CONTAINER" sh -c "
            cp /opt/amnezia/start.sh.final-backup '$AWG_START_SH' 2>/dev/null
            chmod +x '$AWG_START_SH' 2>/dev/null
            rm -f /opt/amnezia/start.sh.final-backup
        " 2>/dev/null
        echo -e "  ${GREEN}✓${NC}  start.sh восстановлен"
    fi

    rm -f "$WGCF_BIN" "$WGCF_ACCOUNT" "$WGCF_PROFILE"
    echo -e "  ${GREEN}✓${NC}  wgcf и профили удалены"
}

awg_restart_container() {
    echo -e "\n${YELLOW}Перезапуск контейнера ${CONTAINER}...${NC}"
    docker restart "$CONTAINER" >/dev/null
    local a=0
    while [ "$a" -lt 10 ]; do
        docker exec "$CONTAINER" sh -c "true" 2>/dev/null && { echo -e "${GREEN}[OK] Перезапущен.${NC}"; log_action "AWG RESTART"; read -p "Enter..."; return; }
        sleep 1; ((a++))
    done
    echo -e "${RED}Не удалось за 10с.${NC}"; read -p "Enter..."
}

# ═══════════════════════════════════════════════════════════════
#  AMNEZIA CLIENT MANAGEMENT
# ═══════════════════════════════════════════════════════════════

# Загружает списки клиентов: основной интерфейс → AWG_SELECTED_IPS,
# Soul Transfer → AWG_SELECTED_IPS2.
awg_load_clients() {
    AWG_SELECTED_IPS=()
    AWG_SELECTED_IPS2=()
    local raw line
    raw=$(docker exec "$CONTAINER" sh -c "cat '$AWG_WARP_CLIENTS' 2>/dev/null || true" | tr -d '\r')
    if [ -n "$raw" ]; then
        while IFS= read -r line; do
            line=$(echo "$line" | xargs)
            [ -n "$line" ] && AWG_SELECTED_IPS+=("$line")
        done <<< "$raw"
    fi
    raw=$(docker exec "$CONTAINER" sh -c "cat '$AWG_WARP2_CLIENTS' 2>/dev/null || true" | tr -d '\r')
    if [ -n "$raw" ]; then
        while IFS= read -r line; do
            line=$(echo "$line" | xargs)
            [ -n "$line" ] && AWG_SELECTED_IPS2+=("$line")
        done <<< "$raw"
    fi
}

awg_save_clients() {
    local content="" content2=""
    for ip in "${AWG_SELECTED_IPS[@]}"; do
        content="${content}${ip}"$'\n'
    done
    for ip in "${AWG_SELECTED_IPS2[@]}"; do
        content2="${content2}${ip}"$'\n'
    done
    docker exec "$CONTAINER" sh -c "mkdir -p '$AWG_WARP_DIR' && cat > '$AWG_WARP_CLIENTS' <<'CLEOF'
${content}CLEOF
"
    docker exec "$CONTAINER" sh -c "mkdir -p '$AWG_WARP_DIR' && cat > '$AWG_WARP2_CLIENTS' <<'CLEOF'
${content2}CLEOF
"
}

awg_parse_clients_table() {
    AWG_CLIENT_NAMES=()

    local raw
    raw=$(docker exec "$CONTAINER" sh -c "cat '$AWG_CLIENTS_TABLE' 2>/dev/null || true" | tr -d '\r')
    [ -z "$raw" ] && return 0

    declare -A key_to_name=()
    local id_name_pairs
    id_name_pairs=$(echo "$raw" | awk '
        /"clientId"/ {
            s = $0
            gsub(/.*"clientId"[[:space:]]*:[[:space:]]*"/, "", s)
            gsub(/".*/, "", s)
            cid = s
        }
        /"clientName"/ {
            s = $0
            gsub(/.*"clientName"[[:space:]]*:[[:space:]]*"/, "", s)
            gsub(/".*/, "", s)
            name = s
            if (cid != "" && name != "") {
                print cid "|" name
            }
        }')

    if [ -n "$id_name_pairs" ]; then
        while IFS='|' read -r cid name; do
            [ -n "$cid" ] && [ -n "$name" ] && key_to_name["$cid"]="$name"
        done <<< "$id_name_pairs"
    fi

    local conf_peers
    conf_peers=$(docker exec "$CONTAINER" sh -c "cat '$AWG_VPN_CONF' 2>/dev/null || true" | tr -d '\r' | awk '
        /^\[Peer\]/ { pubkey=""; ip="" }
        /^PublicKey/ {
            s = $0
            sub(/^[^=]*= */, "", s)
            pubkey = s
        }
        /^AllowedIPs/ {
            s = $0
            sub(/^[^=]*= */, "", s)
            ip = s
            if (pubkey != "" && ip != "") {
                print pubkey "|" ip
            }
        }')

    if [ -n "$conf_peers" ]; then
        while IFS='|' read -r pubkey ip; do
            if [ -n "$pubkey" ] && [ -n "$ip" ] && [ -n "${key_to_name[$pubkey]+_}" ]; then
                local name="${key_to_name[$pubkey]}"
                AWG_CLIENT_NAMES["$ip"]="$name"
                local bare="${ip%/32}"
                AWG_CLIENT_NAMES["$bare"]="$name"
            fi
        done <<< "$conf_peers"
    fi

    return 0
}

awg_get_name() {
    local ip="$1" bare="${1%/32}"
    [ -n "${AWG_CLIENT_NAMES[$bare]+_}" ] && { echo "${AWG_CLIENT_NAMES[$bare]}"; return; }
    [ -n "${AWG_CLIENT_NAMES[$ip]+_}" ] && { echo "${AWG_CLIENT_NAMES[$ip]}"; return; }
    [ -n "${AWG_CLIENT_NAMES[${bare}/32]+_}" ] && { echo "${AWG_CLIENT_NAMES[${bare}/32]}"; return; }
}

awg_format_label() {
    local ip="$1" name; name=$(awg_get_name "$ip")
    [ -n "$name" ] && echo "$ip ($name)" || echo "$ip"
}

awg_get_client_ips() {
    AWG_CLIENT_IPS=()
    mapfile -t AWG_CLIENT_IPS < <(docker exec "$CONTAINER" sh -c "sed -n 's/^AllowedIPs[[:space:]]*=[[:space:]]*\(.*\/32\)[[:space:]]*$/\1/p' '$AWG_VPN_CONF'" 2>/dev/null | tr -d '\r')
    if [ "${#AWG_CLIENT_IPS[@]}" -eq 0 ]; then
        mapfile -t AWG_CLIENT_IPS < <(docker exec "$CONTAINER" sh -c "awk '/^\[Peer\]/,/^$/' '$AWG_VPN_CONF' | sed -n 's/^AllowedIPs[[:space:]]*=[[:space:]]*//p'" 2>/dev/null | tr -d '\r' | grep '/32')
    fi
}

# Переключает клиента $1 (IP) в списке $2: "w" — WARP, "s" — Soul Transfer.
# Клиент состоит только в одном списке: включение в одном убирает из другого,
# повторный выбор выключает. Работает с pending_ips и pending_st вызывающей функции.
awg_pending_toggle() {
    local ip="$1" target="$2" e in_w=0 in_s=0
    local -a nw=() ns=()
    for e in "${pending_ips[@]+"${pending_ips[@]}"}"; do
        if [ "$e" = "$ip" ]; then in_w=1; else nw+=("$e"); fi
    done
    for e in "${pending_st[@]+"${pending_st[@]}"}"; do
        if [ "$e" = "$ip" ]; then in_s=1; else ns+=("$e"); fi
    done
    if [ "$target" = "w" ] && [ "$in_w" -eq 0 ]; then
        nw+=("$ip")
    elif [ "$target" = "s" ] && [ "$in_s" -eq 0 ]; then
        ns+=("$ip")
    fi
    pending_ips=("${nw[@]+"${nw[@]}"}")
    pending_st=("${ns[@]+"${ns[@]}"}")
}

awg_toggle_clients_ssh() {
    awg_get_client_ips; awg_parse_clients_table; awg_load_clients

    if [ ${#AWG_CLIENT_IPS[@]} -eq 0 ]; then
        echo -e "\n  ${RED}Нет клиентов в конфиге VPN.${NC}"
        read -p "Enter..."; return
    fi

    local st_on=0 note=""
    is_warp2_installed && st_on=1

    local -a pending_ips=() pending_st=()
    for ip in "${AWG_SELECTED_IPS[@]}"; do pending_ips+=("$ip"); done
    for ip in "${AWG_SELECTED_IPS2[@]}"; do pending_st+=("$ip"); done

    while true; do
        local set_w=" ${pending_ips[*]+"${pending_ips[*]}"} "
        local set_s=" ${pending_st[*]+"${pending_st[*]}"} "
        clear; echo -e "\n${CYAN}━━━ Управление клиентами WARP ━━━${NC}\n"
        if [ "$st_on" -eq 1 ]; then
            echo -e "  ${DIM}N — вкл/выкл WARP, N-st — вкл/выкл Soul Transfer (можно через запятую: 1,3-st)${NC}\n"
        else
            echo -e "  ${DIM}Нажмите номер чтобы вкл/выкл WARP для клиента${NC}\n"
        fi
        [ -n "$note" ] && { echo -e "  ${YELLOW}${note}${NC}\n"; note=""; }

        local i=1 warp_count=0 st_count=0
        for ip in "${AWG_CLIENT_IPS[@]}"; do
            local label; label=$(awg_format_label "$ip")
            if [[ "$set_w" == *" $ip "* ]]; then
                echo -e "  ${GREEN} $i) ✅  $label${NC}"
                ((warp_count++))
            elif [[ "$set_s" == *" $ip "* ]]; then
                echo -e "  ${BLUE} $i) 🌀  $label  [Soul Transfer]${NC}"
                ((st_count++))
            else
                echo -e "  ${WHITE} $i)${NC} ☐   $label"
            fi
            ((i++))
        done

        echo ""
        if [ "$st_on" -eq 1 ]; then
            echo -e "  ${WHITE}Через WARP: ${CYAN}${warp_count}${NC}, через Soul Transfer: ${CYAN}${st_count}${NC} из ${#AWG_CLIENT_IPS[@]}"
        else
            echo -e "  ${WHITE}Через WARP: ${CYAN}${warp_count}${NC} из ${#AWG_CLIENT_IPS[@]}"
        fi
        echo -e "${CYAN}──────────────────────────────────────────────────────${NC}"
        echo -e "  ${GREEN}all${NC}) Включить всех   ${YELLOW}none${NC}) Выключить всех"
        [ "$st_on" -eq 1 ] && echo -e "  ${BLUE}all-st${NC}) Всех в Soul Transfer"
        echo -e "  ${GREEN}ok${NC})  Применить        ${DIM}0${NC})    Отмена (без изменений)"
        echo ""
        read -p "  > " answer
        answer="${answer,,}"

        case "$answer" in
            0|"")
                return ;;
            all)
                pending_ips=("${AWG_CLIENT_IPS[@]}"); pending_st=() ;;
            all-st)
                if [ "$st_on" -eq 1 ]; then
                    pending_st=("${AWG_CLIENT_IPS[@]}"); pending_ips=()
                else
                    note="Soul Transfer не установлен."
                fi ;;
            none)
                pending_ips=(); pending_st=() ;;
            ok)
                AWG_SELECTED_IPS=("${pending_ips[@]+"${pending_ips[@]}"}")
                AWG_SELECTED_IPS2=("${pending_st[@]+"${pending_st[@]}"}")
                echo -e "\n${YELLOW}  Применяю правила...${NC}"
                awg_save_clients; awg_apply_rules; awg_patch_start_sh
                echo -e "${GREEN}  ✓ Правила сохранены${NC}"
                echo -e "\n${YELLOW}  Перезапуск контейнера ${CONTAINER}...${NC}"
                docker restart "$CONTAINER" >/dev/null 2>&1
                local a=0
                while [ "$a" -lt 15 ]; do
                    docker exec "$CONTAINER" sh -c "true" 2>/dev/null && break
                    sleep 1; ((a++))
                done
                if docker exec "$CONTAINER" sh -c "true" 2>/dev/null; then
                    echo -e "${GREEN}  ✓ Контейнер перезапущен${NC}"
                else
                    echo -e "${RED}  ⚠ Контейнер не отвечает${NC}"
                fi
                log_action "AWG CLIENTS APPLIED: ${#AWG_SELECTED_IPS[@]} in WARP, ${#AWG_SELECTED_IPS2[@]} in Soul Transfer, container restarted"
                read -p "  Enter..."; return ;;
            *)
                IFS=',' read -ra parts <<< "$answer"
                for p in "${parts[@]}"; do
                    p=$(echo "$p" | xargs)
                    if [[ "$p" =~ ^([0-9]+)(-st)?$ ]]; then
                        local n=$((10#${BASH_REMATCH[1]})) kind="w"
                        [ -n "${BASH_REMATCH[2]}" ] && kind="s"
                        if (( n >= 1 && n <= ${#AWG_CLIENT_IPS[@]} )); then
                            if [ "$kind" = "s" ] && [ "$st_on" -ne 1 ]; then
                                note="Soul Transfer не установлен — N-st недоступно."
                            else
                                awg_pending_toggle "${AWG_CLIENT_IPS[$((n-1))]}" "$kind"
                            fi
                        fi
                    fi
                done ;;
        esac
    done
}

awg_warp_settings_menu() {
    while true; do
        clear
        echo -e "\n${CYAN}━━━ Настройки WARP: License / Endpoint (AmneziaWG) ━━━${NC}\n"
        local plan_label="${YELLOW}Free${NC}"
        if [ -n "${WARP_LICENSE_KEY:-}" ]; then
            if [ "${WARP_PLAN:-free}" = "plus" ]; then
                plan_label="${GREEN}WARP+${NC}"
            else
                plan_label="${YELLOW}Лицензия применена, Cloudflare пока сообщает Free${NC}"
            fi
        fi
        echo -e "  ${WHITE}Текущий план:${NC}      $(echo -e "$plan_label")"
        if [ -n "${WARP_LICENSE_KEY:-}" ]; then
            echo -e "  ${WHITE}Сохранённый ключ:${NC} ${CYAN}${WARP_LICENSE_KEY:0:4}****${WARP_LICENSE_KEY: -4}${NC}"
        else
            echo -e "  ${WHITE}Сохранённый ключ:${NC} ${DIM}не задан${NC}"
        fi
        if is_warp_installed_awg; then
            local cur_ep; cur_ep=$(awg_get_active_endpoint)
            if [ "${WARP_RELAY_ENABLED:-0}" = "1" ] && [ -n "${WARP_ENDPOINT_REAL:-}" ]; then
                local relay_st="${RED}не отвечает${NC}"
                awg_relay_is_active && relay_st="${GREEN}активен${NC}"
                echo -e "  ${WHITE}Endpoint:${NC}          ${CYAN}${WARP_ENDPOINT_REAL}${NC} ${DIM}(через локальный relay ${cur_ep:-$WARP_ENDPOINT_OVERRIDE}, socat: $(echo -e "$relay_st"))${NC}"
            elif [ -n "${WARP_ENDPOINT_OVERRIDE:-}" ]; then
                echo -e "  ${WHITE}Endpoint:${NC}          ${CYAN}${cur_ep:-$WARP_ENDPOINT_OVERRIDE}${NC} ${DIM}(задан вручную)${NC}"
            else
                echo -e "  ${WHITE}Endpoint:${NC}          ${CYAN}${cur_ep:-автоматически}${NC} ${DIM}(auto: engage.cloudflareclient.com)${NC}"
            fi
        fi
        local st_on=0
        if is_warp2_installed; then
            st_on=1
            local st_ep; st_ep=$(awg_get_active_endpoint "$AWG_WARP2_CONF")
            if [ "${ST_RELAY_ENABLED:-0}" = "1" ] && [ -n "${ST_ENDPOINT_REAL:-}" ]; then
                local st_relay_st="${RED}не отвечает${NC}"
                awg2_relay_is_active && st_relay_st="${GREEN}активен${NC}"
                echo -e "  ${WHITE}Endpoint ST:${NC}       ${CYAN}${ST_ENDPOINT_REAL}${NC} ${DIM}(через локальный relay ${st_ep}, socat: $(echo -e "$st_relay_st"))${NC}"
            elif [ -n "${ST_ENDPOINT_OVERRIDE:-}" ]; then
                echo -e "  ${WHITE}Endpoint ST:${NC}       ${CYAN}${st_ep:-$ST_ENDPOINT_OVERRIDE}${NC} ${DIM}(задан вручную)${NC}"
            else
                echo -e "  ${WHITE}Endpoint ST:${NC}       ${CYAN}${st_ep:-автоматически}${NC} ${DIM}(auto: engage.cloudflareclient.com)${NC}"
            fi
        fi
        echo -e "\n  1) ${GREEN}Ввести / изменить License Key и активировать WARP+${NC}"
        echo -e "  2) ${YELLOW}Вернуться на Free (отключить WARP+)${NC}"
        echo -e "  3) ${CYAN}Перепроверить статус лицензии (без пересоздания аккаунта)${NC}"
        echo -e "  4) ${GREEN}Указать свой Endpoint (IP:port)${NC}"
        echo -e "  5) ${YELLOW}Сбросить Endpoint на автоматический${NC}"
        echo -e "  6) ${RED}Удалить сохранённый License Key${NC}"
        if [ "$st_on" -eq 1 ]; then
            echo -e "  7) ${MAGENTA}Указать свой Endpoint для Soul Transfer (IP:port или [IPv6]:port)${NC}"
            echo -e "  8) ${MAGENTA}Сбросить Endpoint Soul Transfer на автоматический${NC}"
        fi
        echo -e "  0) ${DIM}Назад${NC}"
        echo ""
        read -p "  Выбор: " lc
        case "$lc" in
            1)
                is_warp_installed_awg || { echo -e "\n${RED}Сначала установите WARP (п.1).${NC}"; read -p "Enter..."; continue; }
                read -p "  Введите WARP+ License Key: " newkey
                newkey=$(echo "$newkey" | xargs)
                [ -z "$newkey" ] && continue
                echo -e "\n${WHITE}Аккаунт wgcf будет пересоздан — это нужно, чтобы Cloudflare гарантированно${NC}"
                echo -e "${WHITE}активировал WARP+ (иначе он часто остаётся на Free для уже подключавшегося аккаунта).${NC}\n"
                if awg_do_provision "$newkey" 1; then
                    save_config_val "WARP_LICENSE_KEY" "$newkey"
                    if [ "${WARP_PLAN:-free}" = "plus" ]; then
                        echo -e "\n${GREEN}[OK] WARP+ активирован и подтверждён.${NC}"
                    else
                        echo -e "\n${YELLOW}[OK] Cloudflare принял лицензию, но статус пока показывает Free.${NC}"
                        echo -e "${YELLOW}     Ключ и конфигурация сохранены — перепроверьте статус позже (п.3 этого меню).${NC}"
                    fi
                else
                    save_config_val "WARP_LICENSE_KEY" ""
                    echo -e "\n${RED}[!] Cloudflare отклонил ключ — он НЕ сохранён, оставлен Free. Проверьте ключ и попробуйте снова.${NC}"
                fi
                read -p "Enter..." ;;
            2)
                is_warp_installed_awg || { echo -e "\n${RED}WARP не установлен.${NC}"; read -p "Enter..."; continue; }
                echo ""
                awg_fallback_to_free
                awg_apply_rules; awg_patch_start_sh
                echo -e "\n${GREEN}[OK] Возвращено на Free.${NC}"
                read -p "Enter..." ;;
            3)
                is_warp_installed_awg || { echo -e "\n${RED}WARP не установлен.${NC}"; read -p "Enter..."; continue; }
                if [ -z "${WARP_LICENSE_KEY:-}" ]; then
                    echo -e "\n${YELLOW}Лицензия не задана — план Free.${NC}"; read -p "Enter..."; continue
                fi
                echo -e "\n${CYAN}Проверяю статус через Cloudflare trace...${NC}"
                local plan; plan=$(awg_detect_warp_plan)
                WARP_PLAN="$plan"; save_config_val "WARP_PLAN" "$plan"
                if [ "$plan" = "plus" ]; then
                    echo -e "${GREEN}[OK] Подтверждено: WARP+.${NC}"
                else
                    echo -e "${YELLOW}Статус: ${plan:-unknown}. Лицензия сохранена, попробуйте перепроверить позже.${NC}"
                fi
                read -p "Enter..." ;;
            4)
                is_warp_installed_awg || { echo -e "\n${RED}Сначала установите WARP (п.1).${NC}"; read -p "Enter..."; continue; }
                echo -e "\n${WHITE}Формат: IP:PORT, например ${CYAN}162.159.192.1:2408${NC}"
                echo -e "${DIM}(рабочие порты Cloudflare WARP: 2408, 500, 1701, 4500, 4443, 8095, 8886, 51820)${NC}"
                echo -e "${DIM}IPv6-endpoint задаётся для второго интерфейса (главное меню → Soul Transfer).${NC}"
                echo -e "${YELLOW}Внимание: контейнер будет перезапущен — все VPN-клиенты на пару секунд отключатся.${NC}"
                read -p "  Введите Endpoint: " newep
                newep=$(echo "$newep" | xargs)
                [ -z "$newep" ] && continue
                if [[ "$newep" =~ ^\[ ]]; then
                    echo -e "\n${RED}IPv6-endpoint для основного интерфейса не поддерживается — используйте Soul Transfer.${NC}"; read -p "Enter..."; continue
                fi
                if ! awg_is_valid_endpoint "$newep"; then
                    echo -e "\n${RED}Неверный формат. Нужно IP:PORT.${NC}"; read -p "Enter..."; continue
                fi

                echo -e "\n${YELLOW}Перезапускаю контейнер и проверяю связь...${NC}"
                if awg_set_endpoint "$newep"; then
                    echo -e "\n${GREEN}[OK] Endpoint изменён на ${newep} и рабочий.${NC}"
                    # Relay из прежних версий больше не нужен
                    [ "${WARP_RELAY_ENABLED:-0}" = "1" ] && awg_teardown_legacy_relay
                else
                    echo -e "\n${RED}[!] Этот endpoint не отвечает — автоматически откачен на предыдущий рабочий.${NC}"
                    echo -e "${WHITE}    Попробуйте ввести другой IP:PORT.${NC}"
                fi
                read -p "Enter..." ;;
            5)
                is_warp_installed_awg || { echo -e "\n${RED}WARP не установлен.${NC}"; read -p "Enter..."; continue; }
                echo ""
                if awg_set_endpoint ""; then
                    echo -e "\n${GREEN}[OK] Endpoint сброшен на автоматический и рабочий.${NC}"
                    [ "${WARP_RELAY_ENABLED:-0}" = "1" ] && awg_teardown_legacy_relay
                else
                    echo -e "\n${RED}[!] Автоматический endpoint тоже не отвечает — откачен на предыдущий.${NC}"
                fi
                read -p "Enter..." ;;
            6)
                if [ -z "${WARP_LICENSE_KEY:-}" ]; then
                    echo -e "\n${YELLOW}Сохранённый ключ отсутствует — удалять нечего.${NC}"; read -p "Enter..."; continue
                fi
                echo -e "\n${WHITE}Будет удалён сохранённый License Key: ${CYAN}${WARP_LICENSE_KEY:0:4}****${WARP_LICENSE_KEY: -4}${NC}"
                read -p "  Удалить? (y/n): " confirm_del
                [[ "$confirm_del" != "y" ]] && continue
                save_config_val "WARP_LICENSE_KEY" ""
                echo ""
                if is_warp_installed_awg; then
                    awg_fallback_to_free
                    awg_apply_rules; awg_patch_start_sh
                    echo -e "\n${GREEN}[OK] Ключ удалён, WARP переведён на Free.${NC}"
                else
                    WARP_PLAN="free"; save_config_val "WARP_PLAN" "free"
                    echo -e "\n${GREEN}[OK] Ключ удалён.${NC}"
                fi
                read -p "Enter..." ;;
            7) awg2_endpoint_menu ;;
            8) awg2_endpoint_reset ;;
            0) return ;;
        esac
    done
}

# ═══════════════════════════════════════════════════════════════
#  AMNEZIA RUNTIME RULES & PERSISTENCE
# ═══════════════════════════════════════════════════════════════

awg_cleanup_rules() {
    docker exec "$CONTAINER" sh -c '
        ip rule | awk "/lookup 100/ {print \$1}" | sed "s/://g" | sort -rn | while read -r pr; do
            ip rule del priority "$pr" 2>/dev/null || true
        done
        iptables -t nat -S POSTROUTING | grep "\-o warp -j MASQUERADE" | while read -r line; do
            rule=$(echo "$line" | sed "s/^-A /-D /")
            iptables -t nat $rule || true
        done
        ip route flush table 100 2>/dev/null || true
    ' >/dev/null 2>&1 || true
}

# Загружает списки клиентов с диска, очищает прежние правила и добавляет
# маршрутизацию выбранных клиентов через warp (ip rule + MASQUERADE),
# затем через warp2 (awg_apply_rules_st).
awg_apply_rules() {
    awg_load_clients
    awg_cleanup_rules
    if [ ${#AWG_SELECTED_IPS[@]} -gt 0 ]; then
        docker exec "$CONTAINER" sh -c "ip route add default dev warp table 100 2>/dev/null || ip route replace default dev warp table 100 2>/dev/null || true"
        local prio=100
        for ip in "${AWG_SELECTED_IPS[@]}"; do
            docker exec "$CONTAINER" sh -c "
                ip rule add from ${ip} table 100 priority ${prio} 2>/dev/null || true
                iptables -t nat -C POSTROUTING -s ${ip} -o warp -j MASQUERADE 2>/dev/null || \
                iptables -t nat -I POSTROUTING 1 -s ${ip} -o warp -j MASQUERADE 2>/dev/null
            " >/dev/null 2>&1
            ((prio++))
        done
    fi
    awg_apply_rules_st
}

# ── Soul Transfer: правила второго интерфейса ────────────────────────────
# Клиенты идут через таблицу 101 с маршрутом default dev warp2. Запасной
# маршрут unreachable (metric 4096) в той же таблице включает режим без
# утечки: если warp2 не поднят, трафик клиентов блокируется, а не уходит
# напрямую через IP сервера.

# Выводит команды очистки правил второго интерфейса (для выполнения в контейнере).
awg2_cleanup_cmds() {
    cat <<EOF
ip rule | awk '/lookup ${ST_TABLE}/ {print \$1}' | sed 's/://g' | sort -rn | while read -r pr; do ip rule del priority "\$pr" 2>/dev/null || true; done
iptables -t nat -S POSTROUTING | grep -e '-o ${ST_IF} -j MASQUERADE' | while read -r line; do iptables -t nat \$(echo "\$line" | sed 's/^-A /-D /') || true; done
EOF
}

awg2_cleanup_rules() {
    docker exec "$CONTAINER" sh -c "$(awg2_cleanup_cmds)
ip route flush table ${ST_TABLE} 2>/dev/null || true" >/dev/null 2>&1 || true
}

# Восстанавливает маршруты таблицы 101 (после подъёма/перезапуска warp2).
awg2_fix_route() {
    docker exec "$CONTAINER" sh -c "
        ip route replace unreachable default metric 4096 table ${ST_TABLE} 2>/dev/null || true
        ip route replace default dev ${ST_IF} table ${ST_TABLE} 2>/dev/null || true
    " >/dev/null 2>&1
}

# Проверяет, что режим без утечки активен (запасной маршрут unreachable есть).
awg2_killswitch_active() {
    docker exec "$CONTAINER" sh -c "ip route show table ${ST_TABLE} 2>/dev/null | grep -q unreachable" 2>/dev/null
}

# Применяет правила клиентов Soul Transfer одним вызовом docker exec,
# чтобы окно между удалением и добавлением правил было минимальным.
awg_apply_rules_st() {
    is_warp2_installed || return 0
    local ip prio=$ST_PRIO_BASE
    local -a cmds=(
        "ip route replace unreachable default metric 4096 table ${ST_TABLE} 2>/dev/null || true"
        "ip route replace default dev ${ST_IF} table ${ST_TABLE} 2>/dev/null || true"
        "$(awg2_cleanup_cmds)"
    )
    for ip in "${AWG_SELECTED_IPS2[@]}"; do
        cmds+=("ip rule add from ${ip} table ${ST_TABLE} priority ${prio} 2>/dev/null || true")
        cmds+=("iptables -t nat -I POSTROUTING 1 -s ${ip} -o ${ST_IF} -j MASQUERADE 2>/dev/null || true")
        ((prio++))
    done
    docker exec "$CONTAINER" sh -c "$(printf '%s\n' "${cmds[@]}")" >/dev/null 2>&1
}

awg_patch_start_sh() {
    [ -z "${AWG_START_SH:-}" ] && return
    docker exec "$CONTAINER" sh -c "[ -f /opt/amnezia/start.sh.final-backup ] || cp '$AWG_START_SH' /opt/amnezia/start.sh.final-backup" 2>/dev/null

    local st_on=0
    is_warp2_installed && st_on=1

    local warp_block=""
    warp_block+="${AWG_MARKER_BEGIN}"$'\n'
    warp_block+=""$'\n'

    # Soul Transfer: режим без утечки включается до подъёма интерфейсов
    if [ "$st_on" -eq 1 ]; then
        warp_block+="ip route add unreachable default metric 4096 table ${ST_TABLE} 2>/dev/null || true"$'\n'
        local sprio=$ST_PRIO_BASE
        for ip in "${AWG_SELECTED_IPS2[@]}"; do
            warp_block+="ip rule add from ${ip} table ${ST_TABLE} priority ${sprio} 2>/dev/null || true"$'\n'
            ((sprio++))
        done
        warp_block+=""$'\n'
    fi

    warp_block+="if [ -f '${AWG_WARP_CONF}' ]; then"$'\n'
    warp_block+="  wg-quick up '${AWG_WARP_CONF}' || true"$'\n'
    warp_block+="  sleep 3"$'\n'
    warp_block+="fi"$'\n'
    warp_block+=""$'\n'

    if [ ${#AWG_SELECTED_IPS[@]} -gt 0 ]; then
        warp_block+="ip route add default dev warp table 100 2>/dev/null || ip route replace default dev warp table 100 2>/dev/null || true"$'\n'
        warp_block+=""$'\n'
        local prio=100
        for ip in "${AWG_SELECTED_IPS[@]}"; do
            warp_block+="ip rule add from ${ip} table 100 priority ${prio} 2>/dev/null || true"$'\n'
            warp_block+="iptables -t nat -C POSTROUTING -s ${ip} -o warp -j MASQUERADE 2>/dev/null || iptables -t nat -I POSTROUTING 1 -s ${ip} -o warp -j MASQUERADE 2>/dev/null"$'\n'
            ((prio++))
        done
    fi

    if [ "$st_on" -eq 1 ]; then
        warp_block+=""$'\n'
        warp_block+="if [ -f '${AWG_WARP2_CONF}' ]; then"$'\n'
        warp_block+="  wg-quick up '${AWG_WARP2_CONF}' || true"$'\n'
        warp_block+="  sleep 2"$'\n'
        warp_block+="fi"$'\n'
        warp_block+="ip route add default dev ${ST_IF} table ${ST_TABLE} 2>/dev/null || ip route replace default dev ${ST_IF} table ${ST_TABLE} 2>/dev/null || true"$'\n'
        for ip in "${AWG_SELECTED_IPS2[@]}"; do
            warp_block+="iptables -t nat -C POSTROUTING -s ${ip} -o ${ST_IF} -j MASQUERADE 2>/dev/null || iptables -t nat -I POSTROUTING 1 -s ${ip} -o ${ST_IF} -j MASQUERADE 2>/dev/null"$'\n'
        done
    fi

    warp_block+=""$'\n'
    warp_block+="${AWG_MARKER_END}"

    docker exec "$CONTAINER" sh -c "
        if grep -qF '${AWG_MARKER_BEGIN}' '$AWG_START_SH'; then
            sed -i '/# --- AWGWARP-MANAGER BEGIN ---/,/# --- AWGWARP-MANAGER END ---/d' '$AWG_START_SH'
        fi
    " 2>/dev/null

    docker exec "$CONTAINER" sh -c "
        if grep -qF 'tail -f /dev/null' '$AWG_START_SH'; then
            tmpfile=\$(mktemp)
            while IFS= read -r line; do
                if echo \"\$line\" | grep -qF 'tail -f /dev/null'; then
                    cat <<'WARPBLOCK'
${warp_block}
WARPBLOCK
                fi
                echo \"\$line\"
            done < '$AWG_START_SH' > \"\$tmpfile\"
            mv \"\$tmpfile\" '$AWG_START_SH'
            chmod +x '$AWG_START_SH'
        else
            cat >> '$AWG_START_SH' <<'WARPBLOCK'

${warp_block}
WARPBLOCK
            chmod +x '$AWG_START_SH'
        fi
    " 2>/dev/null
}

awg_remove_from_start_sh() {
    [ -z "${AWG_START_SH:-}" ] && return
    docker exec "$CONTAINER" sh -c "
        if grep -qF '${AWG_MARKER_BEGIN}' '$AWG_START_SH' 2>/dev/null; then
            sed -i '/# --- AWGWARP-MANAGER BEGIN ---/,/# --- AWGWARP-MANAGER END ---/d' '$AWG_START_SH'
        fi
    " 2>/dev/null
}
# ═══════════════════════════════════════════════════════════════
#  SOUL TRANSFER — второй интерфейс warp2
# ═══════════════════════════════════════════════════════════════

# Регистрирует аккаунт wgcf второго интерфейса и поднимает warp2.
#   $1 — "1" = перевыпуск: новый аккаунт создаётся во временной папке и
#        заменяет прежний только после успешной регистрации
awg2_provision() {
    local force="${1:-0}" work="$WGCF2_DIR"
    [ "$force" = "1" ] && { work="${WGCF2_DIR}.new"; rm -rf "$work"; }
    mkdir -p "$work"

    if [ ! -f "$work/wgcf-account.toml" ]; then
        echo -e "${YELLOW}  [*]${NC} Регистрация аккаунта wgcf..."
        (cd "$work" && yes | "$WGCF_BIN" register 2>/dev/null)
    fi
    if [ ! -f "$work/wgcf-account.toml" ]; then
        echo -e "${RED}  Не удалось зарегистрировать аккаунт (возможно, лимит регистраций Cloudflare — повторите позже).${NC}"
        [ "$force" = "1" ] && rm -rf "$work"
        return 1
    fi
    (cd "$work" && yes | "$WGCF_BIN" generate 2>/dev/null)
    if [ ! -f "$work/wgcf-profile.conf" ]; then
        echo -e "${RED}  Не создан профиль wgcf.${NC}"
        [ "$force" = "1" ] && rm -rf "$work"
        return 1
    fi

    if [ "$force" = "1" ]; then
        docker exec "$CONTAINER" sh -c "wg-quick down '$AWG_WARP2_CONF' 2>/dev/null || true" >/dev/null 2>&1
        rm -rf "$WGCF2_DIR"
        mv "$work" "$WGCF2_DIR"
    fi

    local ep; ep=$(awg_resolve_endpoint "${ST_ENDPOINT_OVERRIDE:-}") || return 1
    awg_build_warp_conf "$ep" "$WGCF2_PROFILE" "$AWG_WARP2_CONF" "wgcf2-profile.conf"
    awg_warp_up "$AWG_WARP2_CONF" "$ST_IF" || return 1
    awg2_fix_route
    return 0
}

# Удаляет второй интерфейс. Клиенты Soul Transfer выключаются из WARP
# (идут напрямую). $1 = "1" — не перезаписывать блок в start.sh.
awg2_remove() {
    local skip_patch="${1:-0}"
    docker exec "$CONTAINER" sh -c "
        wg-quick down '$AWG_WARP2_CONF' 2>/dev/null || true
        ip link del ${ST_IF} 2>/dev/null || true
        rm -f '$AWG_WARP2_CONF' '$AWG_WARP2_CLIENTS' '${AWG_WARP_DIR}/wgcf2-profile.conf'
    " >/dev/null 2>&1
    awg2_cleanup_rules
    AWG_SELECTED_IPS2=()
    awg2_teardown_relay
    save_config_val "ST_ENDPOINT_OVERRIDE" ""
    rm -rf "$WGCF2_DIR" "${WGCF2_DIR}.new"
    if [ "$skip_patch" != "1" ]; then
        awg_load_clients
        awg_patch_start_sh
    fi
}

# Меняет endpoint второго интерфейса: перезапускается только warp2
# (контейнер и остальные клиенты не затрагиваются). Если handshake нет —
# автооткат на предыдущий endpoint.
#   $1 — "ip:port" или "" (автоматический)
awg2_set_endpoint() {
    local val="$1" prev="${ST_ENDPOINT_OVERRIDE:-}"

    save_config_val "ST_ENDPOINT_OVERRIDE" "$val"
    local ep; ep=$(awg_resolve_endpoint "$val") || { save_config_val "ST_ENDPOINT_OVERRIDE" "$prev"; return 1; }
    awg_build_warp_conf "$ep" "$WGCF2_PROFILE" "$AWG_WARP2_CONF" "wgcf2-profile.conf"
    awg_warp_up "$AWG_WARP2_CONF" "$ST_IF" >/dev/null 2>&1
    awg2_fix_route

    echo -e "${YELLOW}  [*]${NC} Проверка реальной связи через новый endpoint..."
    local plan; plan=$(awg_wait_warp_connectivity 3 "$ST_IF")
    if [ "$plan" = "unknown" ]; then
        echo -e "${RED}    ✗ Endpoint не отвечает. Откатываюсь на предыдущий (${prev:-автоматический}).${NC}"
        save_config_val "ST_ENDPOINT_OVERRIDE" "$prev"
        local ep2; ep2=$(awg_resolve_endpoint "$prev" 2>/dev/null)
        if [ -n "$ep2" ]; then
            awg_build_warp_conf "$ep2" "$WGCF2_PROFILE" "$AWG_WARP2_CONF" "wgcf2-profile.conf"
            awg_warp_up "$AWG_WARP2_CONF" "$ST_IF" >/dev/null 2>&1
            awg2_fix_route
        fi
        return 1
    fi
    echo -e "${GREEN}    ✓ Endpoint рабочий${NC}"
    local loc; loc=$(awg_detect_warp_loc "$ST_IF")
    [ -n "$loc" ] && echo -e "      ${WHITE}Страна выхода: ${CYAN}${loc}${NC}"
    return 0
}

# Ввод endpoint для Soul Transfer: IP:PORT или [IPv6]:PORT (через relay).
awg2_endpoint_menu() {
    is_warp2_installed || { echo -e "\n${RED}Soul Transfer не установлен (главное меню → Soul Transfer).${NC}"; read -p "Enter..."; return; }
    echo -e "\n${WHITE}Формат: IP:PORT или [IPv6]:PORT, например:${NC}"
    echo -e "  ${CYAN}162.159.192.1:2408${NC}"
    echo -e "  ${CYAN}[2602:fc59:b0:64::a29f:c08d]:2408${NC}"
    echo -e "${DIM}IPv6-адрес автоматически пойдёт через локальный relay (socat).${NC}"
    echo -e "${DIM}Перезапускается только второй интерфейс — остальные клиенты не затрагиваются.${NC}"
    read -p "  Введите Endpoint: " newep
    newep=$(echo "$newep" | xargs)
    [ -z "$newep" ] && return
    if ! awg_is_valid_endpoint "$newep"; then
        echo -e "\n${RED}Неверный формат. Нужно IP:PORT или [IPv6]:PORT.${NC}"; read -p "Enter..."; return
    fi

    local actual_ep="$newep" is_ipv6=0
    local had_relay="${ST_RELAY_ENABLED:-0}" relay_backup="" old_real="${ST_ENDPOINT_REAL:-}"
    local old_port="${ST_RELAY_PORT:-}" old_gw="${ST_RELAY_GATEWAY:-}"

    if [[ "$newep" =~ ^\[ ]]; then
        is_ipv6=1
        awg_ensure_socat || { read -p "Enter..."; return; }
        [ "$had_relay" = "1" ] && [ -f "$ST_RELAY_SERVICE_FILE" ] && relay_backup=$(cat "$ST_RELAY_SERVICE_FILE")
        echo -e "\n${CYAN}Настраиваю локальный IPv6-relay...${NC}"
        actual_ep=$(awg2_setup_relay "$newep")
        if [ -z "$actual_ep" ]; then
            echo -e "\n${RED}Не удалось настроить relay — endpoint не изменён.${NC}"
            read -p "Enter..."; return
        fi
        echo -e "${GREEN}Relay настроен: ${newep} -> локально ${actual_ep}${NC}"
    fi

    echo -e "\n${YELLOW}Перезапускаю второй интерфейс и проверяю связь...${NC}"
    if awg2_set_endpoint "$actual_ep"; then
        if [ "$is_ipv6" -eq 1 ]; then
            echo -e "\n${GREEN}[OK] Endpoint Soul Transfer: ${newep} (через локальный relay ${actual_ep}).${NC}"
        else
            echo -e "\n${GREEN}[OK] Endpoint Soul Transfer: ${newep}.${NC}"
            # Прямой endpoint: relay больше не нужен
            [ "$had_relay" = "1" ] && awg2_teardown_relay
        fi
    else
        echo -e "\n${RED}[!] Этот endpoint не отвечает — откачен на предыдущий рабочий.${NC}"
        if [ "$is_ipv6" -eq 1 ]; then
            if [ "$had_relay" = "1" ] && [ -n "$relay_backup" ]; then
                # Relay был настроен на другой endpoint — восстанавливает его unit и параметры
                echo "$relay_backup" > "$ST_RELAY_SERVICE_FILE"
                systemctl daemon-reload >/dev/null 2>&1
                systemctl restart "$ST_RELAY_UNIT" >/dev/null 2>&1
                save_config_val "ST_ENDPOINT_REAL" "$old_real"
                save_config_val "ST_RELAY_PORT" "$old_port"
                save_config_val "ST_RELAY_GATEWAY" "$old_gw"
                save_config_val "ST_RELAY_ENABLED" "1"
            else
                # Relay создан для этой попытки — удаляет его
                awg2_teardown_relay
            fi
        fi
    fi
    read -p "Enter..."
}

awg2_endpoint_reset() {
    is_warp2_installed || { echo -e "\n${RED}Soul Transfer не установлен (главное меню → Soul Transfer).${NC}"; read -p "Enter..."; return; }
    echo ""
    if awg2_set_endpoint ""; then
        echo -e "\n${GREEN}[OK] Endpoint Soul Transfer сброшен на автоматический и рабочий.${NC}"
        [ "${ST_RELAY_ENABLED:-0}" = "1" ] && awg2_teardown_relay
    else
        echo -e "\n${RED}[!] Автоматический endpoint не отвечает — откачен на предыдущий.${NC}"
    fi
    read -p "Enter..."
}

awg2_install() {
    clear; echo -e "\n${CYAN}━━━ Установка Soul Transfer (второй интерфейс) ━━━${NC}\n"
    is_warp_installed_awg || { echo -e "${RED}Сначала установите основной WARP (п.1).${NC}"; read -p "Enter..."; return; }

    if is_warp2_installed; then
        if is_warp2_running; then
            echo -e "${YELLOW}Второй интерфейс уже установлен и работает.${NC}"
        else
            echo -e "${YELLOW}[*] Второй интерфейс установлен, поднимаю...${NC}"
            if awg_warp_up "$AWG_WARP2_CONF" "$ST_IF"; then
                awg2_fix_route
                echo -e "${GREEN}  ✓ ${ST_IF} поднят${NC}"
            else
                echo -e "${RED}  Ошибка${NC}"
            fi
        fi
        read -p "Enter..."; return
    fi

    echo -e "${YELLOW}[1/3]${NC} Проверка wgcf..."
    awg_install_wgcf || { read -p "Enter..."; return; }; echo -e "${GREEN}  ✓${NC}"

    echo -e "${YELLOW}[2/3]${NC} Регистрация второго аккаунта и подключение..."
    if ! awg2_provision 0; then
        echo -e "${RED}  ✗ Не удалось установить второй интерфейс.${NC}"
        awg2_remove 1
        read -p "Enter..."; return
    fi
    echo -e "${GREEN}  ✓${NC}"

    echo -e "${YELLOW}[3/3]${NC} Применение правил..."
    awg_apply_rules; awg_patch_start_sh

    local plan loc ip
    plan=$(awg_wait_warp_connectivity 3 "$ST_IF")
    loc=$(awg_detect_warp_loc "$ST_IF"); ip=$(awg_exit_ip "$ST_IF")
    if [ "$plan" = "unknown" ]; then
        echo -e "${YELLOW}  ⚠ Интерфейс поднят, но связь с Cloudflare не подтверждена — проверьте через «Статус».${NC}"
    else
        echo -e "${GREEN}  ✓ Soul Transfer установлен${NC}"
    fi
    [ -n "$ip" ] && echo -e "\n  ${WHITE}WARP IP:  ${GREEN}${ip}${NC}"
    [ -n "$loc" ] && echo -e "  ${WHITE}Страна:   ${GREEN}${loc}${NC}"
    if awg2_killswitch_active; then
        echo -e "  ${WHITE}Режим без утечки: ${GREEN}включён${NC}"
    else
        echo -e "  ${YELLOW}⚠ Режим без утечки не активен (контейнер не принял unreachable-маршрут).${NC}"
    fi
    echo -e "\n${DIM}Клиентов назначают в меню клиентов (N-st), endpoint — в настройках WARP.${NC}"
    log_action "ST INSTALL: ip=${ip:-N/A}, loc=${loc:-N/A}"
    read -p "Enter..."
}

awg2_rekey() {
    is_warp2_installed || { echo -e "\n${RED}Второй интерфейс не установлен.${NC}"; read -p "Enter..."; return; }
    echo -e "\n${CYAN}━━━ Перевыпуск ключа Soul Transfer ━━━${NC}\n"
    echo -e "${WHITE}Будет создан новый аккаунт второго интерфейса. Endpoint и клиенты сохранятся.${NC}"
    read -p "Продолжить? (y/n): " c; [[ "$c" != "y" ]] && return

    echo -e "\n${YELLOW}[*]${NC} Регистрирую новый аккаунт и переподключаю ${ST_IF}..."
    if awg2_provision 1; then
        local loc ip
        loc=$(awg_detect_warp_loc "$ST_IF"); ip=$(awg_exit_ip "$ST_IF")
        echo -e "${GREEN}  ✓ Готово!${NC}"
        [ -n "$ip" ] && echo -e "  ${WHITE}Новый WARP IP: ${GREEN}${ip}${NC}"
        [ -n "$loc" ] && echo -e "  ${WHITE}Страна: ${GREEN}${loc}${NC}"
    else
        echo -e "${RED}  ✗ Не удалось — прежний аккаунт сохранён.${NC}"
    fi
    read -p "Enter..."
}

awg2_delete() {
    is_warp2_installed || { echo -e "\n${YELLOW}Второй интерфейс не установлен.${NC}"; read -p "Enter..."; return; }
    echo -e "\n${WHITE}Будет удалён второй интерфейс: аккаунт, endpoint и relay.${NC}"
    echo -e "${WHITE}Клиенты Soul Transfer будут выключены из WARP и пойдут напрямую.${NC}"
    read -p "  Удалить? (y/n): " c; [[ "$c" != "y" ]] && return
    awg2_remove
    echo -e "\n${GREEN}[OK] Soul Transfer удалён.${NC}"
    read -p "Enter..."
}

awg2_status() {
    clear; echo -e "\n${CYAN}━━━ Статус Soul Transfer ━━━${NC}\n"
    if ! is_warp2_installed; then
        echo -e "  ${WHITE}Второй интерфейс:${NC} ${RED}не установлен${NC}"
        echo ""; read -p "Enter..."; return
    fi

    local state="${YELLOW}Отключён${NC}" loc="" ip=""
    if is_warp2_running; then
        state="${GREEN}Подключён${NC}"
        loc=$(awg_detect_warp_loc "$ST_IF"); ip=$(awg_exit_ip "$ST_IF")
    fi
    echo -e "  ${WHITE}Интерфейс:${NC}  ${ST_IF} — ${state}"
    echo -e "  ${WHITE}План:${NC}       ${YELLOW}Free${NC}"

    local st_ep; st_ep=$(awg_get_active_endpoint "$AWG_WARP2_CONF")
    if [ "${ST_RELAY_ENABLED:-0}" = "1" ] && [ -n "${ST_ENDPOINT_REAL:-}" ]; then
        local relay_st="${RED}не отвечает${NC}"
        awg2_relay_is_active && relay_st="${GREEN}активен${NC}"
        echo -e "  ${WHITE}Endpoint:${NC}   ${CYAN}${ST_ENDPOINT_REAL}${NC} ${DIM}(через relay ${st_ep}, socat: ${relay_st}${DIM})${NC}"
    elif [ -n "${ST_ENDPOINT_OVERRIDE:-}" ]; then
        echo -e "  ${WHITE}Endpoint:${NC}   ${CYAN}${st_ep:-$ST_ENDPOINT_OVERRIDE}${NC} ${DIM}(задан вручную)${NC}"
    else
        echo -e "  ${WHITE}Endpoint:${NC}   ${CYAN}${st_ep:-автоматически}${NC} ${DIM}(auto)${NC}"
    fi
    [ -n "$ip" ] && echo -e "  ${WHITE}WARP IP:${NC}    ${GREEN}${ip}${NC}"
    [ -n "$loc" ] && echo -e "  ${WHITE}Страна:${NC}     ${GREEN}${loc}${NC}"
    if awg2_killswitch_active; then
        echo -e "  ${WHITE}Без утечки:${NC} ${GREEN}включён${NC}"
    else
        echo -e "  ${WHITE}Без утечки:${NC} ${RED}не активен${NC}"
    fi

    awg_load_clients
    echo -e "\n  ${WHITE}Клиентов в Soul Transfer: ${CYAN}${#AWG_SELECTED_IPS2[@]}${NC}"
    if [ ${#AWG_SELECTED_IPS2[@]} -gt 0 ]; then
        awg_parse_clients_table
        for ip in "${AWG_SELECTED_IPS2[@]}"; do
            echo -e "    ${BLUE}●${NC} $(awg_format_label "$ip")"
        done
    fi

    if is_warp2_running; then
        echo -e "\n  ${CYAN}── wg show ${ST_IF} ──${NC}"
        docker exec "$CONTAINER" sh -c "wg show ${ST_IF} 2>/dev/null" | while IFS= read -r l; do echo -e "  ${WHITE}$l${NC}"; done
    fi
    echo ""; read -p "Enter..."
}

st_menu() {
    while true; do
        clear
        echo -e "\n${CYAN}━━━ Soul Transfer ━━━${NC}\n"
        echo -e "  ${DIM}Второй интерфейс WARP (${ST_IF}) с отдельным аккаунтом и своим endpoint.${NC}"
        echo -e "  ${DIM}Клиентов назначают в меню клиентов (N-st), endpoint — в настройках WARP.${NC}\n"
        local state="${RED}не установлен${NC}"
        if is_warp2_installed; then
            if is_warp2_running; then state="${GREEN}подключён${NC}"; else state="${YELLOW}отключён${NC}"; fi
        fi
        echo -e "  ${WHITE}Второй интерфейс:${NC} ${state}\n"
        echo -e "  1) ${GREEN}Установить второй интерфейс${NC}"
        echo -e "  2) ${YELLOW}Перевыпуск ключа${NC}"
        echo -e "  3) 📊 Статус"
        echo -e "  4) ${RED}Удалить второй интерфейс${NC}"
        echo -e "  0) ${DIM}Назад${NC}"
        echo ""
        read -p "  Выбор: " sc
        case "$sc" in
            1) awg2_install ;;
            2) awg2_rekey ;;
            3) awg2_status ;;
            4) awg2_delete ;;
            0) return ;;
        esac
    done
}

# ═══════════════════════════════════════════════════════════════
#  INFO
# ═══════════════════════════════════════════════════════════════

show_info() {
    clear; echo ""
    echo -e "${MAGENTA}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${MAGENTA}  📚 AWGWARP Manager v${WARP_VERSION}                             ${NC}"
    echo -e "${MAGENTA}══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "${CYAN}═══ AmneziaWG ═══${NC}\n"
    echo -e "${WHITE}  Клиент → AmneziaWG Docker → warp WG → Cloudflare → Интернет${NC}\n"
    echo -e "${GREEN}  1.${NC} wgcf генерирует WireGuard-профиль WARP"
    echo -e "${GREEN}  2.${NC} WG-интерфейс warp внутри Docker-контейнера"
    echo -e "${GREEN}  3.${NC} Маршрутизация per-client через ip rule"
    echo -e "${GREEN}  4.${NC} Персистентность через start.sh контейнера"
    echo -e "${GREEN}  5.${NC} Soul Transfer — второй интерфейс warp2 со своим аккаунтом и endpoint"
    echo -e "\n${GREEN}  ✓${NC}  Разблокировка ChatGPT, Netflix, Disney+, Spotify"
    echo -e "${GREEN}  ✓${NC}  Чистый IP от Cloudflare"
    echo -e "${GREEN}  ✓${NC}  Бесплатно (Cloudflare WARP)"
    echo ""; read -p "Enter..."
}

# ═══════════════════════════════════════════════════════════════
#  FULL UNINSTALL
# ═══════════════════════════════════════════════════════════════

full_uninstall() {
    clear
    echo -e "\n${RED}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${RED}            ⚠  ПОЛНОЕ УДАЛЕНИЕ AWGWARP MANAGER  ⚠                  ${NC}"
    echo -e "${RED}════════════════════════════════════════════════════════════════${NC}\n"
    echo -e "${WHITE}Режим: ${CYAN}AmneziaWG${NC}\n"
    read -p "$(echo -e "${RED}Удалить полностью? (y/n): ${NC}")" c1
    [[ "$c1" != "y" ]] && return

    uninstall_awg

    awg_teardown_legacy_relay
    awg2_teardown_relay
    echo -e "  ${GREEN}✓${NC}  IPv6-relay (systemd)"

    rm -rf "$WARP_DIR" "$WARP_LOG"
    echo -e "  ${GREEN}✓${NC}  Конфигурация"
    rm -f /usr/local/bin/awgwarp
    echo -e "  ${GREEN}✓${NC}  Команда awgwarp"

    echo -e "\n${GREEN}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}  AWGWARP Manager полностью удалён.${NC}"
    echo -e "${GREEN}══════════════════════════════════════════════════════════════${NC}"
    log_action "UNINSTALL: full removal (amnezia)"
    read -p "Enter..."
    exit 0
}

# ═══════════════════════════════════════════════════════════════
#  MAIN MENU
# ═══════════════════════════════════════════════════════════════

show_menu() {
    while true; do
        clear
        local st sc
        st=$(get_warp_status_awg)
        sc="$RED"; [[ "$st" == *"Подключён"* ]] && sc="$GREEN"; [[ "$st" == *"Отключён"* && "$st" != *"Подключён"* ]] && sc="$YELLOW"

        echo -e "${MAGENTA}══════════════════════════════════════════════════════${NC}"
        echo -e "${MAGENTA}  AWGWARP Manager v${WARP_VERSION}                        ${NC}"
        echo -e "${MAGENTA}══════════════════════════════════════════════════════${NC}"
        echo -e "  ${WHITE}IP сервера:${NC} ${GREEN}${MY_IP}${NC}   ${WHITE}Режим:${NC} ${CYAN}AmneziaWG${NC}"
        echo -e "  ${WHITE}WARP:${NC} ${sc}${st}${NC}"
        if is_warp2_installed; then
            local st2="${YELLOW}Отключён${NC}"
            is_warp2_running && st2="${GREEN}Подключён${NC}"
            echo -e "  ${WHITE}Soul Transfer:${NC} ${st2}"
        fi
        if [ -n "${CONTAINER:-}" ]; then
            echo -e "  ${WHITE}Контейнер:${NC} ${CYAN}${CONTAINER}${NC}"
        fi

        echo -e "\n${CYAN}── WARP ───────────────────────────────────────────────${NC}"
        echo -e "  1) ${GREEN}Установить WARP${NC}"
        echo -e "  2) ${CYAN}Запустить WARP${NC}"
        echo -e "  3) ${YELLOW}Остановить WARP${NC}"
        echo -e "  4) 📊 Статус"
        echo -e "  5) 🔑 ${YELLOW}Перевыпуск ключа${NC}"
        echo -e "  6) 🌀 ${MAGENTA}Soul Transfer${NC}"

        echo -e "\n${CYAN}── AmneziaWG ──────────────────────────────────────────${NC}"
        echo -e "  7) 👥 ${GREEN}Управление клиентами WARP${NC}"
        local plan_short="Free"
        if [ -n "${WARP_LICENSE_KEY:-}" ]; then
            [ "${WARP_PLAN:-free}" = "plus" ] && plan_short="WARP+" || plan_short="WARP+?"
        fi
        echo -e "  8) 🔐 ${CYAN}Настройки WARP (License / Endpoint)${NC} ${DIM}(план: ${plan_short})${NC}"

        echo -e "\n${CYAN}── Прочее ─────────────────────────────────────────────${NC}"
        echo -e "  9) ${MAGENTA}📚 Инструкция${NC}"
        echo -e " 10) ${RED}⚠  Полное удаление${NC}"
        echo -e "  0) Выход"
        echo -e "${CYAN}──────────────────────────────────────────────────────${NC}"
        read -p "  Выбор: " ch

        case $ch in
            1)  install_warp_awg ;;
            2)  start_warp_awg ;;
            3)  stop_warp_awg ;;
            4)  show_status_awg ;;
            5)  rekey_warp_awg ;;
            6)  st_menu ;;
            7)  awg_toggle_clients_ssh ;;
            8)  awg_warp_settings_menu ;;
            9)  show_info ;;
            10) full_uninstall ;;
            0)  exit 0 ;;
        esac
    done
}

# ═══════════════════════════════════════════════════════════════
#  STARTUP
# ═══════════════════════════════════════════════════════════════

run_startup() {
    local total=6 s=0

    clear; echo ""
    echo -e "${MAGENTA}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${MAGENTA}            AWGWARP Manager v${WARP_VERSION} — Загрузка          ${NC}"
    echo -e "${MAGENTA}══════════════════════════════════════════════════════════════${NC}"
    echo ""

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Проверка root..." "$s" "$total"
    check_root
    printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   root OK                                    \n" "$s" "$total"

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Зависимости..." "$s" "$total"
    check_deps
    printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   Зависимости OK                             \n" "$s" "$total"

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Установка команды awgwarp..." "$s" "$total"
    local upgrade_msg="установлена"
    [ -s "/usr/local/bin/awgwarp" ] && upgrade_msg="обновлена (v${WARP_VERSION})"
    if [ "$(readlink -f "$0" 2>/dev/null)" != "/usr/local/bin/awgwarp" ]; then
        if [ -s "$0" ]; then
            # $0 — обычный файл: копирует его
            cp -f "$0" "/usr/local/bin/awgwarp.tmp" 2>/dev/null
        else
            # $0 — одноразовый канал (bash <(curl ...), /dev/fd/N): копировать нечего
            rm -f "/usr/local/bin/awgwarp.tmp" 2>/dev/null
        fi
        if [ -s "/usr/local/bin/awgwarp.tmp" ]; then
            mv -f "/usr/local/bin/awgwarp.tmp" "/usr/local/bin/awgwarp"
            chmod +x "/usr/local/bin/awgwarp"
        else
            rm -f "/usr/local/bin/awgwarp.tmp" 2>/dev/null
            if [ ! -s "/usr/local/bin/awgwarp" ]; then
                printf "\r  ${CYAN}[%d/%d]${NC}  ${RED}✗${NC}   Не удалось установить команду awgwarp                        \n" "$s" "$total"
                echo -e "${YELLOW}  Похоже, скрипт запущен через 'bash <(curl ...)' — из такого запуска${NC}"
                echo -e "${YELLOW}  self-copy не работает (\$0 указывает на одноразовый канал, не файл).${NC}"
                echo -e "${YELLOW}  Скачайте скрипт в обычный файл и запустите его так:${NC}"
                echo -e "${CYAN}    curl -fsSL <URL> -o awgwarp.sh && bash awgwarp.sh${NC}"
                upgrade_msg="НЕ установлена"
            else
                upgrade_msg="оставлена как есть (не удалось обновить)"
            fi
        fi
    fi
    printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   Команда awgwarp %s (локально)         \n" "$s" "$total" "$upgrade_msg"

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Определение IP..." "$s" "$total"
    get_my_ip
    printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   IP: %-25s             \n" "$s" "$total" "$MY_IP"

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Docker контейнер AmneziaWG..." "$s" "$total"
    if awg_pick_container 2>/dev/null; then
        awg_load_container_data 2>/dev/null
        printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   Контейнер: %-20s        \n" "$s" "$total" "$CONTAINER"
    else
        printf "\r  ${CYAN}[%d/%d]${NC}  ${YELLOW}⚠${NC}   Контейнер не найден                     \n" "$s" "$total"
    fi

    ((s++))
    printf "  ${CYAN}[%d/%d]${NC}  ${YELLOW}⏳${NC}  Проверка WARP..." "$s" "$total"
    local ws; ws=$(get_warp_status_awg)
    printf "\r  ${CYAN}[%d/%d]${NC}  ${GREEN}✓${NC}   WARP: %-25s           \n" "$s" "$total" "$ws"

    echo ""
    local w=40 bar=""
    for ((i=0; i<w; i++)); do bar+="█"; done
    echo -e "  ${CYAN}[${GREEN}${bar}${CYAN}]${NC} ${GREEN}100%${NC}"
    echo -e "\n  ${GREEN}✅  AWGWARP Manager v${WARP_VERSION} (AmneziaWG) готов!${NC}\n"
    sleep 2

    show_info
    show_menu
}

# ═══════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════

case "${1:-}" in
    *) init_config; run_startup ;;
esac
