#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="marzban"
APP_DIR="${MARZBAN_APP_DIR:-/opt/marzban}"
DATA_DIR="${MARZBAN_DATA_DIR:-/var/lib/marzban}"
COMPOSE_FILE="$APP_DIR/docker-compose.yml"
OVERRIDE_FILE="$APP_DIR/docker-compose.yorozu.yml"
ENV_FILE="$APP_DIR/.env"
SCRIPT_PATH="${MARZBAN_SCRIPT_PATH:-/usr/local/bin/marzban}"
PANEL_REPOSITORY="yorozudev/vpn-panel"
PANEL_BRANCH="dev-test"
SCRIPTS_REPOSITORY="yorozudev/Marzban-scripts"
SCRIPTS_BRANCH="master"
IMAGE_BASE="ghcr.io/yorozudev/vpn-panel"
DEFAULT_VERSION="latest"
COMPOSE=()

log() { printf '\033[94m%s\033[0m\n' "$*"; }
ok() { printf '\033[92m%s\033[0m\n' "$*"; }
warn() { printf '\033[93m%s\033[0m\n' "$*" >&2; }
die() { printf '\033[91mОшибка: %s\033[0m\n' "$*" >&2; exit 1; }

require_root() {
    [[ "$(id -u)" -eq 0 ]] || die "запустите команду от root."
}

require_curl() {
    if ! command -v curl >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update
            apt-get install -y curl
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl
        else
            die "curl не установлен; установите его через пакетный менеджер."
        fi
    fi
}

ensure_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        log "Установка Docker"
        require_curl
        curl -fsSL https://get.docker.com | sh
    fi
    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        die "Docker Compose plugin не найден после установки Docker."
    fi
}

fetch_file() {
    local url="$1"
    local destination="$2"
    local temporary mode
    mkdir -p "$(dirname "$destination")"
    temporary="$(mktemp)"
    if ! curl -fL --retry 3 --connect-timeout 15 "$url" -o "$temporary"; then
        rm -f "$temporary"
        die "не удалось скачать $url"
    fi
    mode="$(stat -c '%a' "$destination" 2>/dev/null || printf '600')"
    install -m "$mode" "$temporary" "$destination"
    rm -f "$temporary"
}

install_script() {
    require_root
    require_curl
    local url="https://raw.githubusercontent.com/$SCRIPTS_REPOSITORY/$SCRIPTS_BRANCH/marzban.sh"
    fetch_file "$url" "$SCRIPT_PATH"
    chmod 755 "$SCRIPT_PATH"
    ok "Команда установлена: $SCRIPT_PATH"
}

normalize_version() {
    local version="${1#v}"
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "недопустимая версия образа."
    printf '%s' "$version"
}

image_for_version() {
    local version
    version="$(normalize_version "$1")"
    if [[ -n "${PANEL_IMAGE:-}" ]]; then
        printf '%s' "$PANEL_IMAGE"
    else
        printf '%s:%s' "$IMAGE_BASE" "$version"
    fi
}

compose() {
    local args=(-f "$COMPOSE_FILE" -p "$APP_NAME")
    [[ -f "$OVERRIDE_FILE" ]] && args+=(-f "$OVERRIDE_FILE")
    "${COMPOSE[@]}" "${args[@]}" "$@"
}

require_installed() {
    [[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" ]] || die "панель не установлена в $APP_DIR."
    ensure_docker
}

random_hex() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
    else
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

random_password() {
    od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
    printf '\n'
}

set_env() {
    local key="$1"
    local value="$2"
    local temporary
    temporary="$(mktemp)"
    awk -v key="$key" '
        $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { next }
        { print }
    ' "$ENV_FILE" >"$temporary"
    printf '%s = "%s"\n' "$key" "$value" >>"$temporary"
    cat "$temporary" >"$ENV_FILE"
    rm -f "$temporary"
    chmod 600 "$ENV_FILE"
}

ensure_env_default() {
    local key="$1"
    local value="$2"
    if ! grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "$ENV_FILE"; then
        printf '\n%s = "%s"\n' "$key" "$value" >>"$ENV_FILE"
    fi
    chmod 600 "$ENV_FILE"
}

prepare_fresh_env() {
    local database="$1"
    fetch_file "https://raw.githubusercontent.com/$PANEL_REPOSITORY/$PANEL_BRANCH/.env.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    set_env UVICORN_HOST "0.0.0.0"
    set_env UVICORN_PORT "8000"
    set_env XRAY_JSON "/var/lib/marzban/xray_config.json"
    set_env XRAY_SUBSCRIPTION_PATH "sub"
    set_env REALTIME_REDIS_URL "redis://127.0.0.1:6379/0"
    set_env SUBSCRIPTION_CONTROL_SECRET "$(random_hex)"

    case "$database" in
        sqlite)
            set_env SQLALCHEMY_DATABASE_URL "sqlite:////var/lib/marzban/db.sqlite3"
            ;;
        mysql|mariadb)
            local root_password user_password
            root_password="$(random_password)"
            user_password="$(random_password)"
            set_env MYSQL_ROOT_PASSWORD "$root_password"
            set_env MYSQL_DATABASE "marzban"
            set_env MYSQL_USER "marzban"
            set_env MYSQL_PASSWORD "$user_password"
            set_env SQLALCHEMY_DATABASE_URL "mysql+pymysql://marzban:${user_password}@127.0.0.1:3306/marzban"
            ;;
    esac
}

