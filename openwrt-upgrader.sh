#!/bin/sh
# ==============================================================================
# openwrt-upgrader.sh — Автоматическое обновление OpenWrt 25.12.x на самом роутере
# ==============================================================================
# Совместимость: OpenWrt 25.12+ (BusyBox ash, apk v3, owut, ucode, procd)
#
# Полный цикл обновления (3 стадии через 2 перезагрузки):
#   Стадия 1 (PRE_UPGRADE, интерактивно):
#     1. Pre-flight проверки (root, OpenWrt 25.12, apk, owut, RAM/Flash, сеть)
#     2. Чистый бэкап текущей конфигурации (sysupgrade --create-backup) +
#        снимки состояния (пакеты, UCI, сервисы, сеть, Wi-Fi, фиды)
#     3. Проверка пакетов через owut check, выявление отсутствующих в ASU
#     4. Сборка и скачивание прошивки через owut download + проверка owut verify
#     5. Сверка манифеста собранного образа с установленными пакетами и
#        скачивание недостающих .apk (с их зависимостями) во внутреннюю память
#     6. Регистрация путей в /etc/sysupgrade.conf и включение автопродолжения
#     7. Прошивка образа через owut install (Перезагрузка №1)
#   Стадия 2 (POST_FLASH_INSTALL, автоматически после перезагрузки №1):
#     8. Установка заранее скачанных .apk пакетов (сначала offline --no-network,
#        при необходимости online), восстановление автозапуска их сервисов
#     9. Перезагрузка после установки пакетов (Перезагрузка №2)
#   Стадия 3 (POST_INSTALL_AUDIT, автоматически после перезагрузки №2):
#    10. Аудит работоспособности системы, сети, Wi-Fi, сервисов, пакетов и
#        переноса всех пользовательских настроек (UCI diff, .apk-new, логи)
#    11. Очистка временного кэша .apk и отключение init-хука автопродолжения
# ==============================================================================

VERSION="1.1.1"

# Базовые пути (переопределяются переменными окружения для тестирования)
BASE_DIR="${UPGRADER_BASE_DIR:-/etc/openwrt-upgrader}"
ETC_DIR="${UPGRADER_ETC_DIR:-/etc}"
TMP_DIR="${UPGRADER_TMP_DIR:-/tmp}"
BIN_LINK="${UPGRADER_BIN_LINK:-/usr/sbin/openwrt-upgrader}"

SCRIPT_INSTALLED="${BASE_DIR}/openwrt-upgrader.sh"
CONFIG_FILE="${BASE_DIR}/config.env"
SOURCES_FILE="${BASE_DIR}/sources.conf"
STATE_DIR="${BASE_DIR}/state"
STATE_FILE="${STATE_DIR}/status.env"
BACKUP_DIR="${BASE_DIR}/backups"
SNAP_DIR="${BASE_DIR}/snapshots"
PKG_DIR="${BASE_DIR}/packages"
CUSTOM_APK_DIR="${BASE_DIR}/custom-apks"
LOG_DIR="${BASE_DIR}/logs"
LOG_FILE="${LOG_DIR}/upgrader.log"
LAST_REPORT_LINK="${BASE_DIR}/last-audit-report.txt"
LOCK_DIR="${TMP_DIR}/openwrt-upgrader.lock"

INIT_SCRIPT="${ETC_DIR}/init.d/openwrt-upgrader"
RC_LINK="${ETC_DIR}/rc.d/S99openwrt-upgrader"
UCI_DEFAULTS_HOOK="${ETC_DIR}/uci-defaults/99-openwrt-upgrader-enable"
SYSUPGRADE_CONF="${ETC_DIR}/sysupgrade.conf"

SYSUPGRADE_MARKER_BEGIN="# BEGIN openwrt-upgrader (auto-managed)"
SYSUPGRADE_MARKER_END="# END openwrt-upgrader (auto-managed)"

# Настройки по умолчанию (можно переопределить в config.env или флагами CLI)
TARGET_VERSION=""
FORCE_BUILD=0
DRY_RUN=0
AUTO_YES=0
AUTO_INSTALL_OWUT=1
ALLOW_MISSING_DOWNLOAD=0
FORCE_MISSING_KMOD=0
ALLOW_NEWER_FALLBACK=0
ALLOW_UNTRUSTED_FEEDS=0
CLEANUP_STAGED_PKGS=1
ALWAYS_SECOND_REBOOT=0
MAX_BACKUPS=1
MAX_STAGE_ATTEMPTS=3
MIN_FREE_TMP_KB=24576
MIN_FREE_FLASH_KB=1024
BOOT_SETTLE_DELAY=20
AUDIT_SETTLE_DELAY=30
WAN_WAIT_TIMEOUT=90
TEST_HOST="sysupgrade.openwrt.org"
TEST_PING_IP="1.1.1.1"
GITHUB_API_URL="${UPGRADER_GITHUB_API_URL:-https://api.github.com}"
GITHUB_TOKEN=""
DEFER_PKGS_EXTRA=""
ADD_PKGS=""
REMOVE_PKGS=""
IGNORED_DEFAULTS=""
IGNORED_CHANGES=""
ROOTFS_SIZE=""
IMAGE_PATH="${TMP_DIR}/firmware.bin"

# Загрузка пользовательской конфигурации при наличии
if [ -f "${CONFIG_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CONFIG_FILE}"
fi

# ==============================================================================
# Утилиты логирования, блокировки и состояния
# ==============================================================================

ensure_dirs() {
    mkdir -p "${BASE_DIR}" "${STATE_DIR}" "${BACKUP_DIR}" "${SNAP_DIR}" \
             "${PKG_DIR}" "${CUSTOM_APK_DIR}" "${LOG_DIR}"
    chmod 700 "${BASE_DIR}" "${STATE_DIR}" "${BACKUP_DIR}" "${SNAP_DIR}" 2>/dev/null || true
}

now_ts() {
    date '+%Y-%m-%d %H:%M:%S'
}

file_ts() {
    date '+%Y%m%d-%H%M%S'
}

_log_raw() {
    _lvl="$1"
    shift
    _msg="$*"
    _line="[$(now_ts)] [${_lvl}] ${_msg}"
    printf '%s\n' "${_line}"
    if [ -d "${LOG_DIR}" ]; then
        printf '%s\n' "${_line}" >> "${LOG_FILE}" 2>/dev/null || true
    fi
    if command -v logger >/dev/null 2>&1; then
        logger -t openwrt-upgrader "[${_lvl}] ${_msg}" 2>/dev/null || true
    fi
}

log_info() { _log_raw "INFO" "$*"; }
log_ok()   { _log_raw "OK  " "$*"; }
log_warn() { _log_raw "WARN" "$*"; }
log_err()  { _log_raw "ERR " "$*" >&2; }
log_step() {
    _log_raw "STEP" "============================================================"
    _log_raw "STEP" "$*"
    _log_raw "STEP" "============================================================"
}

die() {
    log_err "$*"
    release_lock
    exit 1
}

acquire_lock() {
    if mkdir "${LOCK_DIR}" 2>/dev/null; then
        printf '%s\n' "$$" > "${LOCK_DIR}/pid"
        return 0
    fi
    if [ -f "${LOCK_DIR}/pid" ]; then
        _old_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
        if [ -n "${_old_pid}" ] && ! kill -0 "${_old_pid}" 2>/dev/null; then
            log_warn "Обнаружен устаревший lock от PID ${_old_pid}, очищаем."
            rm -rf "${LOCK_DIR}"
            if mkdir "${LOCK_DIR}" 2>/dev/null; then
                printf '%s\n' "$$" > "${LOCK_DIR}/pid"
                return 0
            fi
        fi
    fi
    log_err "Другой экземпляр openwrt-upgrader уже выполняется (${LOCK_DIR})."
    exit 1
}

release_lock() {
    if [ -f "${LOCK_DIR}/pid" ]; then
        _cur_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
        if [ "${_cur_pid}" = "$$" ]; then
            rm -rf "${LOCK_DIR}"
        fi
    fi
}

# Безопасное экранирование значения для сохранения в status.env
shell_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

save_state() {
    mkdir -p "${STATE_DIR}"
    _tmp="${STATE_FILE}.tmp"
    {
        printf 'STAGE=%s\n' "$(shell_quote "${STAGE:-IDLE}")"
        printf 'STAGE_ATTEMPTS=%s\n' "$(shell_quote "${STAGE_ATTEMPTS:-0}")"
        printf 'RUN_ID=%s\n' "$(shell_quote "${RUN_ID:-}")"
        printf 'FROM_VERSION=%s\n' "$(shell_quote "${FROM_VERSION:-}")"
        printf 'FROM_REVISION=%s\n' "$(shell_quote "${FROM_REVISION:-}")"
        printf 'FROM_KERNEL=%s\n' "$(shell_quote "${FROM_KERNEL:-}")"
        printf 'TARGET_VERSION=%s\n' "$(shell_quote "${TARGET_VERSION:-}")"
        printf 'EXPECTED_VERSION=%s\n' "$(shell_quote "${EXPECTED_VERSION:-}")"
        printf 'EXPECTED_REVISION=%s\n' "$(shell_quote "${EXPECTED_REVISION:-}")"
        printf 'EXPECTED_KERNEL=%s\n' "$(shell_quote "${EXPECTED_KERNEL:-}")"
        printf 'BACKUP_FILE=%s\n' "$(shell_quote "${BACKUP_FILE:-}")"
        printf 'BACKUP_SHA256=%s\n' "$(shell_quote "${BACKUP_SHA256:-}")"
        printf 'CLEANUP_STAGED_PKGS=%s\n' "$(shell_quote "${CLEANUP_STAGED_PKGS:-1}")"
        printf 'ALWAYS_SECOND_REBOOT=%s\n' "$(shell_quote "${ALWAYS_SECOND_REBOOT:-0}")"
        printf 'ALLOW_MISSING_DOWNLOAD=%s\n' "$(shell_quote "${ALLOW_MISSING_DOWNLOAD:-0}")"
        printf 'BOOT_SETTLE_DELAY=%s\n' "$(shell_quote "${BOOT_SETTLE_DELAY:-20}")"
        printf 'AUDIT_SETTLE_DELAY=%s\n' "$(shell_quote "${AUDIT_SETTLE_DELAY:-30}")"
        printf 'WAN_WAIT_TIMEOUT=%s\n' "$(shell_quote "${WAN_WAIT_TIMEOUT:-90}")"
        printf 'INSTALLED_EXTRA_COUNT=%s\n' "$(shell_quote "${INSTALLED_EXTRA_COUNT:-0}")"
        printf 'FAILED_EXTRA_COUNT=%s\n' "$(shell_quote "${FAILED_EXTRA_COUNT:-0}")"
        printf 'LAST_REPORT_FILE=%s\n' "$(shell_quote "${LAST_REPORT_FILE:-}")"
        printf 'UPDATED_AT=%s\n' "$(shell_quote "$(now_ts)")"
    } > "${_tmp}"
    mv "${_tmp}" "${STATE_FILE}"
    sync 2>/dev/null || true
}

load_state() {
    STAGE="IDLE"
    STAGE_ATTEMPTS=0
    RUN_ID=""
    FROM_VERSION=""
    FROM_REVISION=""
    FROM_KERNEL=""
    EXPECTED_VERSION=""
    EXPECTED_REVISION=""
    EXPECTED_KERNEL=""
    BACKUP_FILE=""
    BACKUP_SHA256=""
    INSTALLED_EXTRA_COUNT=0
    FAILED_EXTRA_COUNT=0
    LAST_REPORT_FILE=""
    UPDATED_AT=""
    if [ -f "${STATE_FILE}" ]; then
        # shellcheck disable=SC1090
        . "${STATE_FILE}"
    fi
}

# Преобразование списка разделённого пробелами/запятыми/переводами строк в уникальные строки
normalize_pkg_list() {
    printf '%s\n' "$*" | tr ', \t' '\n\n\n' | sed '/^[[:space:]]*$/d' | sort -u
}

join_csv() {
    awk 'NF { if (n++) printf ","; printf "%s", $0 } END { printf "\n" }'
}

# Удаление ANSI escape-последовательностей (POSIX awk, совместимо с BusyBox)
strip_ansi() {
    _esc="$(printf '\033')"
    awk -v esc="${_esc}" '{ gsub(esc "\\[[0-9;]*[A-Za-z]", ""); print }'
}

# Свободное место в KiB на указанном пути
get_free_kb() {
    _path="$1"
    df -k "${_path}" 2>/dev/null | awk 'NR==2 { print $4 }'
}

get_flash_mount() {
    if [ -d "/overlay" ] && df -k /overlay >/dev/null 2>&1; then
        printf '/overlay\n'
    else
        printf '/\n'
    fi
}

# ==============================================================================
# JSON-парсеры на базе ucode (встроен в OpenWrt 25.12) с fallback на jsonfilter
# ==============================================================================

json_board_field() {
    _file="$1"
    _field="$2"
    if [ ! -f "${_file}" ]; then
        return 0
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" UFIELD="${_field}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            let f = getenv("UFIELD");
            let v = null;
            if (f == "version")  v = d?.release?.version;
            else if (f == "revision") v = d?.release?.revision;
            else if (f == "target")   v = d?.release?.target;
            else if (f == "kernel")   v = d?.kernel;
            else if (f == "model")    v = d?.model;
            else if (f == "board_name") v = d?.board_name;
            else if (f == "hostname") v = d?.hostname;
            if (v != null) print(v, "\n");
        ' 2>/dev/null
    elif command -v jsonfilter >/dev/null 2>&1; then
        case "${_field}" in
            version)    jsonfilter -i "${_file}" -e '@.release.version' 2>/dev/null ;;
            revision)   jsonfilter -i "${_file}" -e '@.release.revision' 2>/dev/null ;;
            target)     jsonfilter -i "${_file}" -e '@.release.target' 2>/dev/null ;;
            kernel)     jsonfilter -i "${_file}" -e '@.kernel' 2>/dev/null ;;
            model)      jsonfilter -i "${_file}" -e '@.model' 2>/dev/null ;;
            board_name) jsonfilter -i "${_file}" -e '@.board_name' 2>/dev/null ;;
            hostname)   jsonfilter -i "${_file}" -e '@.hostname' 2>/dev/null ;;
        esac
    fi
}

# Извлечение списка всех пакетов, включённых в собранный образ (/tmp/firmware-manifest.json)
json_manifest_packages() {
    _file="$1"
    if [ ! -f "${_file}" ]; then
        return 1
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            let seen = {};
            if (type(d.manifest) == "object") {
                for (let k in keys(d.manifest))
                    seen[k] = true;
            }
            if (length(seen) == 0 && type(d.packages) == "array") {
                for (let p in d.packages)
                    if (type(p) == "string" && substr(p, 0, 1) != "-")
                        seen[p] = true;
            }
            let out = sort(keys(seen));
            for (let k in out) print(k, "\n");
        ' 2>/dev/null
    elif command -v jsonfilter >/dev/null 2>&1; then
        # Fallback через jsonfilter + awk для ключей manifest
        jsonfilter -i "${_file}" -e '@.manifest' 2>/dev/null | \
            awk -F'"' '{ for (i=2; i<=NF; i+=4) if ($i != "") print $i }' | sort -u
    else
        return 1
    fi
}

# Извлечение версии конкретного пакета (например, kernel с vermagic) из firmware-manifest.json
json_manifest_pkg_version() {
    _file="$1"
    _pkg="$2"
    if [ ! -f "${_file}" ] || [ -z "${_pkg}" ]; then
        return 0
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" UPKG="${_pkg}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            let v = d?.manifest?.[getenv("UPKG")];
            if (type(v) == "string") print(v, "\n");
        ' 2>/dev/null
    elif command -v jsonfilter >/dev/null 2>&1; then
        jsonfilter -i "${_file}" -e "@.manifest[\"${_pkg}\"]" 2>/dev/null || \
        jsonfilter -i "${_file}" -e "@.manifest.${_pkg}" 2>/dev/null || true
    fi
}

# ==============================================================================
# Определение типа пакета (kernel-dependent vs userspace), источники и верификация
# ==============================================================================

get_device_arch() {
    _arch=""
    if command -v apk >/dev/null 2>&1; then
        _arch="$(apk --print-arch 2>/dev/null | head -n 1 || true)"
    fi
    if [ -z "${_arch}" ] && [ -f "${ETC_DIR}/openwrt_release" ]; then
        _arch="$(awk -F"'" '/^DISTRIB_ARCH=/ { print $2 }' "${ETC_DIR}/openwrt_release")"
    fi
    printf '%s\n' "${_arch}"
}

get_device_target() {
    _t=""
    if [ -f "${SNAP_DIR}/board_before.json" ]; then
        _t="$(json_board_field "${SNAP_DIR}/board_before.json" "target")"
    fi
    if [ -z "${_t}" ] && [ -f "${ETC_DIR}/openwrt_release" ]; then
        _t="$(awk -F"'" '/^DISTRIB_TARGET=/ { print $2 }' "${ETC_DIR}/openwrt_release")"
    fi
    printf '%s\n' "${_t}"
}

# Точная установленная версия пакета на роутере (до обновления)
get_installed_pkg_version() {
    _pkg="$1"
    _ver=""
    if [ -f "${SNAP_DIR}/packages_manifest_before.txt" ]; then
        _ver="$(awk -v p="${_pkg}" '$1 == p { print $2; exit }' "${SNAP_DIR}/packages_manifest_before.txt")"
    fi
    if [ -z "${_ver}" ] && command -v apk >/dev/null 2>&1; then
        _ver="$(apk list --installed --manifest "${_pkg}" 2>/dev/null | awk -v p="${_pkg}" '$1 == p { print $2; exit }')"
    fi
    printf '%s\n' "${_ver}"
}

# Возвращает 0 (true), если пакет собирается под конкретную версию ядра
is_kernel_dependent_pkg() {
    _pkg="$1"
    case "${_pkg}" in
        kmod-*|kernel) return 0 ;;
    esac
    if apk info -R "${_pkg}" 2>/dev/null | awk '
        NR == 1 && /depends on:/ { next }
        $1 ~ /^kernel([=<>~]|$)/ { found=1; exit }
        END { exit(found ? 0 : 1) }
    '; then
        return 0
    fi
    return 1
}

