#!/usr/bin/env bash
# setup-gateway.sh — Первоначальная настройка Gateway VM для hvcli
# Запускается один раз на Gateway VM с правами root.
# Устанавливает: таблицы маршрутизации, watchdog VPN, conntrack, hvcli-routes.service

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

ok()   { echo -e "${GREEN}✔${NC} $*"; }
fail() { echo -e "${RED}✗${NC} $*"; }
info() { echo -e "${CYAN}→${NC} $*"; }
warn() { echo -e "${YELLOW}!${NC} $*"; }
ask()  { echo -en "${CYAN}?${NC} $* "; }

hr() { echo -e "${CYAN}$(printf '─%.0s' {1..60})${NC}"; }

# ── root check ──────────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Запустите скрипт с правами root: sudo bash $0${NC}"
    exit 1
fi

hr
echo -e "${CYAN}  hvcli — Настройка Gateway VM${NC}"
hr
echo ""

# ── проверка на повторный запуск ─────────────────────────────────────────────
ALREADY_CONFIGURED=false
if [[ -d /etc/hvcli ]] || systemctl is-enabled hvcli-routes.service &>/dev/null; then
    ALREADY_CONFIGURED=true
    warn "Обнаружена существующая конфигурация hvcli!"
    echo -e "  Найдено:"
    [[ -d /etc/hvcli ]]     && echo -e "    ${YELLOW}→${NC} /etc/hvcli/"
    [[ -f /etc/hvcli/routes.conf ]] && echo -e "    ${YELLOW}→${NC} /etc/hvcli/routes.conf"
    systemctl is-enabled hvcli-routes.service &>/dev/null && echo -e "    ${YELLOW}→${NC} hvcli-routes.service"
    systemctl is-enabled hvcli-vpn-watchdog.timer &>/dev/null && echo -e "    ${YELLOW}→${NC} hvcli-vpn-watchdog.timer"
    [[ -f /etc/sudoers.d/hvcli ]] && echo -e "    ${YELLOW}→${NC} /etc/sudoers.d/hvcli"
    echo ""
    ask "Перенастроить? Существующие правила маршрутизации будут сохранены. (y/n) [n]:"; read -r RECONF
    RECONF="${RECONF:-n}"
    if [[ "$RECONF" != "y" && "$RECONF" != "Y" ]]; then
        echo "Отменено."
        exit 0
    fi
    echo ""
fi

# ── сбор информации ──────────────────────────────────────────────────────────
echo -e "${CYAN}Интерфейсы:${NC}"
ip -br addr show 2>/dev/null || ip link show | grep -E '^[0-9]+:'
echo ""

ask "WAN-интерфейс (интернет, напр. enp1s0):"; read -r WAN_IF
ask "LAN-интерфейс (внутренняя сеть, напр. enp7s0):"; read -r LAN_IF
ask "IP шлюза в LAN (напр. 192.168.10.1):"; read -r GW_LAN_IP
ask "LAN-подсеть (напр. 192.168.10.0/24):"; read -r LAN_SUBNET

echo ""
echo -e "${CYAN}Конфигурация VPN:${NC}"
ask "Имя OpenVPN-конфига (напр. myvps, без .conf; Enter — пропустить):"; read -r OVPN_CONFIG
ask "WireGuard-интерфейс IVPN (напр. wg0; Enter — пропустить):"; read -r WG_IF

# дефолты
OVPN_CONFIG="${OVPN_CONFIG:-}"
WG_IF="${WG_IF:-}"
OVPN_TUN="${OVPN_TUN:-tun0}"

echo ""
hr
info "Проверяем пакеты..."
hr

PKGS_NEEDED=""
for pkg in nftables dnsmasq conntrack python3 iproute2; do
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

# ── директория конфигов hvcli ────────────────────────────────────────────────
mkdir -p /etc/hvcli
touch /etc/hvcli/routes.conf
ok "Директория /etc/hvcli создана"

# ── таблицы маршрутизации (/etc/iproute2/rt_tables) ─────────────────────────
hr
info "Настройка таблиц маршрутизации..."
hr