write_fresh_compose() {
    local image="$1"
    local database="$2"
    cat >"$COMPOSE_FILE" <<EOF
services:
  marzban:
    image: ${image}
    restart: always
    env_file: .env
    network_mode: host
    volumes:
      - /var/lib/marzban:/var/lib/marzban
    depends_on:
      - redis
EOF
    if [[ "$database" != "sqlite" ]]; then
        printf '      - %s\n' "$database" >>"$COMPOSE_FILE"
    fi
    cat >>"$COMPOSE_FILE" <<'EOF'

  redis:
    image: redis:7-alpine
    restart: always
    network_mode: host
    command: redis-server --bind 127.0.0.1 --port 6379 --save "" --appendonly no
EOF
    if [[ "$database" == "mysql" ]]; then
        cat >>"$COMPOSE_FILE" <<'EOF'

  mysql:
    image: mysql:8.0
    restart: always
    network_mode: host
    command: --bind-address=127.0.0.1 --port=3306
    environment:
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
    volumes:
      - /var/lib/marzban/mysql:/var/lib/mysql
EOF
    elif [[ "$database" == "mariadb" ]]; then
        cat >>"$COMPOSE_FILE" <<'EOF'

  mariadb:
    image: mariadb:10.11
    restart: always
    network_mode: host
    command: --bind-address=127.0.0.1 --port=3306
    environment:
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
    volumes:
      - /var/lib/marzban/mysql:/var/lib/mysql
EOF
    fi
    chmod 600 "$COMPOSE_FILE"
}

write_migration_override() {
    local image="$1"
    cat >"$OVERRIDE_FILE" <<EOF
# Дополнение к существующему Marzban Compose: БД, volumes и остальные настройки сохраняются.
services:
  marzban:
    image: ${image}
    depends_on:
      redis:
        condition: service_started

  redis:
    image: redis:7-alpine
    restart: always
    network_mode: host
    command: redis-server --bind 127.0.0.1 --port 6379 --save "" --appendonly no
EOF
    chmod 600 "$OVERRIDE_FILE"
}

prepare_xray_config() {
    local image="$1"
    local config="$DATA_DIR/xray_config.json"
    [[ -f "$config" ]] && return 0

    local key_output private_key short_id
    key_output="$(docker run --rm "$image" xray x25519 2>&1)" || die "не удалось сгенерировать REALITY keypair."
    private_key="$(awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}' <<<"$key_output")"
    [[ -n "$private_key" ]] || die "xray x25519 не вернул private key."
    short_id="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"

    cat >"$config" <<EOF
{
  "log": {"loglevel": "none"},
  "inbounds": [{
    "tag": "VLESS TCP REALITY",
    "listen": "0.0.0.0",
    "port": 443,
    "protocol": "vless",
    "settings": {"clients": [], "decryption": "none"},
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false,
        "target": "gstatic.com:443",
        "serverNames": ["gstatic.com"],
        "privateKey": "${private_key}",
        "shortIds": ["${short_id}"]
      }
    },
    "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
  }],
  "outbounds": [
    {"protocol": "freedom", "tag": "DIRECT"},
    {"protocol": "blackhole", "tag": "BLOCK"}
  ],
  "routing": {"rules": [
    {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
    {"domain": ["geosite:private"], "outboundTag": "BLOCK"},
    {"protocol": ["bittorrent"], "outboundTag": "BLOCK"}
  ]}
}
EOF
    chmod 600 "$config"
}

start_panel() {
    compose up -d
    compose ps
}

