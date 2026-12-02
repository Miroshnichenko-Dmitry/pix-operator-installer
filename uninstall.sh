#!/usr/bin/env bash
#
# uninstall.sh — полное удаление PIX Operator (серверная поставка, linux-x64)
#
# Применение:
#   sudo ./uninstall.sh        # интерактивно: список удаляемого, ввод "yes"
#
# Удаляет службу и unit systemd, приложение, данные, логи, базу и роль
# PostgreSQL, системного пользователя, сайт Nginx, TLS-сертификаты и файл
# с первичными секретами. Идемпотентен: отсутствующие компоненты пропускаются.
#
# НЕ трогает: пакеты apt (postgresql, nginx и др.), правила ufw, системный
# журнал journald — команды для ручной зачистки выводятся в конце.
#
# Резервная копия НЕ создаётся: удаление необратимо.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Константы (совпадают с install.sh)
# ---------------------------------------------------------------------------
APP_USER="pixoperator"
APP_DIR="/opt/pixoperator"
DATA_DIR="/var/lib/pixoperator"
LOG_DIR="/var/log/pixoperator"
DB_NAME="pixoperator"
DB_USER="pixoperator"
SERVICE_NAME="pixoperator"
UNIT_FILE="/etc/systemd/system/pixoperator.service"
UNIT_DIR="/etc/systemd/system/pixoperator.service.d"
SECRETS_FILE="/root/pixoperator-secrets.txt"
TLS_DIR="/etc/ssl/pixoperator"
NGINX_AVAIL="/etc/nginx/sites-available/pixoperator"
NGINX_ENABLED="/etc/nginx/sites-enabled/pixoperator"

# ---------------------------------------------------------------------------
# Параметры командной строки
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Использование: sudo $0

Полное удаление PIX Operator. Скрипт покажет список найденных компонентов
и попросит подтверждение (yes). Без подтверждения ничего не удаляется.
Резервная копия не создаётся — удаление необратимо.

  -h, --help   Показать эту справку
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "Неизвестный параметр: $1" >&2; usage; exit 2 ;;
    esac
done