for entry in "100 hvcli_nat" "101 hvcli_openvpn" "102 hvcli_ivpn"; do
    table_id="${entry%% *}"
    table_name="${entry##* }"
    if ! grep -q "^${table_id}" /etc/iproute2/rt_tables 2>/dev/null; then
        echo "${table_id}    ${table_name}" >> /etc/iproute2/rt_tables
        ok "Таблица ${table_name} (${table_id}) добавлена"
    else
        warn "Таблица ${table_id} уже существует — пропускаем"
    fi
done

# ── маршруты в таблицах ──────────────────────────────────────────────────────
WAN_GW=$(ip route show default | awk '/default via/{print $3; exit}')
if [[ -n "$WAN_GW" ]]; then
    ip route replace default via "$WAN_GW" dev "$WAN_IF" table 100 2>/dev/null || true
    ok "Таблица 100 (nat): default via ${WAN_GW} dev ${WAN_IF}"
else
    warn "Не удалось определить WAN-шлюз автоматически"
fi

if [[ -n "$OVPN_CONFIG" ]]; then
    info "Маршрут для OpenVPN будет добавлен автоматически при поднятии ${OVPN_TUN}"
fi

if [[ -n "$WG_IF" ]]; then
    info "Маршрут для IVPN (${WG_IF}) будет добавлен при поднятии интерфейса"
fi

# ── systemd сервис: hvcli-routes ─────────────────────────────────────────────
hr
if systemctl is-enabled hvcli-routes.service &>/dev/null; then
    warn "Сервис hvcli-routes.service уже существует."
    ask "Перезаписать? (y/n) [y]:"; read -r OVERWRITE_ROUTES
    OVERWRITE_ROUTES="${OVERWRITE_ROUTES:-y}"
    if [[ "$OVERWRITE_ROUTES" != "y" && "$OVERWRITE_ROUTES" != "Y" ]]; then
        ok "hvcli-routes.service — пропущено"
    fi
fi
if [[ "${OVERWRITE_ROUTES:-y}" == "y" || "${OVERWRITE_ROUTES:-y}" == "Y" ]]; then
info "Создание сервиса hvcli-routes (восстановление ip rule при перезагрузке)..."
hr

cat > /usr/local/lib/hvcli-routes.py << 'PYEOF'
#!/usr/bin/env python3
"""Применяет ip rule из /etc/hvcli/routes.conf при старте системы."""
import subprocess, sys, os

ROUTES_FILE = "/etc/hvcli/routes.conf"
TABLE_MAP = {"nat": "100", "openvpn": "101", "ivpn": "102"}

def run(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True)

def flush_hvcli_rules():
    result = run("ip rule list")
    for line in result.stdout.splitlines():
        if "lookup hvcli_" in line or "lookup 100" in line or "lookup 101" in line or "lookup 102" in line:
            prio = line.split(":")[0].strip()
            run(f"ip rule del priority {prio} 2>/dev/null || true")

def apply_rules():
    if not os.path.exists(ROUTES_FILE):
        print(f"[hvcli-routes] {ROUTES_FILE} не найден, пропускаем")
        return
    flush_hvcli_rules()
    with open(ROUTES_FILE) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            ip, table = parts[0], parts[1]
            # table может быть именем (nat/openvpn/ivpn) или числом
            table_id = TABLE_MAP.get(table, table)
            r = run(f"ip rule add from {ip} lookup {table_id}")
            if r.returncode == 0:
                print(f"[hvcli-routes] {ip} → table {table_id} ({table})")
            else:
                print(f"[hvcli-routes] ОШИБКА {ip}: {r.stderr.strip()}", file=sys.stderr)

if __name__ == "__main__":
    apply_rules()
PYEOF
chmod +x /usr/local/lib/hvcli-routes.py

cat > /etc/systemd/system/hvcli-routes.service << EOF
[Unit]
Description=hvcli: restore IP routing policy rules
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/local/lib/hvcli-routes.py
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable hvcli-routes.service
ok "Сервис hvcli-routes.service создан и включён"
fi # конец блока OVERWRITE_ROUTES

