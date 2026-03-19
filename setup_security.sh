#!/usr/bin/env bash
# =============================================================================
# setup_security.sh — Скрипт первичной настройки безопасности сервера
# Поддерживаемые ОС: Ubuntu 20.04+, Debian 10+
# Использование: sudo bash setup_security.sh --user <username> [--ssh-port <port>]
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Цвета и вывод
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

TOTAL_STEPS=9
CURRENT_STEP=0
FAILED_CHECKS=0

log_info()  { echo -e "${BLUE}[INFO]${RESET}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${RESET}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
log_error() { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
log_check_ok()   { echo -e "  ${GREEN}✔${RESET} $*"; }
log_check_fail() { echo -e "  ${RED}✘${RESET} $*"; ((FAILED_CHECKS++)); }

step() {
    ((CURRENT_STEP++))
    echo ""
    echo -e "${BOLD}${CYAN}━━━ [${CURRENT_STEP}/${TOTAL_STEPS}] $* ━━━${RESET}"
}

# ---------------------------------------------------------------------------
# Аргументы
# ---------------------------------------------------------------------------
NEW_USER=""
SSH_PORT=2222

usage() {
    echo "Использование: sudo bash $0 --user <username> [--ssh-port <port>]"
    echo "  --user       Имя нового sudo-пользователя (обязательно)"
    echo "  --ssh-port   Новый SSH-порт (по умолчанию: 2222)"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --user)      NEW_USER="$2";    shift 2 ;;
        --ssh-port)  SSH_PORT="$2";   shift 2 ;;
        -h|--help)   usage ;;
        *)           log_error "Неизвестный аргумент: $1"; usage ;;
    esac
done

[[ -z "$NEW_USER" ]] && { log_error "Параметр --user обязателен."; usage; }
[[ "$EUID" -ne 0 ]]  && { log_error "Запустите скрипт от root: sudo bash $0 ..."; exit 1; }

# Проверка допустимости порта
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
    log_error "Некорректный SSH-порт: $SSH_PORT"; exit 1
fi

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}║       Настройка безопасности сервера                ║${RESET}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${RESET}"
echo -e "  Пользователь : ${CYAN}${NEW_USER}${RESET}"
echo -e "  SSH-порт     : ${CYAN}${SSH_PORT}${RESET}"
echo ""

# ---------------------------------------------------------------------------
# Шаг 1: Обновление системы
# ---------------------------------------------------------------------------
step "Обновление системы"
log_info "Обновляю списки пакетов..."
apt-get update -qq
log_info "Устанавливаю обновления безопасности..."
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold"
log_ok "Система обновлена"

# ---------------------------------------------------------------------------
# Шаг 2: Создание sudo-пользователя
# ---------------------------------------------------------------------------
step "Создание пользователя '${NEW_USER}' с sudo-доступом"

if id "$NEW_USER" &>/dev/null; then
    log_warn "Пользователь '${NEW_USER}' уже существует, пропускаю создание"
else
    log_info "Создаю пользователя..."
    useradd -m -s /bin/bash "$NEW_USER"
    log_ok "Пользователь создан"
fi

log_info "Добавляю в группу sudo..."
usermod -aG sudo "$NEW_USER"
log_ok "Пользователь добавлен в группу sudo"

# Копируем SSH-ключи из root
if [[ -f /root/.ssh/authorized_keys ]]; then
    log_info "Копирую SSH-ключи из root..."
    USER_HOME="/home/${NEW_USER}"
    mkdir -p "${USER_HOME}/.ssh"
    cp /root/.ssh/authorized_keys "${USER_HOME}/.ssh/authorized_keys"
    chown -R "${NEW_USER}:${NEW_USER}" "${USER_HOME}/.ssh"
    chmod 700 "${USER_HOME}/.ssh"
    chmod 600 "${USER_HOME}/.ssh/authorized_keys"
    log_ok "SSH-ключи скопированы"
else
    log_warn "authorized_keys у root не найден — добавьте ключи вручную: /home/${NEW_USER}/.ssh/authorized_keys"
fi

# Разрешаем sudo без пароля для автоматизации (опционально — безопасно для CI/CD)
# Закомментировано — раскомментируйте если нужно
# echo "${NEW_USER} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${NEW_USER}

