#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="npvpn-subscription"
APP_DIR="${SUB_SERVICE_APP_DIR:-/opt/npvpn-subscription}"
DATA_DIR="${SUB_SERVICE_DATA_DIR:-/var/lib/npvpn-subscription}"
COMPOSE_FILE="$APP_DIR/docker-compose.yml"
ENV_FILE="$APP_DIR/.env.subscription"
SCRIPT_PATH="${SUB_SERVICE_SCRIPT_PATH:-/usr/local/bin/sub-service}"
SCRIPTS_REPOSITORY="yorozudev/Marzban-scripts"
SCRIPTS_BRANCH="master"
IMAGE_BASE="ghcr.io/yorozudev/sub-service"
DEFAULT_VERSION="latest"
COMPOSE=()

log() { printf '\033[94m%s\033[0m\n' "$*"; }
ok() { printf '\033[92m%s\033[0m\n' "$*"; }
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
    fetch_file "https://raw.githubusercontent.com/$SCRIPTS_REPOSITORY/$SCRIPTS_BRANCH/sub-service.sh" "$SCRIPT_PATH"
    chmod 755 "$SCRIPT_PATH"
    ok "Команда установлена: $SCRIPT_PATH"
}

compose() {
    "${COMPOSE[@]}" -f "$COMPOSE_FILE" -p "$APP_NAME" "$@"
}