# ── systemd сервис: hvcli-vpn-watchdog ──────────────────────────────────────
hr
OVERWRITE_WATCHDOG="y"
if systemctl is-enabled hvcli-vpn-watchdog.timer &>/dev/null; then
    warn "Сервис hvcli-vpn-watchdog.timer уже существует."
    ask "Перезаписать? (y/n) [y]:"; read -r OVERWRITE_WATCHDOG
    OVERWRITE_WATCHDOG="${OVERWRITE_WATCHDOG:-y}"
    if [[ "$OVERWRITE_WATCHDOG" != "y" && "$OVERWRITE_WATCHDOG" != "Y" ]]; then
        ok "hvcli-vpn-watchdog — пропущено"
    fi
fi
if [[ "$OVERWRITE_WATCHDOG" == "y" || "$OVERWRITE_WATCHDOG" == "Y" ]]; then
info "Создание VPN watchdog (автопереподключение OpenVPN/IVPN)..."
hr

cat > /usr/local/lib/hvcli-vpn-watchdog.py << PYEOF
#!/usr/bin/env python3
"""
hvcli-vpn-watchdog: проверяет VPN-каналы и переподключает при сбое.
Запускается как systemd-таймер каждые 30 секунд.
"""
import subprocess, os, sys, datetime, time

LOG = "/var/log/hvcli-vpn.log"
PING_TARGET = "8.8.8.8"
PING_TIMEOUT = 5  # секунд
OVPN_CONFIG = "${OVPN_CONFIG}"
WG_IF = "${WG_IF}"
OVPN_TUN = "tun0"

def log(msg):
    ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    with open(LOG, "a") as f:
        f.write(line + "\n")

def run(cmd, timeout=10):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)
    return r.returncode, r.stdout.strip(), r.stderr.strip()

def iface_up(iface):
    rc, out, _ = run(f"ip link show {iface} 2>/dev/null")
    return rc == 0 and "UP" in out

def ping_via(iface):
    rc, _, _ = run(
        f"ping -c 1 -W {PING_TIMEOUT} -I {iface} {PING_TARGET}",
        timeout=PING_TIMEOUT + 2
    )
    return rc == 0

def check_openvpn():
    if not OVPN_CONFIG:
        return
    svc = f"openvpn@{OVPN_CONFIG}"
    rc, out, _ = run(f"systemctl is-active {svc}")
    active = rc == 0
    tun_ok = iface_up(OVPN_TUN) if active else False
    ping_ok = ping_via(OVPN_TUN) if tun_ok else False

    if active and tun_ok and ping_ok:
        log(f"OpenVPN ({svc}): OK")
        return
    log(f"OpenVPN ({svc}): СБОЙ (active={active} tun={tun_ok} ping={ping_ok}) → перезапуск")
    run(f"systemctl restart {svc}")
    time.sleep(10)
    rc2, _, _ = run(f"systemctl is-active {svc}")
    if rc2 == 0:
        log(f"OpenVPN ({svc}): перезапущен успешно")
    else:
        log(f"OpenVPN ({svc}): ОШИБКА после перезапуска")

def check_wireguard():
    if not WG_IF:
        return
    rc, out, _ = run(f"wg show {WG_IF} 2>/dev/null")
    iface_ok = rc == 0
    ping_ok = ping_via(WG_IF) if iface_ok else False

    if iface_ok and ping_ok:
        log(f"WireGuard ({WG_IF}): OK")
        return
    log(f"WireGuard ({WG_IF}): СБОЙ (iface={iface_ok} ping={ping_ok}) → переподключение")
    run(f"wg-quick down {WG_IF} 2>/dev/null || true")
    time.sleep(2)
    run(f"wg-quick up {WG_IF}")
    time.sleep(5)
    rc2, _, _ = run(f"wg show {WG_IF} 2>/dev/null")
    if rc2 == 0:
        log(f"WireGuard ({WG_IF}): переподключён успешно")
    else:
        log(f"WireGuard ({WG_IF}): ОШИБКА после переподключения")