# ---------------------------------------------------------------------------
# Шаг 3: Установка необходимых пакетов
# ---------------------------------------------------------------------------
step "Установка пакетов безопасности"
log_info "Устанавливаю: ufw, fail2ban, unattended-upgrades, auditd..."
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    ufw \
    fail2ban \
    unattended-upgrades \
    apt-listchanges \
    auditd \
    audispd-plugins 2>/dev/null || true
log_ok "Пакеты установлены"

# ---------------------------------------------------------------------------
# Шаг 4: Настройка файрвола UFW (БЕЗ потери SSH-соединения)
# ---------------------------------------------------------------------------
step "Настройка файрвола UFW"

log_info "Сбрасываю правила UFW..."
ufw --force reset >/dev/null 2>&1

log_info "Устанавливаю политику по умолчанию (deny incoming / allow outgoing)..."
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

# ВАЖНО: сначала открываем ОБА порта SSH, чтобы не потерять соединение
log_info "Открываю текущий SSH-порт 22 (временно)..."
ufw allow 22/tcp >/dev/null

log_info "Открываю новый SSH-порт ${SSH_PORT}..."
ufw allow "${SSH_PORT}/tcp" >/dev/null

log_info "Включаю UFW..."
ufw --force enable >/dev/null
log_ok "UFW включён. Открыты порты 22 (временно) и ${SSH_PORT}"

# ---------------------------------------------------------------------------
# Шаг 5: Настройка SSH
# ---------------------------------------------------------------------------
step "Hardening SSH"

SSH_CONFIG="/etc/ssh/sshd_config"
log_info "Создаю резервную копию: ${SSH_CONFIG}.bak"
cp "$SSH_CONFIG" "${SSH_CONFIG}.bak"

log_info "Применяю настройки безопасности SSH..."

# Функция для надёжного изменения/добавления параметров sshd_config
set_ssh_param() {
    local param="$1"
    local value="$2"
    if grep -qE "^#?${param}\s" "$SSH_CONFIG"; then
        sed -i "s|^#\?${param}.*|${param} ${value}|" "$SSH_CONFIG"
    else
        echo "${param} ${value}" >> "$SSH_CONFIG"
    fi
}

set_ssh_param "Port"                    "$SSH_PORT"
set_ssh_param "PermitRootLogin"         "no"
set_ssh_param "PasswordAuthentication" "no"
set_ssh_param "PubkeyAuthentication"   "yes"
set_ssh_param "MaxAuthTries"            "3"
set_ssh_param "MaxSessions"             "5"
set_ssh_param "LoginGraceTime"          "30"
set_ssh_param "X11Forwarding"           "no"
set_ssh_param "AllowAgentForwarding"    "no"
set_ssh_param "AllowTcpForwarding"      "no"
set_ssh_param "PermitEmptyPasswords"    "no"
set_ssh_param "ClientAliveInterval"     "300"
set_ssh_param "ClientAliveCountMax"     "2"
set_ssh_param "UsePAM"                  "yes"
set_ssh_param "PrintLastLog"            "yes"

# Разрешаем только нового пользователя
if grep -q "^AllowUsers" "$SSH_CONFIG"; then
    sed -i "s|^AllowUsers.*|AllowUsers ${NEW_USER}|" "$SSH_CONFIG"
else
    echo "AllowUsers ${NEW_USER}" >> "$SSH_CONFIG"
fi

log_info "Проверяю конфигурацию SSH..."
if sshd -t; then
    log_ok "Конфигурация SSH валидна"
else
    log_error "Ошибка в конфигурации SSH! Восстанавливаю backup..."
    cp "${SSH_CONFIG}.bak" "$SSH_CONFIG"
    exit 1
fi

log_info "Перезапускаю SSH..."
systemctl restart sshd
log_ok "SSH перезапущен на порту ${SSH_PORT}"

# Проверяем что SSH слушает новый порт
sleep 2
if ss -tlnp | grep -q ":${SSH_PORT}"; then
    log_ok "SSH успешно слушает порт ${SSH_PORT}"
    log_info "Закрываю старый порт 22 из UFW..."
    ufw delete allow 22/tcp >/dev/null 2>&1 || true
    log_ok "Порт 22 закрыт"
else
    log_warn "SSH не слушает порт ${SSH_PORT}. Порт 22 оставлен открытым для безопасности!"
fi