# Чтение метаданных локального .apk (version | arch | kernel_dep) через apk adbdump
apk_file_meta() {
    _apk="$1"
    _field="$2"
    [ -f "${_apk}" ] || return 0

    _dump=""
    if command -v apk >/dev/null 2>&1; then
        _dump="$(apk adbdump "${_apk}" 2>/dev/null || true)"
    fi

    if [ -n "${_dump}" ]; then
        case "${_field}" in
            version)
                printf '%s\n' "${_dump}" | awk '
                    /^[[:space:]]*version:[[:space:]]*/ {
                        v = $2; gsub(/["'\'']/, "", v); print v; exit
                    }
                '
                ;;
            arch)
                printf '%s\n' "${_dump}" | awk '
                    /^[[:space:]]*arch:[[:space:]]*/ {
                        v = $2; gsub(/["'\'']/, "", v); print v; exit
                    }
                '
                ;;
            kernel_dep)
                printf '%s\n' "${_dump}" | awk '
                    /kernel=/ {
                        if (match($0, /kernel=[^[:space:]",'\''}\]]+/)) {
                            print substr($0, RSTART + 7, RLENGTH - 7)
                            exit
                        }
                    }
                '
                ;;
        esac
    fi
}

# Проверка совместимости скачанного .apk модуля ядра с ЦЕЛЕВЫМ ядром новой прошивки
verify_kernel_apk() {
    _apk="$1"
    _pkg="$2"
    [ -s "${_apk}" ] || return 1

    _bn="$(basename "${_apk}")"
    _f_arch="$(apk_file_meta "${_apk}" "arch")"
    _f_kdep="$(apk_file_meta "${_apk}" "kernel_dep")"

    if [ -n "${_f_arch}" ] && [ -n "${DEVICE_ARCH}" ] && \
       [ "${_f_arch}" != "noarch" ] && [ "${_f_arch}" != "all" ] && \
       [ "${_f_arch}" != "${DEVICE_ARCH}" ]; then
        log_err "Несовместимая архитектура ${_bn}: в пакете '${_f_arch}', на роутере '${DEVICE_ARCH}'."
        return 1
    fi

    # Если идёт обновление версии OpenWrt, а имя файла явно указывает на старую версию без новой — отклоняем
    if [ -n "${FROM_VERSION}" ] && [ -n "${EXPECTED_VERSION}" ] && [ "${FROM_VERSION}" != "${EXPECTED_VERSION}" ]; then
        case "${_bn}" in
            *"${EXPECTED_VERSION}"*) ;;
            *"${FROM_VERSION}"*)
                log_err "Пакет ${_bn} собран под старую версию OpenWrt ${FROM_VERSION}, а не под целевую ${EXPECTED_VERSION}!"
                return 1
                ;;
        esac
    fi

    if [ -n "${_f_kdep}" ]; then
        if [ -n "${TARGET_KERNEL_PKG_VER}" ]; then
            if [ "${_f_kdep}" = "${TARGET_KERNEL_PKG_VER}" ]; then
                log_ok "Проверена совместимость ядра ${_bn}: kernel=${_f_kdep} (точное совпадение vermagic)."
                return 0
            fi
            # Если в манифесте есть полный vermagic — требуем строгое совпадение
            case "${TARGET_KERNEL_PKG_VER}" in
                *~*|*-*)
                    log_err "Несовместимый vermagic ядра в ${_bn}: пакет требует kernel=${_f_kdep}, новая прошивка имеет kernel=${TARGET_KERNEL_PKG_VER}!"
                    return 1
                    ;;
            esac
        fi
        # На ранней проверке (до получения манифеста): если версия OpenWrt меняется, отклоняем старый vermagic
        if [ -n "${FROM_VERSION}" ] && [ -n "${EXPECTED_VERSION}" ] && [ "${FROM_VERSION}" != "${EXPECTED_VERSION}" ] && \
           [ -n "${FROM_KERNEL_PKG_VER:-}" ] && [ "${_f_kdep}" = "${FROM_KERNEL_PKG_VER}" ]; then
            log_err "Пакет ${_bn} собран под старый vermagic ядра (${_f_kdep}) текущей прошивки ${FROM_VERSION}!"
            return 1
        fi
        if [ -n "${EXPECTED_KERNEL}" ]; then
            case "${_f_kdep}" in
                "${EXPECTED_KERNEL}"*)
                    log_ok "Проверена совместимость ядра ${_bn}: kernel=${_f_kdep} (совпадает с ${EXPECTED_KERNEL})."
                    return 0
                    ;;
                *)
                    log_err "Несовместимая версия ядра в ${_bn}: пакет требует kernel=${_f_kdep}, целевое ядро ${EXPECTED_KERNEL}!"
                    return 1
                    ;;
            esac
        fi
    else
        # Если adbdump не вернул kernel=, требуем явного упоминания целевой версии OpenWrt/ядра в имени файла
        if [ -n "${EXPECTED_VERSION}" ] && [ "${FROM_VERSION}" != "${EXPECTED_VERSION}" ]; then
            case "${_bn}" in
                *"${EXPECTED_VERSION}"*)
                    log_ok "Проверена совместимость по имени файла ${_bn} (целевая OpenWrt ${EXPECTED_VERSION})."
                    return 0
                    ;;
                *"${EXPECTED_KERNEL}"*)
                    if [ -n "${EXPECTED_KERNEL}" ] && [ "${FROM_KERNEL}" != "${EXPECTED_KERNEL}" ]; then
                        log_ok "Проверена совместимость по имени файла ${_bn} (целевое ядро ${EXPECTED_KERNEL})."
                        return 0
                    fi
                    log_err "Не удалось подтвердить сборку ${_bn} под целевую версию OpenWrt ${EXPECTED_VERSION}."
                    return 1
                    ;;
                *)
                    log_err "Не удалось извлечь зависимость kernel= из ${_bn} через apk adbdump; имя файла не содержит ${EXPECTED_VERSION}/${EXPECTED_KERNEL}."
                    return 1
                    ;;
            esac
        fi
    fi
    return 0
}

# Проверка, что скачанный kernel-independent .apk соответствует ТОЧНОЙ установленной версии
verify_exact_version_apk() {
    _apk="$1"
    _pkg="$2"
    _want_ver="$3"
    [ -s "${_apk}" ] || return 1

    _bn="$(basename "${_apk}")"
    _f_arch="$(apk_file_meta "${_apk}" "arch")"
    _f_ver="$(apk_file_meta "${_apk}" "version")"

    if [ -n "${_f_arch}" ] && [ -n "${DEVICE_ARCH}" ] && \
       [ "${_f_arch}" != "noarch" ] && [ "${_f_arch}" != "all" ] && \
       [ "${_f_arch}" != "${DEVICE_ARCH}" ]; then
        log_err "Несовместимая архитектура ${_bn}: в пакете '${_f_arch}', на роутере '${DEVICE_ARCH}'."
        return 1
    fi

    if [ -n "${_want_ver}" ]; then
        _want_base="$(printf '%s' "${_want_ver}" | sed 's/-r[0-9][0-9]*$//')"
        if [ -n "${_f_ver}" ]; then
            if [ "${_f_ver}" = "${_want_ver}" ]; then
                log_ok "Подтверждена точная версия ${_bn}: ${_f_ver}."
                return 0
            fi
            log_warn "Версия в ${_bn} (${_f_ver}) отличается от установленной (${_want_ver})."
            return 1
        else
            case "${_bn}" in
                *"${_want_ver}"*|*"${_want_base}"*)
                    log_ok "Подтверждена версия по имени файла ${_bn} (установлена ${_want_ver})."
                    return 0
                    ;;
                *)
                    log_warn "Имя файла ${_bn} не совпадает с установленной версией ${_want_ver}."
                    return 1
                    ;;
            esac
        fi
    fi
    return 0
}

# Подстановка переменных шаблона для sources.conf
expand_source_template() {
    _tpl="$1"
    _pkg="$2"
    _inst_ver="$3"
    _inst_base="$(printf '%s' "${_inst_ver}" | sed 's/-r[0-9][0-9]*$//')"
    _branch="$(printf '%s' "${EXPECTED_VERSION:-${FROM_VERSION}}" | awk -F. '{ if (NF>=2) print $1 "." $2; else print $0 }')"
    _t_main="$(printf '%s' "${DEVICE_TARGET}" | awk -F/ '{ print $1 }')"
    _t_sub="$(printf '%s' "${DEVICE_TARGET}" | awk -F/ '{ print $2 }')"
    _t_dash="$(printf '%s' "${DEVICE_TARGET}" | tr '/' '-')"
    _t_under="$(printf '%s' "${DEVICE_TARGET}" | tr '/' '_')"

    printf '%s\n' "${_tpl}" | awk \
        -v pkg="${_pkg}" \
        -v inst_ver="${_inst_ver}" \
        -v inst_base="${_inst_base}" \
        -v ver="${EXPECTED_VERSION}" \
        -v branch="${_branch}" \
        -v kern="${EXPECTED_KERNEL}" \
        -v kpkg="${TARGET_KERNEL_PKG_VER}" \
        -v tgt="${DEVICE_TARGET}" \
        -v tmain="${_t_main}" \
        -v tsub="${_t_sub}" \
        -v tdash="${_t_dash}" \
        -v tunder="${_t_under}" \
        -v arch="${DEVICE_ARCH}" '
        function rep(s, k, v,   pos, out) {
            out = ""
            while ((pos = index(s, k)) > 0) {
                out = out substr(s, 1, pos - 1) v
                s = substr(s, pos + length(k))
            }
            return out s
        }
        {
            s = $0
            s = rep(s, "{pkg}", pkg)
            s = rep(s, "{installed_ver}", inst_ver)
            s = rep(s, "{installed_ver_base}", inst_base)
            s = rep(s, "{version}", ver)
            s = rep(s, "{branch}", branch)
            s = rep(s, "{kernel}", kern)
            s = rep(s, "{kernel_pkg_ver}", kpkg)
            s = rep(s, "{target}", tgt)
            s = rep(s, "{target_main}", tmain)
            s = rep(s, "{subtarget}", tsub)
            s = rep(s, "{target_dash}", tdash)
            s = rep(s, "{target_under}", tunder)
            s = rep(s, "{arch}", arch)
            print s
        }'
}

# Универсальная HTTP-загрузка файла (curl / uclient-fetch / wget) с поддержкой GITHUB_TOKEN
http_get_file() {
    _url="$1"
    _dest="$2"
    _is_gh_api="${3:-0}"

    rm -f "${_dest}"
    if command -v curl >/dev/null 2>&1; then
        if [ "${_is_gh_api}" -eq 1 ] && [ -n "${GITHUB_TOKEN}" ]; then
            curl -fsSL --connect-timeout 15 --max-time 120 \
                -H "Accept: application/vnd.github+json" \
                -H "User-Agent: openwrt-upgrader/${VERSION}" \
                -H "Authorization: Bearer ${GITHUB_TOKEN}" \
                -o "${_dest}" "${_url}" 2>/dev/null
        elif [ "${_is_gh_api}" -eq 1 ]; then
            curl -fsSL --connect-timeout 15 --max-time 120 \
                -H "Accept: application/vnd.github+json" \
                -H "User-Agent: openwrt-upgrader/${VERSION}" \
                -o "${_dest}" "${_url}" 2>/dev/null
        else
            curl -fsSL --connect-timeout 15 --max-time 180 \
                -H "User-Agent: openwrt-upgrader/${VERSION}" \
                -o "${_dest}" "${_url}" 2>/dev/null
        fi
        return $?
    elif command -v uclient-fetch >/dev/null 2>&1; then
        if [ "${_is_gh_api}" -eq 1 ] && [ -n "${GITHUB_TOKEN}" ]; then
            uclient-fetch -q -T 30 \
                --header="Accept: application/vnd.github+json" \
                --header="Authorization: Bearer ${GITHUB_TOKEN}" \
                -U "openwrt-upgrader/${VERSION}" \
                -O "${_dest}" "${_url}" 2>/dev/null
        else
            uclient-fetch -q -T 30 \
                -U "openwrt-upgrader/${VERSION}" \
                -O "${_dest}" "${_url}" 2>/dev/null
        fi
        return $?
    elif command -v wget >/dev/null 2>&1; then
        if [ "${_is_gh_api}" -eq 1 ] && [ -n "${GITHUB_TOKEN}" ]; then
            wget -q -T 30 \
                --header="Accept: application/vnd.github+json" \
                --header="Authorization: Bearer ${GITHUB_TOKEN}" \
                -U "openwrt-upgrader/${VERSION}" \
                -O "${_dest}" "${_url}" 2>/dev/null
        else
            wget -q -T 30 -U "openwrt-upgrader/${VERSION}" \
                -O "${_dest}" "${_url}" 2>/dev/null
        fi
        return $?
    fi
    return 1
}

# Извлечение GitHub owner/repo из поля webpage установленного пакета (`apk info -w`)
github_extract_repo_from_webpage() {
    _pkg="$1"
    apk info -w "${_pkg}" 2>/dev/null | awk '
        /github\.com\// {
            if (match($0, /github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/)) {
                s = substr($0, RSTART + 11, RLENGTH - 11)
                sub(/\.git$/, "", s)
                print s
                exit
            }
        }
    '
}

# Поиск URL .apk ассета в GitHub Releases API (режим: "kernel" или "exact_version")
# Возвращает: "<asset_name>\t<download_url>"
github_find_asset() {
    _repo="$1"
    _mode="$2"
    _pkg="$3"
    _inst_ver="$4"
    _asset_re="${5:-}"

    _slug="$(printf '%s' "${_repo}" | tr '/.' '__')"
    _cache="${TMP_DIR}/gh-releases-${_slug}.json"

    if [ ! -s "${_cache}" ]; then
        _api_url="${GITHUB_API_URL}/repos/${_repo}/releases?per_page=30"
        log_info "Проверяем GitHub Releases: ${_repo}..." >&2
        if ! http_get_file "${_api_url}" "${_cache}" 1; then
            log_warn "Не удалось запросить GitHub API для ${_repo} (${_api_url})." >&2
            rm -f "${_cache}"
            return 1
        fi
    fi

    _inst_base="$(printf '%s' "${_inst_ver}" | sed 's/-r[0-9][0-9]*$//')"
    _t_main="$(printf '%s' "${DEVICE_TARGET}" | awk -F/ '{ print $1 }')"
    _t_sub="$(printf '%s' "${DEVICE_TARGET}" | awk -F/ '{ print $2 }')"
    _expanded_re=""
    if [ -n "${_asset_re}" ]; then
        _expanded_re="$(expand_source_template "${_asset_re}" "${_pkg}" "${_inst_ver}")"
    fi

    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_cache}" UMODE="${_mode}" UPKG="${_pkg}" UIVER="${_inst_ver}" UIBASE="${_inst_base}" \
        UFVER="${FROM_VERSION}" UFKERN="${FROM_KERNEL}" \
        UTVER="${EXPECTED_VERSION}" UTKERN="${EXPECTED_KERNEL}" UARCH="${DEVICE_ARCH}" \
        UTMAIN="${_t_main}" UTSUB="${_t_sub}" URE="${_expanded_re}" \
        ucode -e '
            import { readfile } from "fs";
            let rels = json(readfile(getenv("UFILE")) || "[]");
            if (type(rels) != "array") exit(1);
            let mode  = getenv("UMODE");
            let pkg   = getenv("UPKG");
            let iver  = getenv("UIVER");
            let ibase = getenv("UIBASE");
            let fver  = getenv("UFVER");
            let fkern = getenv("UFKERN");
            let tver  = getenv("UTVER");
            let tkern = getenv("UTKERN");
            let arch  = getenv("UARCH");
            let tmain = getenv("UTMAIN");
            let tsub  = getenv("UTSUB");
            let re_s  = getenv("URE");
            let rx    = (re_s != "") ? regexp(re_s) : null;

            let best = null;
            let best_score = -1;

            for (let rel in rels) {
                let tag = rel?.tag_name || "";
                let rname = rel?.name || "";
                let assets = rel?.assets || [];
                for (let a in assets) {
                    let name = a?.name || "";
                    let url  = a?.browser_download_url || "";
                    if (url == "" || !match(name, /\.apk$/)) continue;

                    if (rx != null) {
                        if (!match(name, rx)) continue;
                        print(name, "\t", url, "\n");
                        exit(0);
                    }

                    // Имя ассета должно содержать имя пакета
                    if (index(name, pkg) < 0) continue;

                    let ctx = tag + " " + rname + " " + name;
                    let score = 0;

                    if (mode == "kernel") {
                        let ok_ver = (tver != "" && index(ctx, tver) >= 0);
                        let ok_kern = (tkern != "" && index(ctx, tkern) >= 0);
                        // Отбрасываем релизы, явно собранные под старую версию OpenWrt без упоминания целевой
                        if (fver != "" && tver != "" && fver != tver && index(ctx, fver) >= 0 && !ok_ver) continue;
                        // Если версия OpenWrt меняется, а номер ядра совпал — обязательно требуем целевую версию OpenWrt
                        if (fver != "" && tver != "" && fver != tver && fkern != "" && fkern == tkern) {
                            if (!ok_ver) continue;
                        } else {
                            if (!ok_ver && !ok_kern) continue;
                        }
                        if (ok_kern) score += 20;
                        if (ok_ver)  score += 10;

                        // Совпадение target/subtarget или arch
                        let ok_tgt = (tmain != "" && tsub != "" && index(ctx, tmain) >= 0 && index(ctx, tsub) >= 0);
                        let ok_arch = (arch != "" && index(ctx, arch) >= 0);
                        if (!ok_tgt && !ok_arch) continue;
                        if (ok_tgt)  score += 15;
                        if (ok_arch) score += 10;
                    } else {
                        // Режим exact_version: ищем именно установленную версию
                        let ok_exact = (iver != "" && index(ctx, iver) >= 0);
                        let ok_base  = (ibase != "" && index(ctx, ibase) >= 0);
                        if (!ok_exact && !ok_base) continue;
                        if (ok_exact) score += 25;
                        else score += 10;

                        if (arch != "" && index(name, arch) >= 0) {
                            score += 15;
                        } else if (match(name, /(all|noarch)/)) {
                            score += 10;
                        } else if (match(name, /(x86_64|aarch64_|mips|arm_|riscv64|i386)/)) {
                            // Чужая архитектура — пропускаем
                            continue;
                        } else {
                            score += 5;
                        }
                    }

                    if (score > best_score) {
                        best_score = score;
                        best = name + "\t" + url;
                    }
                }
            }
            if (best != null) {
                print(best, "\n");
                exit(0);
            }
            exit(1);
        ' 2>/dev/null
        return $?
    else
        # POSIX awk fallback (если ucode недоступен, например в тестовой среде)
        awk \
            -v mode="${_mode}" -v pkg="${_pkg}" -v iver="${_inst_ver}" -v ibase="${_inst_base}" \
            -v fver="${FROM_VERSION}" -v fkern="${FROM_KERNEL}" \
            -v tver="${EXPECTED_VERSION}" -v tkern="${EXPECTED_KERNEL}" -v arch="${DEVICE_ARCH}" \
            -v tmain="${_t_main}" -v tsub="${_t_sub}" -v re_s="${_expanded_re}" '
            /"tag_name"[[:space:]]*:/ {
                s = $0; sub(/^.*"tag_name"[[:space:]]*:[[:space:]]*"/, "", s); sub(/".*$/, "", s); tag = s
            }
            /"name"[[:space:]]*:/ {
                s = $0; sub(/^.*"name"[[:space:]]*:[[:space:]]*"/, "", s); sub(/".*$/, "", s); aname = s
            }
            /"browser_download_url"[[:space:]]*:/ {
                u = $0; sub(/^.*"browser_download_url"[[:space:]]*:[[:space:]]*"/, "", u); sub(/".*$/, "", u)
                if (aname !~ /\.apk$/) next
                if (re_s != "") {
                    if (aname ~ re_s) { printf "%s\t%s\n", aname, u; found=1; exit 0 }
                    next
                }
                if (index(aname, pkg) == 0) next
                ctx = tag " " aname
                score = 0
                if (mode == "kernel") {
                    ok_v = (tver != "" && index(ctx, tver) > 0)
                    ok_k = (tkern != "" && index(ctx, tkern) > 0)
                    if (fver != "" && tver != "" && fver != tver && index(ctx, fver) > 0 && !ok_v) next
                    if (fver != "" && tver != "" && fver != tver && fkern != "" && fkern == tkern) {
                        if (!ok_v) next
                    } else {
                        if (!ok_v && !ok_k) next
                    }
                    if (ok_k) score += 20
                    if (ok_v) score += 10
                    ok_t = (tmain != "" && tsub != "" && index(ctx, tmain) > 0 && index(ctx, tsub) > 0)
                    ok_a = (arch != "" && index(ctx, arch) > 0)
                    if (!ok_t && !ok_a) next
                    if (ok_t) score += 15
                    if (ok_a) score += 10
                } else {
                    ok_e = (iver != "" && index(ctx, iver) > 0)
                    ok_b = (ibase != "" && index(ctx, ibase) > 0)
                    if (!ok_e && !ok_b) next
                    score += (ok_e ? 25 : 10)
                    if (arch != "" && index(aname, arch) > 0) score += 15
                    else if (aname ~ /(all|noarch)/) score += 10
                    else if (aname ~ /(x86_64|aarch64_|mips|arm_|riscv64|i386)/) next
                    else score += 5
                }
                if (score > best_score) {
                    best_score = score
                    best = aname "\t" u
                }
            }
            END {
                if (found) exit 0
                if (best != "") { print best; exit 0 }
                exit 1
            }
        ' "${_cache}"
        return $?
    fi
}