require_installed() {
    [[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" ]] || die "sub-service не установлен в $APP_DIR."
    ensure_docker
}

normalize_version() {
    local version="${1#v}"
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "недопустимая версия образа."
    printf '%s' "$version"
}

image_for_version() {
    local version
    version="$(normalize_version "$1")"
    if [[ -n "${SUB_SERVICE_IMAGE:-}" ]]; then
        printf '%s' "$SUB_SERVICE_IMAGE"
    else
        printf '%s:%s' "$IMAGE_BASE" "$version"
    fi
}

random_hex() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
    else
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

validate_url() {
    local value="$1"
    [[ "$value" =~ ^https?://[^[:space:]\"]+$ ]] || die "нужен абсолютный HTTP(S) URL без пробелов и кавычек."
}

validate_port() {
    if [[ ! "$1" =~ ^[0-9]+$ ]] || ((10#$1 < 1 || 10#$1 > 65535)); then
        die "порт должен быть от 1 до 65535."
    fi
}

write_compose() {
    local image="$1"
    cat >"$COMPOSE_FILE" <<EOF
services:
  subscription:
    image: ${image}
    restart: always
    env_file: .env.subscription
    environment:
      SUBSCRIPTION_REPLICA_PATH: /data/subscription.sqlite3
    network_mode: host
    volumes:
      - /var/lib/npvpn-subscription:/data
      - /etc/letsencrypt:/etc/letsencrypt:ro
      - /var/lib/marzban/subscription:/var/lib/marzban/subscription:ro
EOF
    chmod 600 "$COMPOSE_FILE"
}

write_env() {
    local panel_url="$1"
    local public_origin="$2"
    local secret="$3"
    local listen_host="$4"
    local port="$5"
    cat >"$ENV_FILE" <<EOF
PANEL_CONTROL_URL = "${panel_url}"
SUBSCRIPTION_CONTROL_SECRET = "${secret}"
PANEL_CONTROL_TIMEOUT = 30
PANEL_CONTROL_TLS_VERIFY = true
SUBSCRIPTION_LEGACY_LINK_ENABLED = true
SUBSCRIPTION_PUBLIC_PATH = "sub"
SUBSCRIPTION_PUBLIC_ORIGIN = "${public_origin}"
SUBSCRIPTION_REPLICA_PATH = "/data/subscription.sqlite3"
SUBSCRIPTION_SYNC_ENABLED = true
SUBSCRIPTION_SYNC_INTERVAL = 300
SUBSCRIPTION_SYNC_BATCH_SIZE = 10
SUBSCRIPTION_SYNC_CATALOG_PAGE_SIZE = 200
SUBSCRIPTION_SYNC_CLIENT_TYPES = "v2ray-json,incy"
SUBSCRIPTION_OUTBOX_RETRY_BASE = 15
SUBSCRIPTION_OUTBOX_RETRY_MAX = 3600
SUBSCRIPTION_SERVICE_HOST = "${listen_host}"
SUBSCRIPTION_SERVICE_PORT = ${port}
SUBSCRIPTION_SERVICE_ACCESS_LOG = false
EOF
    chmod 600 "$ENV_FILE"
}

install_command() {
    local version="$DEFAULT_VERSION"
    local panel_url=""
    local public_origin=""
    local listen_host="127.0.0.1"
    local port="8443"
    local non_interactive="false"
    local secret="${SUBSCRIPTION_CONTROL_SECRET:-}"
    local generated="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dev) version="main"; shift ;;
            --version)
                [[ $# -ge 2 ]] || die "--version требует значение."
                version="$2"
                shift 2
                ;;
            --panel-url)
                [[ $# -ge 2 ]] || die "--panel-url требует значение."
                panel_url="$2"
                shift 2
                ;;
            --public-origin)
                [[ $# -ge 2 ]] || die "--public-origin требует значение."
                public_origin="$2"
                shift 2
                ;;
            --listen-host)
                [[ $# -ge 2 ]] || die "--listen-host требует значение."
                listen_host="$2"
                shift 2
                ;;
            --port)
                [[ $# -ge 2 ]] || die "--port требует значение."
                port="$2"
                shift 2
                ;;
            -y|--yes|--non-interactive) non_interactive="true"; shift ;;
            *) die "неизвестный параметр install: $1" ;;
        esac
    done

    require_root
    require_curl
    ensure_docker
    [[ ! -e "$COMPOSE_FILE" ]] || die "установка уже существует; используйте update."

    if [[ "$non_interactive" == "false" ]]; then
        [[ -n "$panel_url" ]] || read -r -p "HTTPS/HTTP Control URL панели: " panel_url
        [[ -n "$public_origin" ]] || read -r -p "Публичный origin подписок (например, https://sub.example.com): " public_origin
        if [[ -z "$secret" ]]; then
            read -r -s -p "Общий SUBSCRIPTION_CONTROL_SECRET (пусто — создать автоматически): " secret
            printf '\n'
        fi
    fi
    [[ -n "$panel_url" && -n "$public_origin" ]] || die "panel URL и public origin обязательны."
    panel_url="${panel_url%/}"
    public_origin="${public_origin%/}"
    validate_url "$panel_url"
    validate_url "$public_origin"
    validate_port "$port"
    [[ "$listen_host" =~ ^[A-Za-z0-9.:-]+$ ]] || die "недопустимый listen host."
    if [[ -z "$secret" ]]; then
        secret="$(random_hex)"
        generated="true"
    fi
    [[ "$secret" =~ ^[A-Za-z0-9._~-]{32,}$ ]] || die "secret должен содержать минимум 32 URL-safe символа."

    umask 077
    mkdir -p "$APP_DIR" "$DATA_DIR" /etc/letsencrypt /var/lib/marzban/subscription
    chmod 700 "$DATA_DIR"
    install_script
    write_env "$panel_url" "$public_origin" "$secret" "$listen_host" "$port"
    write_compose "$(image_for_version "$version")"
    compose pull
    compose up -d
    compose ps

    ok "Sub-service запущен; SQLite-реплика создаётся автоматически."
    if [[ "$generated" == "true" ]]; then
        printf 'Секрет сгенерирован и сохранён в %s (не выводится в лог).\n' "$ENV_FILE"
    fi
    printf 'Укажите тот же SUBSCRIPTION_CONTROL_SECRET в .env панели и перезапустите её.\n'
    printf 'Nginx должен проксировать подписки на http://%s:%s.\n' "$listen_host" "$port"
    printf 'Проверка: %s logs\n' "$SCRIPT_PATH"
}

update_command() {
    require_root
    require_installed
    install_script
    compose pull
    compose up -d
    compose ps
    ok "Sub-service обновлён; конфигурация и SQLite-реплика сохранены."
}

logs_command() {
    require_installed
    if [[ "${1:-}" == "-n" || "${1:-}" == "--no-follow" ]]; then
        compose logs --tail=200
    else
        compose logs -f --tail=100
    fi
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
    local answer
    read -r -p "Остановить sub-service и удалить $APP_DIR? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || die "операция отменена."
    compose down
    rm -rf "$APP_DIR"
    read -r -p "Также удалить SQLite-реплику, кеш и outbox в $DATA_DIR? [y/N] " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        rm -rf "$DATA_DIR"
    fi
    rm -f "$SCRIPT_PATH"
    ok "Sub-service удалён."
}

usage() {
    cat <<EOF
Установка и управление автономным subscription service.

Использование:
  sub-service install [--version v2026.12.06|--dev]
                      [--panel-url URL] [--public-origin URL]
                      [--listen-host 127.0.0.1] [--port 8443] [-y]
  sub-service update
  sub-service up | down | restart | status
  sub-service logs [-n]
  sub-service edit | edit-env
  sub-service install-script
  sub-service uninstall

Для неинтерактивной установки секрет можно передать через переменную окружения
SUBSCRIPTION_CONTROL_SECRET. Если секрет не задан, он будет сгенерирован.
Административный токен панели и DB/Redis credentials не требуются.

Каталоги:
  Конфигурация: $APP_DIR
  Реплика:      $DATA_DIR
EOF
}

main() {
    local command="${1:-help}"
    [[ $# -gt 0 ]] && shift
    case "$command" in
        install) install_command "$@" ;;
        update) update_command "$@" ;;
        up) require_installed; compose up -d; compose ps ;;
        down) require_installed; compose down ;;
        restart) require_installed; compose restart; compose ps ;;
        status) require_installed; compose ps ;;
        logs) logs_command "$@" ;;
        edit) require_installed; edit_file "$COMPOSE_FILE" ;;
        edit-env) require_installed; edit_file "$ENV_FILE" ;;
        install-script) install_script ;;
        uninstall) uninstall_command "$@" ;;
        help|-h|--help) usage ;;
        *) usage; die "неизвестная команда: $command" ;;
    esac
}

if [[ "${SUB_SERVICE_SCRIPT_SOURCE_ONLY:-0}" != "1" ]]; then
    main "$@"
fi
