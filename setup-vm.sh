#!/usr/bin/env bash
# setup-vm.sh — Настройка клиентской ВМ для работы строго через Gateway
# Поддерживает: Ubuntu Server, Linux Mint, Debian-based системы
# Запустите: sudo bash setup-vm.sh

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

ok()   { echo -e "${GREEN}✔${NC} $*"; }
fail() { echo -e "${RED}✗${NC} $*"; }
info() { echo -e "${CYAN}→${NC} $*"; }
warn() { echo -e "${YELLOW}!${NC} $*"; }
ask()  { echo -en "${CYAN}?${NC} ${BOLD}$*${NC} "; }

hr() { echo -e "${CYAN}$(printf '─%.0s' {1..60})${NC}"; }
step() { echo ""; hr; echo -e "  ${BOLD}$*${NC}"; hr; }

# ── root check ───────────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Запустите скрипт с правами root: sudo bash $0${NC}"
    exit 1
fi

hr
echo -e "${CYAN}${BOLD}  hvcli — Настройка клиентской ВМ${NC}"
echo -e "${CYAN}  Весь трафик будет идти только через Gateway.${NC}"
hr
echo ""

# ── проверка на повторный запуск ─────────────────────────────────────────────
ALREADY_CONFIGURED=false
if nft list table inet hvcli_lockdown &>/dev/null; then
    ALREADY_CONFIGURED=true
fi

if $ALREADY_CONFIGURED; then
    warn "Обнаружена существующая конфигурация hvcli!"
    echo -e "  Найдено:"
    nft list table inet hvcli_lockdown &>/dev/null && echo -e "    ${YELLOW}→${NC} nftables: таблица hvcli_lockdown"
    ip route show default 2>/dev/null | head -1 | while read -r line; do
        echo -e "    ${YELLOW}→${NC} Маршрут: $line"
    done
    if [[ -f /etc/netplan/00-hvcli.yaml ]]; then
        echo -e "    ${YELLOW}→${NC} Netplan: /etc/netplan/00-hvcli.yaml"
    fi
    echo ""
    ask "Перенастроить? (y/n) [n]:"; read -r RECONF
    RECONF="${RECONF:-n}"
    if [[ "$RECONF" != "y" && "$RECONF" != "Y" ]]; then
        echo "Отменено."
        exit 0
    fi
    echo ""
fi

# ── определение ОС ───────────────────────────────────────────────────────────
OS_ID="unknown"
if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
fi

NETPLAN_AVAILABLE=false
if command -v netplan &>/dev/null; then
    NETPLAN_AVAILABLE=true
fi

info "ОС: ${PRETTY_NAME:-$OS_ID}"
info "Netplan: ${NETPLAN_AVAILABLE}"
echo ""

# ── сбор информации ──────────────────────────────────────────────────────────
step "Шаг 1: Параметры сети"

echo -e "${CYAN}Доступные интерфейсы:${NC}"
ip link show | awk -F': ' '/^[0-9]+:/{iface=$2} /link\/ether/{print "  " iface}' | grep -v lo || \
    ip link show | grep -E '^[0-9]+:' | grep -v lo | awk -F': ' '{print "  " $2}'
echo ""

# Автодетект первого non-loopback интерфейса
DEFAULT_IF=$(ip link show | awk -F': ' '/^[0-9]+: /{iface=$2} /link\/ether/{print iface; exit}')
DEFAULT_IF="${DEFAULT_IF:-eth0}"

ask "Сетевой интерфейс ВМ [${DEFAULT_IF}]:"; read -r VM_IF
VM_IF="${VM_IF:-$DEFAULT_IF}"