# Поиск правил для пакета в /etc/openwrt-upgrader/sources.conf
# Формат строки: <pkg_pattern> | <github|feed|url> | <source> [| <asset_regex>]
lookup_source_rules() {
    _pkg="$1"
    [ -f "${SOURCES_FILE}" ] || return 0
    while IFS='|' read -r _pat _stype _src _regex; do
        _pat="$(printf '%s' "${_pat}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "${_pat}" ] || continue
        case "${_pat}" in \#*) continue ;; esac
        _stype="$(printf '%s' "${_stype}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        _src="$(printf '%s' "${_src}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        _regex="$(printf '%s' "${_regex}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        # shellcheck disable=SC2254
        case "${_pkg}" in
            ${_pat})
                printf '%s|%s|%s\n' "${_stype}" "${_src}" "${_regex}"
                ;;
        esac
    done < "${SOURCES_FILE}"
}

# Скачивание пакета из указанного URL apk-фида во временный каталог
fetch_from_feed_url() {
    _feed_url="$1"
    _pkg_spec="$2"
    _stage_dir="$3"
    _tmp_repo="${TMP_DIR}/upgrader-feed-$$.list"
    printf '%s\n' "${_feed_url}" > "${_tmp_repo}"
    _rc=1
    if apk fetch --repositories-file "${_tmp_repo}" --output "${_stage_dir}" "${_pkg_spec}" >/dev/null 2>&1; then
        _rc=0
    elif [ "${ALLOW_UNTRUSTED_FEEDS}" -eq 1 ] && \
         apk fetch --allow-untrusted --repositories-file "${_tmp_repo}" --output "${_stage_dir}" "${_pkg_spec}" >/dev/null 2>&1; then
        _rc=0
    fi
    rm -f "${_tmp_repo}"
    return "${_rc}"
}

# Автопоиск целевых URL в /etc/apk/repositories.d/*.list с заменой старой версии/ядра на целевую
try_shifted_custom_feeds() {
    _pkg="$1"
    _stage_dir="$2"
    _dest_dir="${3:-${PKG_DIR}}"
    [ -d "${ETC_DIR}/apk/repositories.d" ] || return 1

    for _rfile in "${ETC_DIR}/apk/repositories.d"/*.list; do
        [ -f "${_rfile}" ] || continue
        case "$(basename "${_rfile}")" in
            distfeeds.list) continue ;;
        esac
        while IFS= read -r _line; do
            _url="$(printf '%s' "${_line}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [ -n "${_url}" ] || continue
            case "${_url}" in \#*) continue ;; esac
            # Убираем @tag префикс, если есть
            _url="$(printf '%s' "${_url}" | awk '{ print $NF }')"
            _new_url="${_url}"
            if [ -n "${FROM_VERSION}" ] && [ -n "${EXPECTED_VERSION}" ] && [ "${FROM_VERSION}" != "${EXPECTED_VERSION}" ]; then
                _new_url="$(printf '%s' "${_new_url}" | sed "s|${FROM_VERSION}|${EXPECTED_VERSION}|g")"
            fi
            if [ -n "${FROM_KERNEL}" ] && [ -n "${EXPECTED_KERNEL}" ] && [ "${FROM_KERNEL}" != "${EXPECTED_KERNEL}" ]; then
                _new_url="$(printf '%s' "${_new_url}" | sed "s|${FROM_KERNEL}|${EXPECTED_KERNEL}|g")"
            fi
            [ "${_new_url}" != "${_url}" ] || continue

            log_info "Проверяем сторонний фид под целевую версию: ${_new_url}"
            rm -f "${_stage_dir}"/*.apk 2>/dev/null || true
            if fetch_from_feed_url "${_new_url}" "${_pkg}" "${_stage_dir}"; then
                for _dl in "${_stage_dir}"/*.apk; do
                    [ -f "${_dl}" ] || continue
                    if verify_kernel_apk "${_dl}" "${_pkg}"; then
                        mv "${_dl}" "${_dest_dir}/"
                        RESOLVED_FILE="$(basename "${_dl}")"
                        RESOLVED_SRC="shifted-feed:${_new_url}"
                        return 0
                    fi
                done
            fi
        done < "${_rfile}"
    done
    return 1
}

# Скачивание и строгая проверка пакета, ЗАВИСЯЩЕГО от версии ядра (kmod-*)
resolve_kernel_dependent_pkg() {
    _pkg="$1"
    _inst_ver="$2"
    _dest_dir="${3:-${PKG_DIR}}"
    _stage="${TMP_DIR}/stage-kpkg-$$"
    mkdir -p "${_stage}" "${_dest_dir}"
    RESOLVED_FILE=""
    RESOLVED_SRC=""

    # 1. Локально положенный пользователем .apk в custom-apks (принимаем только если прошёл проверку целевого ядра!)
    for _cand in "${CUSTOM_APK_DIR}/${_pkg}"-[0-9]*.apk "${CUSTOM_APK_DIR}/${_pkg}"_[0-9]*.apk "${CUSTOM_APK_DIR}/${_pkg}.apk"; do
        [ -f "${_cand}" ] || continue
        if verify_kernel_apk "${_cand}" "${_pkg}"; then
            cp "${_cand}" "${_dest_dir}/"
            RESOLVED_FILE="$(basename "${_cand}")"
            RESOLVED_SRC="custom-apks"
            rm -rf "${_stage}"
            return 0
        fi
    done

    # 2. Правила из /etc/openwrt-upgrader/sources.conf (github / feed / url)
    _rules="$(lookup_source_rules "${_pkg}")"
    if [ -n "${_rules}" ]; then
        _rules_file="${_stage}/rules.txt"
        printf '%s\n' "${_rules}" > "${_rules_file}"
        while IFS='|' read -r _stype _src _regex; do
            [ -n "${_stype}" ] || continue
            rm -f "${_stage}"/*.apk 2>/dev/null || true
            case "${_stype}" in
                github)
                    _found="$(github_find_asset "${_src}" "kernel" "${_pkg}" "${_inst_ver}" "${_regex}" || true)"
                    if [ -n "${_found}" ]; then
                        _aname="$(printf '%s' "${_found}" | cut -f1)"
                        _aurl="$(printf '%s' "${_found}" | cut -f2)"
                        log_info "Найден релиз на GitHub (${_src}): ${_aname}"
                        if http_get_file "${_aurl}" "${_stage}/${_aname}" 0 && verify_kernel_apk "${_stage}/${_aname}" "${_pkg}"; then
                            mv "${_stage}/${_aname}" "${_dest_dir}/"
                            RESOLVED_FILE="${_aname}"
                            RESOLVED_SRC="github:${_src}"
                            rm -rf "${_stage}"
                            return 0
                        fi
                    fi
                    ;;
                feed)
                    _furl="$(expand_source_template "${_src}" "${_pkg}" "${_inst_ver}")"
                    log_info "Пробуем целевой apk-фид из sources.conf: ${_furl}"
                    if fetch_from_feed_url "${_furl}" "${_pkg}" "${_stage}"; then
                        for _dl in "${_stage}"/*.apk; do
                            [ -f "${_dl}" ] || continue
                            if verify_kernel_apk "${_dl}" "${_pkg}"; then
                                mv "${_dl}" "${_dest_dir}/"
                                RESOLVED_FILE="$(basename "${_dl}")"
                                RESOLVED_SRC="feed:${_furl}"
                                rm -rf "${_stage}"
                                return 0
                            fi
                        done
                    fi
                    ;;
                url)
                    _durl="$(expand_source_template "${_src}" "${_pkg}" "${_inst_ver}")"
                    _aname="$(basename "${_durl}")"
                    case "${_aname}" in *.apk) ;; *) _aname="${_pkg}-${EXPECTED_VERSION}.apk" ;; esac
                    log_info "Пробуем прямой URL из sources.conf: ${_durl}"
                    if http_get_file "${_durl}" "${_stage}/${_aname}" 0 && verify_kernel_apk "${_stage}/${_aname}" "${_pkg}"; then
                        mv "${_stage}/${_aname}" "${_dest_dir}/"
                        RESOLVED_FILE="${_aname}"
                        RESOLVED_SRC="url:${_durl}"
                        rm -rf "${_stage}"
                        return 0
                    fi
                    ;;
            esac
        done < "${_rules_file}"
    fi

    # 3. Автоматическая подстановка целевой версии/ядра в сторонние фиды /etc/apk/repositories.d/*.list
    if try_shifted_custom_feeds "${_pkg}" "${_stage}" "${_dest_dir}"; then
        rm -rf "${_stage}"
        return 0
    fi

    # 4. Автообнаружение GitHub-репозитория из метаданных установленного пакета (`apk info -w`)
    _gh_repo="$(github_extract_repo_from_webpage "${_pkg}")"
    if [ -n "${_gh_repo}" ]; then
        log_info "Обнаружен GitHub-источник пакета '${_pkg}' из метаданных apk: ${_gh_repo}"
        _found="$(github_find_asset "${_gh_repo}" "kernel" "${_pkg}" "${_inst_ver}" "" || true)"
        if [ -n "${_found}" ]; then
            _aname="$(printf '%s' "${_found}" | cut -f1)"
            _aurl="$(printf '%s' "${_found}" | cut -f2)"
            log_info "Найден подходящий ассет на GitHub (${_gh_repo}): ${_aname}"
            if http_get_file "${_aurl}" "${_stage}/${_aname}" 0 && verify_kernel_apk "${_stage}/${_aname}" "${_pkg}"; then
                mv "${_stage}/${_aname}" "${_dest_dir}/"
                RESOLVED_FILE="${_aname}"
                RESOLVED_SRC="github-auto:${_gh_repo}"
                rm -rf "${_stage}"
                return 0
            fi
        fi
    fi

    # 5. Пересборка ТОЙ ЖЕ версии OpenWrt и ТОГО ЖЕ ядра (например с --force)
    if [ -n "${FROM_VERSION}" ] && [ "${FROM_VERSION}" = "${EXPECTED_VERSION}" ] && \
       [ -n "${FROM_KERNEL}" ] && [ "${FROM_KERNEL}" = "${EXPECTED_KERNEL}" ]; then
        rm -f "${_stage}"/*.apk 2>/dev/null || true
        if apk fetch --output "${_stage}" "${_pkg}" >/dev/null 2>&1 || \
           { [ "${ALLOW_UNTRUSTED_FEEDS}" -eq 1 ] && apk fetch --allow-untrusted --output "${_stage}" "${_pkg}" >/dev/null 2>&1; }; then
            for _dl in "${_stage}"/*.apk; do
                [ -f "${_dl}" ] || continue
                if verify_kernel_apk "${_dl}" "${_pkg}"; then
                    mv "${_dl}" "${_dest_dir}/"
                    RESOLVED_FILE="$(basename "${_dl}")"
                    RESOLVED_SRC="apk-feed(same-version)"
                    rm -rf "${_stage}"
                    return 0
                fi
            done
        fi
    fi

    rm -rf "${_stage}"
    return 1
}

# Скачивание пакета, НЕ зависящего от ядра — строго ТОЙ ЖЕ версии, что установлена на роутере
resolve_kernel_independent_pkg() {
    _pkg="$1"
    _inst_ver="$2"
    _stage="${TMP_DIR}/stage-upkg-$$"
    mkdir -p "${_stage}"
    RESOLVED_FILE=""
    RESOLVED_SRC=""

    _inst_base="$(printf '%s' "${_inst_ver}" | sed 's/-r[0-9][0-9]*$//')"

    # 1. Локальный каталог custom-apks (сначала ищем точное совпадение версии!)
    if [ -n "${_inst_ver}" ]; then
        for _cand in "${CUSTOM_APK_DIR}/${_pkg}-${_inst_ver}"*.apk \
                     "${CUSTOM_APK_DIR}/${_pkg}_${_inst_ver}"*.apk \
                     "${CUSTOM_APK_DIR}/${_pkg}-${_inst_base}"*.apk; do
            [ -f "${_cand}" ] || continue
            if verify_exact_version_apk "${_cand}" "${_pkg}" "${_inst_ver}"; then
                cp "${_cand}" "${PKG_DIR}/"
                RESOLVED_FILE="$(basename "${_cand}")"
                RESOLVED_SRC="custom-apks(exact)"
                rm -rf "${_stage}"
                return 0
            fi
        done
    fi

    # 2. Точное скачивание из настроенных фидов apk: `apk fetch pkg=installed_ver`
    if [ -n "${_inst_ver}" ]; then
        _spec="${_pkg}=${_inst_ver}"
        rm -f "${_stage}"/*.apk 2>/dev/null || true
        if apk fetch --output "${_stage}" "${_spec}" >/dev/null 2>&1 || \
           { [ "${ALLOW_UNTRUSTED_FEEDS}" -eq 1 ] && apk fetch --allow-untrusted --output "${_stage}" "${_spec}" >/dev/null 2>&1; }; then
            for _dl in "${_stage}"/*.apk; do
                [ -f "${_dl}" ] || continue
                if verify_exact_version_apk "${_dl}" "${_pkg}" "${_inst_ver}"; then
                    mv "${_dl}" "${PKG_DIR}/"
                    RESOLVED_FILE="$(basename "${_dl}")"
                    RESOLVED_SRC="apk-feed(exact=${_inst_ver})"
                    rm -rf "${_stage}"
                    return 0
                fi
            done
        fi
    fi

    # 3. Правила из /etc/openwrt-upgrader/sources.conf (github exact_version / url / feed)
    _rules="$(lookup_source_rules "${_pkg}")"
    if [ -n "${_rules}" ]; then
        _rules_file="${_stage}/rules.txt"
        printf '%s\n' "${_rules}" > "${_rules_file}"
        while IFS='|' read -r _stype _src _regex; do
            [ -n "${_stype}" ] || continue
            rm -f "${_stage}"/*.apk 2>/dev/null || true
            case "${_stype}" in
                github)
                    _found="$(github_find_asset "${_src}" "exact_version" "${_pkg}" "${_inst_ver}" "${_regex}" || true)"
                    if [ -n "${_found}" ]; then
                        _aname="$(printf '%s' "${_found}" | cut -f1)"
                        _aurl="$(printf '%s' "${_found}" | cut -f2)"
                        log_info "Найдена установленная версия на GitHub (${_src}): ${_aname}"
                        if http_get_file "${_aurl}" "${_stage}/${_aname}" 0 && verify_exact_version_apk "${_stage}/${_aname}" "${_pkg}" "${_inst_ver}"; then
                            mv "${_stage}/${_aname}" "${PKG_DIR}/"
                            RESOLVED_FILE="${_aname}"
                            RESOLVED_SRC="github:${_src}(exact)"
                            rm -rf "${_stage}"
                            return 0
                        fi
                    fi
                    ;;
                url)
                    _durl="$(expand_source_template "${_src}" "${_pkg}" "${_inst_ver}")"
                    _aname="$(basename "${_durl}")"
                    case "${_aname}" in *.apk) ;; *) _aname="${_pkg}-${_inst_ver}.apk" ;; esac
                    if http_get_file "${_durl}" "${_stage}/${_aname}" 0 && verify_exact_version_apk "${_stage}/${_aname}" "${_pkg}" "${_inst_ver}"; then
                        mv "${_stage}/${_aname}" "${PKG_DIR}/"
                        RESOLVED_FILE="${_aname}"
                        RESOLVED_SRC="url:${_durl}"
                        rm -rf "${_stage}"
                        return 0
                    fi
                    ;;
                feed)
                    _furl="$(expand_source_template "${_src}" "${_pkg}" "${_inst_ver}")"
                    _spec="${_pkg}${_inst_ver:+=${_inst_ver}}"
                    if fetch_from_feed_url "${_furl}" "${_spec}" "${_stage}"; then
                        for _dl in "${_stage}"/*.apk; do
                            [ -f "${_dl}" ] || continue
                            if verify_exact_version_apk "${_dl}" "${_pkg}" "${_inst_ver}"; then
                                mv "${_dl}" "${PKG_DIR}/"
                                RESOLVED_FILE="$(basename "${_dl}")"
                                RESOLVED_SRC="feed:${_furl}(exact)"
                                rm -rf "${_stage}"
                                return 0
                            fi
                        done
                    fi
                    ;;
            esac
        done < "${_rules_file}"
    fi

    # 4. Автообнаружение GitHub-репозитория из `apk info -w` для поиска точной установленной версии
    _gh_repo="$(github_extract_repo_from_webpage "${_pkg}")"
    if [ -n "${_gh_repo}" ] && [ -n "${_inst_ver}" ]; then
        _found="$(github_find_asset "${_gh_repo}" "exact_version" "${_pkg}" "${_inst_ver}" "" || true)"
        if [ -n "${_found}" ]; then
            _aname="$(printf '%s' "${_found}" | cut -f1)"
            _aurl="$(printf '%s' "${_found}" | cut -f2)"
            log_info "Найдена установленная версия в GitHub Releases (${_gh_repo}): ${_aname}"
            if http_get_file "${_aurl}" "${_stage}/${_aname}" 0 && verify_exact_version_apk "${_stage}/${_aname}" "${_pkg}" "${_inst_ver}"; then
                mv "${_stage}/${_aname}" "${PKG_DIR}/"
                RESOLVED_FILE="${_aname}"
                RESOLVED_SRC="github-auto:${_gh_repo}(exact)"
                rm -rf "${_stage}"
                return 0
            fi
        fi
    fi

    # 5. Fallback на актуальную версию из фида ТОЛЬКО если пользователь явно включил --allow-newer-fallback
    if [ "${ALLOW_NEWER_FALLBACK}" -eq 1 ]; then
        rm -f "${_stage}"/*.apk 2>/dev/null || true
        if apk fetch --output "${_stage}" "${_pkg}" >/dev/null 2>&1 || \
           { [ "${ALLOW_UNTRUSTED_FEEDS}" -eq 1 ] && apk fetch --allow-untrusted --output "${_stage}" "${_pkg}" >/dev/null 2>&1; }; then
            for _dl in "${_stage}"/*.apk; do
                [ -f "${_dl}" ] || continue
                mv "${_dl}" "${PKG_DIR}/"
                RESOLVED_FILE="$(basename "${_dl}")"
                RESOLVED_SRC="apk-feed(newer-fallback)"
                log_warn "Точная версия ${_pkg}=${_inst_ver} не найдена — скачана актуальная из фида (--allow-newer-fallback): ${RESOLVED_FILE}"
                rm -rf "${_stage}"
                return 0
            done
        fi
    fi

    rm -rf "${_stage}"
    return 1
}

# Извлечение списка запущенных procd-сервисов из вывода `ubus call service list`
json_running_services() {
    _file="$1"
    if [ ! -f "${_file}" ]; then
        return 0
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            let out = [];
            for (let svc in sort(keys(d))) {
                let insts = d[svc]?.instances;
                if (type(insts) != "object") continue;
                let any_run = false;
                for (let k in keys(insts)) {
                    if (insts[k]?.running == true) {
                        any_run = true;
                        break;
                    }
                }
                if (any_run) push(out, svc);
            }
            for (let s in out) print(s, "\n");
        ' 2>/dev/null
    else
        awk -F'"' '/^(\t|  )"[^"]+": \{/ { svc=$2 } /"running": true/ { if (svc != "") { print svc; svc="" } }' "${_file}" | sort -u
    fi
}

# Извлечение сводки сетевых интерфейсов из `ubus call network.interface dump`
json_net_interfaces() {
    _file="$1"
    if [ ! -f "${_file}" ]; then
        return 0
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            let ifs = d?.interface || [];
            let lines = [];
            for (let i in ifs) {
                let name = i.interface || "unknown";
                let up = i.up ? "up" : "down";
                let proto = i.proto || "none";
                let v4 = (i["ipv4-address"] && i["ipv4-address"][0]) ? i["ipv4-address"][0].address : "-";
                let v6 = (i["ipv6-address"] && i["ipv6-address"][0]) ? i["ipv6-address"][0].address : "-";
                push(lines, sprintf("%s\t%s\t%s\t%s\t%s", name, up, proto, v4, v6));
            }
            for (let l in sort(lines)) print(l, "\n");
        ' 2>/dev/null
    else
        awk '
            /"interface":/ { gsub(/[",]/, "", $2); name=$2; up="down"; proto="none" }
            /"up": true/   { up="up" }
            /"proto":/     { gsub(/[",]/, "", $2); proto=$2; if (name != "") { printf "%s\t%s\t%s\t-\t-\n", name, up, proto; name="" } }
        ' "${_file}" | sort -u
    fi
}

# Извлечение статуса Wi-Fi радиомодулей из `ubus call network.wireless status`
json_wifi_status() {
    _file="$1"
    if [ ! -f "${_file}" ]; then
        return 0
    fi
    if command -v ucode >/dev/null 2>&1; then
        UFILE="${_file}" ucode -e '
            import { readfile } from "fs";
            let d = json(readfile(getenv("UFILE")) || "{}");
            for (let radio in sort(keys(d))) {
                let r = d[radio];
                let up = r?.up ? "up" : "down";
                let dis = r?.disabled ? "disabled" : "enabled";
                let n = (type(r?.interfaces) == "array") ? length(r.interfaces) : 0;
                printf("%s\t%s\t%s\tifaces=%d\n", radio, up, dis, n);
            }
        ' 2>/dev/null
    else
        awk -F'"' '/^[[:space:]]*"radio[0-9]+":/ { r=$2; up="down" } /"up": true/ { if (r != "") { printf "%s\tup\tenabled\tifaces=?\n", r; r="" } }' "${_file}" | sort -u
    fi
}

# ==============================================================================
# Управление /etc/sysupgrade.conf и автозапуском (init.d + uci-defaults)
# ==============================================================================

unregister_sysupgrade_paths() {
    if [ ! -f "${SYSUPGRADE_CONF}" ]; then
        return 0
    fi
    _tmp="${SYSUPGRADE_CONF}.upgrader.tmp"
    awk -v b="${SYSUPGRADE_MARKER_BEGIN}" -v e="${SYSUPGRADE_MARKER_END}" '
        $0 == b { skip=1; next }
        $0 == e { skip=0; next }
        !skip   { print }
    ' "${SYSUPGRADE_CONF}" > "${_tmp}"
    mv "${_tmp}" "${SYSUPGRADE_CONF}"
}

register_sysupgrade_paths() {
    unregister_sysupgrade_paths
    mkdir -p "$(dirname "${SYSUPGRADE_CONF}")"
    {
        printf '%s\n' "${SYSUPGRADE_MARKER_BEGIN}"
        printf '%s\n' "${BASE_DIR}"
        printf '%s\n' "${INIT_SCRIPT}"
        printf '%s\n' "${RC_LINK}"
        printf '%s\n' "${UCI_DEFAULTS_HOOK}"
        [ -f "${ETC_DIR}/apk/repositories.d/customfeeds.list" ] && printf '%s\n' "${ETC_DIR}/apk/repositories.d/customfeeds.list"
        [ -d "${ETC_DIR}/apk/keys" ] && printf '%s\n' "${ETC_DIR}/apk/keys"
        printf '%s\n' "${SYSUPGRADE_MARKER_END}"
    } >> "${SYSUPGRADE_CONF}"
}

install_init_service() {
    mkdir -p "$(dirname "${INIT_SCRIPT}")" "$(dirname "${RC_LINK}")" "$(dirname "${UCI_DEFAULTS_HOOK}")"
    cat > "${INIT_SCRIPT}" <<EOF
#!/bin/sh /etc/rc.common
# Автопродолжение обновления OpenWrt 25.12 после перезагрузки

START=99
STOP=10

UPGRADER_BIN="${SCRIPT_INSTALLED}"
STATE_FILE="${STATE_FILE}"

boot() {
    if [ ! -f "\${STATE_FILE}" ] || [ ! -x "\${UPGRADER_BIN}" ]; then
        return 0
    fi
    # Запускаем в фоне, чтобы не блокировать загрузку procd
    (
        "\${UPGRADER_BIN}" resume >/dev/null 2>&1
    ) &
}

start() {
    boot
}
EOF
    chmod 755 "${INIT_SCRIPT}"
}

enable_auto_resume() {
    install_init_service
    mkdir -p "$(dirname "${RC_LINK}")" "$(dirname "${UCI_DEFAULTS_HOOK}")"
    ln -sf "../init.d/openwrt-upgrader" "${RC_LINK}"

    # Страховочный uci-defaults хук на случай, если симлинк в /etc/rc.d не перенёсся
    cat > "${UCI_DEFAULTS_HOOK}" <<EOF
#!/bin/sh
if [ -x "${INIT_SCRIPT}" ] && [ ! -e "${RC_LINK}" ]; then
    ln -sf "../init.d/openwrt-upgrader" "${RC_LINK}"
fi
exit 0
EOF
    chmod 755 "${UCI_DEFAULTS_HOOK}"
}

disable_auto_resume() {
    rm -f "${RC_LINK}" "${UCI_DEFAULTS_HOOK}"
}

# ==============================================================================
# Сбор снимков состояния (до и после обновления)
# ==============================================================================

capture_system_snapshot() {
    _prefix="$1" # "before" или "after"
    mkdir -p "${SNAP_DIR}"

    # 1. Информация о плате и прошивке
    if command -v ubus >/dev/null 2>&1; then
        ubus call system board > "${SNAP_DIR}/board_${_prefix}.json" 2>/dev/null || true
    fi

    # 2. Пакеты apk
    if command -v apk >/dev/null 2>&1; then
        apk info 2>/dev/null | sort -u > "${SNAP_DIR}/packages_installed_${_prefix}.txt" || true
        apk list --installed --manifest 2>/dev/null | sort -u > "${SNAP_DIR}/packages_manifest_${_prefix}.txt" || true
    fi
    if [ -f "${ETC_DIR}/apk/world" ]; then
        awk '
            NF {
                name = $1
                sub(/[=<>~@].*$/, "", name)
                if (name != "") print name
            }
        ' "${ETC_DIR}/apk/world" | sort -u > "${SNAP_DIR}/packages_world_${_prefix}.txt"
    else
        : > "${SNAP_DIR}/packages_world_${_prefix}.txt"
    fi

    # 3. Пользовательские настройки UCI и контрольные суммы /etc/config/*
    if command -v uci >/dev/null 2>&1; then
        uci show 2>/dev/null | sort > "${SNAP_DIR}/uci_${_prefix}.txt" || true
    fi
    if [ -d "${ETC_DIR}/config" ]; then
        (
            cd "${ETC_DIR}/config" || exit 0
            for _f in *; do
                [ -f "${_f}" ] || continue
                sha256sum "${_f}" 2>/dev/null || true
            done | sort -k2
        ) > "${SNAP_DIR}/config_hashes_${_prefix}.txt"
        ls -1 "${ETC_DIR}/config" 2>/dev/null | sort > "${SNAP_DIR}/config_list_${_prefix}.txt"
    fi

    # 4. Список файлов, сохраняемых sysupgrade
    if command -v sysupgrade >/dev/null 2>&1; then
        sysupgrade -l 2>/dev/null | sort -u > "${SNAP_DIR}/sysupgrade_files_${_prefix}.txt" || true
    fi

    # 5. Включённые и запущенные сервисы
    if [ -d "${ETC_DIR}/rc.d" ]; then
        for _l in "${ETC_DIR}/rc.d"/S*; do
            [ -e "${_l}" ] || continue
            _bn="$(basename "${_l}")"
            printf '%s\n' "${_bn}" | sed 's/^S[0-9][0-9]*//'
        done | sort -u > "${SNAP_DIR}/services_enabled_${_prefix}.txt"
    else
        : > "${SNAP_DIR}/services_enabled_${_prefix}.txt"
    fi

    if command -v ubus >/dev/null 2>&1; then
        ubus call service list > "${SNAP_DIR}/services_raw_${_prefix}.json" 2>/dev/null || true
        json_running_services "${SNAP_DIR}/services_raw_${_prefix}.json" > "${SNAP_DIR}/services_running_${_prefix}.txt"
    fi

    # 6. Сеть, маршруты, Wi-Fi
    if command -v ubus >/dev/null 2>&1; then
        ubus call network.interface dump > "${SNAP_DIR}/network_raw_${_prefix}.json" 2>/dev/null || true
        json_net_interfaces "${SNAP_DIR}/network_raw_${_prefix}.json" > "${SNAP_DIR}/network_${_prefix}.txt"
        ubus call network.wireless status > "${SNAP_DIR}/wireless_raw_${_prefix}.json" 2>/dev/null || true
        json_wifi_status "${SNAP_DIR}/wireless_raw_${_prefix}.json" > "${SNAP_DIR}/wireless_${_prefix}.txt"
    fi
    if command -v ip >/dev/null 2>&1; then
        ip route 2>/dev/null | sort > "${SNAP_DIR}/routes_${_prefix}.txt" || true
    fi

    # 7. Сторонние apk-репозитории и ключи
    if [ -d "${ETC_DIR}/apk/repositories.d" ]; then
        ls -1 "${ETC_DIR}/apk/repositories.d" 2>/dev/null | sort > "${SNAP_DIR}/apk_repos_${_prefix}.txt"
    else
        : > "${SNAP_DIR}/apk_repos_${_prefix}.txt"
    fi
    if [ -d "${ETC_DIR}/apk/keys" ]; then
        ls -1 "${ETC_DIR}/apk/keys" 2>/dev/null | sort > "${SNAP_DIR}/apk_keys_${_prefix}.txt"
    else
        : > "${SNAP_DIR}/apk_keys_${_prefix}.txt"
    fi
}

