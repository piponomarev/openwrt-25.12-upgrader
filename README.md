# OpenWrt 25.12 Auto-Upgrader (`openwrt-upgrader.sh`)

Автономный POSIX-скрипт (BusyBox `ash`) для безопасного обновления роутеров **OpenWrt 25.12.x** непосредственно на самом роутере с использованием **`owut` (Attended Sysupgrade)** и **`apk` v3**, переживающий обе перезагрузки и завершающий цикл полным аудитом системы и переноса настроек.

## Ключевая логика обработки невключённых в сборку пакетов

Скрипт автоматически делит все пакеты, не вошедшие в образ ASU (`/tmp/firmware-manifest.json`), на **две категории**:

### 1. Пакеты, зависящие от версии ядра (`kmod-*` или прямая зависимость `kernel=...`)
Скрипт **НИКОГДА не копирует старый `kmod-*` под новое ядро** — вместо этого он ищет и проверяет сборку **строго под целевую версию OpenWrt / ядра (и `vermagic` из манифеста собранной прошивки)** в следующем порядке:
1. `/etc/openwrt-upgrader/custom-apks/` — если вы уже положили туда `.apk`, он принимается только при прохождении проверки совместимости с новым ядром.
2. **`/etc/openwrt-upgrader/sources.conf`** — явные источники:
   - `github` — проверяет GitHub Releases API (`owner/repo`), выбирает `.apk` строго под целевые `{version}` / `{kernel}` и `{target}` / `{arch}` (отбрасывая `.ipk`, старые релизы и чужие архитектуры).
   - `feed` — подключает сторонний `apk`-фид с подстановкой `{version}` / `{target}` и скачивает пакет через `apk fetch --repositories-file`.
   - `url` — скачивает по прямому URL-шаблону.
3. **Автоподстановка версии в `/etc/apk/repositories.d/*.list`** — если в вашем `customfeeds.list` указана текущая версия OpenWrt или ядра (например `25.12.6`), скрипт автоматически проверит URL с целевой версией (`25.12.7`).
4. **Автопоиск на GitHub по метаданным `apk info -w`** — если в поле `webpage` установленного пакета указан репозиторий `https://github.com/<owner>/<repo>`, скрипт сам проверит его GitHub Releases.
5. **Двойная жёсткая блокировка апгрейда, если `kmod-*` ещё не обновлён под целевую OpenWrt**:
   - **Ранняя проверка ДО бэкапа и сборки прошивки** (работает и в `openwrt-upgrader check`, и в `start`): если для любого `kmod-*` ещё нет сборки под целевую версию OpenWrt `{version}` / ядро `{kernel}` — скрипт **сразу останавливается**, не тратя время на сборку образа и не внося никаких изменений в роутер.
   - **Точная проверка `vermagic` через `apk adbdump` ПОСЛЕ сборки и ДО прошивки**: сверяется точный `kernel=<версия~vermagic>` из `/tmp/firmware-manifest.json`. При несовпадении образ `/tmp/firmware.bin` удаляется, а апгрейд **безусловно отменяется** (даже при переданном `--allow-missing-download`; обойти можно только явным опасным флагом `--force-missing-kmod`).

### 2. Пакеты, НЕ зависящие от версии ядра (userspace / noarch)
Для таких пакетов скрипт сохраняет **ровно ту версию, которая была установлена на роутере** (`pkg=installed_ver`), чтобы не сломать конфиги и поведение неожиданным обновлением:
1. `/etc/openwrt-upgrader/custom-apks/` — ищет файл с точной установленной версией.
2. `apk fetch "${pkg}=${installed_ver}"` — запрашивает из настроенных фидов **именно установленную версию**, а не последнюю.
3. `/etc/openwrt-upgrader/sources.conf` (`github` / `url` / `feed`) — ищет релиз с точной установленной версией.
4. Автопоиск точной версии в GitHub Releases через `apk info -w`.
5. Проверка скачанного `.apk` (`apk adbdump`) на точное совпадение версии и архитектуры. Если точная версия больше не доступна нигде — скрипт останавливается **до прошивки** (можно положить нужный `.apk` в `custom-apks/` либо явно разрешить актуальную версию из фида флагом `--allow-newer-fallback`).

---

## Полный цикл обновления (3 стадии через 2 перезагрузки)

1. **Стадия 1 (`start`)**: pre-flight проверки → анализ `owut check` → **ранняя проверка готовности всех `kmod-*` под целевую версию OpenWrt (стоп при отсутствии!)** → чистый не-рекурсивный бэкап `sysupgrade --create-backup` + снимки состояния → сборка и проверка `owut download` + `owut verify` → скачивание невключённых `.apk` во флеш-память и точная проверка `vermagic` → регистрация в `/etc/sysupgrade.conf` → прошивка `owut install` (**Перезагрузка №1**).
2. **Стадия 2 (`resume`, автозапуск после перезагрузки №1)**: автономная установка `.apk` (`apk add --no-network --allow-untrusted`, при необходимости с сетью и fallback на поштучную установку) → восстановление автозапуска сервисов (`rc.d`) → **Перезагрузка №2**.
3. **Стадия 3 (`resume`, автозапуск после перезагрузки №2)**: аудит из 6 разделов (версия/ядро, точные версии отложенных пакетов и `kmod-*`, перенос и синтаксис UCI + diff + `*.apk-new`, сервисы `rc.d`/`ubus`, сеть/маршруты/Wi-Fi/ICMP/DNS, флеш и `logread`) → очистка кэша `.apk` → отключение автозапуска `S99openwrt-upgrader`.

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
- `/etc/openwrt-upgrader/openwrt-upgrader.sh` и симлинк `/usr/sbin/openwrt-upgrader` (команда доступна глобально).
- `/etc/openwrt-upgrader/config.env` — основные настройки (включая опциональный `GITHUB_TOKEN` для обхода лимита 60 req/h GitHub API).
- `/etc/openwrt-upgrader/sources.conf` — реестр источников сторонних пакетов (GitHub / feed / URL).
- `/etc/openwrt-upgrader/custom-apks/` — каталог для локально подложенных `.apk`.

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
| `-V, --version-to <ver>` | Целевая версия или ветка (`25.12.7`, `25.12`) |
| `--dry-run` | Выполнить всё до прошивки (бэкап, сборка, проверка и скачивание `.apk`) |
| `--force` | Передать `--force` в `owut` |
| `--defer-pkg <a,b>` | Дополнительно исключить пакеты из образа и доустановить после прошивки |
| `--add-pkg <a,b>` | Добавить новые пакеты в сборку образа |
| `--remove-pkg <a,b>` | Окончательно удалить пакеты (не доустанавливать) |
| `--allow-newer-fallback` | Для не-ядерных пакетов: разрешить взять актуальную версию из фида, если точная установленная недоступна |
| `--allow-missing-download` | Не останавливаться до прошивки, если какой-то `.apk` не скачался |
| `--allow-untrusted-feeds` | Разрешить `apk fetch --allow-untrusted` для неподписанных сторонних фидов |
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