# ---------------------------------------------------------------------------
# Шаг 6: Настройка Fail2ban
# ---------------------------------------------------------------------------
step "Настройка Fail2ban"

log_info "Создаю конфигурацию Fail2ban..."
cat > /etc/fail2ban/jail.local << EOF
[DEFAULT]
bantime  = 3600
findtime = 600
maxretry = 5
backend  = systemd

[sshd]
enabled  = true
port     = ${SSH_PORT}
logpath  = %(sshd_log)s
maxretry = 3
bantime  = 7200
EOF

log_info "Перезапускаю Fail2ban..."
systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban
log_ok "Fail2ban настроен и запущен"

# ---------------------------------------------------------------------------
# Шаг 7: Автоматические обновления безопасности
# ---------------------------------------------------------------------------
step "Настройка автоматических обновлений безопасности"

log_info "Настраиваю unattended-upgrades..."
cat > /etc/apt/apt.conf.d/50unattended-upgrades << 'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-Time "02:00";
EOF

cat > /etc/apt/apt.conf.d/20auto-upgrades << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF

log_ok "Автоматические обновления безопасности настроены"

# ---------------------------------------------------------------------------
# Шаг 8: Параметры ядра (sysctl)
# ---------------------------------------------------------------------------
step "Усиление параметров ядра (sysctl)"

log_info "Применяю настройки сетевой безопасности..."
SYSCTL_FILE="/etc/sysctl.d/99-security.conf"

cat > "$SYSCTL_FILE" << 'EOF'
# ============================================================
# Настройки сетевой безопасности
# ============================================================

# Защита от IP spoofing (rp_filter)
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# Отключение ICMP redirects
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0

# Защита от SYN-flood атак
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 2048
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 5

# Логирование подозрительных пакетов
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1

# Отключение ICMP broadcast (Smurf attack)
net.ipv4.icmp_echo_ignore_broadcasts = 1

# Игнорирование ошибочных ICMP
net.ipv4.icmp_ignore_bogus_error_responses = 1

# Отключение IP source routing
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0

# Защита /proc от утечки информации
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2

# Ограничение ptrace
kernel.yama.ptrace_scope = 1
EOF

sysctl --system >/dev/null 2>&1
log_ok "Параметры ядра применены"

# ---------------------------------------------------------------------------
# Шаг 9: Аудит и логирование (auditd)
# ---------------------------------------------------------------------------
step "Настройка аудита системных событий (auditd)"

log_info "Настраиваю правила аудита..."
AUDIT_RULES="/etc/audit/rules.d/security.rules"

cat > "$AUDIT_RULES" << 'EOF'
# Аудит изменений файлов аутентификации
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/group  -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d/ -p wa -k sudoers

# Аудит SSH
-w /etc/ssh/sshd_config -p wa -k sshd_config

# Аудит входов в систему
-w /var/log/wtmp -p wa -k logins
-w /var/log/lastlog -p wa -k logins
-w /var/run/faillock -p wa -k logins

# Аудит сетевых изменений
-a always,exit -F arch=b64 -S sethostname -S setdomainname -k system-locale

# Запись использования sudo
-w /usr/bin/sudo -p x -k sudo_usage
EOF

systemctl enable auditd >/dev/null 2>&1
systemctl restart auditd 2>/dev/null || true
log_ok "Auditd настроен и запущен"

# ---------------------------------------------------------------------------
# ПРОВЕРКИ БЕЗОПАСНОСТИ
# ---------------------------------------------------------------------------
echo ""
echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo -e "${BOLD}          Проверка результатов настройки${RESET}"
echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo ""