# ==============================================================================
# СТАДИЯ 1: Pre-flight, бэкап, анализ пакетов, сборка, скачивание .apk, прошивка
# ==============================================================================

preflight_checks() {
    log_step "Этап 0: Предварительные проверки системы"

    if [ -z "${UPGRADER_SKIP_ROOT_CHECK:-}" ] && [ "$(id -u)" -ne 0 ]; then
        die "Скрипт должен запускаться от root."
    fi

    if ! command -v apk >/dev/null 2>&1; then
        die "Пакетный менеджер apk не найден. Скрипт предназначен для OpenWrt 25.12+."
    fi

    if ! command -v sysupgrade >/dev/null 2>&1; then
        die "Утилита sysupgrade не найдена."
    fi

    if [ -f "${ETC_DIR}/openwrt_release" ]; then
        _rel="$(awk -F"'" '/^DISTRIB_RELEASE=/ { print $2 }' "${ETC_DIR}/openwrt_release")"
        log_info "Текущая версия OpenWrt (openwrt_release): ${_rel:-неизвестно}"
        case "${_rel}" in
            25.12*) ;;
            *)
                log_warn "Обнаружена версия '${_rel}', отличная от 25.12.x. Продолжаем с осторожностью."
                ;;
        esac
    fi

    if ! command -v owut >/dev/null 2>&1; then
        if [ "${AUTO_INSTALL_OWUT}" -eq 1 ]; then
            log_warn "Утилита owut не установлена. Устанавливаем через apk -U add owut..."
            apk -U add owut || die "Не удалось установить owut. Установите вручную: apk -U add owut"
        else
            die "Утилита owut не найдена. Установите её: apk -U add owut"
        fi
    fi
    log_ok "owut доступен: $(owut --version 2>/dev/null || printf 'ok')"

    # Проверка свободного места в RAM (/tmp) и Flash (/overlay или /)
    _tmp_free="$(get_free_kb "${TMP_DIR}")"
    _flash_mnt="$(get_flash_mount)"
    _flash_free="$(get_free_kb "${_flash_mnt}")"
    log_info "Свободно в ${TMP_DIR} (RAM): ${_tmp_free:-?} KiB; в ${_flash_mnt} (Flash): ${_flash_free:-?} KiB"

    if [ -n "${_tmp_free}" ] && [ "${_tmp_free}" -lt "${MIN_FREE_TMP_KB}" ]; then
        die "Недостаточно свободной памяти в ${TMP_DIR}: ${_tmp_free} KiB < ${MIN_FREE_TMP_KB} KiB."
    fi
    if [ -n "${_flash_free}" ] && [ "${_flash_free}" -lt "${MIN_FREE_FLASH_KB}" ]; then
        die "Недостаточно свободной флеш-памяти в ${_flash_mnt}: ${_flash_free} KiB < ${MIN_FREE_FLASH_KB} KiB."
    fi

    # Проверка доступности ASU-сервера
    if command -v uclient-fetch >/dev/null 2>&1; then
        if ! uclient-fetch -q --spider -T 10 "https://${TEST_HOST}/" 2>/dev/null; then
            log_warn "Не удалось проверить доступность https://${TEST_HOST}/ через uclient-fetch (owut попробует подключиться сам)."
        else
            log_ok "Сервер сборки https://${TEST_HOST}/ доступен."
        fi
    fi
}

step_backup() {
    log_step "Этап 1: Резервное копирование текущей версии и снятие снимков"

    RUN_ID="$(file_ts)"
    capture_system_snapshot "before"

    FROM_VERSION="$(json_board_field "${SNAP_DIR}/board_before.json" "version")"
    FROM_REVISION="$(json_board_field "${SNAP_DIR}/board_before.json" "revision")"
    FROM_KERNEL="$(json_board_field "${SNAP_DIR}/board_before.json" "kernel")"
    log_info "Исходная система: OpenWrt ${FROM_VERSION:-?} (${FROM_REVISION:-?}), kernel ${FROM_KERNEL:-?}"

    # Временно убираем записи upgrader из sysupgrade.conf, чтобы бэкап не был рекурсивным
    unregister_sysupgrade_paths

    _ver_slug="$(printf '%s' "${FROM_VERSION:-unknown}" | tr '/ ' '__')"
    _tmp_backup="${TMP_DIR}/openwrt-backup-${_ver_slug}-${RUN_ID}.tar.gz"
    log_info "Создаём резервную копию конфигурации: ${_tmp_backup}"

    if ! sysupgrade --create-backup "${_tmp_backup}"; then
        die "Ошибка создания резервной копии sysupgrade --create-backup."
    fi

    # Проверка целостности архива
    if ! tar -tzf "${_tmp_backup}" >/dev/null 2>&1; then
        rm -f "${_tmp_backup}"
        die "Архив бэкапа повреждён (tar -tzf вернул ошибку)."
    fi

    BACKUP_SHA256="$(sha256sum "${_tmp_backup}" | awk '{ print $1 }')"
    _bkp_kb="$(du -k "${_tmp_backup}" | awk '{ print $1 }')"
    log_ok "Бэкап создан и проверен (${_bkp_kb} KiB, sha256: ${BACKUP_SHA256})"

    # Ротация старых бэкапов во флеш-памяти (чтобы не переполнять overlay)
    if [ "${MAX_BACKUPS}" -gt 0 ] && [ -d "${BACKUP_DIR}" ]; then
        _keep=$((MAX_BACKUPS - 1))
        _existing="$(ls -1t "${BACKUP_DIR}"/openwrt-backup-*.tar.gz 2>/dev/null || true)"
        _idx=0
        for _old in ${_existing}; do
            _idx=$((_idx + 1))
            if [ "${_idx}" -gt "${_keep}" ]; then
                log_info "Удаляем старый бэкап для экономии флеш-памяти: ${_old}"
                rm -f "${_old}" "${_old}.sha256"
            fi
        done
    fi

    BACKUP_FILE="${BACKUP_DIR}/$(basename "${_tmp_backup}")"
    mv "${_tmp_backup}" "${BACKUP_FILE}"
    printf '%s  %s\n' "${BACKUP_SHA256}" "$(basename "${BACKUP_FILE}")" > "${BACKUP_FILE}.sha256"

    # Возвращаем пути upgrader в sysupgrade.conf (чтобы --dry-run или сбой не оставили conf без них)
    register_sysupgrade_paths

    log_ok "Бэкап сохранён: ${BACKUP_FILE}"
    log_info "Совет: при желании скопируйте бэкап на ПК командой: scp root@<router-ip>:${BACKUP_FILE} ."
}