check_openvpn()
check_wireguard()
PYEOF
chmod +x /usr/local/lib/hvcli-vpn-watchdog.py

cat > /etc/systemd/system/hvcli-vpn-watchdog.service << EOF
[Unit]
Description=hvcli: VPN watchdog (reconnect on failure)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/local/lib/hvcli-vpn-watchdog.py
EOF

cat > /etc/systemd/system/hvcli-vpn-watchdog.timer << EOF
[Unit]
Description=hvcli: run VPN watchdog every 30 seconds

[Timer]
OnBootSec=60
OnUnitActiveSec=30s
Unit=hvcli-vpn-watchdog.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now hvcli-vpn-watchdog.timer
ok "Сервис hvcli-vpn-watchdog.timer создан и запущен"
fi # конец блока OVERWRITE_WATCHDOG

# ── sudoers для hvcli SSH-пользователя ──────────────────────────────────────
hr
info "Настройка sudoers для удалённого управления..."
hr

if [[ -f /etc/sudoers.d/hvcli ]]; then
    warn "Файл /etc/sudoers.d/hvcli уже существует:"
    echo -e "  ${CYAN}$(head -3 /etc/sudoers.d/hvcli)${NC}"
    ask "Перезаписать? (y/n) [y]:"; read -r OVERWRITE_SUDOERS
    OVERWRITE_SUDOERS="${OVERWRITE_SUDOERS:-y}"
    if [[ "$OVERWRITE_SUDOERS" != "y" && "$OVERWRITE_SUDOERS" != "Y" ]]; then
        ok "sudoers — пропущено"
    fi
fi

if [[ "${OVERWRITE_SUDOERS:-y}" == "y" || "${OVERWRITE_SUDOERS:-y}" == "Y" ]]; then
ask "Пользователь SSH для hvcli (напр. ubuntu):"; read -r HVCLI_USER

cat > /etc/sudoers.d/hvcli << EOF
# hvcli: разрешить управление сетью и VPN без пароля
${HVCLI_USER} ALL=(ALL) NOPASSWD: \\
    /usr/sbin/nft, \\
    /sbin/ip, \\
    /usr/bin/ip, \\
    /bin/systemctl is-active *, \\
    /bin/systemctl restart *, \\
    /bin/systemctl status *, \\
    /usr/bin/conntrack, \\
    /usr/sbin/conntrack, \\
    /usr/bin/wg, \\
    /usr/bin/wg-quick, \\
    /bin/cat /proc/sys/net/ipv4/ip_forward, \\
    /bin/cat /proc/net/dev, \\
    /usr/bin/tee /etc/hvcli/routes.conf
EOF
chmod 0440 /etc/sudoers.d/hvcli
ok "sudoers /etc/sudoers.d/hvcli создан для пользователя ${HVCLI_USER}"
fi # конец блока OVERWRITE_SUDOERS

# ── итоговый статус ──────────────────────────────────────────────────────────
echo ""
hr
echo -e "${GREEN}  Gateway VM настроена успешно!${NC}"
hr
echo ""
echo -e "  WAN интерфейс:   ${CYAN}${WAN_IF}${NC}"
echo -e "  LAN интерфейс:   ${CYAN}${LAN_IF}${NC}  (${GW_LAN_IP})"
echo -e "  LAN подсеть:     ${CYAN}${LAN_SUBNET}${NC}"
[[ -n "$OVPN_CONFIG" ]] && echo -e "  OpenVPN config:  ${CYAN}${OVPN_CONFIG}${NC}"
[[ -n "$WG_IF" ]]       && echo -e "  WireGuard (IVPN):${CYAN}${WG_IF}${NC}"
echo ""
echo -e "  ${YELLOW}Файлы:${NC}"
echo -e "  /etc/hvcli/routes.conf    — правила маршрутизации ВМ"
echo -e "  /var/log/hvcli-vpn.log    — лог VPN watchdog"
echo -e "  /etc/sudoers.d/hvcli      — права для SSH-управления"
echo ""
echo -e "  ${YELLOW}Следующий шаг:${NC} запустите hvcli на хосте гипервизора."
echo ""