ask "IP-адрес этой ВМ с маской (напр. 192.168.10.10/24):"; read -r VM_IP
while [[ ! "$VM_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; do
    warn "Введите IP в формате X.X.X.X/XX"
    ask "IP-адрес этой ВМ с маской:"; read -r VM_IP
done

ask "IP Gateway (напр. 192.168.10.1):"; read -r GW_IP
while [[ ! "$GW_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; do
    warn "Введите корректный IP-адрес"
    ask "IP Gateway:"; read -r GW_IP
done

ask "DNS-сервер [${GW_IP}]:"; read -r DNS_IP
DNS_IP="${DNS_IP:-$GW_IP}"

echo ""
echo -e "${CYAN}Параметры:${NC}"
echo -e "  Интерфейс: ${BOLD}${VM_IF}${NC}"
echo -e "  IP ВМ:     ${BOLD}${VM_IP}${NC}"
echo -e "  Gateway:   ${BOLD}${GW_IP}${NC}"
echo -e "  DNS:       ${BOLD}${DNS_IP}${NC}"
echo ""
ask "Всё верно? (y/n) [y]:"; read -r CONFIRM
CONFIRM="${CONFIRM:-y}"
if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
    echo "Отменено."
    exit 0
fi

# ── установка зависимостей ───────────────────────────────────────────────────
step "Шаг 2: Установка пакетов"

PKGS_NEEDED=""
for pkg in nftables dnsutils iproute2; do
    if ! dpkg -l "$pkg" &>/dev/null; then
        PKGS_NEEDED="$PKGS_NEEDED $pkg"
    fi
done

if [[ -n "$PKGS_NEEDED" ]]; then
    info "Устанавливаем:${PKGS_NEEDED}"
    apt-get update -q
    apt-get install -y -q $PKGS_NEEDED
    ok "Пакеты установлены"
else
    ok "Все необходимые пакеты уже установлены"
fi

# ── настройка сети ───────────────────────────────────────────────────────────
step "Шаг 3: Настройка сети"

if $NETPLAN_AVAILABLE; then
    NETPLAN_DIR="/etc/netplan"
    # Найти существующий конфиг или создать новый
    EXISTING=$(find "${NETPLAN_DIR}" -maxdepth 1 -name '*.yaml' 2>/dev/null | head -1 || true)
    if [[ -n "$EXISTING" ]]; then
        NETPLAN_FILE="$EXISTING"
        info "Найден существующий конфиг: ${NETPLAN_FILE}"
        # Показываем текущую конфигурацию
        echo -e "  ${CYAN}Текущий netplan:${NC}"
        sed 's/^/    /' "$NETPLAN_FILE"
        echo ""
        ask "Перезаписать ${NETPLAN_FILE}? (y/n) [y]:"; read -r OVERWRITE_NETPLAN
        OVERWRITE_NETPLAN="${OVERWRITE_NETPLAN:-y}"
        if [[ "$OVERWRITE_NETPLAN" != "y" && "$OVERWRITE_NETPLAN" != "Y" ]]; then
            ok "Netplan — пропущено (оставлен текущий конфиг)"
            NETPLAN_SKIP=true
        fi
        if [[ "${NETPLAN_SKIP:-false}" != "true" ]]; then
            cp "${NETPLAN_FILE}" "${NETPLAN_FILE}.bak"
            ok "Резервная копия: ${NETPLAN_FILE}.bak"
        fi
    else
        NETPLAN_FILE="${NETPLAN_DIR}/00-hvcli.yaml"
    fi

    if [[ "${NETPLAN_SKIP:-false}" != "true" ]]; then
    cat > "$NETPLAN_FILE" << NETPLAN
network:
  version: 2
  ethernets:
    ${VM_IF}:
      dhcp4: false
      addresses:
        - ${VM_IP}
      routes:
        - to: default
          via: ${GW_IP}
          metric: 100
      nameservers:
        addresses:
          - ${DNS_IP}
NETPLAN

    chmod 600 "$NETPLAN_FILE"
    ok "Netplan конфиг записан: ${NETPLAN_FILE}"

    info "Применяем netplan..."
    netplan apply
    ok "Netplan применён"
    fi # конец NETPLAN_SKIP

else
    # Для систем без netplan — /etc/network/interfaces
    info "Netplan не найден, используем /etc/network/interfaces"
    IFACES_FILE="/etc/network/interfaces"
    IFACES_SKIP=false

    # Проверяем есть ли уже конфигурация этого интерфейса
    if grep -q "iface ${VM_IF}" "$IFACES_FILE" 2>/dev/null; then
        warn "Интерфейс ${VM_IF} уже настроен в ${IFACES_FILE}"
        grep -A5 "iface ${VM_IF}" "$IFACES_FILE" | sed 's/^/    /'
        ask "Перезаписать? (y/n) [y]:"; read -r OVERWRITE_IFACES
        OVERWRITE_IFACES="${OVERWRITE_IFACES:-y}"
        if [[ "$OVERWRITE_IFACES" != "y" && "$OVERWRITE_IFACES" != "Y" ]]; then
            ok "/etc/network/interfaces — пропущено"
            IFACES_SKIP=true
        fi
    fi

    if [[ "$IFACES_SKIP" != "true" ]]; then
    cp "${IFACES_FILE}" "${IFACES_FILE}.bak" 2>/dev/null || true
    ok "Резервная копия: ${IFACES_FILE}.bak"

    # Убираем старую конфигурацию интерфейса
    sed -i "/^auto ${VM_IF}/,/^$/d" "$IFACES_FILE" 2>/dev/null || true
    sed -i "/^iface ${VM_IF}/,/^$/d" "$IFACES_FILE" 2>/dev/null || true

    cat >> "$IFACES_FILE" << IFACES

auto ${VM_IF}
iface ${VM_IF} inet static
    address ${VM_IP}
    gateway ${GW_IP}
    dns-nameservers ${DNS_IP}
IFACES

    ok "/etc/network/interfaces обновлён"
    info "Перезапускаем networking..."
    systemctl restart networking 2>/dev/null || ifup "$VM_IF" 2>/dev/null || true
    ok "Сеть перезапущена"
    fi # конец IFACES_SKIP
fi

# ── блокировка обхода шлюза (nftables) ───────────────────────────────────────
step "Шаг 4: Блокировка обхода Gateway (nftables)"

NFT_SKIP=false
if nft list table inet hvcli_lockdown &>/dev/null; then
    warn "Правила nftables (hvcli_lockdown) уже существуют."
    ask "Перезаписать? (y/n) [y]:"; read -r OVERWRITE_NFT
    OVERWRITE_NFT="${OVERWRITE_NFT:-y}"
    if [[ "$OVERWRITE_NFT" != "y" && "$OVERWRITE_NFT" != "Y" ]]; then
        ok "nftables — пропущено (оставлены текущие правила)"
        NFT_SKIP=true
    fi
fi

if [[ "$NFT_SKIP" != "true" ]]; then

# Извлекаем подсеть шлюза
GW_NETWORK=$(python3 -c "
import ipaddress
net = ipaddress.ip_interface('${VM_IP}').network
print(str(net))
" 2>/dev/null || echo "${GW_IP%.*}.0/24")

cat > /etc/nftables.conf << NFTEOF
#!/usr/sbin/nft -f
# hvcli: блокировка обхода Gateway

flush ruleset

table inet hvcli_lockdown {

  chain output {
    type filter hook output priority 0;
    policy accept;

    # Разрешаем трафик внутри LAN-подсети
    ip daddr ${GW_NETWORK} accept

    # Разрешаем DNS только через gateway
    ip daddr != ${GW_IP} udp dport 53 drop
    ip daddr != ${GW_IP} tcp dport 53 drop

    # Разрешаем исходящий только через gateway (localhost исключаем)
    ip daddr 127.0.0.0/8 accept
    ip daddr ${GW_IP} accept

    # Блокируем прямой выход в интернет (обход gateway)
    ip daddr != ${GW_NETWORK} drop
  }

  chain input {
    type filter hook input priority 0;
    policy accept;

    # Разрешаем установленные соединения
    ct state established,related accept

    # Разрешаем ICMP
    ip protocol icmp accept

    # Разрешаем SSH с gateway
    ip saddr ${GW_IP} tcp dport 22 accept

    # Разрешаем трафик с LAN
    ip saddr ${GW_NETWORK} accept

    # Остальное — дропаем
    drop
  }
}
NFTEOF

systemctl enable nftables
systemctl restart nftables
ok "nftables правила применены и включены при загрузке"
ok "Блокировка: DNS только через ${GW_IP}, выход только через ${GW_IP}"

fi # конец NFT_SKIP

# ── resolv.conf ──────────────────────────────────────────────────────────────
step "Шаг 5: DNS"

DNS_SKIP=false
# Проверяем текущий DNS
CURRENT_DNS=$(grep -v '^#' /etc/resolv.conf 2>/dev/null | grep nameserver | head -1 | awk '{print $2}')
if [[ "$CURRENT_DNS" == "$DNS_IP" ]]; then
    ok "DNS уже настроен на ${DNS_IP} — пропускаем"
    DNS_SKIP=true
elif [[ -n "$CURRENT_DNS" ]]; then
    warn "DNS уже настроен: nameserver ${CURRENT_DNS}"
    ask "Перенастроить на ${DNS_IP}? (y/n) [y]:"; read -r OVERWRITE_DNS
    OVERWRITE_DNS="${OVERWRITE_DNS:-y}"
    if [[ "$OVERWRITE_DNS" != "y" && "$OVERWRITE_DNS" != "Y" ]]; then
        ok "DNS — пропущено"
        DNS_SKIP=true
    fi
fi

if [[ "$DNS_SKIP" != "true" ]]; then
# Отключаем systemd-resolved если мешает
if systemctl is-active systemd-resolved &>/dev/null; then
    warn "systemd-resolved активен, будет отключён для прямого DNS."
    ask "Отключить systemd-resolved? (y/n) [y]:"; read -r DISABLE_RESOLVED
    DISABLE_RESOLVED="${DISABLE_RESOLVED:-y}"
    if [[ "$DISABLE_RESOLVED" == "y" || "$DISABLE_RESOLVED" == "Y" ]]; then
        systemctl disable --now systemd-resolved 2>/dev/null || true
        rm -f /etc/resolv.conf
        info "systemd-resolved отключён"
    fi
fi

echo "nameserver ${DNS_IP}" > /etc/resolv.conf
ok "DNS настроен: ${DNS_IP}"
fi # конец DNS_SKIP

# ── проверка ─────────────────────────────────────────────────────────────────
step "Шаг 6: Проверка подключения"

echo ""
PASS=0; FAIL=0

check() {
    local desc="$1"; local cmd="$2"
    if eval "$cmd" &>/dev/null; then
        ok "$desc"
        ((PASS++)) || true
    else
        fail "$desc"
        ((FAIL++)) || true
    fi
}

check "Маршрут по умолчанию через ${GW_IP}" \
    "ip route show default | grep -q 'via ${GW_IP}'"

check "Ping gateway (${GW_IP})" \
    "ping -c 1 -W 3 ${GW_IP}"

check "Ping внешний (8.8.8.8)" \
    "ping -c 1 -W 5 8.8.8.8"

check "DNS-запрос через gateway" \
    "dig +short +timeout=5 google.com @${DNS_IP} | grep -E '^[0-9]+\.[0-9]+'"

check "nftables активен" \
    "systemctl is-active nftables"

check "Нет обходного маршрута (только один default GW)" \
    "test \$(ip route show default | wc -l) -le 1"

echo ""
hr

if [[ $FAIL -eq 0 ]]; then
    echo -e "${GREEN}${BOLD}  ВМ настроена успешно! Все проверки пройдены (${PASS}/${PASS}).${NC}"
else
    echo -e "${YELLOW}${BOLD}  Завершено с предупреждениями: ${PASS} ОК / ${FAIL} ОШИБОК${NC}"
    warn "Проверьте настройки Gateway VM и сетевую связность."
fi

hr
echo ""
echo -e "  ${CYAN}Конфигурация:${NC}"
echo -e "  IP ВМ:   ${BOLD}${VM_IP}${NC}"
echo -e "  Gateway: ${BOLD}${GW_IP}${NC}"
echo -e "  DNS:     ${BOLD}${DNS_IP}${NC}"
echo ""
echo -e "  ${YELLOW}Все изменения сохранены и будут применяться после перезагрузки.${NC}"
echo ""