install_command() {
    local version="$DEFAULT_VERSION"
    local database="sqlite"
    local image
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dev) version="dev-test"; shift ;;
            --version)
                [[ $# -ge 2 ]] || die "--version требует значение."
                version="$2"
                shift 2
                ;;
            --database)
                [[ $# -ge 2 ]] || die "--database требует sqlite, mysql или mariadb."
                database="$2"
                shift 2
                ;;
            *) die "неизвестный параметр install: $1" ;;
        esac
    done
    [[ "$database" =~ ^(sqlite|mysql|mariadb)$ ]] || die "поддерживаются sqlite, mysql и mariadb."
    [[ ! -e "$COMPOSE_FILE" ]] || die "установка уже существует; используйте update или migrate."

    require_root
    require_curl
    ensure_docker
    umask 077
    mkdir -p "$APP_DIR" "$DATA_DIR"
    install_script
    prepare_fresh_env "$database"
    image="$(image_for_version "$version")"
    write_fresh_compose "$image" "$database"
    compose pull
    prepare_xray_config "$image"
    start_panel
    ok "Панель запущена. Alembic-миграции выполняются при старте контейнера."
    printf '\nСоздайте первого администратора:\n  %s cli admin create --sudo\n' "$SCRIPT_PATH"
    printf 'Логи:\n  %s logs\n' "$SCRIPT_PATH"
}

migrate_command() {
    local version="$DEFAULT_VERSION"
    local image
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dev) version="dev-test"; shift ;;
            --version)
                [[ $# -ge 2 ]] || die "--version требует значение."
                version="$2"
                shift 2
                ;;
            *) die "неизвестный параметр migrate: $1" ;;
        esac
    done
    require_root
    require_curl
    ensure_docker
    [[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" ]] || die "исходный Marzban в $APP_DIR не найден."
    [[ -d "$DATA_DIR" ]] || die "каталог данных $DATA_DIR не найден."

    umask 077
    install_script
    image="$(image_for_version "$version")"
    write_migration_override "$image"
    ensure_env_default REALTIME_REDIS_URL "redis://127.0.0.1:6379/0"
    ensure_env_default SUBSCRIPTION_CONTROL_SECRET "$(random_hex)"

    log "Остановка старых контейнеров без удаления volumes"
    compose down
    compose pull
    prepare_xray_config "$image"
    start_panel
    ok "Миграция завершена. .env, БД, Xray, сертификаты, volumes и токены сохранены."
    printf 'Исходный Compose сохранён: %s\nOverride нашей панели: %s\n' "$COMPOSE_FILE" "$OVERRIDE_FILE"
}

update_command() {
    require_root
    require_installed
    install_script
    compose pull
    compose up -d
    compose ps
    ok "Образы обновлены; миграции БД выполнены при запуске панели."
}

logs_command() {
    require_installed
    if [[ "${1:-}" == "-n" || "${1:-}" == "--no-follow" ]]; then
        compose logs --tail=200
    else
        compose logs -f --tail=100
    fi
}

status_command() {
    require_installed
    compose ps
}

cli_command() {
    require_installed
    compose exec -e CLI_PROG_NAME="marzban cli" marzban marzban-cli "$@"
}

edit_file() {
    local file="$1"
    local editor="${EDITOR:-}"
    if [[ -z "$editor" ]]; then
        if command -v nano >/dev/null 2>&1; then
            editor="nano"
        else
            editor="vi"
        fi
    fi
    "$editor" "$file"
}

uninstall_command() {
    require_root
    require_installed
    local remove_data="false"
    read -r -p "Остановить панель и удалить $APP_DIR? Будут удалены только контейнеры и конфигурация. [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || die "операция отменена."
    compose down
    rm -rf "$APP_DIR"
    read -r -p "Также безвозвратно удалить БД, Xray и сертификаты в $DATA_DIR? [y/N] " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        remove_data="true"
        rm -rf "$DATA_DIR"
    fi
    rm -f "$SCRIPT_PATH"
    ok "Панель удалена. Данные удалены: $remove_data"
}

usage() {
    cat <<EOF
Установка и управление нашей версией Marzban/npvpn.

Использование:
  marzban install [--version v2026.12.06|--dev] [--database sqlite|mysql|mariadb]
  marzban migrate [--version v2026.12.06|--dev]
  marzban update
  marzban up | down | restart | status
  marzban logs [-n]
  marzban cli <аргументы>
  marzban edit | edit-env
  marzban install-script
  marzban uninstall

Каталоги:
  Конфигурация: $APP_DIR
  Данные:       $DATA_DIR

По умолчанию используется ${IMAGE_BASE}:latest.
--dev использует образ :dev-test. --version v2026.12.06 использует :2026.12.06.
PANEL_IMAGE позволяет явно переопределить полный image reference.
EOF
}

main() {
    local command="${1:-help}"
    [[ $# -gt 0 ]] && shift
    case "$command" in
        install) install_command "$@" ;;
        migrate) migrate_command "$@" ;;
        update) update_command "$@" ;;
        up) require_installed; start_panel ;;
        down) require_installed; compose down ;;
        restart) require_installed; compose restart; compose ps ;;
        status) status_command "$@" ;;
        logs) logs_command "$@" ;;
        cli) cli_command "$@" ;;
        edit) require_installed; edit_file "$COMPOSE_FILE" ;;
        edit-env) require_installed; edit_file "$ENV_FILE" ;;
        install-script) install_script ;;
        uninstall) uninstall_command "$@" ;;
        help|-h|--help) usage ;;
        *) usage; die "неизвестная команда: $command" ;;
    esac
}

if [[ "${MARZBAN_SCRIPT_SOURCE_ONLY:-0}" != "1" ]]; then
    main "$@"
fi