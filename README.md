# OpenWrt 25.12 Auto-Upgrader (`openwrt-upgrader.sh`)

Автономный POSIX-скрипт (BusyBox `ash`) для безопасного обновления роутеров **OpenWrt 25.12.x** непосредственно на самом роутере с использованием **`owut` (Attended Sysupgrade)** и **`apk` v3**, переживающий обе перезагрузки и завершающий цикл полным аудитом системы и переноса настроек.

## Ключевая логика обработки невключённых в сборку пакетов

Скрипт автоматически делит все пакеты, не вошедшие в образ ASU (`/tmp/firmware-manifest.json`), на **две категории**:

### 1. Пакеты, зависящие от версии ядра (`kmod-*` или прямая зависимость `kernel=...`)
Скрипт **НИКОГДА не копирует старый `kmod-*` под новое ядро** — вместо этого он ищет и проверяет сборку **строго под целевую версию OpenWrt / ядра (и `vermagic` из манифеста собранной прошивки)** в следующем порядке:
1. `/etc/openwrt-upgrader/custom-apks/` — поддерживает любые схемы именования (в т.ч. `kmod-amneziawg_v25.12.7_*.apk`), но принимает файл **только** после строгой проверки метаданных `apk adbdump` и контрольной суммы SHA-256 (`<file>.apk.sha256` или `SHA256SUMS` в этом каталоге).
2. **`/etc/openwrt-upgrader/sources.conf`** — явные источники:
   - `github` — проверяет GitHub Releases API (`owner/repo`), выбирает `.apk` строго под целевые `{version}` / `{kernel}` и `{target}` / `{arch}` (отбрасывая `.ipk`, старые релизы и чужие архитектуры) и подтверждает SHA-256 по GitHub Release Asset `digest`, sidecar `*.apk.sha256` или `SHA256SUMS` релиза.
   - `feed` — подключает сторонний `apk`-фид с подстановкой `{version}` / `{target}` и скачивает пакет через подписанный `apk fetch --repositories-file`.
   - `url` — скачивает по прямому URL-шаблону с проверкой `<url>.sha256` / `SHA256SUMS`.
3. **Автоподстановка версии в `/etc/apk/repositories.d/*.list`** — если в вашем `customfeeds.list` указана текущая версия OpenWrt или ядра (например `25.12.6`), скрипт автоматически проверит URL с целевой версией (`25.12.7`).
4. **Автопоиск на GitHub по метаданным `apk info -w` и сторонним фидам (`*.github.io`)** — если в поле `webpage` установленного пакета указан `https://github.com/<owner>/<repo>` или в `/etc/apk/repositories.d/*.list` прописан фид `https://<owner>.github.io/<repo>/...`, скрипт сам проверит соответствующий GitHub Releases (сначала точечный тег `v{version}` для экономии RAM роутера).
5. **Строгая fail-closed верификация метаданных и SHA-256 (v1.1.2+)**:
   - **Никакого fallback на имя файла**: через `apk adbdump` обязательно проверяются внутреннее имя пакета (`name`), архитектура (`arch`), полная зависимость `kernel=` и точное совпадение ABI/vermagic с `/tmp/firmware-manifest.json`. Если метаданные недоступны — обновление останавливается.
   - **Обязательная проверка SHA-256 сторонних APK**: все скачанные/локальные `.apk` проверяются по GitHub `digest` / `SHA256SUMS` / `*.sha256` (или подписанному индексу `apk fetch`), фиксируются в `/etc/openwrt-upgrader/state/packages.sha256` и повторно сверяются после перезагрузки до запуска `apk add`. Неподтверждённые пакеты запрещены по умолчанию.
   - **Двойная блокировка ДО сборки и ДО прошивки**: если `kmod-*` не обновлён под целевую OpenWrt `{version}` / `{kernel}`, скрипт останавливается до сборки; при несовпадении `vermagic` образ `/tmp/firmware.bin` удаляется, а апгрейд отменяется.

