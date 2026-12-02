#!/usr/bin/env bash
#
# install.sh — установка и обновление PIX Operator (серверная поставка, linux-x64)
#
# Применение:
#   sudo ./install.sh                      # интерактивная установка
#   sudo ./install.sh --domain op.example.ru --cert /path.crt --key /path.key
#   sudo ./install.sh --yes                # без вопросов, значения по умолчанию
#
# Скрипт ищет рядом с собой ровно один архив pixoperator-server-*-linux-x64.zip.
# Если PIX Operator уже установлен — выполняется обновление с сохранением
# конфигурации (appsettings.Production.json), базы данных и данных.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Константы
# ---------------------------------------------------------------------------
APP_USER="pixoperator"
APP_DIR="/opt/pixoperator"
DATA_DIR="/var/lib/pixoperator"
LOG_DIR="/var/log/pixoperator"
DB_NAME="pixoperator"
DB_USER="pixoperator"
SERVICE_NAME="pixoperator"
SECRETS_FILE="/root/pixoperator-secrets.txt"
TLS_DIR="/etc/ssl/pixoperator"
NGINX_AVAIL="/etc/nginx/sites-available/pixoperator"
NGINX_ENABLED="/etc/nginx/sites-enabled/pixoperator"
APP_PORT="5000"
APP_URL="http://127.0.0.1:${APP_PORT}"

# ---------------------------------------------------------------------------
# Параметры командной строки
# ---------------------------------------------------------------------------
DOMAIN=""
CERT_PATH=""
KEY_PATH=""
ASSUME_YES=0

usage() {
    cat <<EOF
Использование: sudo $0 [опции]

  --domain NAME   Доменное имя портала (по умолчанию: pixoperator.local)
  --cert PATH     Путь к TLS-сертификату (PEM). Без него — самоподписанный
  --key PATH      Путь к закрытому ключу (PEM)
  --yes           Не задавать вопросов, взять значения по умолчанию
  -h, --help      Показать эту справку
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --domain) DOMAIN="${2:?укажите значение --domain}"; shift 2 ;;
        --cert)   CERT_PATH="${2:?укажите значение --cert}"; shift 2 ;;
        --key)    KEY_PATH="${2:?укажите значение --key}"; shift 2 ;;
        --yes)    ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Неизвестный параметр: $1" >&2; usage; exit 2 ;;
    esac
done

# ---------------------------------------------------------------------------
# Утилиты
# ---------------------------------------------------------------------------
log()  { echo -e "\033[1;34m[install]\033[0m $*"; }
ok()   { echo -e "\033[1;32m[  ok  ]\033[0m $*"; }
warn() { echo -e "\033[1;33m[ warn ]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[ошибка]\033[0m $*" >&2; exit 1; }

ask() {
    # ask <переменная> <вопрос> <умолчание>
    local __var="$1" __q="$2" __def="$3" __ans
    if [[ "$ASSUME_YES" == "1" ]]; then
        printf -v "$__var" '%s' "$__def"
        return
    fi
    read -r -p "$__q [$__def]: " __ans || true
    printf -v "$__var" '%s' "${__ans:-$__def}"
}

# ---------------------------------------------------------------------------
# Предпроверки
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Запустите от root: sudo $0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ОС: Ubuntu 22.04 LTS или новее
if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    [[ "${ID:-}" == "ubuntu" ]] || warn "ОС не Ubuntu (${ID:-unknown}) — скрипт проверен на Ubuntu 22.04+"
    VER="${VERSION_ID%%.*}"
    [[ "$VER" =~ ^[0-9]+$ && "$VER" -ge 22 ]] || warn "Версия Ubuntu ${VERSION_ID:-?} — рекомендуется 22.04 LTS или новее"
fi