run_checks() {
    # Проверка 1: UFW активен
    if ufw status | grep -q "Status: active"; then
        log_check_ok "UFW: активен"
    else
        log_check_fail "UFW: не активен"
    fi

    # Проверка 2: Новый SSH-порт открыт в UFW
    if ufw status | grep -q "${SSH_PORT}"; then
        log_check_ok "UFW: порт ${SSH_PORT}/tcp открыт"
    else
        log_check_fail "UFW: порт ${SSH_PORT}/tcp НЕ открыт"
    fi

    # Проверка 3: Старый порт 22 закрыт
    if ! ufw status | grep -qE "^22/tcp\s+ALLOW"; then
        log_check_ok "UFW: порт 22 закрыт"
    else
        log_check_fail "UFW: порт 22 всё ещё открыт (проверьте вручную)"
    fi

    # Проверка 4: SSH слушает новый порт
    if ss -tlnp | grep -q ":${SSH_PORT}"; then
        log_check_ok "SSH: слушает порт ${SSH_PORT}"
    else
        log_check_fail "SSH: НЕ слушает порт ${SSH_PORT}"
    fi

    # Проверка 5: Root-логин отключён
    if grep -qE "^PermitRootLogin\s+no" "$SSH_CONFIG"; then
        log_check_ok "SSH: вход под root отключён"
    else
        log_check_fail "SSH: вход под root НЕ отключён"
    fi

    # Проверка 6: Парольная аутентификация отключена
    if grep -qE "^PasswordAuthentication\s+no" "$SSH_CONFIG"; then
        log_check_ok "SSH: парольная аутентификация отключена"
    else
        log_check_fail "SSH: парольная аутентификация НЕ отключена"
    fi

    # Проверка 7: Пользователь создан и в sudo
    if id "$NEW_USER" &>/dev/null && groups "$NEW_USER" | grep -q sudo; then
        log_check_ok "Пользователь '${NEW_USER}': создан и добавлен в sudo"
    else
        log_check_fail "Пользователь '${NEW_USER}': не найден или не в группе sudo"
    fi

    # Проверка 8: SSH-ключи у нового пользователя
    if [[ -f "/home/${NEW_USER}/.ssh/authorized_keys" ]]; then
        log_check_ok "SSH-ключи: найдены у пользователя '${NEW_USER}'"
    else
        log_check_fail "SSH-ключи: НЕ найдены у '${NEW_USER}' — добавьте вручную!"
    fi

    # Проверка 9: Fail2ban запущен
    if systemctl is-active --quiet fail2ban; then
        log_check_ok "Fail2ban: запущен"
    else
        log_check_fail "Fail2ban: не запущен"
    fi

    # Проверка 10: sshd-jail в Fail2ban
    if fail2ban-client status sshd &>/dev/null 2>&1; then
        log_check_ok "Fail2ban: sshd-jail активен"
    else
        log_check_fail "Fail2ban: sshd-jail не активен"
    fi

    # Проверка 11: unattended-upgrades установлен
    if dpkg -l unattended-upgrades 2>/dev/null | grep -q "^ii"; then
        log_check_ok "unattended-upgrades: установлен"
    else
        log_check_fail "unattended-upgrades: не установлен"
    fi

    # Проверка 12: auditd запущен
    if systemctl is-active --quiet auditd; then
        log_check_ok "auditd: запущен"
    else
        log_check_fail "auditd: не запущен"
    fi

    # Проверка 13: sysctl — SYN cookies включены
    if [[ "$(sysctl -n net.ipv4.tcp_syncookies 2>/dev/null)" == "1" ]]; then
        log_check_ok "sysctl: защита от SYN-flood включена"
    else
        log_check_fail "sysctl: защита от SYN-flood не активна"
    fi

    # Проверка 14: rp_filter включён
    if [[ "$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)" == "1" ]]; then
        log_check_ok "sysctl: защита от IP spoofing (rp_filter) включена"
    else
        log_check_fail "sysctl: rp_filter не активен"
    fi
}

run_checks

# ---------------------------------------------------------------------------
# Итог
# ---------------------------------------------------------------------------
echo ""
echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
if [[ "$FAILED_CHECKS" -eq 0 ]]; then
    echo -e "${GREEN}${BOLD}  ✔  Все проверки пройдены! Сервер настроен успешно.${RESET}"
else
    echo -e "${YELLOW}${BOLD}  ⚠  Обнаружены проблемы: ${FAILED_CHECKS} проверок не прошло.${RESET}"
    echo -e "${YELLOW}     Просмотрите вывод выше и устраните проблемы вручную.${RESET}"
fi
echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo ""
echo -e "${BOLD}Важно:${RESET}"
echo -e "  • Не закрывайте текущую SSH-сессию!"
echo -e "  • Проверьте подключение с новым портом в отдельном окне:"
echo -e "    ${CYAN}ssh -p ${SSH_PORT} ${NEW_USER}@<IP_сервера>${RESET}"
echo -e "  • Только убедившись что подключение работает — закрывайте эту сессию."
echo ""