### 2. Пакеты, НЕ зависящие от версии ядра (userspace / noarch)
Для таких пакетов скрипт сохраняет **ровно ту версию, которая была установлена на роутере** (`pkg=installed_ver`) и рекурсивно разрешает **все вложенные транзитивные зависимости**, отсутствующие в манифесте новой прошивки:
1. `/etc/openwrt-upgrader/custom-apks/` — ищет файл с точной установленной версией (требуются метаданные `apk adbdump` и `.sha256` / `SHA256SUMS`).
2. `apk --no-cache fetch "${pkg}=${installed_ver}"` — запрашивает из подписанных фидов **именно установленную версию**, а не последнюю.
3. `/etc/openwrt-upgrader/sources.conf` (`github` / `url` / `feed`) — ищет релиз с точной установленной версией и подтверждённым SHA-256.
4. Автопоиск точной версии в GitHub Releases через `apk info -w` и сторонние фиды (`*.github.io`).
5. Проверка скачанного `.apk` (`apk adbdump`) на точное совпадение `name`, `arch` и `version`. Если точная версия недоступна — скрипт останавливается **до прошивки** (можно положить `.apk` + `.sha256` в `custom-apks/` либо явно разрешить актуальную версию флагом `--allow-newer-fallback`).

---

## Полный цикл обновления (3 стадии через 2 перезагрузки)

1. **Стадия 1 (`start`)**: pre-flight проверки (вкл. строгую привязку к ветке `25.12.x`) → анализ `owut check --repositories-mode disable` → **ранняя проверка готовности всех `kmod-*` под целевую OpenWrt** → чистый не-рекурсивный бэкап `sysupgrade --create-backup` + снимки состояния → сборка и проверка `owut download --repositories-mode disable` + `owut verify` → рекурсивный расчёт зависимостей, скачивание `.apk`, проверка метаданных и SHA-256 (`packages.sha256`) → регистрация путей (вкл. `/usr/sbin/openwrt-upgrader`) в `/etc/sysupgrade.conf` → **тестовое создание, распаковка и полная проверка итогового архива `sysupgrade` (все APK, SHA-256, конфиги, автозапуск, свободное место)** → прошивка `owut install` (**Перезагрузка №1**).
2. **Стадия 2 (`resume`, автозапуск после перезагрузки №1)**: **обязательная проверка загруженной прошивки** (`EXPECTED_VERSION`, `EXPECTED_REVISION`, `EXPECTED_KERNEL`, `TARGET_KERNEL_PKG_VER`, `board_name`) → **повторная сверка SHA-256 всех `.apk` по `packages.sha256`** → автономная установка `.apk` (`apk add --no-network --allow-untrusted`, при необходимости с сетью) → фактическая проверка наличия всех ожидаемых пакетов (`apk info -e`) → при любой ошибке установки вторая перезагрузка **отменяется** (`STAGE=PACKAGE_INSTALL_FAILED`) и автопродолжение отключается → восстановление автозапуска сервисов (`rc.d`) → **Перезагрузка №2**.
3. **Стадия 3 (`resume`, автозапуск после перезагрузки №2)**: аудит из 6 разделов (версия/ядро, точные версии отложенных пакетов и `kmod-*`, перенос и синтаксис UCI + diff + `*.apk-new`, сервисы `rc.d`/`ubus`, сеть/маршруты/Wi-Fi/ICMP/DNS, флеш и `logread`) → очистка кэша `.apk` и манифеста → отключение автозапуска `S99openwrt-upgrader`.

---

## Установка на роутер одной командой (`wget`)

На OpenWrt 25.12 утилита `wget` (обёртка над `uclient-fetch`) уже встроена. Установщик `install.sh` сам скачает скрипт, проверит его синтаксис, установит в `/etc/openwrt-upgrader`, создаст симлинк `/usr/sbin/openwrt-upgrader`, конфиги и удалит временные файлы:

```sh
# 1. Только установить (по умолчанию):
wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh

# 2. Установить и сразу сделать сухой прогон (бэкап + сборка + скачивание .apk БЕЗ прошивки):
wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --dry-run

# 3. Установить и сразу запустить полное обновление (с подтверждением перед прошивкой):
wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --run

# 4. Установить и полностью автоматически обновить без вопросов:
wget -qO- https://raw.githubusercontent.com/piponomarev/openwrt-25.12-upgrader/main/install.sh | sh -s -- --run --yes
```

> Все дополнительные флаги (`-V 25.12.7`, `--force`, `--allow-newer-fallback`, `--keep-packages` и др.) можно передавать сразу после `--run` или `--dry-run`.

При установке автоматически создаются:
- `/etc/openwrt-upgrader/openwrt-upgrader.sh` и симлинк `/usr/sbin/openwrt-upgrader` (включается в управляемый блок `/etc/sysupgrade.conf` и восстанавливается через `uci-defaults`).
- `/etc/openwrt-upgrader/config.env` — основные настройки (включая `OWUT_REPOSITORIES_MODE="disable"` и опциональный `GITHUB_TOKEN` для обхода лимита 60 req/h GitHub API).
- `/etc/openwrt-upgrader/sources.conf` — реестр источников сторонних пакетов (GitHub / feed / URL).
- `/etc/openwrt-upgrader/custom-apks/` — каталог для локально подложенных `.apk` (рядом разместите `<файл>.apk.sha256` или общий `SHA256SUMS`).