# Формирование общих флагов owut (возвращает через глобальные переменные, без bash-массивов)
run_owut_cmd() {
    _subcmd="$1"
    _remove_csv="$2"
    set -- owut "${_subcmd}" --verbose
    [ -n "${TARGET_VERSION}" ]   && set -- "$@" --version-to "${TARGET_VERSION}"
    [ "${FORCE_BUILD}" -eq 1 ]   && set -- "$@" --force
    [ -n "${_remove_csv}" ]      && set -- "$@" --remove "${_remove_csv}"
    [ -n "${ADD_PKGS}" ]         && set -- "$@" --add "${ADD_PKGS}"
    [ -n "${IGNORED_DEFAULTS}" ] && set -- "$@" --ignored-defaults "${IGNORED_DEFAULTS}"
    [ -n "${IGNORED_CHANGES}" ]  && set -- "$@" --ignored-changes "${IGNORED_CHANGES}"
    [ -n "${ROOTFS_SIZE}" ]      && set -- "$@" --rootfs-size "${ROOTFS_SIZE}"
    if [ "${_subcmd}" = "download" ] || [ "${_subcmd}" = "verify" ] || [ "${_subcmd}" = "install" ]; then
        set -- "$@" --image "${IMAGE_PATH}"
    fi
    "$@"
}

step_check_packages_and_plan() {
    log_step "Этап 2: Проверка установленных пакетов через owut check"

    _check_log="${LOG_DIR}/owut-check-initial-${RUN_ID}.log"
    _check_rc=0
    run_owut_cmd "check" "${REMOVE_PKGS}" > "${_check_log}" 2>&1 || _check_rc=$?

    _clean_log="${TMP_DIR}/owut-check-clean-${RUN_ID}.txt"
    strip_ansi < "${_check_log}" > "${_clean_log}"
    cat "${_clean_log}"

    # Парсим исходную (если запущено через `check` без `step_backup`) и целевую версии/ядра
    if [ -z "${FROM_VERSION:-}" ]; then
        FROM_VERSION="$(awk '/^Version-from[[:space:]]+/ { print $2; exit }' "${_clean_log}")"
    fi
    if [ -z "${FROM_KERNEL:-}" ]; then
        FROM_KERNEL="$(awk '/^Version-from[[:space:]]+/ {
            if (match($0, /\(kernel [^)]+\)/)) {
                print substr($0, RSTART + 8, RLENGTH - 9); exit
            }
        }' "${_clean_log}")"
    fi
    EXPECTED_VERSION="$(awk '/^Version-to[[:space:]]+/ { print $2; exit }' "${_clean_log}")"
    EXPECTED_REVISION="$(awk '/^Version-to[[:space:]]+/ { print $3; exit }' "${_clean_log}")"
    EXPECTED_KERNEL="$(awk '/^Version-to[[:space:]]+/ {
        if (match($0, /\(kernel [^)]+\)/)) {
            s = substr($0, RSTART + 8, RLENGTH - 9)
            print s
            exit
        }
    }' "${_clean_log}")"

    log_info "Целевая сборка: OpenWrt ${EXPECTED_VERSION:-?} (${EXPECTED_REVISION:-?}), kernel ${EXPECTED_KERNEL:-?}"

    # Извлекаем пакеты со статусом "missing to-version" (отсутствуют на ASU-сервере)
    _missing_asu_file="${STATE_DIR}/missing_in_asu.list"
    awk '/missing to-version/ { print $1 }' "${_clean_log}" | sort -u > "${_missing_asu_file}"

    # Объединяем с явно отложенными пользователем (--defer-pkg), исключая --remove-pkg
    _defer_plan_file="${STATE_DIR}/defer_plan.list"
    _perm_remove_file="${TMP_DIR}/perm_remove-${RUN_ID}.list"
    normalize_pkg_list "${REMOVE_PKGS}" > "${_perm_remove_file}"

    {
        cat "${_missing_asu_file}"
        normalize_pkg_list "${DEFER_PKGS_EXTRA}"
    } | sort -u | awk '
        FILENAME==ARGV[1] { rem[$0]=1; next }
        !($0 in rem) && NF { print }
    ' "${_perm_remove_file}" - > "${_defer_plan_file}"

    _missing_cnt="$(wc -l < "${_defer_plan_file}" | tr -d ' ')"
    if [ "${_missing_cnt}" -gt 0 ]; then
        log_warn "Обнаружено ${_missing_cnt} пакет(ов), не включённых в официальную сборку ASU:"
        while IFS= read -r _p; do
            log_warn "  - ${_p}"
            case "${_p}" in
                kmod-*)
                    if [ -n "${FROM_KERNEL}" ] && [ -n "${EXPECTED_KERNEL}" ] && [ "${FROM_KERNEL}" != "${EXPECTED_KERNEL}" ]; then
                        log_warn "    ВНИМАНИЕ: ${_p} — модуль ядра! Ядро меняется (${FROM_KERNEL} -> ${EXPECTED_KERNEL})."
                        log_warn "    Старый .apk модуля ядра может оказаться несовместим с новым ядром."
                    fi
                    ;;
            esac
        done < "${_defer_plan_file}"
    else
        log_ok "Все установленные пакеты доступны на сервере сборки ASU."
    fi

    # Формируем общий список --remove для owut (отложенные + постоянно удаляемые)
    OWUT_REMOVE_CSV="$({ cat "${_defer_plan_file}"; cat "${_perm_remove_file}"; } | sort -u | join_csv)"

    # Повторная проверка owut check с исключением отложенных пакетов
    _final_check_rc="${_check_rc}"
    _final_check_log="${_check_log}"
    if [ -n "${OWUT_REMOVE_CSV}" ] && [ "${OWUT_REMOVE_CSV}" != "${REMOVE_PKGS}" ]; then
        log_info "Повторная проверка owut check с параметром --remove '${OWUT_REMOVE_CSV}'..."
        _check2_log="${LOG_DIR}/owut-check-filtered-${RUN_ID}.log"
        _final_check_rc=0
        run_owut_cmd "check" "${OWUT_REMOVE_CSV}" > "${_check2_log}" 2>&1 || _final_check_rc=$?
        strip_ansi < "${_check2_log}" > "${_clean_log}"
        cat "${_clean_log}"
        _final_check_log="${_check2_log}"
    fi

    if grep -qiE 'no changes|up-to-date|nothing to do' "${_clean_log}" && [ "${FORCE_BUILD}" -ne 1 ]; then
        log_ok "Система уже обновлена до актуальной версии (${FROM_VERSION}). Для принудительной пересборки используйте --force."
        rm -f "${_clean_log}" "${_perm_remove_file}"
        release_lock
        exit 0
    fi

    if grep -qi 'downgrades' "${_clean_log}" && [ "${FORCE_BUILD}" -ne 1 ]; then
        rm -f "${_clean_log}" "${_perm_remove_file}"
        die "owut обнаружил понижение версий пакетов (downgrade). Проверьте вывод выше и при уверенности запустите с --force."
    fi

    if [ "${_final_check_rc}" -ne 0 ]; then
        rm -f "${_clean_log}" "${_perm_remove_file}"
        die "owut check завершился с ошибкой (код ${_final_check_rc}). См. лог: ${_final_check_log}"
    fi

    rm -f "${_clean_log}" "${_perm_remove_file}"
    log_ok "Проверка owut успешно пройдена."
}

# Ранняя проверка готовности модулей ядра ДО сборки прошивки (экономит 2-4 мин и сразу отменяет апгрейд!)
step_precheck_kernel_packages() {
    _defer_plan_file="${STATE_DIR}/defer_plan.list"
    [ -s "${_defer_plan_file}" ] || return 0

    DEVICE_ARCH="$(get_device_arch)"
    DEVICE_TARGET="$(get_device_target)"
    [ -n "${FROM_KERNEL_PKG_VER:-}" ] || FROM_KERNEL_PKG_VER="$(get_installed_pkg_version "kernel")"
    TARGET_KERNEL_PKG_VER=""

    _kmods_list="${TMP_DIR}/precheck-kmods-list-$$"
    : > "${_kmods_list}"
    while IFS= read -r _p; do
        [ -n "${_p}" ] || continue
        if is_kernel_dependent_pkg "${_p}"; then
            printf '%s\n' "${_p}" >> "${_kmods_list}"
        fi
    done < "${_defer_plan_file}"

    if [ ! -s "${_kmods_list}" ]; then
        rm -f "${_kmods_list}"
        return 0
    fi

    log_step "Этап 2.5: Предварительная проверка готовности модулей ядра под OpenWrt ${EXPECTED_VERSION:-?} / ядро ${EXPECTED_KERNEL:-?}"
    rm -f "${TMP_DIR}"/gh-releases-*.json 2>/dev/null || true

    _pre_dir="${TMP_DIR}/precheck-kmods-dl-$$"
    mkdir -p "${_pre_dir}"
    _not_ready=""
    _not_ready_cnt=0

    while IFS= read -r _kp; do
        [ -n "${_kp}" ] || continue
        _iv="$(get_installed_pkg_version "${_kp}")"
        log_info "Проверяем наличие сборки модуля ядра '${_kp}' под OpenWrt ${EXPECTED_VERSION:-?} (ядро ${EXPECTED_KERNEL:-?})..."
        if resolve_kernel_dependent_pkg "${_kp}" "${_iv}" "${_pre_dir}"; then
            log_ok "Модуль ядра '${_kp}' готов к обновлению: ${RESOLVED_FILE} (${RESOLVED_SRC})"
        else
            log_err "Модуль ядра '${_kp}' ЕЩЁ НЕ ОБНОВЛЁН под OpenWrt ${EXPECTED_VERSION:-?} / ядро ${EXPECTED_KERNEL:-?}!"
            _not_ready="${_not_ready}${_kp}\n"
            _not_ready_cnt=$((_not_ready_cnt + 1))
        fi
    done < "${_kmods_list}"

    rm -rf "${_pre_dir}" "${_kmods_list}"

    if [ "${_not_ready_cnt}" -gt 0 ]; then
        log_err "============================================================"
        log_err "ОБНОВЛЕНИЕ ОСТАНОВЛЕНО ДО СБОРКИ ПРОШИВКИ!"
        log_err "Не найдены сборки под целевую версию OpenWrt ${EXPECTED_VERSION:-?} (ядро ${EXPECTED_KERNEL:-?}) для ${_not_ready_cnt} модул(я/ей) ядра:"
        printf '%b' "${_not_ready}" | while IFS= read -r _nr; do
            [ -n "${_nr}" ] && log_err "  - ${_nr}"
        done
        log_err "Дождитесь выхода сборки под OpenWrt ${EXPECTED_VERSION:-?}, укажите источник в ${SOURCES_FILE} или положите совместимый .apk в ${CUSTOM_APK_DIR}/."
        log_err "============================================================"
        if [ "${FORCE_MISSING_KMOD}" -ne 1 ]; then
            rm -f "${TMP_DIR}"/gh-releases-*.json 2>/dev/null || true
            die "Апгрейд отменён: пакет(ы), собранные под ядро, не обновлены до целевой версии OpenWrt ${EXPECTED_VERSION:-?}."
        fi
        log_warn "Продолжаем по флагу --force-missing-kmod (на ваш риск)."
    fi
}

step_build_firmware() {
    log_step "Этап 3: Сборка и проверка новой прошивки через owut download"

    # Удаляем устаревшие артефакты прошлых сборок перед новой загрузкой
    rm -f "${IMAGE_PATH}" "${TMP_DIR}/firmware-manifest.json" "${TMP_DIR}/firmware.sha256sums"

    _dl_log="${LOG_DIR}/owut-download-${RUN_ID}.log"
    _dl_rc_file="${TMP_DIR}/owut-dl-rc-${RUN_ID}"
    (
        run_owut_cmd "download" "${OWUT_REMOVE_CSV}" 2>&1
        printf '%s\n' "$?" > "${_dl_rc_file}"
    ) | tee "${_dl_log}"

    _dl_rc="$(cat "${_dl_rc_file}" 2>/dev/null || printf '1')"
    rm -f "${_dl_rc_file}"

    if [ "${_dl_rc}" -ne 0 ] || [ ! -s "${IMAGE_PATH}" ]; then
        die "Сборка или загрузка образа не удалась (код ${_dl_rc}, файл ${IMAGE_PATH}). См. лог ${_dl_log}"
    fi

    log_info "Выполняем верификацию образа (SHA-256 + sysupgrade --test)..."
    if ! run_owut_cmd "verify" ""; then
        die "Верификация образа owut verify не пройдена! Прошивка отменена."
    fi

    _img_kb="$(du -k "${IMAGE_PATH}" | awk '{ print $1 }')"
    log_ok "Образ прошивки собран, скачан и верифицирован: ${IMAGE_PATH} (${_img_kb} KiB)"
}