# Архив поставки: ровно один рядом со скриптом
shopt -s nullglob
ZIPS=( "$SCRIPT_DIR"/pixoperator-server-*-linux-x64.zip )
shopt -u nullglob
[[ ${#ZIPS[@]} -eq 1 ]] || die "Рядом со скриптом должен лежать ровно один pixoperator-server-*-linux-x64.zip (найдено: ${#ZIPS[@]})"
ZIP_FILE="${ZIPS[0]}"
log "Поставка: $(basename "$ZIP_FILE")"

# ---------------------------------------------------------------------------
# Режим: установка или обновление
# ---------------------------------------------------------------------------
if [[ -x "$APP_DIR/PixOperator.Api" ]]; then
    MODE="update"
else
    MODE="install"
fi

# ===========================================================================
# РЕЖИМ ОБНОВЛЕНИЯ
# ===========================================================================
if [[ "$MODE" == "update" ]]; then
    log "Обнаружена существующая установка в $APP_DIR — режим ОБНОВЛЕНИЯ."
    log "Конфигурация, база данных и данные сохраняются."

    command -v unzip >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq unzip; }

    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    log "Распаковка новой поставки..."
    unzip -q "$ZIP_FILE" -d "$TMP_DIR"
    NEW_APP="$(echo "$TMP_DIR"/pixoperator-server-*/app)"
    [[ -d "$NEW_APP" ]] || die "В архиве не найден каталог app/"

    log "Остановка службы..."
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true

    log "Сохранение конфигурации..."
    cp -a "$APP_DIR/appsettings.Production.json" "$TMP_DIR/appsettings.Production.json.bak"

    log "Замена файлов приложения..."
    find "$APP_DIR" -mindepth 1 -delete
    cp -r "$NEW_APP/." "$APP_DIR/"
    cp -a "$TMP_DIR/appsettings.Production.json.bak" "$APP_DIR/appsettings.Production.json"
    chmod +x "$APP_DIR/PixOperator.Api"
    chown root:"$APP_USER" "$APP_DIR/appsettings.Production.json"
    chmod 640 "$APP_DIR/appsettings.Production.json"

    log "Запуск службы (миграции БД применятся автоматически)..."
    systemctl daemon-reload
    systemctl enable --now "$SERVICE_NAME"

    log "Проверка /health..."
    HEALTHY=0
    for i in $(seq 1 30); do
        if curl -sf "$APP_URL/health" >/dev/null 2>&1; then HEALTHY=1; break; fi
        sleep 2
    done
    [[ "$HEALTHY" == "1" ]] || die "Приложение не отвечает на $APP_URL/health. Логи: journalctl -u $SERVICE_NAME -n 100"

    ok "Обновление завершено. Портал работает, конфигурация и данные на месте."
    exit 0
fi

# ===========================================================================
# РЕЖИМ УСТАНОВКИ
# ===========================================================================
log "Новая установка PIX Operator."

# ---------------------------------------------------------------------------
# Диалог с пользователем
# ---------------------------------------------------------------------------
ask DOMAIN "Доменное имя портала (по нему сотрудники будут открывать PIX Operator)" "pixoperator.local"
[[ "$DOMAIN" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Недопустимое имя домена: $DOMAIN (разрешены латиница, цифры, '.', '-', '_')"

if [[ -z "$CERT_PATH" && "$ASSUME_YES" != "1" ]]; then
    ask CERT_PATH "Путь к TLS-сертификату (Enter — сгенерировать самоподписанный)" ""
fi
if [[ -n "$CERT_PATH" && -z "$KEY_PATH" && "$ASSUME_YES" != "1" ]]; then
    ask KEY_PATH "Путь к закрытому ключу" ""
fi
if [[ -n "$CERT_PATH" ]]; then
    [[ -r "$CERT_PATH" ]] || die "Сертификат не читается: $CERT_PATH"
    [[ -n "$KEY_PATH" && -r "$KEY_PATH" ]] || die "Для сертификата нужен читаемый ключ (--key)"
fi

PORTAL_URL="https://${DOMAIN}"

# ---------------------------------------------------------------------------
# Пакеты
# ---------------------------------------------------------------------------
log "Установка пакетов (postgresql, nginx, unzip, openssl, libicu)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

# Имена пакетов зависят от выпуска Ubuntu (libicu70/74/78, libssl3/libssl3t64/libssl4):
# берём актуальные из репозитория
ICU_PKG="$(apt-cache pkgnames libicu 2>/dev/null | grep -E '^libicu[0-9]+$' | sort -V | tail -n 1 || true)"
SSL_PKG="$(apt-cache pkgnames libssl 2>/dev/null | grep -E '^libssl[0-9]+(\.[0-9]+)?(t64)?$' | sort -V | tail -n 1 || true)"

apt-get install -y -qq postgresql nginx unzip openssl curl ${ICU_PKG:+$ICU_PKG} ${SSL_PKG:+$SSL_PKG}
ldconfig

# Системные библиотеки .NET: ICU и OpenSSL
if ! ldconfig -p | grep -q libicuuc && ! compgen -G "/usr/lib/x86_64-linux-gnu/libicuuc.so.*" >/dev/null; then
    die "Не найдена libicuuc — установите пакет libicu из репозитория"
fi
if ! ldconfig -p | grep -q 'libssl\.so' && ! compgen -G "/usr/lib/x86_64-linux-gnu/libssl.so.*" >/dev/null; then
    die "Не найдена libssl — установите пакет libssl из репозитория"
fi
ok "Зависимости на месте."

# ---------------------------------------------------------------------------
# Пользователь и каталоги
# ---------------------------------------------------------------------------
if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --system --home "$DATA_DIR" --shell /usr/sbin/nologin "$APP_USER"
fi
install -d -o "$APP_USER" -g "$APP_USER" "$DATA_DIR" "$LOG_DIR"
mkdir -p "$APP_DIR"
ok "Пользователь $APP_USER и каталоги созданы."

# ---------------------------------------------------------------------------
# Распаковка приложения
# ---------------------------------------------------------------------------
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

log "Распаковка поставки в $APP_DIR..."
unzip -q "$ZIP_FILE" -d "$TMP_DIR"
SRC_APP="$(echo "$TMP_DIR"/pixoperator-server-*/app)"
SRC_DEPLOY="$(echo "$TMP_DIR"/pixoperator-server-*/deploy)"
[[ -d "$SRC_APP" ]] || die "В архиве не найден каталог app/"
cp -r "$SRC_APP/." "$APP_DIR/"
chmod +x "$APP_DIR/PixOperator.Api"
ok "Приложение развёрнуто."

# ---------------------------------------------------------------------------
# База данных PostgreSQL
# ---------------------------------------------------------------------------
log "Настройка PostgreSQL..."
systemctl enable --now postgresql

DB_PASSWORD="$(openssl rand -hex 24)"

if sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" | grep -q 1; then
    warn "Пользователь БД $DB_USER уже существует — пароль обновлён"
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER USER $DB_USER WITH PASSWORD '$DB_PASSWORD';" >/dev/null
else
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "CREATE USER $DB_USER WITH PASSWORD '$DB_PASSWORD';" >/dev/null
fi
if sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1; then
    warn "База $DB_NAME уже существует — используется как есть"
else
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "CREATE DATABASE $DB_NAME OWNER $DB_USER;" >/dev/null
fi
ok "База данных готова (схема будет создана миграциями при первом старте)."

# ---------------------------------------------------------------------------
# Секреты и конфигурация
# ---------------------------------------------------------------------------
log "Генерация секретов и конфигурации..."
JWT_SECRET="$(openssl rand -base64 32)"
ENCRYPTION_KEY="$(openssl rand -base64 32)"
ADMIN_PASSWORD="$(openssl rand -hex 12)"

cat > "$APP_DIR/appsettings.Production.json" <<EOF
{
  "Deployment": {
    "Mode": "Server"
  },
  "Database": {
    "Provider": "PostgreSql",
    "ConnectionString": "Host=127.0.0.1;Port=5432;Database=$DB_NAME;Username=$DB_USER;Password=$DB_PASSWORD;Ssl Mode=Prefer;Pooling=true;Maximum Pool Size=50"
  },
  "Jwt": {
    "Secret": "$JWT_SECRET",
    "AccessExpirationMinutes": 15,
    "RefreshExpirationDays": 30
  },
  "Encryption": {
    "Key": "$ENCRYPTION_KEY"
  },
  "Server": {
    "PublicBaseUrl": "$PORTAL_URL"
  },
  "OpenAI": {
    "ApiKey": "",
    "Model": "gpt-4o",
    "Endpoint": "",
    "UserAgentApplicationId": "PIX Operator"
  },
  "Files": {
    "StorageRoot": "$DATA_DIR/files"
  },
  "Datasets": {
    "StorageRoot": "$DATA_DIR/datasets",
    "TempDirectory": "$DATA_DIR/datasets/tmp",
    "MemoryLimit": "512MB",
    "Threads": 2,
    "MaxConcurrentOperations": 4
  },
  "Auth": {
    "AllowPublicRegistration": false
  },
  "Admin": {
    "DefaultUsername": "admin",
    "DefaultPassword": "$ADMIN_PASSWORD"
  },
  "Invite": {
    "BaseUrl": "$PORTAL_URL",
    "DefaultExpirationDays": 14
  },
  "Smtp": {
    "Host": "",
    "Port": 587,
    "Username": "",
    "Password": "",
    "FromAddress": "noreply@$DOMAIN",
    "FromName": "PIX Оператор",
    "EnableSsl": true
  },
  "Serilog": {
    "MinimumLevel": {
      "Default": "Information",
      "Override": {
        "Microsoft": "Warning",
        "Microsoft.EntityFrameworkCore": "Warning"
      }
    },
    "WriteTo": [
      { "Name": "Console" },
      {
        "Name": "File",
        "Args": {
          "path": "$LOG_DIR/agent-.log",
          "rollingInterval": "Day",
          "retainedFileCountLimit": 30
        }
      }
    ]
  }
}
EOF
chown root:"$APP_USER" "$APP_DIR/appsettings.Production.json"
chmod 640 "$APP_DIR/appsettings.Production.json"
ok "Конфигурация записана (права root:$APP_USER 640)."

# ---------------------------------------------------------------------------
# TLS-сертификат
# ---------------------------------------------------------------------------
install -d -m 755 "$TLS_DIR"
if [[ -n "$CERT_PATH" ]]; then
    log "Установка предоставленного сертификата..."
    cp "$CERT_PATH" "$TLS_DIR/operator.crt"
    cp "$KEY_PATH"  "$TLS_DIR/operator.key"
else
    log "Генерация самоподписанного сертификата для $DOMAIN..."
    SAN="DNS:$DOMAIN"
    [[ "$DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && SAN="IP:$DOMAIN"
    openssl req -x509 -nodes -newkey rsa:2048 -days 825 \
        -subj "/CN=$DOMAIN" -addext "subjectAltName=$SAN" \
        -keyout "$TLS_DIR/operator.key" -out "$TLS_DIR/operator.crt" 2>/dev/null
    warn "Используется самоподписанный сертификат: браузеры будут показывать предупреждение."
    warn "Для боевой эксплуатации замените его на сертификат корпоративного ЦС:"
    warn "  $TLS_DIR/operator.crt и $TLS_DIR/operator.key, затем: systemctl reload nginx"
fi
chmod 600 "$TLS_DIR/operator.key"

# ---------------------------------------------------------------------------
# Nginx (обратный прокси с HTTPS)
# ---------------------------------------------------------------------------
log "Настройка Nginx..."
cat > "$NGINX_AVAIL" <<EOF
# PIX Operator — обратный прокси
server {
    listen 80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    http2 on;
    server_name $DOMAIN;

    ssl_certificate     $TLS_DIR/operator.crt;
    ssl_certificate_key $TLS_DIR/operator.key;

    client_max_body_size 50m;          # транспортный лимит приложения
    proxy_read_timeout   3600s;        # SSE-стриминг ответов чата

    location / {
        proxy_pass $APP_URL;
        proxy_http_version 1.1;
        proxy_set_header Host              \$proxy_host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host  \$http_host;

        # Потоковая выдача (SSE): буферизация отключена
        proxy_buffering off;
        proxy_cache off;
    }
}
EOF
ln -sf "$NGINX_AVAIL" "$NGINX_ENABLED"
nginx -t >/dev/null 2>&1 || { nginx -t; die "Ошибка в конфигурации Nginx"; }
ok "Nginx настроен ($PORTAL_URL → $APP_URL)."

# ---------------------------------------------------------------------------
# Служба systemd
# ---------------------------------------------------------------------------
log "Регистрация службы systemd..."
[[ -f "$SRC_DEPLOY/pixoperator.service" ]] || die "В поставке не найден deploy/pixoperator.service"
cp "$SRC_DEPLOY/pixoperator.service" /etc/systemd/system/pixoperator.service
systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

# ---------------------------------------------------------------------------
# Проверка работоспособности
# ---------------------------------------------------------------------------
log "Ожидание запуска приложения (миграции БД)..."
HEALTHY=0
for i in $(seq 1 60); do
    if curl -sf "$APP_URL/health" >/dev/null 2>&1; then HEALTHY=1; break; fi
    sleep 2
done
[[ "$HEALTHY" == "1" ]] || die "Приложение не отвечает на $APP_URL/health за 2 минуты. Логи: journalctl -u $SERVICE_NAME -n 100"

systemctl reload-or-restart nginx

# Брандмауэр: открыть 443, если ufw активен
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 443/tcp >/dev/null
    ufw allow 80/tcp >/dev/null
    log "ufw: открыты порты 80 и 443"
fi
ok "Приложение запущено, /health отвечает."

# ---------------------------------------------------------------------------
# Файл с первичными доступами
# ---------------------------------------------------------------------------
cat > "$SECRETS_FILE" <<EOF
============================================================
 PIX Operator — первичные доступы и секреты
 Сервер: $(hostname)   Дата: $(date '+%Y-%m-%d %H:%M:%S')
============================================================

ПОРТАЛ
  Адрес:            $PORTAL_URL
  Администратор:    admin
  Пароль админа:    $ADMIN_PASSWORD
  (смените пароль после первого входа)

БАЗА ДАННЫХ PostgreSQL
  Хост:             127.0.0.1:5432
  База:             $DB_NAME
  Пользователь:     $DB_USER
  Пароль:           $DB_PASSWORD

КЛЮЧИ ПРИЛОЖЕНИЯ
  Jwt:Secret и Encryption:Key хранятся в:
    $APP_DIR/appsettings.Production.json
  НЕ удаляйте и не теряйте этот файл: без Encryption:Key
  зашифрованные учётные данные коннекторов не восстановить.
  Включите его в резервное копирование (вместе с БД и
  каталогом $DATA_DIR).

ДИАГНОСТИКА
  Статус службы:    systemctl status $SERVICE_NAME
  Логи службы:      journalctl -u $SERVICE_NAME -f
  Логи приложения:  $LOG_DIR/agent-*.log
  Проверка:         curl http://127.0.0.1:$APP_PORT/health

СЛЕДУЮЩИЕ ШАГИ
  1. Откройте $PORTAL_URL, войдите как admin, смените пароль.
  2. Подключите языковую модель: Админ → Модели
     (нужен OpenAI-совместимый endpoint, ключ и имя модели).
  3. Заведите пользователей или разошлите приглашения.

ВАЖНО
  После того как переписали доступы, удалите этот файл:
    shred -u $SECRETS_FILE
============================================================
EOF
chmod 600 "$SECRETS_FILE"

# ---------------------------------------------------------------------------
# Итог
# ---------------------------------------------------------------------------
echo
ok "PIX Operator установлен и запущен."
echo
echo "  Портал:        $PORTAL_URL"
echo "  Логин:         admin"
echo "  Пароль:        $ADMIN_PASSWORD"
echo "  Все доступы:   $SECRETS_FILE (только для root)"
echo
echo "  Передайте доступы ответственному, затем удалите файл:"
echo "    shred -u $SECRETS_FILE"
echo