---

## Настройка `/etc/openwrt-upgrader/sources.conf`

Формат строки:
```text
<маска_имени_пакета> | <тип: github|feed|url> | <источник> [| <regex_ассета>]
```

Примеры:
```text
# Модуль ядра с GitHub Releases (автоматически подберёт .apk под целевые version/kernel/target/arch):
kmod-amneziawg | github | Slava-Shchipunov/awg-openwrt

# Модуль ядра с кастомным regex для имени ассета:
kmod-my-drv    | github | owner/repo | kmod-my-drv.*{version}.*{target_under}.*\.apk$

# Сторонний apk-фид, публикующий сборки по версиям OpenWrt:
kmod-custom*   | feed   | https://example.org/openwrt/{version}/targets/{target}/packages.adb

# Пакет без привязки к ядру — скачает установленную версию {installed_ver}:
my-tool        | github | owner/my-tool-openwrt
my-static-pkg  | url    | https://example.org/dl/{pkg}-{installed_ver}-{arch}.apk
```

Доступные переменные шаблона: `{pkg}`, `{installed_ver}`, `{installed_ver_base}`, `{version}`, `{branch}`, `{kernel}`, `{kernel_pkg_ver}`, `{target}`, `{target_main}`, `{subtarget}`, `{target_dash}`, `{target_under}`, `{arch}`.

---

## Использование

```sh
# 1. Проверить обновление и список пакетов вне ASU (без изменений):
openwrt-upgrader check
openwrt-upgrader check -V 25.12.7

# 2. Рекомендуемый сухой прогон (бэкап + сборка + проверка/скачивание kmod и exact .apk БЕЗ прошивки):
openwrt-upgrader start --dry-run

# 3. Полное обновление:
openwrt-upgrader start
openwrt-upgrader start -V 25.12.7 --yes

# 4. Посмотреть статус и отчёт аудита после перезагрузок:
openwrt-upgrader status
openwrt-upgrader report
```

### Основные опции

| Опция | Описание |
|---|---|
| `-V, --version-to <ver>` | Целевая версия или ветка `25.12.x` (`25.12.7`, `25.12`) |
| `--repositories-mode <mode>` | Режим сторонних репозиториев для `owut`: `disable` (по умолчанию, защищает от ASU HTTP 400), `append`, `replace` |
| `--dry-run` | Выполнить всё до прошивки (бэкап, сборка, проверка и скачивание `.apk`) |
| `--force` | Передать `--force` в `owut` |
| `--defer-pkg <a,b>` | Дополнительно исключить пакеты из образа и доустановить после прошивки |
| `--add-pkg <a,b>` | Добавить новые пакеты в сборку образа |
| `--remove-pkg <a,b>` | Окончательно удалить пакеты (не доустанавливать) |
| `--allow-newer-fallback` | Для не-ядерных пакетов: разрешить взять актуальную версию из фида, если точная установленная недоступна |
| `--allow-missing-download` | Не останавливаться до прошивки при ошибке скачивания userspace-пакета (`kmod-*` всё равно блокируют) |
| `--allow-untrusted-feeds` | Разрешить `apk fetch --allow-untrusted` для неподписанных сторонних фидов |
| `--allow-unverified-sha256` | **ОПАСНО**: разрешить сторонние `.apk` без источника SHA-256 (`digest`/`SHA256SUMS`) |
| `--allow-branch-change` | **ОПАСНО**: разрешить переход за пределы ветки `25.12.x` |
| `--keep-packages` | Не удалять скачанные `.apk` после успешного аудита |
| `--always-second-reboot` | Выполнять 2-ю перезагрузку даже при 0 доп. пакетов |
| `-y, --yes` | Без интерактивного подтверждения перед прошивкой |

---

## Откат и восстановление

```sh
# Сброс зависшего состояния и отключение автопродолжения:
openwrt-upgrader reset

# Восстановление конфигурации из бэкапа:
sysupgrade --restore-backup /etc/openwrt-upgrader/backups/openwrt-backup-*.tar.gz
reboot

# Полное удаление скрипта и записей из sysupgrade.conf:
openwrt-upgrader uninstall
```

## Локальная проверка (тест-сьют)

```sh
sh tests/test_upgrader.sh
```