step_fetch_missing_packages() {
    log_step "Этап 4: Сверка манифеста и скачивание невключённых пакетов в память роутера"

    _manifest_json="${TMP_DIR}/firmware-manifest.json"
    _manifest_pkgs="${STATE_DIR}/manifest_packages.list"
    _deferred_list="${STATE_DIR}/deferred_packages.list"
    _deferred_deps="${STATE_DIR}/deferred_with_deps.list"
    _deferred_resolved="${STATE_DIR}/deferred_resolved.tsv"
    _missing_dl="${STATE_DIR}/deferred_missing_download.list"
    _missing_reasons="${STATE_DIR}/deferred_missing_reasons.txt"
    _perm_remove_file="${TMP_DIR}/perm_remove2-${RUN_ID}.list"

    normalize_pkg_list "${REMOVE_PKGS}" > "${_perm_remove_file}"
    : > "${_manifest_pkgs}"
    : > "${_deferred_list}"
    : > "${_deferred_deps}"
    : > "${_deferred_resolved}"
    : > "${_missing_dl}"
    : > "${_missing_reasons}"

    # Определяем платформу, архитектуру и точный vermagic целевого ядра
    DEVICE_ARCH="$(get_device_arch)"
    DEVICE_TARGET="$(get_device_target)"
    [ -n "${FROM_KERNEL_PKG_VER:-}" ] || FROM_KERNEL_PKG_VER="$(get_installed_pkg_version "kernel")"
    TARGET_KERNEL_PKG_VER=""

    if [ -f "${_manifest_json}" ]; then
        json_manifest_packages "${_manifest_json}" > "${_manifest_pkgs}" || true
        TARGET_KERNEL_PKG_VER="$(json_manifest_pkg_version "${_manifest_json}" "kernel")"
        cp "${_manifest_json}" "${SNAP_DIR}/firmware-manifest-${RUN_ID}.json" 2>/dev/null || true
    fi

    _mf_cnt="$(wc -l < "${_manifest_pkgs}" | tr -d ' ')"
    log_info "Платформа: target=${DEVICE_TARGET:-?}, arch=${DEVICE_ARCH:-?}, target_kernel_pkg=${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL:-?}}"
    log_info "Пакетов в манифесте новой прошивки: ${_mf_cnt}"

    # Определяем полный список пакетов, которых НЕТ в новой сборке:
    # 1) все пакеты из defer_plan.list (missing to-version + --defer-pkg)
    # 2) если манифест доступен — также проверяем top-level пакеты из /etc/apk/world
    if [ "${_mf_cnt}" -gt 0 ]; then
        {
            cat "${STATE_DIR}/defer_plan.list" 2>/dev/null || true
            cat "${SNAP_DIR}/packages_world_before.txt" 2>/dev/null || true
        } | sort -u | awk '
            FILENAME == ARGV[1] { mf[$0]=1; next }
            FILENAME == ARGV[2] { rem[$0]=1; next }
            NF && !($0 in mf) && !($0 in rem) { print }
        ' "${_manifest_pkgs}" "${_perm_remove_file}" - > "${_deferred_list}"
    else
        log_warn "Манифест ${_manifest_json} не содержит списка пакетов — используем план из owut check."
        cp "${STATE_DIR}/defer_plan.list" "${_deferred_list}"
    fi

    rm -f "${_perm_remove_file}"

    # Очищаем прошлый каталог скачанных пакетов (кэш GitHub API оставляем из этапа 2.5, чтобы не бить лимит дважды)
    rm -f "${PKG_DIR}"/*.apk 2>/dev/null || true

    _def_cnt="$(wc -l < "${_deferred_list}" | tr -d ' ')"
    if [ "${_def_cnt}" -eq 0 ]; then
        log_ok "Все пользовательские пакеты уже включены в собранный образ. Скачивать отдельные .apk не требуется."
        rm -f "${TMP_DIR}"/gh-releases-*.json 2>/dev/null || true
        return 0
    fi

    log_info "Необходимо подготовить ${_def_cnt} пакет(ов) (не вошедших в образ):"
    while IFS= read -r _p; do
        _iv="$(get_installed_pkg_version "${_p}")"
        if is_kernel_dependent_pkg "${_p}"; then
            log_info "  * ${_p} (установлен: ${_iv:-?}) [KERNEL-DEP -> ищем сборку под ядро ${EXPECTED_KERNEL:-?} / OpenWrt ${EXPECTED_VERSION:-?}]"
        else
            log_info "  * ${_p} (установлен: ${_iv:-?}) [EXACT-VER -> скачиваем ту же версию ${_iv:-?}]"
        fi
    done < "${_deferred_list}"

    # Дополнительно вычисляем зависимости этих пакетов, которых также нет в манифесте
    {
        cat "${_deferred_list}"
        while IFS= read -r _p; do
            apk info -R "${_p}" 2>/dev/null | awk '
                NR == 1 && /depends on:/ { next }
                /^[[:space:]]*$/ { next }
                {
                    dep = $1
                    # Пропускаем виртуальные so:/cmd:/pc: зависимости и сам пакет kernel
                    if (dep ~ /^(so|cmd|pc):/) next
                    sub(/[=<>~@].*$/, "", dep)
                    if (dep == "" || dep == "kernel") next
                    print dep
                }
            '
        done < "${_deferred_list}"
    } | sort -u | awk '
        FILENAME==ARGV[1] { mf[$0]=1; next }
        NF && !($0 in mf) { print }
    ' "${_manifest_pkgs}" - > "${_deferred_deps}"

    # Обновляем индексы apk (чтобы apk fetch видел актуальные фиды, в т.ч. customfeeds)
    log_info "Обновляем индексы репозиториев apk..."
    if ! apk update >/dev/null 2>&1; then
        log_warn "apk update завершился с предупреждениями (возможно, неподписанный сторонний фид)."
    fi

    _fetched_cnt=0
    _failed_kernel_cnt=0
    _failed_exact_cnt=0

    while IFS= read -r _pkg; do
        [ -n "${_pkg}" ] || continue

        # Проверяем свободное место во флеш перед скачиванием каждого пакета
        _flash_mnt="$(get_flash_mount)"
        _flash_free="$(get_free_kb "${_flash_mnt}")"
        if [ -n "${_flash_free}" ] && [ "${_flash_free}" -lt "${MIN_FREE_FLASH_KB}" ]; then
            die "Закончилось место во флеш-памяти (${_flash_mnt}: ${_flash_free} KiB < ${MIN_FREE_FLASH_KB} KiB) при скачивании пакета '${_pkg}'."
        fi

        _inst_ver="$(get_installed_pkg_version "${_pkg}")"

        if is_kernel_dependent_pkg "${_pkg}"; then
            log_info "[KERNEL-DEP] Проверяем и скачиваем '${_pkg}' под OpenWrt ${EXPECTED_VERSION:-?} / kernel=${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL:-?}}..."
            if resolve_kernel_dependent_pkg "${_pkg}" "${_inst_ver}" "${PKG_DIR}"; then
                log_ok "[KERNEL-DEP] Подготовлен '${_pkg}': ${RESOLVED_FILE} (источник: ${RESOLVED_SRC})"
                printf '%s\tkernel\t%s\t%s\t%s\n' "${_pkg}" "${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL}}" "${RESOLVED_SRC}" "${RESOLVED_FILE}" >> "${_deferred_resolved}"
                _fetched_cnt=$((_fetched_cnt + 1))
            else
                log_err "[KERNEL-DEP] НЕ найдена совместимая сборка '${_pkg}' под целевое ядро ${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL:-?}} / OpenWrt ${EXPECTED_VERSION:-?}!"
                printf '%s\n' "${_pkg}" >> "${_missing_dl}"
                printf '%s\t[KERNEL-DEP] нет совместимой сборки под OpenWrt %s / kernel=%s (добавьте источник в %s или .apk в %s)\n' \
                    "${_pkg}" "${EXPECTED_VERSION:-?}" "${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL:-?}}" "${SOURCES_FILE}" "${CUSTOM_APK_DIR}" >> "${_missing_reasons}"
                _failed_kernel_cnt=$((_failed_kernel_cnt + 1))
            fi
        else
            log_info "[EXACT-VER] Скачиваем установленную версию '${_pkg}' (${_inst_ver:-любая})..."
            if resolve_kernel_independent_pkg "${_pkg}" "${_inst_ver}"; then
                log_ok "[EXACT-VER] Подготовлен '${_pkg}': ${RESOLVED_FILE} (источник: ${RESOLVED_SRC})"
                printf '%s\texact\t%s\t%s\t%s\n' "${_pkg}" "${_inst_ver}" "${RESOLVED_SRC}" "${RESOLVED_FILE}" >> "${_deferred_resolved}"
                _fetched_cnt=$((_fetched_cnt + 1))
            else
                log_err "[EXACT-VER] НЕ удалось скачать установленную версию '${_pkg}=${_inst_ver}'!"
                printf '%s\n' "${_pkg}" >> "${_missing_dl}"
                printf '%s\t[EXACT-VER] не найдена точная версия %s (положите .apk в %s, укажите источник в %s или используйте --allow-newer-fallback)\n' \
                    "${_pkg}" "${_inst_ver:-?}" "${CUSTOM_APK_DIR}" "${SOURCES_FILE}" >> "${_missing_reasons}"
                _failed_exact_cnt=$((_failed_exact_cnt + 1))
            fi
        fi
    done < "${_deferred_deps}"

    rm -f "${TMP_DIR}"/gh-releases-*.json 2>/dev/null || true

    _failed_cnt=$((_failed_kernel_cnt + _failed_exact_cnt))
    _total_apk_kb="$(du -sk "${PKG_DIR}" 2>/dev/null | awk '{ print $1 }')"
    _flash_mnt="$(get_flash_mount)"
    _flash_free="$(get_free_kb "${_flash_mnt}")"
    log_info "Подготовлено пакетов: ${_fetched_cnt}, ошибок kmod: ${_failed_kernel_cnt}, ошибок userspace: ${_failed_exact_cnt}. Занято в ${PKG_DIR}: ${_total_apk_kb:-0} KiB (свободно: ${_flash_free:-?} KiB)."

    if [ "${_failed_cnt}" -gt 0 ]; then
        log_warn "Проблемные пакеты:"
        while IFS= read -r _mr; do
            log_warn "  - ${_mr}"
        done < "${_missing_reasons}"

        # ЖЁСТКИЙ СТОП при несовместимом/необновлённом модуле ядра (не обходится флагом --allow-missing-download!)
        if [ "${_failed_kernel_cnt}" -gt 0 ] && [ "${FORCE_MISSING_KMOD}" -ne 1 ]; then
            rm -f "${IMAGE_PATH}"
            die "Апгрейд ОСТАНОВЛЕН ДО ПРОШИВКИ: ${_failed_kernel_cnt} модул(ь/ей) ядра несовместимы или не обновлены под OpenWrt ${EXPECTED_VERSION:-?} (${TARGET_KERNEL_PKG_VER:-${EXPECTED_KERNEL:-?}}). Образ ${IMAGE_PATH} удалён."
        fi

        if [ "${_failed_exact_cnt}" -gt 0 ] && [ "${ALLOW_MISSING_DOWNLOAD}" -ne 1 ]; then
            die "Остановлено ДО прошивки: не удалось скачать установленные версии userspace-пакетов (используйте --allow-missing-download или --allow-newer-fallback)."
        fi
    fi
}

step_flash_firmware() {
    log_step "Этап 5: Подготовка переноса состояния и прошивка образа"

    if [ "${DRY_RUN}" -eq 1 ]; then
        log_ok "Режим --dry-run завершён! Прошивка НЕ запускалась."
        log_info "  Бэкап:         ${BACKUP_FILE}"
        log_info "  Образ:         ${IMAGE_PATH}"
        log_info "  Пакеты (.apk): ${PKG_DIR}"
        log_info "  Снимки:        ${SNAP_DIR}"
        return 0
    fi

    # Подтверждение перед прошивкой (если не --yes)
    if [ "${AUTO_YES}" -ne 1 ]; then
        printf '\nГотово к прошивке OpenWrt %s -> %s.\n' "${FROM_VERSION:-?}" "${EXPECTED_VERSION:-?}"
        printf 'Роутер будет перезагружен (возможно 2 раза: после прошивки и после установки доп. пакетов).\n'
        printf 'Продолжить прошивку? [y/N]: '
        read -r _ans
        case "${_ans}" in
            y|Y|yes|YES) ;;
            *)
                log_warn "Прошивка отменена пользователем. Бэкап и образ сохранены."
                return 0
                ;;
        esac
    fi

    # Гарантируем, что сам скрипт скопирован в постоянную папку BASE_DIR
    if [ ! -f "${SCRIPT_INSTALLED}" ] || [ "$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")" != "${SCRIPT_INSTALLED}" ]; then
        cp "$0" "${SCRIPT_INSTALLED}" 2>/dev/null || true
        chmod 755 "${SCRIPT_INSTALLED}" 2>/dev/null || true
    fi

    # Настраиваем автопродолжение после перезагрузки и сохранение в sysupgrade
    enable_auto_resume
    register_sysupgrade_paths

    # Проверяем, что sysupgrade действительно сохранит наш каталог
    if ! sysupgrade -l 2>/dev/null | grep -q "${BASE_DIR}"; then
        die "Критическая ошибка: ${BASE_DIR} не попал в список сохранения sysupgrade -l!"
    fi
    log_ok "Пути автопродолжения и пакеты зарегистрированы в ${SYSUPGRADE_CONF} и проверены через sysupgrade -l."

    # Сохраняем состояние для Стадии 2
    STAGE="POST_FLASH_INSTALL"
    STAGE_ATTEMPTS=0
    save_state

    log_warn "Запускаем прошивку образа ${IMAGE_PATH} через owut install..."
    log_warn "SSH-соединение сейчас оборвётся. После перезагрузок проверьте отчёт: openwrt-upgrader report"
    sync 2>/dev/null || true

    if ! run_owut_cmd "install" ""; then
        STAGE="FLASH_FAILED"
        save_state
        disable_auto_resume
        die "owut install завершился с ошибкой! Автопродолжение отключено."
    fi
}

# ==============================================================================
# СТАДИЯ 2: Установка заранее подготовленных пакетов и вторая перезагрузка
# ==============================================================================

wait_for_boot_ready() {
    _delay="$1"
    if [ "${_delay}" -gt 0 ]; then
        log_info "Ожидаем стабилизацию загрузки системы (${_delay} сек)..."
        sleep "${_delay}"
    fi
    _i=0
    while [ "${_i}" -lt 30 ]; do
        if command -v ubus >/dev/null 2>&1 && ubus list >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
        _i=$((_i + 1))
    done
    log_warn "ubus не ответил за отведённое время, продолжаем..."
}

wait_for_wan() {
    _timeout="$1"
    _elapsed=0
    log_info "Проверяем доступность сети/DNS (таймаут ${_timeout} сек)..."
    while [ "${_elapsed}" -lt "${_timeout}" ]; do
        if ping -c 1 -W 2 "${TEST_PING_IP}" >/dev/null 2>&1; then
            log_ok "Внешняя сеть доступна (${TEST_PING_IP})."
            return 0
        fi
        sleep 3
        _elapsed=$((_elapsed + 3))
    done
    log_warn "Внешняя сеть не поднялась за ${_timeout} сек."
    return 1
}

stage_post_flash_install() {
    log_step "Стадия 2 (после прошивки): Установка заранее подготовленных пакетов"

    STAGE_ATTEMPTS=$((STAGE_ATTEMPTS + 1))
    if [ "${STAGE_ATTEMPTS}" -gt "${MAX_STAGE_ATTEMPTS}" ]; then
        log_err "Превышен лимит попыток (${MAX_STAGE_ATTEMPTS}) на стадии POST_FLASH_INSTALL. Останавливаем автозапуск во избежание boot-loop."
        STAGE="FAILED_BOOT_LOOP_GUARD"
        save_state
        disable_auto_resume
        return 1
    fi
    save_state

    wait_for_boot_ready "${BOOT_SETTLE_DELAY}"

    _cur_board="${TMP_DIR}/board_post_flash.json"
    ubus call system board > "${_cur_board}" 2>/dev/null || true
    _cur_ver="$(json_board_field "${_cur_board}" "version")"
    _cur_rev="$(json_board_field "${_cur_board}" "revision")"
    _cur_kern="$(json_board_field "${_cur_board}" "kernel")"
    rm -f "${_cur_board}"

    log_info "Загружена система: OpenWrt ${_cur_ver:-?} (${_cur_rev:-?}), kernel ${_cur_kern:-?}"

    _install_report="${STATE_DIR}/pkg_install_report.txt"
    : > "${_install_report}"
    INSTALLED_EXTRA_COUNT=0
    FAILED_EXTRA_COUNT=0

    # Собираем список локальных .apk файлов в PKG_DIR
    _has_apks=0
    for _f in "${PKG_DIR}"/*.apk; do
        if [ -f "${_f}" ]; then
            _has_apks=1
            break
        fi
    done

    if [ "${_has_apks}" -eq 1 ]; then
        log_info "Найдены подготовленные .apk пакеты в ${PKG_DIR}. Пробуем автономную пакетную установку (--no-network)..."
        _apk_log="${LOG_DIR}/apk-install-${RUN_ID}.log"

        if apk add --no-network --allow-untrusted "${PKG_DIR}"/*.apk > "${_apk_log}" 2>&1; then
            log_ok "Все подготовленные .apk пакеты успешно установлены автономно!"
            for _f in "${PKG_DIR}"/*.apk; do
                [ -f "${_f}" ] || continue
                printf 'OK (offline): %s\n' "$(basename "${_f}")" >> "${_install_report}"
                INSTALLED_EXTRA_COUNT=$((INSTALLED_EXTRA_COUNT + 1))
            done
        else
            log_warn "Автономная пакетная установка не удалась (возможно, нужны зависимости из официальных репозиториев). Пробуем с сетью..."
            cat "${_apk_log}" >> "${LOG_FILE}" 2>/dev/null || true

            _wan_ok=0
            if wait_for_wan "${WAN_WAIT_TIMEOUT}"; then
                _wan_ok=1
                apk update >> "${_apk_log}" 2>&1 || true
            fi

            if [ "${_wan_ok}" -eq 1 ] && apk add --allow-untrusted "${PKG_DIR}"/*.apk >> "${_apk_log}" 2>&1; then
                log_ok "Все подготовленные .apk пакеты успешно установлены с подтягиванием зависимостей!"
                for _f in "${PKG_DIR}"/*.apk; do
                    [ -f "${_f}" ] || continue
                    printf 'OK (online): %s\n' "$(basename "${_f}")" >> "${_install_report}"
                    INSTALLED_EXTRA_COUNT=$((INSTALLED_EXTRA_COUNT + 1))
                done
            else
                log_warn "Пакетная установка не удалась — переходим к поштучной установке .apk..."
                for _f in "${PKG_DIR}"/*.apk; do
                    [ -f "${_f}" ] || continue
                    _bn="$(basename "${_f}")"
                    if apk add --no-network --allow-untrusted "${_f}" >> "${_apk_log}" 2>&1; then
                        log_ok "Установлен (offline): ${_bn}"
                        printf 'OK (offline): %s\n' "${_bn}" >> "${_install_report}"
                        INSTALLED_EXTRA_COUNT=$((INSTALLED_EXTRA_COUNT + 1))
                    elif [ "${_wan_ok}" -eq 1 ] && apk add --allow-untrusted "${_f}" >> "${_apk_log}" 2>&1; then
                        log_ok "Установлен (online): ${_bn}"
                        printf 'OK (online): %s\n' "${_bn}" >> "${_install_report}"
                        INSTALLED_EXTRA_COUNT=$((INSTALLED_EXTRA_COUNT + 1))
                    else
                        log_err "Ошибка установки пакета: ${_bn}"
                        printf 'FAIL: %s\n' "${_bn}" >> "${_install_report}"
                        FAILED_EXTRA_COUNT=$((FAILED_EXTRA_COUNT + 1))
                    fi
                done
            fi
        fi
    else
        log_info "Локальных .apk файлов в ${PKG_DIR} нет."
    fi

    # Попытка доустановить пакеты из списка deferred_missing_download.list (если был --allow-missing-download)
    if [ -s "${STATE_DIR}/deferred_missing_download.list" ]; then
        if wait_for_wan "${WAN_WAIT_TIMEOUT}"; then
            apk update >/dev/null 2>&1 || true
            while IFS= read -r _mpkg; do
                [ -n "${_mpkg}" ] || continue
                if apk info -e "${_mpkg}" >/dev/null 2>&1; then
                    continue
                fi
                if apk add "${_mpkg}" >/dev/null 2>&1; then
                    log_ok "Доустановлен из фида: ${_mpkg}"
                    printf 'OK (feed): %s\n' "${_mpkg}" >> "${_install_report}"
                    INSTALLED_EXTRA_COUNT=$((INSTALLED_EXTRA_COUNT + 1))
                else
                    log_err "Не удалось доустановить из фида: ${_mpkg}"
                    printf 'FAIL (feed): %s\n' "${_mpkg}" >> "${_install_report}"
                    FAILED_EXTRA_COUNT=$((FAILED_EXTRA_COUNT + 1))
                fi
            done < "${STATE_DIR}/deferred_missing_download.list"
        fi
    fi

    # Восстанавливаем автозапуск сервисов, которые были включены до обновления
    if [ -f "${SNAP_DIR}/services_enabled_before.txt" ]; then
        _cur_enabled=""
        if [ -d "${ETC_DIR}/rc.d" ]; then
            _cur_enabled="$(
                for _l in "${ETC_DIR}/rc.d"/S*; do
                    [ -e "${_l}" ] || continue
                    basename "${_l}" | sed 's/^S[0-9][0-9]*//'
                done
            )"
        fi
        while IFS= read -r _svc; do
            [ -n "${_svc}" ] || continue
            [ "${_svc}" = "openwrt-upgrader" ] && continue
            if [ -x "${ETC_DIR}/init.d/${_svc}" ]; then
                if ! printf '%s\n' "${_cur_enabled}" | grep -qx "${_svc}"; then
                    log_info "Включаем автозапуск сервиса '${_svc}' (был включён до обновления)..."
                    "${ETC_DIR}/init.d/${_svc}" enable >/dev/null 2>&1 || true
                fi
            fi
        done < "${SNAP_DIR}/services_enabled_before.txt"
    fi

    # Переход к Стадии 3
    STAGE="POST_INSTALL_AUDIT"
    STAGE_ATTEMPTS=0
    save_state

    if [ "${INSTALLED_EXTRA_COUNT}" -gt 0 ] || [ "${ALWAYS_SECOND_REBOOT}" -eq 1 ]; then
        log_step "Этап 7: Перезагрузка после установки пакетов (установлено: ${INSTALLED_EXTRA_COUNT}, ошибок: ${FAILED_EXTRA_COUNT})"
        sync 2>/dev/null || true
        if [ -z "${UPGRADER_DRY_REBOOT:-}" ]; then
            reboot
            sleep 10
        else
            log_info "[DRY_REBOOT] Перезагрузка пропущена (тестовый режим)."
        fi
    else
        log_info "Дополнительные пакеты не устанавливались — переходим сразу к финальному аудиту."
        stage_post_install_audit
    fi
}