# ---------------------------------------------------------------------------
# Утилиты
# ---------------------------------------------------------------------------
log()  { echo -e "\033[1;34m[uninstall]\033[0m $*"; }
ok()   { echo -e "\033[1;32m[  ok  ]\033[0m $*"; }
warn() { echo -e "\033[1;33m[ warn ]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[ошибка]\033[0m $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Предпроверки
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Запустите от root: sudo $0"

# ---------------------------------------------------------------------------
# Сканирование: что от PIX Operator есть в системе
# ---------------------------------------------------------------------------
log "Поиск компонентов PIX Operator..."

FOUND=0
NGINX_SITE_FOUND=0
DB_FOUND=0
ROLE_FOUND=0
PG_DOWN=0

item() { echo "  - $*"; FOUND=$((FOUND + 1)); }

[[ -f "$UNIT_FILE" || -d "$UNIT_DIR" ]] && item "служба systemd: $UNIT_FILE"
[[ -d "$APP_DIR" ]]                     && item "приложение: $APP_DIR"
[[ -d "$DATA_DIR" ]]                    && item "данные: $DATA_DIR"
[[ -d "$LOG_DIR" ]]                     && item "логи: $LOG_DIR"
id "$APP_USER" >/dev/null 2>&1          && item "системный пользователь: $APP_USER"
[[ -f "$NGINX_AVAIL" || -L "$NGINX_ENABLED" ]] && { item "сайт Nginx: $NGINX_AVAIL"; NGINX_SITE_FOUND=1; }
[[ -d "$TLS_DIR" ]]                     && item "TLS-сертификаты: $TLS_DIR"
[[ -f "$SECRETS_FILE" ]]                && item "файл с секретами: $SECRETS_FILE"

# PostgreSQL: проверяем базу и роль, только если сервер отвечает
if command -v psql >/dev/null 2>&1 && sudo -u postgres psql -tAc "SELECT 1" >/dev/null 2>&1; then
    if sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1; then
        item "база данных PostgreSQL: $DB_NAME"
        DB_FOUND=1
    fi
    if sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" | grep -q 1; then
        item "роль PostgreSQL: $DB_USER"
        ROLE_FOUND=1
    fi
elif command -v psql >/dev/null 2>&1; then
    PG_DOWN=1
    warn "PostgreSQL установлен, но не отвечает — состояние базы $DB_NAME проверить нельзя."
fi

if [[ "$FOUND" -eq 0 && "$PG_DOWN" == "0" ]]; then
    ok "Компоненты PIX Operator не найдены — удалять нечего."
    exit 0
fi

# ---------------------------------------------------------------------------
# Подтверждение
# ---------------------------------------------------------------------------
echo
warn "Всё перечисленное будет удалено НЕОБРАТИМО. Резервная копия не создаётся."
read -r -p "Введите yes для подтверждения: " ANSWER || true
if [[ "$ANSWER" != "yes" ]]; then
    echo "Отменено — ничего не удалено."
    exit 0
fi

# ---------------------------------------------------------------------------
# 1. Служба systemd
# ---------------------------------------------------------------------------
if [[ -f "$UNIT_FILE" || -d "$UNIT_DIR" ]]; then
    log "Остановка и удаление службы..."
    if ! systemctl stop "$SERVICE_NAME" 2>/dev/null; then
        warn "Служба не остановилась штатно — принудительный kill."
        systemctl kill "$SERVICE_NAME" 2>/dev/null || true
    fi
    systemctl disable "$SERVICE_NAME" 2>/dev/null || warn "Не удалось отключить автозапуск службы."
    rm -f "$UNIT_FILE"
    rm -rf "$UNIT_DIR"
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
    ok "Служба удалена."
fi

# ---------------------------------------------------------------------------
# 2. Сайт Nginx
# ---------------------------------------------------------------------------
if [[ "$NGINX_SITE_FOUND" == "1" ]]; then
    log "Удаление сайта Nginx..."
    rm -f "$NGINX_ENABLED"
    rm -f "$NGINX_AVAIL"
    ok "Сайт Nginx удалён."
fi

# ---------------------------------------------------------------------------
# 3. База данных PostgreSQL (данные — строго: сбой = прерывание)
# ---------------------------------------------------------------------------
if [[ "$PG_DOWN" == "1" ]]; then
    die "PostgreSQL не отвечает, состояние базы $DB_NAME неизвестно. Запустите PostgreSQL (systemctl start postgresql) и повторите — скрипт идемпотентен."
fi
if [[ "$DB_FOUND" == "1" ]]; then
    log "Разрыв подключений и удаление базы $DB_NAME..."
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$DB_NAME' AND pid <> pg_backend_pid();" >/dev/null
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $DB_NAME;" >/dev/null
    ok "База данных удалена."
fi
if [[ "$ROLE_FOUND" == "1" ]]; then
    log "Удаление роли $DB_USER..."
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "DROP ROLE IF EXISTS $DB_USER;" >/dev/null
    ok "Роль PostgreSQL удалена."
fi

# ---------------------------------------------------------------------------
# 4. Каталоги приложения, данных и логов
# ---------------------------------------------------------------------------
for DIR in "$APP_DIR" "$DATA_DIR" "$LOG_DIR"; do
    if [[ -d "$DIR" ]]; then
        log "Удаление $DIR..."
        rm -rf "$DIR"
    fi
done
ok "Каталоги удалены."

# ---------------------------------------------------------------------------
# 5. Системный пользователь
# ---------------------------------------------------------------------------
if id "$APP_USER" >/dev/null 2>&1; then
    log "Удаление пользователя $APP_USER..."
    userdel "$APP_USER" 2>/dev/null || warn "Не удалось удалить пользователя $APP_USER — удалите вручную: userdel $APP_USER"
fi

# ---------------------------------------------------------------------------
# 6. TLS-сертификаты
# ---------------------------------------------------------------------------
if [[ -d "$TLS_DIR" ]]; then
    log "Удаление $TLS_DIR..."
    rm -rf "$TLS_DIR"
fi

# ---------------------------------------------------------------------------
# 7. Файл с первичными секретами
# ---------------------------------------------------------------------------
if [[ -f "$SECRETS_FILE" ]]; then
    log "Уничтожение $SECRETS_FILE..."
    if command -v shred >/dev/null 2>&1; then
        shred -u "$SECRETS_FILE" 2>/dev/null || rm -f "$SECRETS_FILE"
    else
        rm -f "$SECRETS_FILE"
    fi
fi

# ---------------------------------------------------------------------------
# 8. Применение конфигурации Nginx
# ---------------------------------------------------------------------------
if [[ "$NGINX_SITE_FOUND" == "1" ]] && command -v nginx >/dev/null 2>&1; then
    if nginx -t >/dev/null 2>&1; then
        systemctl reload nginx 2>/dev/null || warn "Не удалось перезагрузить Nginx — выполните вручную: systemctl reload nginx"
    else
        warn "nginx -t сообщает об ошибке после удаления сайта — проверьте конфигурацию вручную (nginx -t)."
    fi
fi

# ---------------------------------------------------------------------------
# Итог
# ---------------------------------------------------------------------------
echo
ok "PIX Operator полностью удалён."
echo
echo "  Осознанно оставлено (общие ресурсы сервера):"
echo "  - пакеты PostgreSQL и Nginx. Если они больше не нужны:"
echo "      sudo apt purge postgresql* nginx* && sudo apt autoremove"
echo "  - правила ufw для портов 80/443 (если ufw активен):"
echo "      sudo ufw delete allow 443/tcp && sudo ufw delete allow 80/tcp"
echo "  - архивные записи службы в системном журнале:"
echo "      journalctl -u $SERVICE_NAME   # просмотр; хранение ограничено настройками journald"
echo
