#!/bin/sh
# ==============================================================================
# install.sh — Установка (и опциональный запуск) openwrt-upgrader одной командой
# ==============================================================================
# Примеры запуска на роутере OpenWrt 25.12:
#   Только установка:
#     wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh
#   Установка + проверка обновления:
#     wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --check
#   Установка + сухой прогон (бэкап, сборка, скачивание .apk без прошивки):
#     wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --dry-run
#   Установка + сразу запуск полного обновления:
#     wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --run
#   Установка + полностью автоматическое обновление без вопросов:
#     wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --run --yes
# ==============================================================================

set -eu

REPO="${UPGRADER_REPO:-piponomarev/openwrt-25.12-upgrader}"
REF="${UPGRADER_REF:-main}"
RAW_URL="https://raw.githubusercontent.com/${REPO}/${REF}/openwrt-upgrader.sh"
TMP_SCRIPT="${UPGRADER_TMP_DIR:-/tmp}/openwrt-upgrader-dl-$$.sh"

ACTION="install"
EXTRA_ARGS=""

usage() {
    cat <<EOF
Установщик openwrt-upgrader (OpenWrt 25.12)

Использование:
  wget -qO- https://raw.githubusercontent.com/${REPO}/${REF}/install.sh | sh
  wget -qO- https://raw.githubusercontent.com/${REPO}/${REF}/install.sh | sh -s -- [режим] [опции openwrt-upgrader]

Режимы:
  (без флагов)   Только скачать и установить скрипт (по умолчанию)
  --check        Установить и сразу выполнить 'openwrt-upgrader check'
  --dry-run      Установить и сразу выполнить 'openwrt-upgrader start --dry-run'
  --run          Установить и сразу запустить 'openwrt-upgrader start'
  -h, --help     Показать эту справку

Все остальные опции (-V 25.12.7, --yes, --force, --allow-newer-fallback и т.д.)
автоматически передаются в openwrt-upgrader.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            ACTION="check"
            shift
            ;;
        --dry-run)
            ACTION="dry-run"
            shift
            ;;
        --run|--start|--upgrade)
            ACTION="run"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            # Безопасно экранируем дополнительные аргументы для передачи дальше
            _escaped="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
            EXTRA_ARGS="${EXTRA_ARGS} '${_escaped}'"
            shift
            ;;
    esac
done

cleanup() {
    rm -f "${TMP_SCRIPT}"
}
trap cleanup EXIT INT TERM

if [ -z "${UPGRADER_SKIP_ROOT_CHECK:-}" ] && [ "$(id -u)" -ne 0 ]; then
    printf 'ERR: Запустите установщик от root.\n' >&2
    exit 1
fi

download_file() {
    _url="$1"
    _dest="$2"
    if command -v wget >/dev/null 2>&1; then
        wget -qO "${_dest}" "${_url}"
    elif command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -q -O "${_dest}" "${_url}"
    elif command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "${_dest}" "${_url}"
    else
        printf 'ERR: Не найден wget, uclient-fetch или curl.\n' >&2
        return 1
    fi
}

printf '[install] Скачиваем openwrt-upgrader.sh из %s (%s)...\n' "${REPO}" "${REF}"
if ! download_file "${RAW_URL}" "${TMP_SCRIPT}"; then
    printf 'ERR: Не удалось скачать %s\n' "${RAW_URL}" >&2
    exit 1
fi

# Проверка, что скачался корректный POSIX-скрипт, а не страница ошибки
if ! head -n 1 "${TMP_SCRIPT}" | grep -q '^#!/bin/sh'; then
    printf 'ERR: Скачанный файл не является корректным shell-скриптом.\n' >&2
    exit 1
fi
if ! sh -n "${TMP_SCRIPT}"; then
    printf 'ERR: Ошибка синтаксиса в скачанном скрипте (возможна обрывная загрузка).\n' >&2
    exit 1
fi

chmod 755 "${TMP_SCRIPT}"
printf '[install] Устанавливаем openwrt-upgrader в систему...\n'
"${TMP_SCRIPT}" install

BIN_PATH="${UPGRADER_BIN_LINK:-/usr/sbin/openwrt-upgrader}"
if [ ! -x "${BIN_PATH}" ]; then
    BIN_PATH="${UPGRADER_BASE_DIR:-/etc/openwrt-upgrader}/openwrt-upgrader.sh"
fi

case "${ACTION}" in
    install)
        printf '[install] Готово! Команда openwrt-upgrader установлена.\n'
        ;;
    check)
        printf '[install] Запускаем проверку обновления...\n'
        # shellcheck disable=SC2086
        eval "\"${BIN_PATH}\" check ${EXTRA_ARGS}"
        ;;
    dry-run)
        printf '[install] Запускаем тестовый прогон (--dry-run)...\n'
        # shellcheck disable=SC2086
        eval "\"${BIN_PATH}\" start --dry-run ${EXTRA_ARGS}"
        ;;
    run)
        printf '[install] Запускаем полный цикл обновления...\n'
        if [ -r /dev/tty ] && [ -z "${UPGRADER_SKIP_TTY:-}" ]; then
            # Возвращаем интерактивный ввод с терминала (актуально при запуске через | sh)
            # shellcheck disable=SC2086
            eval "\"${BIN_PATH}\" start ${EXTRA_ARGS}" < /dev/tty
        else
            # shellcheck disable=SC2086
            eval "\"${BIN_PATH}\" start ${EXTRA_ARGS}"
        fi
        ;;
esac