# ==============================================================================
# СТАДИЯ 3: Финальный аудит работоспособности и переноса настроек
# ==============================================================================

_audit_pass=0
_audit_warn=0
_audit_fail=0
_audit_out=""

audit_line() {
    printf '%s\n' "$*" >> "${_audit_out}"
}

audit_pass() {
    _audit_pass=$((_audit_pass + 1))
    audit_line "[PASS] $*"
}

audit_warn() {
    _audit_warn=$((_audit_warn + 1))
    audit_line "[WARN] $*"
}

audit_fail() {
    _audit_fail=$((_audit_fail + 1))
    audit_line "[FAIL] $*"
}

run_full_audit() {
    _audit_pass=0
    _audit_warn=0
    _audit_fail=0

    _ts="$(file_ts)"
    _audit_out="${LOG_DIR}/audit-report-${_ts}.txt"
    : > "${_audit_out}"

    capture_system_snapshot "after"

    _after_ver="$(json_board_field "${SNAP_DIR}/board_after.json" "version")"
    _after_rev="$(json_board_field "${SNAP_DIR}/board_after.json" "revision")"
    _after_kern="$(json_board_field "${SNAP_DIR}/board_after.json" "kernel")"
    _after_model="$(json_board_field "${SNAP_DIR}/board_after.json" "model")"

    audit_line "========================================================================"
    audit_line " ОТЧЁТ АУДИТА ОБНОВЛЕНИЯ OPENWRT 25.12"
    audit_line "========================================================================"
    audit_line "Дата аудита:   $(now_ts)"
    audit_line "Устройство:    ${_after_model:-неизвестно}"
    audit_line "Было:          OpenWrt ${FROM_VERSION:-?} (${FROM_REVISION:-?}), kernel ${FROM_KERNEL:-?}"
    audit_line "Стало:         OpenWrt ${_after_ver:-?} (${_after_rev:-?}), kernel ${_after_kern:-?}"
    audit_line "Ожидалось:     OpenWrt ${EXPECTED_VERSION:-?} (${EXPECTED_REVISION:-?}), kernel ${EXPECTED_KERNEL:-?}"
    audit_line "Бэкап:         ${BACKUP_FILE:-не найден}"
    audit_line ""

    # --------------------------------------------------------------------------
    # 1. Проверка версии прошивки и ядра
    # --------------------------------------------------------------------------
    audit_line "--- 1. ВЕРСИЯ СИСТЕМЫ И ЯДРА ---"
    if [ -n "${EXPECTED_VERSION}" ]; then
        if [ "${_after_ver}" = "${EXPECTED_VERSION}" ]; then
            audit_pass "Версия OpenWrt соответствует целевой: ${_after_ver}"
        else
            audit_fail "Версия OpenWrt (${_after_ver}) не совпадает с целевой (${EXPECTED_VERSION})"
        fi
    elif [ -n "${_after_ver}" ]; then
        audit_pass "Текущая версия OpenWrt: ${_after_ver} (${_after_rev})"
    else
        audit_warn "Не удалось определить версию OpenWrt через ubus."
    fi

    if [ -n "${FROM_REVISION}" ] && [ -n "${_after_rev}" ] && [ "${FROM_REVISION}" != "${_after_rev}" ]; then
        audit_pass "Ревизия прошивки обновлена: ${FROM_REVISION} -> ${_after_rev}"
    elif [ -n "${_after_rev}" ]; then
        audit_warn "Ревизия прошивки не изменилась (${_after_rev})."
    fi

    # --------------------------------------------------------------------------
    # 2. Проверка пакетов и установки отложенных .apk
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "--- 2. АУДИТ ПАКЕТОВ (APK) ---"
    if [ -f "${STATE_DIR}/deferred_packages.list" ] && [ -s "${STATE_DIR}/deferred_packages.list" ]; then
        _def_ok=0
        _def_miss=0
        while IFS= read -r _p; do
            [ -n "${_p}" ] || continue
            _r_line="$(awk -F'\t' -v p="${_p}" '$1 == p { print; exit }' "${STATE_DIR}/deferred_resolved.tsv" 2>/dev/null || true)"
            _r_kind="$(printf '%s' "${_r_line}" | cut -f2)"
            _r_want="$(printf '%s' "${_r_line}" | cut -f3)"
            _r_src="$(printf '%s' "${_r_line}" | cut -f4)"
            _after_pver="$(awk -v p="${_p}" '$1 == p { print $2; exit }' "${SNAP_DIR}/packages_manifest_after.txt" 2>/dev/null || true)"
            if apk info -e "${_p}" >/dev/null 2>&1; then
                if [ "${_r_kind}" = "exact" ] && [ -n "${_r_want}" ] && [ -n "${_after_pver}" ] && [ "${_after_pver}" != "${_r_want}" ]; then
                    audit_warn "Отложенный пакет установлен, но версия изменилась: ${_p} (было ${_r_want}, стало ${_after_pver}; источник: ${_r_src:-?})"
                elif [ "${_r_kind}" = "kernel" ]; then
                    audit_pass "Модуль ядра установлен под новое ядро: ${_p} (${_after_pver:-ok}; источник: ${_r_src:-?})"
                else
                    audit_pass "Отложенный пакет установлен в исходной версии: ${_p} (${_after_pver:-${_r_want:-ok}}; источник: ${_r_src:-?})"
                fi
                _def_ok=$((_def_ok + 1))
            else
                audit_fail "Отложенный пакет НЕ установлен: ${_p} (тип: ${_r_kind:-?})"
                _def_miss=$((_def_miss + 1))
            fi
        done < "${STATE_DIR}/deferred_packages.list"
        audit_line "  Итого по отложенным пакетам: установлено ${_def_ok}, отсутствует ${_def_miss}."
    else
        audit_pass "Отложенных (невключённых в образ) пакетов не было."
    fi

    # Сравнение top-level пакетов (/etc/apk/world до vs apk info после)
    if [ -f "${SNAP_DIR}/packages_world_before.txt" ] && [ -f "${SNAP_DIR}/packages_installed_after.txt" ]; then
        _lost_world="$(awk '
            FILENAME==ARGV[1] { after[$0]=1; next }
            NF && !($0 in after) { print }
        ' "${SNAP_DIR}/packages_installed_after.txt" "${SNAP_DIR}/packages_world_before.txt")"

        if [ -z "${_lost_world}" ]; then
            audit_pass "Все пакеты из прежнего /etc/apk/world присутствуют в системе."
        else
            _lw_cnt="$(printf '%s\n' "${_lost_world}" | wc -l | tr -d ' ')"
            audit_warn "Отсутствуют ${_lw_cnt} пакет(ов) из прежнего /etc/apk/world (часть могла быть переименована/заменена):"
            printf '%s\n' "${_lost_world}" | while IFS= read -r _lp; do
                audit_line "    - ${_lp}"
            done
        fi
    fi

    if [ -f "${STATE_DIR}/pkg_install_report.txt" ] && [ -s "${STATE_DIR}/pkg_install_report.txt" ]; then
        audit_line "  Протокол установки локальных .apk:"
        while IFS= read -r _rl; do
            audit_line "    ${_rl}"
        done < "${STATE_DIR}/pkg_install_report.txt"
    fi

    # --------------------------------------------------------------------------
    # 3. Аудит переноса пользовательских настроек (UCI, /etc/config, .apk-new)
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "--- 3. АУДИТ ПЕРЕНОСА ПОЛЬЗОВАТЕЛЬСКИХ НАСТРОЕК ---"

    # 3.1 Наличие всех файлов /etc/config/*
    if [ -f "${SNAP_DIR}/config_list_before.txt" ] && [ -f "${SNAP_DIR}/config_list_after.txt" ]; then
        _missing_cfgs="$(awk '
            FILENAME==ARGV[1] { after[$0]=1; next }
            NF && !($0 in after) { print }
        ' "${SNAP_DIR}/config_list_after.txt" "${SNAP_DIR}/config_list_before.txt")"
        if [ -z "${_missing_cfgs}" ]; then
            audit_pass "Все файлы в ${ETC_DIR}/config/ успешно перенесены."
        else
            audit_fail "Отсутствуют файлы конфигурации в ${ETC_DIR}/config/:"
            printf '%s\n' "${_missing_cfgs}" | while IFS= read -r _mc; do
                audit_line "    - ${ETC_DIR}/config/${_mc}"
            done
        fi
    fi

    # 3.2 Синтаксическая валидация каждого файла UCI
    _uci_bad=0
    if command -v uci >/dev/null 2>&1 && [ -d "${ETC_DIR}/config" ]; then
        for _cf in "${ETC_DIR}/config"/*; do
            [ -f "${_cf}" ] || continue
            _cname="$(basename "${_cf}")"
            if ! uci show "${_cname}" >/dev/null 2>&1; then
                audit_fail "Ошибка синтаксиса UCI в конфиге: ${_cf}"
                _uci_bad=$((_uci_bad + 1))
            fi
        done
        if [ "${_uci_bad}" -eq 0 ]; then
            audit_pass "Синтаксическая проверка всех UCI-конфигов пройдена без ошибок."
        fi
    fi

    # 3.3 Построчный diff UCI (до vs после) через POSIX awk
    if [ -f "${SNAP_DIR}/uci_before.txt" ] && [ -f "${SNAP_DIR}/uci_after.txt" ]; then
        _uci_diff="${LOG_DIR}/uci-diff-${_ts}.txt"
        awk '
            FILENAME==ARGV[1] { before[$0]=1; next }
            {
                if ($0 in before) {
                    delete before[$0]
                } else {
                    added[++na] = $0
                }
            }
            END {
                for (k in before) removed[++nr] = k
                if (nr > 0) {
                    print "=== УДАЛЕНЫ / ИЗМЕНЕНЫ (БЫЛО) ==="
                    for (i=1; i<=nr; i++) print "- " removed[i]
                }
                if (na > 0) {
                    print "=== ДОБАВЛЕНЫ / ИЗМЕНЕНЫ (СТАЛО) ==="
                    for (i=1; i<=na; i++) print "+ " added[i]
                }
            }
        ' "${SNAP_DIR}/uci_before.txt" "${SNAP_DIR}/uci_after.txt" > "${_uci_diff}"

        if [ ! -s "${_uci_diff}" ]; then
            audit_pass "Все параметры UCI идентичны состоянию до обновления (0 расхождений)."
        else
            _rm_cnt="$(awk '/^- / { c++ } END { print c+0 }' "${_uci_diff}")"
            _ad_cnt="$(awk '/^\+ / { c++ } END { print c+0 }' "${_uci_diff}")"
            audit_warn "Есть отличия в дереве UCI: удалено/изменено ${_rm_cnt}, добавлено ${_ad_cnt} строк (подробно: ${_uci_diff})."
            head -n 20 "${_uci_diff}" | while IFS= read -r _dl; do
                audit_line "    ${_dl}"
            done
        fi
    fi

    # 3.4 Проверка конфликтных файлов .apk-new и -opkg в /etc
    _conflicts="$(find "${ETC_DIR}" \( -name '*.apk-new' -o -name '*-opkg' \) 2>/dev/null | sort || true)"
    if [ -z "${_conflicts}" ]; then
        audit_pass "Конфликтных файлов конфигурации (*.apk-new / *-opkg) в ${ETC_DIR} не обнаружено."
    else
        audit_warn "Найдены новые шаблоны конфигов от пакетов (*.apk-new — проверьте и при необходимости объедините):"
        printf '%s\n' "${_conflicts}" | while IFS= read -r _cf2; do
            audit_line "    - ${_cf2}"
        done
    fi

    # 3.5 Проверка сторонних фидов и ключей apk
    if [ -f "${SNAP_DIR}/apk_repos_before.txt" ] && [ -f "${SNAP_DIR}/apk_repos_after.txt" ]; then
        _lost_repos="$(awk 'FILENAME==ARGV[1]{a[$0]=1;next} NF && !($0 in a){print}' \
            "${SNAP_DIR}/apk_repos_after.txt" "${SNAP_DIR}/apk_repos_before.txt")"
        if [ -z "${_lost_repos}" ]; then
            audit_pass "Все файлы репозиториев apk (${ETC_DIR}/apk/repositories.d/) сохранены."
        else
            audit_warn "Утеряны файлы репозиториев apk: $(printf '%s' "${_lost_repos}" | tr '\n' ' ')"
        fi
    fi
    if [ -f "${SNAP_DIR}/apk_keys_before.txt" ] && [ -f "${SNAP_DIR}/apk_keys_after.txt" ]; then
        _lost_keys="$(awk 'FILENAME==ARGV[1]{a[$0]=1;next} NF && !($0 in a){print}' \
            "${SNAP_DIR}/apk_keys_after.txt" "${SNAP_DIR}/apk_keys_before.txt")"
        if [ -z "${_lost_keys}" ]; then
            audit_pass "Все ключи подписи apk (${ETC_DIR}/apk/keys/) сохранены."
        else
            audit_warn "Утеряны ключи apk: $(printf '%s' "${_lost_keys}" | tr '\n' ' ')"
        fi
    fi

    # 3.6 Проверка пользовательских файлов из sysupgrade -l
    if [ -f "${SNAP_DIR}/sysupgrade_files_before.txt" ]; then
        _lost_files=0
        while IFS= read -r _sf; do
            [ -n "${_sf}" ] || continue
            # Пропускаем собственные временные файлы upgrader
            case "${_sf}" in
                "${BASE_DIR}"/*|"${UCI_DEFAULTS_HOOK}"|"${RC_LINK}") continue ;;
            esac
            if [ ! -e "${_sf}" ]; then
                if [ "${_lost_files}" -eq 0 ]; then
                    audit_warn "Не найдены некоторые файлы из прежнего списка sysupgrade -l:"
                fi
                audit_line "    - ${_sf}"
                _lost_files=$((_lost_files + 1))
            fi
        done < "${SNAP_DIR}/sysupgrade_files_before.txt"
        if [ "${_lost_files}" -eq 0 ]; then
            audit_pass "Все пользовательские файлы из sysupgrade -l присутствуют на диске."
        fi
    fi

    # --------------------------------------------------------------------------
    # 4. Аудит сервисов и демонов
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "--- 4. АУДИТ СЕРВИСОВ ---"

    if [ -f "${SNAP_DIR}/services_enabled_before.txt" ] && [ -f "${SNAP_DIR}/services_enabled_after.txt" ]; then
        _lost_en="$(awk 'FILENAME==ARGV[1]{a[$0]=1;next} NF && $0!="openwrt-upgrader" && !($0 in a){print}' \
            "${SNAP_DIR}/services_enabled_after.txt" "${SNAP_DIR}/services_enabled_before.txt")"
        if [ -z "${_lost_en}" ]; then
            audit_pass "Все ранее включённые сервисы (rc.d) остались в автозапуске."
        else
            audit_warn "Сервисы, пропавшие из автозапуска (rc.d):"
            printf '%s\n' "${_lost_en}" | while IFS= read -r _ls; do
                audit_line "    - ${_ls}"
            done
        fi
    fi

    if [ -f "${SNAP_DIR}/services_running_before.txt" ] && [ -f "${SNAP_DIR}/services_running_after.txt" ]; then
        _stopped_svcs="$(awk 'FILENAME==ARGV[1]{a[$0]=1;next} NF && !($0 in a){print}' \
            "${SNAP_DIR}/services_running_after.txt" "${SNAP_DIR}/services_running_before.txt")"
        if [ -z "${_stopped_svcs}" ]; then
            audit_pass "Все ранее работавшие procd-сервисы запущены."
        else
            audit_fail "Сервисы, работавшие до обновления, но НЕ запущенные сейчас:"
            printf '%s\n' "${_stopped_svcs}" | while IFS= read -r _ss; do
                audit_line "    - ${_ss}"
            done
        fi
    fi

    # Проверка критически важных базовых сервисов (если присутствуют в системе)
    for _core in network dnsmasq dropbear; do
        if [ -x "${ETC_DIR}/init.d/${_core}" ]; then
            if grep -qx "${_core}" "${SNAP_DIR}/services_running_after.txt" 2>/dev/null; then
                audit_pass "Базовый сервис активен: ${_core}"
            else
                audit_warn "Базовый сервис не отображается среди запущенных в ubus: ${_core}"
            fi
        fi
    done

    # --------------------------------------------------------------------------
    # 5. Аудит сети, маршрутизации, Wi-Fi и DNS
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "--- 5. АУДИТ СЕТИ, WI-FI И DNS ---"

    if [ -f "${SNAP_DIR}/network_before.txt" ] && [ -f "${SNAP_DIR}/network_after.txt" ]; then
        # Проверяем, что все интерфейсы, которые были UP до обновления, снова UP
        _down_ifs="$(awk -F'\t' '
            FILENAME==ARGV[1] { after_up[$1] = ($2 == "up" ? 1 : 0); next }
            $2 == "up" && !after_up[$1] { print $1 " (было: " $3 ", ip=" $4 ")" }
        ' "${SNAP_DIR}/network_after.txt" "${SNAP_DIR}/network_before.txt")"

        if [ -z "${_down_ifs}" ]; then
            audit_pass "Все сетевые интерфейсы, бывшие активными до обновления, подняты (up)."
        else
            audit_fail "Интерфейсы не поднялись после обновления:"
            printf '%s\n' "${_down_ifs}" | while IFS= read -r _di; do
                audit_line "    - ${_di}"
            done
        fi
    fi

    if command -v ip >/dev/null 2>&1; then
        _def_rt="$(ip route show default 2>/dev/null || true)"
        if [ -n "${_def_rt}" ]; then
            audit_pass "Маршрут по умолчанию присутствует: $(printf '%s' "${_def_rt}" | head -n 1)"
        else
            audit_fail "Маршрут по умолчанию (default route) отсутствует!"
        fi
    fi

    if [ -f "${SNAP_DIR}/wireless_before.txt" ] && [ -s "${SNAP_DIR}/wireless_before.txt" ]; then
        _down_wifi="$(awk -F'\t' '
            FILENAME==ARGV[1] { after_up[$1] = ($2 == "up" ? 1 : 0); next }
            $2 == "up" && !after_up[$1] { print $1 }
        ' "${SNAP_DIR}/wireless_after.txt" "${SNAP_DIR}/wireless_before.txt")"
        if [ -z "${_down_wifi}" ]; then
            audit_pass "Все Wi-Fi радиомодули, работавшие до обновления, активны."
        else
            audit_fail "Wi-Fi радиомодули не поднялись: $(printf '%s' "${_down_wifi}" | tr '\n' ' ')"
        fi
    fi

    if ping -c 2 -W 3 "${TEST_PING_IP}" >/dev/null 2>&1; then
        audit_pass "Доступ в Интернет (ICMP ${TEST_PING_IP}) работает."
    else
        audit_fail "Нет ответа ICMP от ${TEST_PING_IP} (проверьте WAN/firewall/VPN)."
    fi

    if command -v nslookup >/dev/null 2>&1; then
        if nslookup openwrt.org >/dev/null 2>&1; then
            audit_pass "DNS-резолвинг (nslookup openwrt.org) работает."
        else
            audit_fail "Ошибка DNS-резолвинга (nslookup openwrt.org)."
        fi
    fi

    # --------------------------------------------------------------------------
    # 6. Память и системный журнал (logread)
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "--- 6. ПАМЯТЬ И СИСТЕМНЫЙ ЖУРНАЛ ---"
    _flash_mnt="$(get_flash_mount)"
    _flash_use="$(df -k "${_flash_mnt}" 2>/dev/null | awk 'NR==2 { gsub(/%/, "", $5); print $5 }')"
    _flash_free="$(get_free_kb "${_flash_mnt}")"
    if [ -n "${_flash_use}" ] && [ "${_flash_use}" -ge 90 ]; then
        audit_warn "Флеш-память ${_flash_mnt} заполнена на ${_flash_use}% (свободно ${_flash_free} KiB)."
    else
        audit_pass "Флеш-память ${_flash_mnt}: занято ${_flash_use:-?}%, свободно ${_flash_free:-?} KiB."
    fi

    if command -v logread >/dev/null 2>&1; then
        _err_logs="$(logread 2>/dev/null | grep -iE '(\.err |\.crit |\.emerg |segfault|kernel panic|Call Trace|failed to start)' | tail -n 15 || true)"
        if [ -z "${_err_logs}" ]; then
            audit_pass "Критических ошибок и падений в системном журнале (logread) не обнаружено."
        else
            audit_warn "В logread обнаружены ошибки (последние до 15 строк):"
            printf '%s\n' "${_err_logs}" | while IFS= read -r _el; do
                audit_line "    ${_el}"
            done
        fi
    fi

    # --------------------------------------------------------------------------
    # Итог аудита
    # --------------------------------------------------------------------------
    audit_line ""
    audit_line "========================================================================"
    audit_line " ИТОГ АУДИТА: PASS=${_audit_pass} | WARN=${_audit_warn} | FAIL=${_audit_fail}"
    if [ "${_audit_fail}" -eq 0 ]; then
        audit_line " СТАТУС: ОБНОВЛЕНИЕ ЗАВЕРШЕНО УСПЕШНО"
    else
        audit_line " СТАТУС: ТРЕБУЕТСЯ ВНИМАНИЕ (есть ошибки FAIL)"
    fi
    audit_line "========================================================================"

    ln -sf "${_audit_out}" "${LAST_REPORT_LINK}"
    LAST_REPORT_FILE="${_audit_out}"

    log_ok "Отчёт аудита сохранён: ${_audit_out} (PASS=${_audit_pass}, WARN=${_audit_warn}, FAIL=${_audit_fail})"
}

stage_post_install_audit() {
    log_step "Стадия 3 (после перезагрузки): Аудит работоспособности и переноса настроек"

    STAGE_ATTEMPTS=$((STAGE_ATTEMPTS + 1))
    if [ "${STAGE_ATTEMPTS}" -gt "${MAX_STAGE_ATTEMPTS}" ]; then
        log_err "Превышен лимит попыток аудита. Отключаем автозапуск."
        STAGE="AUDIT_FAILED"
        save_state
        disable_auto_resume
        return 1
    fi
    save_state

    wait_for_boot_ready "${AUDIT_SETTLE_DELAY}"
    wait_for_wan "${WAN_WAIT_TIMEOUT}" || true

    run_full_audit

    # Очищаем скачанные .apk файлы после успешной установки, чтобы не занимать флеш
    if [ "${CLEANUP_STAGED_PKGS}" -eq 1 ] && [ "${FAILED_EXTRA_COUNT:-0}" -eq 0 ]; then
        rm -f "${PKG_DIR}"/*.apk 2>/dev/null || true
        log_info "Временные .apk пакеты в ${PKG_DIR} очищены для освобождения флеш-памяти."
    else
        log_info "Скачанные .apk пакеты оставлены в ${PKG_DIR} (CLEANUP_STAGED_PKGS=${CLEANUP_STAGED_PKGS}, ошибок установки=${FAILED_EXTRA_COUNT:-0})."
    fi

    # Отключаем автопродолжение, чтобы обычные перезагрузки роутера не запускали скрипт
    disable_auto_resume
    if [ "${_audit_fail}" -eq 0 ]; then
        STAGE="COMPLETED"
    else
        STAGE="COMPLETED_WITH_ERRORS"
    fi
    STAGE_ATTEMPTS=0
    save_state

    log_ok "Обновление завершено (${STAGE}). Полный отчёт: openwrt-upgrader report"
}

# ==============================================================================
# Команды CLI
# ==============================================================================

cmd_install() {
    ensure_dirs
    _src="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
    if [ "${_src}" != "${SCRIPT_INSTALLED}" ]; then
        cp "$0" "${SCRIPT_INSTALLED}"
    fi
    chmod 755 "${SCRIPT_INSTALLED}"
    mkdir -p "$(dirname "${BIN_LINK}")"
    ln -sf "${SCRIPT_INSTALLED}" "${BIN_LINK}"
    install_init_service
    register_sysupgrade_paths

    if [ ! -f "${CONFIG_FILE}" ]; then
        cat > "${CONFIG_FILE}" <<'EOF'
# Пользовательская конфигурация openwrt-upgrader (OpenWrt 25.12)
# Раскомментируйте нужные параметры:

# TARGET_VERSION="25.12"
# DEFER_PKGS_EXTRA=""
# ADD_PKGS=""
# REMOVE_PKGS=""
# IGNORED_DEFAULTS=""
# IGNORED_CHANGES=""
# GITHUB_TOKEN=""             # Опционально: токен GitHub для обхода лимита 60 req/h
# ALLOW_NEWER_FALLBACK=0      # 1 = разрешить скачать более новую версию, если точная не найдена
# ALLOW_UNTRUSTED_FEEDS=0
# CLEANUP_STAGED_PKGS=1
# ALWAYS_SECOND_REBOOT=0
# MAX_BACKUPS=1
# MIN_FREE_TMP_KB=24576
# MIN_FREE_FLASH_KB=1024
# BOOT_SETTLE_DELAY=20
# AUDIT_SETTLE_DELAY=30
# WAN_WAIT_TIMEOUT=90
EOF
        chmod 600 "${CONFIG_FILE}"
    fi

    if [ ! -f "${SOURCES_FILE}" ]; then
        cat > "${SOURCES_FILE}" <<'EOF'
# Источники сторонних пакетов для openwrt-upgrader (OpenWrt 25.12)
#
# Формат строки:
#   <маска_имени_пакета> | <тип: github|feed|url> | <источник> [| <regex_ассета>]
#
# Доступные переменные шаблона в URL / regex:
#   {pkg}                — имя пакета (например, kmod-amneziawg)
#   {installed_ver}      — точная установленная версия на роутере (например, 70.2-r1)
#   {installed_ver_base} — версия без суффикса -rN (например, 70.2)
#   {version}            — целевая версия OpenWrt (например, 25.12.7)
#   {branch}             — целевая ветка OpenWrt (например, 25.12)
#   {kernel}             — целевая версия ядра (например, 6.12.115)
#   {kernel_pkg_ver}     — точная версия пакета kernel с vermagic из манифеста
#   {target}             — mediatek/filogic
#   {target_main}        — mediatek
#   {subtarget}          — filogic
#   {target_dash}        — mediatek-filogic
#   {target_under}       — mediatek_filogic
#   {arch}               — архитектура apk (например, aarch64_cortex-a53)
#
# Поведение скрипта:
# - Пакеты, зависящие от ядра (kmod-* / depends on kernel=...):
#     ищутся и проверяются СТРОГО под целевую версию OpenWrt / ядро {version} / {kernel}.
# - Пакеты, НЕ зависящие от ядра:
#     скачиваются СТРОГО в той же версии {installed_ver}, что установлена на роутере.
#
# Примеры (раскомментируйте и настройте под свои пакеты):
# kmod-amneziawg | github | Slava-Shchipunov/awg-openwrt
# kmod-custom*   | feed   | https://example.org/openwrt/{version}/targets/{target}/packages.adb
# my-vpn-tool    | github | owner/my-vpn-openwrt
# my-static-pkg  | url    | https://example.org/dl/{pkg}-{installed_ver}-{arch}.apk
EOF
        chmod 600 "${SOURCES_FILE}"
    fi

    log_ok "Скрипт установлен:       ${SCRIPT_INSTALLED}"
    log_ok "Симлинк в PATH:          ${BIN_LINK}"
    log_ok "Конфигурация:            ${CONFIG_FILE}"
    log_ok "Источники пакетов:       ${SOURCES_FILE}"
    log_ok "Каталог для ручных .apk: ${CUSTOM_APK_DIR}"
    log_info "Для проверки готовности выполните: openwrt-upgrader check"
    log_info "Для тестового прогона без прошивки: openwrt-upgrader start --dry-run"
}

cmd_check() {
    ensure_dirs
    acquire_lock
    preflight_checks
    RUN_ID="check-$(file_ts)"
    step_check_packages_and_plan
    step_precheck_kernel_packages
    rm -f "${TMP_DIR}"/gh-releases-*.json 2>/dev/null || true
    log_ok "Все проверки пройдены — система и модули ядра готовы к обновлению до OpenWrt ${EXPECTED_VERSION:-?}."
    release_lock
}

cmd_start() {
    ensure_dirs
    acquire_lock
    load_state

    if [ "${STAGE}" = "POST_FLASH_INSTALL" ] || [ "${STAGE}" = "POST_INSTALL_AUDIT" ]; then
        die "Обнаружено незавершённое обновление в стадии '${STAGE}'. Выполните 'openwrt-upgrader status', 'resume' или 'reset'."
    fi

    RUN_ID="$(file_ts)"
    preflight_checks
    step_check_packages_and_plan
    step_precheck_kernel_packages
    step_backup
    step_build_firmware
    step_fetch_missing_packages
    step_flash_firmware

    release_lock
}

cmd_resume() {
    ensure_dirs
    acquire_lock
    load_state

    case "${STAGE}" in
        POST_FLASH_INSTALL)
            stage_post_flash_install
            ;;
        POST_INSTALL_AUDIT)
            stage_post_install_audit
            ;;
        IDLE|COMPLETED|COMPLETED_WITH_ERRORS)
            log_info "Автопродолжение не требуется (текущая стадия: ${STAGE})."
            disable_auto_resume
            ;;
        *)
            log_warn "Неожиданная стадия '${STAGE}'. Для сброса выполните: openwrt-upgrader reset"
            ;;
    esac

    release_lock
}

cmd_audit() {
    ensure_dirs
    acquire_lock
    load_state
    run_full_audit
    cat "${LAST_REPORT_FILE}"
    release_lock
}

cmd_status() {
    load_state
    printf '=== Статус openwrt-upgrader (v%s) ===\n' "${VERSION}"
    printf 'Стадия:                 %s (попыток: %s)\n' "${STAGE}" "${STAGE_ATTEMPTS}"
    printf 'Последнее обновление:   %s\n' "${UPDATED_AT:-нет}"
    printf 'Исходная версия:        %s (%s)\n' "${FROM_VERSION:-нет}" "${FROM_REVISION:-?}"
    printf 'Целевая версия:         %s (%s)\n' "${EXPECTED_VERSION:-нет}" "${EXPECTED_REVISION:-?}"
    printf 'Бэкап:                  %s\n' "${BACKUP_FILE:-нет}"
    printf 'Установлено доп. .apk:  %s (ошибок: %s)\n' "${INSTALLED_EXTRA_COUNT:-0}" "${FAILED_EXTRA_COUNT:-0}"
    printf 'Последний отчёт аудита: %s\n' "${LAST_REPORT_FILE:-нет}"
    if [ -e "${RC_LINK}" ]; then
        printf 'Автопродолжение boot:   ВКЛЮЧЕНО (%s)\n' "${RC_LINK}"
    else
        printf 'Автопродолжение boot:   выключено\n'
    fi
}

cmd_report() {
    if [ -f "${LAST_REPORT_LINK}" ]; then
        cat "${LAST_REPORT_LINK}"
    else
        log_warn "Отчёт аудита ещё не сформирован (${LAST_REPORT_LINK})."
        exit 1
    fi
}

cmd_reset() {
    ensure_dirs
    disable_auto_resume
    STAGE="IDLE"
    STAGE_ATTEMPTS=0
    save_state
    rm -rf "${LOCK_DIR}"
    log_ok "Состояние сброшено в IDLE, автозапуск после перезагрузки отключён."
}

cmd_uninstall() {
    disable_auto_resume
    unregister_sysupgrade_paths
    rm -f "${INIT_SCRIPT}" "${BIN_LINK}"
    log_ok "Init-скрипт, симлинк и записи в ${SYSUPGRADE_CONF} удалены."
    log_info "Каталог с бэкапами и отчётами сохранён в ${BASE_DIR} (удалите вручную при необходимости: rm -rf ${BASE_DIR})."
}

usage() {
    cat <<EOF
openwrt-upgrader.sh v${VERSION} — Автоматическое обновление OpenWrt 25.12.x на роутере

Использование:
  openwrt-upgrader <команда> [опции]

Команды:
  install     Установить скрипт в ${BASE_DIR}, создать ${BIN_LINK}, sources.conf и init-сервис
  check       Проверить обновление, пакеты вне ASU и готовность модулей ядра под целевую версию
  start       Запустить полный цикл обновления (проверка kmod -> бэкап -> сборка ->
              скачивание .apk -> прошивка -> установка .apk -> перезагрузка -> аудит)
  resume      Продолжить незавершённую стадию (вызывается автоматически после перезагрузки)
  audit       Запустить аудит работоспособности и переноса настроек вручную
  status      Показать текущую стадию и параметры последнего обновления
  report      Показать последний отчёт аудита
  reset       Сбросить зависшее состояние в IDLE и выключить автопродолжение
  uninstall   Удалить init-скрипт, симлинк и записи из sysupgrade.conf

Опции (для check / start):
  -V, --version-to <ver>       Целевая версия/ветка OpenWrt (например: 25.12.7 или 25.12)
      --dry-run                Выполнить всё ДО прошивки (бэкап, сборка, скачивание .apk) и остановиться
      --force                  Передать --force в owut (при downgrade или пересборке той же версии)
      --defer-pkg <a,b>        Дополнительно исключить пакеты из образа и доустановить их после прошивки
      --add-pkg <a,b>          Добавить новые пакеты в сборку owut
      --remove-pkg <a,b>       Окончательно удалить пакеты (НЕ доустанавливать после прошивки)
      --ignored-defaults <a,b> Передать --ignored-defaults в owut
      --ignored-changes <a,b>  Передать --ignored-changes в owut
      --rootfs-size <MB>       Размер rootfs в МБ (для x86/ARM SBC)
      --allow-newer-fallback   Разрешить скачать актуальную версию из фида для не-ядерных пакетов,
                               если точная установленная версия больше недоступна
      --allow-missing-download Не прерывать обновление при ошибке скачивания userspace-пакета
                               (модули ядра kmod-* при этом ВСЁ РАВНО блокируют апгрейд!)
      --force-missing-kmod     ОПАСНО: принудительно продолжить апгрейд даже без готового kmod-*
      --allow-untrusted-feeds  Разрешить apk fetch --allow-untrusted для неподписанных сторонних фидов
      --keep-packages          Не удалять скачанные .apk из ${PKG_DIR} после успешного аудита
      --always-second-reboot   Делать 2-ю перезагрузку даже если дополнительных пакетов было 0
  -y, --yes                    Не спрашивать подтверждение перед прошивкой
  -h, --help                   Показать эту справку
EOF
}

# ==============================================================================
# Разбор аргументов CLI
# ==============================================================================

COMMAND="${1:-}"
if [ -z "${COMMAND}" ]; then
    usage
    exit 1
fi
shift

while [ $# -gt 0 ]; do
    case "$1" in
        -V|--version-to)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            TARGET_VERSION="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE_BUILD=1
            shift
            ;;
        --defer-pkg)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            DEFER_PKGS_EXTRA="${DEFER_PKGS_EXTRA:+${DEFER_PKGS_EXTRA},}$2"
            shift 2
            ;;
        --add-pkg)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            ADD_PKGS="${ADD_PKGS:+${ADD_PKGS},}$2"
            shift 2
            ;;
        --remove-pkg)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            REMOVE_PKGS="${REMOVE_PKGS:+${REMOVE_PKGS},}$2"
            shift 2
            ;;
        --ignored-defaults)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            IGNORED_DEFAULTS="${IGNORED_DEFAULTS:+${IGNORED_DEFAULTS},}$2"
            shift 2
            ;;
        --ignored-changes)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            IGNORED_CHANGES="${IGNORED_CHANGES:+${IGNORED_CHANGES},}$2"
            shift 2
            ;;
        --rootfs-size)
            [ $# -ge 2 ] || die "Опция $1 требует аргумент."
            ROOTFS_SIZE="$2"
            shift 2
            ;;
        --allow-newer-fallback)
            ALLOW_NEWER_FALLBACK=1
            shift
            ;;
        --allow-missing-download)
            ALLOW_MISSING_DOWNLOAD=1
            shift
            ;;
        --force-missing-kmod)
            FORCE_MISSING_KMOD=1
            shift
            ;;
        --allow-untrusted-feeds)
            ALLOW_UNTRUSTED_FEEDS=1
            shift
            ;;
        --keep-packages)
            CLEANUP_STAGED_PKGS=0
            shift
            ;;
        --always-second-reboot)
            ALWAYS_SECOND_REBOOT=1
            shift
            ;;
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Неизвестная опция: $1 (см. --help)"
            ;;
    esac
done

trap 'release_lock' INT TERM EXIT

case "${COMMAND}" in
    install)        cmd_install ;;
    check)          cmd_check ;;
    start|upgrade)  cmd_start ;;
    resume)         cmd_resume ;;
    audit)          cmd_audit ;;
    status)         cmd_status ;;
    report)         cmd_report ;;
    reset)          cmd_reset ;;
    uninstall)      cmd_uninstall ;;
    -h|--help|help) usage ;;
    *)              die "Неизвестная команда: ${COMMAND} (см. --help)" ;;
esac
