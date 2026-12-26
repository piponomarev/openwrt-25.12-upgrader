#!/bin/sh
# End-to-end mock test suite for openwrt-upgrader.sh v1.1.2 (POSIX dash / ash)
# Проверяет все критические и существенные исправления v1.1.2:
#  - синтаксис POSIX dash / BusyBox ash
#  - строгая проверка метаданных APK (name, arch, kernel=, ABI) без fallback на имя файла
#  - проверка SHA-256 сторонних APK (GitHub digest, SHA256SUMS, *.sha256), локальный манифест и повторная проверка после перезагрузки
#  - поддержка маски _v25.12.7_ в custom-apks/
#  - передача --repositories-mode disable в owut
#  - строгая привязка к ветке 25.12.x
#  - транзитивный расчёт вложенных зависимостей (zapret -> libcustom -> libnested)
#  - включение BIN_LINK (/usr/sbin/openwrt-upgrader) в sysupgrade.conf и проверка итогового архива sysupgrade (создание + распаковка + SHA-256)
#  - блокировка установки после прошивки при загрузке старой прошивки / неверного board_name / неверного ABI ядра
#  - отмена 2-й перезагрузки при частичной ошибке установки пакетов (STAGE=PACKAGE_INSTALL_FAILED)
#  - сохранение новой целевой версии (-V 25.12.8) при повторном запуске поверх предыдущего status.env (25.12.7)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UPGRADER="${SCRIPT_DIR}/openwrt-upgrader.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

MOCK_BIN="${TEST_ROOT}/mock_bin"
FAKE_ETC="${TEST_ROOT}/etc"
FAKE_BASE="${FAKE_ETC}/openwrt-upgrader"
FAKE_TMP="${TEST_ROOT}/tmp"
FAKE_BIN_LINK="${TEST_ROOT}/usr_sbin/openwrt-upgrader"
MOCK_STATE="${TEST_ROOT}/mock_state"
MOCK_GH_DIR="${TEST_ROOT}/mock_gh"

mkdir -p "${MOCK_BIN}" "${FAKE_ETC}/config" "${FAKE_ETC}/init.d" "${FAKE_ETC}/rc.d" \
         "${FAKE_ETC}/uci-defaults" "${FAKE_ETC}/apk/repositories.d" "${FAKE_ETC}/apk/keys" \
         "${FAKE_TMP}" "${MOCK_STATE}" "${MOCK_GH_DIR}"

sha256_of() {
    sha256sum "$1" | awk '{ print tolower($1) }'
}

# Фейковая OpenWrt 25.12.6
cat > "${FAKE_ETC}/openwrt_release" <<'EOF'
DISTRIB_ID='OpenWrt'
DISTRIB_RELEASE='25.12.6'
DISTRIB_REVISION='r33311-981c978eff'
DISTRIB_TARGET='mediatek/filogic'
DISTRIB_ARCH='aarch64_cortex-a53'
EOF

cat > "${FAKE_ETC}/sysupgrade.conf" <<'EOF'
## User custom files
/etc/custom-script.sh
EOF
printf '#!/bin/sh\necho hi\n' > "${FAKE_ETC}/custom-script.sh"

printf 'config system\n\toption hostname Router\n' > "${FAKE_ETC}/config/system"
printf 'config interface lan\n\toption proto static\n' > "${FAKE_ETC}/config/network"
printf 'config dnsmasq\n\toption local /lan/\n' > "${FAKE_ETC}/config/dhcp"

cat > "${FAKE_ETC}/apk/world" <<'EOF'
base-files
dnsmasq
owut
zapret=70.2-r1
custom-vpn><Q1abc=
gh-exact-tool
kmod-amneziawg
kmod-auto-gh
EOF

printf 'https://repo.owfeed.org/releases/25.12/targets/mediatek/filogic/packages.adb\n' > "${FAKE_ETC}/apk/repositories.d/customfeeds.list"
printf 'PUBLIC KEY\n' > "${FAKE_ETC}/apk/keys/custom.pem"

# Init-скрипты и включённые сервисы
for s in network dnsmasq dropbear zapret; do
    cat > "${FAKE_ETC}/init.d/${s}" <<EOF
#!/bin/sh
if [ "\$1" = "enable" ]; then
    ln -sf "../init.d/${s}" "${FAKE_ETC}/rc.d/S50${s}"
fi
EOF
    chmod 755 "${FAKE_ETC}/init.d/${s}"
    ln -sf "../init.d/${s}" "${FAKE_ETC}/rc.d/S50${s}"
done

# Начальное состояние мока (пакет + точная версия)
printf '25.12.6\n' > "${MOCK_STATE}/version"
printf 'r33311-981c978eff\n' > "${MOCK_STATE}/revision"
printf '6.12.112\n' > "${MOCK_STATE}/kernel"
printf 'glinet,gl-mt6000\n' > "${MOCK_STATE}/board_name"
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1640-r1
dnsmasq 2.92-r1
dropbear 2026.90-r1
kernel 6.12.112~oldvermagic-r1
libcustom 1.0-r1
libnested 0.3-r1
owut 2026.11.08-r1
zapret 70.2-r1
custom-vpn 2.1-r1
gh-exact-tool 1.4.0-r1
kmod-amneziawg 6.12.112.1.0.20260101-r1
kmod-auto-gh 6.12.112.0.5-r1
EOF
printf 'network\ndnsmasq\ndropbear\nzapret\n' > "${MOCK_STATE}/running_svcs"

# --- Генерируем фейковые .apk файлы с встроенными метаданными (читаются моком `apk adbdump`) ---
cat > "${MOCK_GH_DIR}/kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk" <<'EOF'
name: kmod-amneziawg
version: 6.12.115.1.0.20260301-r1
arch: aarch64_cortex-a53
depends:
  - kernel=6.12.115~deadbeef-r1
EOF

cat > "${MOCK_GH_DIR}/kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk" <<'EOF'
name: kmod-auto-gh
version: 6.12.115.0.6-r1
arch: aarch64_cortex-a53
depends:
  - kernel=6.12.115~deadbeef-r1
EOF

cat > "${MOCK_GH_DIR}/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk" <<'EOF'
name: gh-exact-tool
version: 1.4.0-r1
arch: aarch64_cortex-a53
depends:
  - libc
EOF

cat > "${MOCK_GH_DIR}/kmod-bad-vermagic_25.12.7_6.12.115_mediatek_filogic.apk" <<'EOF'
name: kmod-bad-vermagic
version: 6.12.115.0.1-r1
arch: aarch64_cortex-a53
depends:
  - kernel=6.12.115~WRONGHASH-r1
EOF

# Вычисляем реальные SHA-256 для GitHub digest / SHA256SUMS / sidecar
SHA_AWG="$(sha256_of "${MOCK_GH_DIR}/kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk")"
SHA_AUTO="$(sha256_of "${MOCK_GH_DIR}/kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk")"
SHA_EXACT="$(sha256_of "${MOCK_GH_DIR}/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk")"
SHA_BAD="$(sha256_of "${MOCK_GH_DIR}/kmod-bad-vermagic_25.12.7_6.12.115_mediatek_filogic.apk")"

# Файл SHA256SUMS для vendor/auto-kmod и sidecar .sha256 для vendor/gh-exact-tool
printf '%s  kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk\n' "${SHA_AUTO}" > "${MOCK_GH_DIR}/SHA256SUMS-auto-kmod"
printf '%s  gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk\n' "${SHA_EXACT}" > "${MOCK_GH_DIR}/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk.sha256"

# --- Подготовка моковых GitHub Releases JSON ---
# 1. Slava-Shchipunov/awg-openwrt (проверка через GitHub Release Asset digest!)
cat > "${MOCK_GH_DIR}/releases_Slava-Shchipunov_awg-openwrt.json" <<JSON
[
  {
    "tag_name": "v25.12.7",
    "name": "OpenWrt 25.12.7",
    "assets": [
      {
        "name": "kmod-amneziawg_25.12.7_6.12.115_x86_64.apk",
        "digest": "sha256:0000000000000000000000000000000000000000000000000000000000000000",
        "browser_download_url": "https://mock.gh/dl/kmod-amneziawg_25.12.7_6.12.115_x86_64.apk"
      },
      {
        "name": "kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic.ipk",
        "browser_download_url": "https://mock.gh/dl/kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic.ipk"
      },
      {
        "name": "kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk",
        "digest": "sha256:${SHA_AWG}",
        "browser_download_url": "https://mock.gh/dl/kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk"
      }
    ]
  },
  {
    "tag_name": "v25.12.6",
    "name": "OpenWrt 25.12.6",
    "assets": [
      {
        "name": "kmod-amneziawg_25.12.6_6.12.112_mediatek_filogic_aarch64_cortex-a53.apk",
        "browser_download_url": "https://mock.gh/dl/kmod-amneziawg_25.12.6_6.12.112_mediatek_filogic_aarch64_cortex-a53.apk"
      }
    ]
  }
]
JSON

# 2. vendor/auto-kmod (проверка через SHA256SUMS ассет в релизе, размещённый ПОСЛЕ .apk!)
cat > "${MOCK_GH_DIR}/releases_vendor_auto-kmod.json" <<'JSON'
[
  {
    "tag_name": "openwrt-25.12.7",
    "name": "25.12.7",
    "assets": [
      {
        "name": "kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk",
        "browser_download_url": "https://mock.gh/dl/kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk"
      },
      {
        "name": "SHA256SUMS",
        "browser_download_url": "https://mock.gh/dl/SHA256SUMS-auto-kmod"
      }
    ]
  }
]
JSON

# 3. vendor/gh-exact-tool (проверка через sidecar .apk.sha256, должен выбрать 1.4.0, а не 1.5.0!)
cat > "${MOCK_GH_DIR}/releases_vendor_gh-exact-tool.json" <<'JSON'
[
  {
    "tag_name": "v1.5.0",
    "name": "v1.5.0",
    "assets": [
      {
        "name": "gh-exact-tool-1.5.0-r1-aarch64_cortex-a53.apk",
        "browser_download_url": "https://mock.gh/dl/gh-exact-tool-1.5.0-r1-aarch64_cortex-a53.apk"
      }
    ]
  },
  {
    "tag_name": "v1.4.0",
    "name": "v1.4.0",
    "assets": [
      {
        "name": "gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk",
        "browser_download_url": "https://mock.gh/dl/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk"
      },
      {
        "name": "gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk.sha256",
        "browser_download_url": "https://mock.gh/dl/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk.sha256"
      }
    ]
  }
]
JSON

# 4. vendor/bad-kmod (валидный digest, но несовместимый vermagic ядра)
cat > "${MOCK_GH_DIR}/releases_vendor_bad-kmod.json" <<JSON
[
  {
    "tag_name": "v25.12.7",
    "name": "v25.12.7",
    "assets": [
      {
        "name": "kmod-bad-vermagic_25.12.7_6.12.115_mediatek_filogic.apk",
        "digest": "sha256:${SHA_BAD}",
        "browser_download_url": "https://mock.gh/dl/kmod-bad-vermagic_25.12.7_6.12.115_mediatek_filogic.apk"
      }
    ]
  }
]
JSON

# 5. vendor/old-kmod (НЕ обновлён до 25.12.7 — на GitHub есть только старый релиз 25.12.6)
cat > "${MOCK_GH_DIR}/releases_vendor_old-kmod.json" <<'JSON'
[
  {
    "tag_name": "v25.12.6",
    "name": "OpenWrt 25.12.6",
    "assets": [
      {
        "name": "kmod-not-updated_25.12.6_6.12.112_mediatek_filogic_aarch64_cortex-a53.apk",
        "browser_download_url": "https://mock.gh/dl/kmod-not-updated_25.12.6_6.12.112_mediatek_filogic_aarch64_cortex-a53.apk"
      }
    ]
  }
]
JSON

# --- Мок curl (обрабатывает GitHub API и скачивание ассетов) ---
cat > "${MOCK_BIN}/curl" <<EOF
#!/bin/sh
OUT=""
URL=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) OUT="\$2"; shift 2 ;;
        -H|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) URL="\$1"; shift ;;
    esac
done

case "\$URL" in
    *"/repos/Slava-Shchipunov/awg-openwrt/releases/tags/v25.12.7"*|*"/repos/slava-shchipunov/awg-openwrt/releases/tags/v25.12.7"*)
        cp "${MOCK_GH_DIR}/releases_Slava-Shchipunov_awg-openwrt.json" "\$OUT"
        exit 0
        ;;
    *"/repos/Slava-Shchipunov/awg-openwrt/releases"*|*"/repos/slava-shchipunov/awg-openwrt/releases"*)
        cp "${MOCK_GH_DIR}/releases_Slava-Shchipunov_awg-openwrt.json" "\$OUT"
        exit 0
        ;;
    *"/repos/vendor/auto-kmod/releases/tags/"*)
        exit 1
        ;;
    *"/repos/vendor/auto-kmod/releases"*)
        cp "${MOCK_GH_DIR}/releases_vendor_auto-kmod.json" "\$OUT"
        exit 0
        ;;
    *"/repos/vendor/gh-exact-tool/releases"*)
        cp "${MOCK_GH_DIR}/releases_vendor_gh-exact-tool.json" "\$OUT"
        exit 0
        ;;
    *"/repos/vendor/bad-kmod/releases/tags/"*)
        exit 1
        ;;
    *"/repos/vendor/bad-kmod/releases"*)
        cp "${MOCK_GH_DIR}/releases_vendor_bad-kmod.json" "\$OUT"
        exit 0
        ;;
    *"/repos/vendor/old-kmod/releases/tags/"*)
        exit 1
        ;;
    *"/repos/vendor/old-kmod/releases"*)
        cp "${MOCK_GH_DIR}/releases_vendor_old-kmod.json" "\$OUT"
        exit 0
        ;;
    https://mock.gh/dl/*)
        bn="\$(basename "\$URL")"
        if [ -f "${MOCK_GH_DIR}/\${bn}" ]; then
            cp "${MOCK_GH_DIR}/\${bn}" "\$OUT"
            exit 0
        fi
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "${MOCK_BIN}/curl"

# --- Мок jsonfilter ---
cat > "${MOCK_BIN}/jsonfilter" <<'EOF'
#!/usr/bin/env python3
import json, re, sys

args = sys.argv[1:]
inp = None
expr = None
i = 0
while i < len(args):
    if args[i] == "-i":
        inp = args[i+1]; i += 2
    elif args[i] == "-e":
        expr = args[i+1]; i += 2
    else:
        i += 1

with open(inp) as f:
    data = json.load(f)

cur = data
tokens = re.findall(r'\["([^"]+)"\]|\.([^.\[]+)', expr.lstrip("@"))
for t in tokens:
    key = t[0] or t[1]
    if isinstance(cur, dict) and key in cur:
        cur = cur[key]
    else:
        sys.exit(1)

if isinstance(cur, (dict, list)):
    print(json.dumps(cur))
else:
    print(cur)
EOF
chmod +x "${MOCK_BIN}/jsonfilter"

# --- Мок ubus ---
cat > "${MOCK_BIN}/ubus" <<EOF
#!/bin/sh
STATE="${MOCK_STATE}"
if [ "\$1" = "list" ]; then
    printf 'system\nservice\nnetwork.interface\nnetwork.wireless\n'
    exit 0
fi
if [ "\$1" = "call" ] && [ "\$2" = "system" ] && [ "\$3" = "board" ]; then
    V="\$(cat "\${STATE}/version")"
    R="\$(cat "\${STATE}/revision")"
    K="\$(cat "\${STATE}/kernel")"
    B="\$(cat "\${STATE}/board_name")"
    cat <<JSON
{
  "kernel": "\${K}",
  "hostname": "Router",
  "model": "GL.iNet GL-MT6000",
  "board_name": "\${B}",
  "release": {
    "distribution": "OpenWrt",
    "version": "\${V}",
    "revision": "\${R}",
    "target": "mediatek/filogic"
  }
}
JSON
    exit 0
fi
if [ "\$1" = "call" ] && [ "\$2" = "service" ] && [ "\$3" = "list" ]; then
    printf '{\n'
    first=1
    while IFS= read -r svc; do
        [ -n "\$svc" ] || continue
        [ "\$first" -eq 0 ] && printf ',\n'
        first=0
        printf '\t"%s": {\n\t\t"instances": {\n\t\t\t"main": {\n\t\t\t\t"running": true\n\t\t\t}\n\t\t}\n\t}' "\$svc"
    done < "\${STATE}/running_svcs"
    printf '\n}\n'
    exit 0
fi
if [ "\$1" = "call" ] && [ "\$2" = "network.interface" ] && [ "\$3" = "dump" ]; then
    cat <<'JSON'
{
  "interface": [
    { "interface": "lan", "up": true, "proto": "static", "ipv4-address": [{"address": "192.168.1.1"}] },
    { "interface": "wan", "up": true, "proto": "dhcp", "ipv4-address": [{"address": "203.0.113.10"}] }
  ]
}
JSON
    exit 0
fi
if [ "\$1" = "call" ] && [ "\$2" = "network.wireless" ] && [ "\$3" = "status" ]; then
    cat <<'JSON'
{
  "radio0": { "up": true, "disabled": false, "interfaces": [{"section": "default_radio0"}] }
}
JSON
    exit 0
fi
EOF
chmod +x "${MOCK_BIN}/ubus"

# --- Мок uci ---
cat > "${MOCK_BIN}/uci" <<EOF
#!/bin/sh
if [ "\$1" = "show" ]; then
    if [ -n "\${2:-}" ]; then
        [ -f "${FAKE_ETC}/config/\$2" ] || exit 1
        printf '%s.@section[0]=section\n' "\$2"
    else
        printf 'dhcp.@dnsmasq[0].local='\''/lan/'\''\n'
        printf 'network.lan.proto='\''static'\''\n'
        printf 'system.@system[0].hostname='\''Router'\''\n'
        [ -f "${MOCK_STATE}/uci_extra" ] && cat "${MOCK_STATE}/uci_extra"
    fi
fi
EOF
chmod +x "${MOCK_BIN}/uci"

# --- Мок apk (поддержка --print-arch, info -w, info -R, adbdump, fetch pkg=ver, fail_install_pkg) ---
cat > "${MOCK_BIN}/apk" <<EOF
#!/bin/sh
STATE="${MOCK_STATE}"
REPO_FILE=""
ALLOW_UNTRUSTED=0
while [ \$# -gt 0 ]; do
    case "\$1" in
        --no-cache|--update-cache|-U|--no-network) shift ;;
        --allow-untrusted) ALLOW_UNTRUSTED=1; shift ;;
        --repositories-file) REPO_FILE="\$2"; shift 2 ;;
        *) break ;;
    esac
done
case "\${1:-}" in
    --print-arch)
        printf 'aarch64_cortex-a53\n'
        exit 0
        ;;
    adbdump)
        if grep -q 'CORRUPT_NO_META' "\$2" 2>/dev/null; then
            exit 1
        fi
        cat "\$2"
        exit 0
        ;;
    info)
        if [ "\${2:-}" = "-e" ]; then
            awk -v p="\$3" '\$1 == p { found=1; exit } END { exit(found ? 0 : 1) }' "\${STATE}/installed_pkgs"
            exit \$?
        elif [ "\${2:-}" = "-w" ]; then
            case "\$3" in
                kmod-auto-gh)
                    printf 'kmod-auto-gh webpage:\nhttps://github.com/vendor/auto-kmod\n'
                    ;;
                gh-exact-tool)
                    printf 'gh-exact-tool webpage:\nhttps://github.com/vendor/gh-exact-tool\n'
                    ;;
                kmod-bad-vermagic)
                    printf 'kmod-bad-vermagic webpage:\nhttps://github.com/vendor/bad-kmod\n'
                    ;;
                kmod-not-updated)
                    printf 'kmod-not-updated webpage:\nhttps://github.com/vendor/old-kmod\n'
                    ;;
                *)
                    printf '%s webpage:\nhttps://example.org/\n' "\$3"
                    ;;
            esac
        elif [ "\${2:-}" = "-R" ]; then
            case "\$3" in
                zapret)
                    printf 'zapret-70.2-r1 depends on:\nlibc\nlibcustom\nso:libm.so\n'
                    ;;
                libcustom)
                    # Вложенная транзитивная зависимость уровня 2!
                    printf 'libcustom-1.0-r1 depends on:\nlibc\nlibnested\n'
                    ;;
                kmod-*)
                    printf '%s depends on:\nkernel=6.12.112~oldvermagic-r1\n' "\$3"
                    ;;
                *)
                    printf '%s depends on:\nlibc\n' "\$3"
                    ;;
            esac
        else
            awk '{ print \$1 }' "\${STATE}/installed_pkgs"
        fi
        ;;
    list)
        cat "\${STATE}/installed_pkgs"
        ;;
    update)
        printf 'OK: updated\n'
        ;;
    fetch)
        shift
        out="."
        while [ \$# -gt 0 ]; do
            case "\$1" in
                --output|-o) out="\$2"; shift 2 ;;
                --repositories-file) REPO_FILE="\$2"; shift 2 ;;
                --allow-untrusted) ALLOW_UNTRUSTED=1; shift ;;
                --no-cache) shift ;;
                *) spec="\$1"; shift ;;
            esac
        done
        if [ -n "\${REPO_FILE}" ] && grep -q 'github.io' "\${REPO_FILE}" 2>/dev/null && [ "\${ALLOW_UNTRUSTED}" -eq 0 ]; then
            printf 'WARNING: fetching %s: UNTRUSTED signature\n' "\$(cat "\${REPO_FILE}")" >&2
            exit 1
        fi
        case "\$spec" in
            zapret=70.2-r1)
                cat > "\${out}/zapret-70.2-r1.apk" <<'APK'
name: zapret
version: 70.2-r1
arch: aarch64_cortex-a53
depends:
  - libc
  - libcustom
APK
                exit 0
                ;;
            zapret)
                cat > "\${out}/zapret-71.0-r1.apk" <<'APK'
name: zapret
version: 71.0-r1
arch: aarch64_cortex-a53
APK
                exit 0
                ;;
            libcustom=1.0-r1|libcustom)
                cat > "\${out}/libcustom-1.0-r1.apk" <<'APK'
name: libcustom
version: 1.0-r1
arch: aarch64_cortex-a53
depends:
  - libc
  - libnested
APK
                exit 0
                ;;
            libnested=0.3-r1|libnested)
                cat > "\${out}/libnested-0.3-r1.apk" <<'APK'
name: libnested
version: 0.3-r1
arch: aarch64_cortex-a53
APK
                exit 0
                ;;
            *)
                exit 1
                ;;
        esac
        ;;
    add)
        shift
        fail_pat=""
        [ -f "\${STATE}/fail_install_pkg" ] && fail_pat="\$(cat "\${STATE}/fail_install_pkg")"
        # Если в пакетном вызове есть проблемный пакет — имитируем ошибку пакетной установки
        if [ -n "\$fail_pat" ]; then
            for arg in "\$@"; do
                case "\$arg" in
                    *"\${fail_pat}"*) exit 1 ;;
                esac
            done
        fi
        while [ \$# -gt 0 ]; do
            case "\$1" in
                --no-network|--allow-untrusted|--update-cache|-U) shift ;;
                *.apk)
                    p="\$(awk '/^name:/ { print \$2; exit }' "\$1")"
                    v="\$(awk '/^version:/ { print \$2; exit }' "\$1")"
                    [ -n "\$p" ] || p="\$(basename "\$1" | sed 's/[-_][0-9].*//')"
                    [ -n "\$v" ] || v="1.0-r1"
                    awk -v p="\$p" '\$1 != p { print }' "\${STATE}/installed_pkgs" > "\${STATE}/installed_pkgs.tmp"
                    printf '%s %s\n' "\$p" "\$v" >> "\${STATE}/installed_pkgs.tmp"
                    mv "\${STATE}/installed_pkgs.tmp" "\${STATE}/installed_pkgs"
                    shift
                    ;;
                *)
                    printf '%s 1.0-r1\n' "\$1" >> "\${STATE}/installed_pkgs"
                    shift
                    ;;
            esac
        done
        exit 0
        ;;
esac
EOF
chmod +x "${MOCK_BIN}/apk"

# --- Мок sysupgrade (реально пакует /etc/config и все пути из sysupgrade.conf от корня '/') ---
cat > "${MOCK_BIN}/sysupgrade" <<EOF
#!/bin/sh
case "\$1" in
    --create-backup|-b)
        dest="\$2"
        list_f="${FAKE_TMP}/mock-sysupgrade-pack-\$\$.list"
        : > "\$list_f"
        printf '%s\n' "${FAKE_ETC}/config" | sed 's|^/||' >> "\$list_f"
        printf '%s\n' "${FAKE_ETC}/sysupgrade.conf" | sed 's|^/||' >> "\$list_f"
        if [ -f "${FAKE_ETC}/sysupgrade.conf" ]; then
            while IFS= read -r line; do
                case "\$line" in ""|\#*) continue ;; esac
                if [ -e "\$line" ] || [ -L "\$line" ]; then
                    printf '%s\n' "\$line" | sed 's|^/||' >> "\$list_f"
                fi
            done < "${FAKE_ETC}/sysupgrade.conf"
        fi
        tar -czf "\$dest" -C / -T "\$list_f"
        rc=\$?
        rm -f "\$list_f"
        exit \$rc
        ;;
    -l|--list-backup)
        printf '%s/config/system\n' "${FAKE_ETC}"
        printf '%s/config/network\n' "${FAKE_ETC}"
        printf '%s/custom-script.sh\n' "${FAKE_ETC}"
        if grep -q "${FAKE_BASE}" "${FAKE_ETC}/sysupgrade.conf" 2>/dev/null; then
            printf '%s/openwrt-upgrader.sh\n' "${FAKE_BASE}"
            printf '%s/state/status.env\n' "${FAKE_BASE}"
        fi
        if grep -q "${FAKE_BIN_LINK}" "${FAKE_ETC}/sysupgrade.conf" 2>/dev/null; then
            printf '%s\n' "${FAKE_BIN_LINK}"
        fi
        ;;
esac
EOF
chmod +x "${MOCK_BIN}/sysupgrade"

# --- Мок owut (записывает аргументы в owut_calls.log и поддерживает разные --version-to) ---
cat > "${MOCK_BIN}/owut" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "${MOCK_STATE}/owut_calls.log"
SUB="\$1"
shift || true
REMOVE=""
VER_TO="25.12.7"
IMAGE="${FAKE_TMP}/firmware.bin"
while [ \$# -gt 0 ]; do
    case "\$1" in
        --version) printf 'owut 2026.11.08\n'; exit 0 ;;
        --remove|-r) REMOVE="\$2"; shift 2 ;;
        --image|-i) IMAGE="\$2"; shift 2 ;;
        --version-to|-V) VER_TO="\$2"; shift 2 ;;
        --repositories-mode|--add|-a|--ignored-defaults|--ignored-changes|--rootfs-size) shift 2 ;;
        *) shift ;;
    esac
done

ESC="\$(printf '\033')"
case "\$SUB" in
    check)
        CUR_V="\$(cat "${MOCK_STATE}/version")"
        CUR_R="\$(cat "${MOCK_STATE}/revision")"
        CUR_K="\$(cat "${MOCK_STATE}/kernel")"
        printf 'Version-from %s %s (kernel %s)\n' "\$CUR_V" "\$CUR_R" "\$CUR_K"
        if [ "\$VER_TO" = "25.12.8" ]; then
            printf 'Version-to   25.12.8 r33500-9999999999 (kernel 6.12.118)\n'
            printf '12 packages are out-of-date\n'
            printf 'It is safe to proceed with an upgrade\n'
            exit 0
        fi
        printf 'Version-to   %s r33400-abcdef1234 (kernel 6.12.115)\n' "\$VER_TO"
        if [ -z "\$REMOVE" ]; then
            printf '%s[31mzapret%s[0m   70.2-r1  missing to-version\n' "\$ESC" "\$ESC"
            printf '%s[31mcustom-vpn%s[0m 2.1-r1 missing to-version\n' "\$ESC" "\$ESC"
            printf '%s[31mgh-exact-tool%s[0m 1.4.0-r1 missing to-version\n' "\$ESC" "\$ESC"
            printf '%s[31mkmod-amneziawg%s[0m 6.12.112.1.0.20260101-r1 missing to-version\n' "\$ESC" "\$ESC"
            printf '%s[31mkmod-auto-gh%s[0m 6.12.112.0.5-r1 missing to-version\n' "\$ESC" "\$ESC"
            if [ -f "${MOCK_STATE}/enable_bad_kmod" ]; then
                printf '%s[31mkmod-bad-vermagic%s[0m 6.12.112.0.1-r1 missing to-version\n' "\$ESC" "\$ESC"
            fi
            if [ -f "${MOCK_STATE}/enable_old_kmod" ]; then
                printf '%s[31mkmod-not-updated%s[0m 6.12.112.0.9-r1 missing to-version\n' "\$ESC" "\$ESC"
            fi
            printf 'packages missing in target version, DO NOT UPGRADE!\n'
            exit 1
        fi
        printf '18 packages are out-of-date\n'
        printf 'It is safe to proceed with an upgrade\n'
        exit 0
        ;;
    download)
        printf 'Building image on ASU server...\n'
        printf 'FAKE_FIRMWARE_%s\n' "\$VER_TO" > "\$IMAGE"
        if [ "\$VER_TO" = "25.12.8" ]; then
            cat > "${FAKE_TMP}/firmware-manifest.json" <<'JSON'
{
  "version_number": "25.12.8",
  "version_code": "r33500-9999999999",
  "manifest": {
    "base-files": "1660-r1",
    "dnsmasq": "2.93-r2",
    "dropbear": "2026.91-r1",
    "kernel": "6.12.118~cafebabe-r1",
    "libc": "1.2.5-r1",
    "owut": "2026.11.08-r1",
    "zapret": "70.2-r1",
    "custom-vpn": "2.1-r1",
    "gh-exact-tool": "1.4.0-r1",
    "kmod-amneziawg": "6.12.118.1.0-r1",
    "kmod-auto-gh": "6.12.118.0.6-r1"
  }
}
JSON
        else
            cat > "${FAKE_TMP}/firmware-manifest.json" <<'JSON'
{
  "version_number": "25.12.7",
  "version_code": "r33400-abcdef1234",
  "manifest": {
    "base-files": "1650-r1",
    "dnsmasq": "2.93-r1",
    "dropbear": "2026.91-r1",
    "kernel": "6.12.115~deadbeef-r1",
    "libc": "1.2.5-r1",
    "owut": "2026.11.08-r1"
  }
}
JSON
        fi
        sha256sum "\$IMAGE" > "${FAKE_TMP}/firmware.sha256sums"
        exit 0
        ;;
    verify)
        [ -s "\$IMAGE" ] || exit 1
        printf 'Checks complete, image is valid.\n'
        exit 0
        ;;
    install)
        printf 'Installing %s and rebooting...\n' "\$IMAGE"
        printf '1\n' > "${MOCK_STATE}/flashed"
        exit 0
        ;;
esac
EOF
chmod +x "${MOCK_BIN}/owut"

# --- Моки сети / логов / reboot ---
cat > "${MOCK_BIN}/ping" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "${MOCK_BIN}/nslookup" <<'EOF'
#!/bin/sh
printf 'Address: 139.59.209.225\n'
exit 0
EOF
cat > "${MOCK_BIN}/ip" <<'EOF'
#!/bin/sh
printf 'default via 203.0.113.1 dev wan\n'
EOF
cat > "${MOCK_BIN}/logread" <<'EOF'
#!/bin/sh
printf 'Mon Dec 21 21:40:00 2026 daemon.info procd: - init complete -\n'
EOF
cat > "${MOCK_BIN}/reboot" <<EOF
#!/bin/sh
printf '1\n' > "${MOCK_STATE}/reboot_called"
exit 0
EOF
chmod +x "${MOCK_BIN}/ping" "${MOCK_BIN}/nslookup" "${MOCK_BIN}/ip" "${MOCK_BIN}/logread" "${MOCK_BIN}/reboot"

export PATH="${MOCK_BIN}:${PATH}"
export UPGRADER_BASE_DIR="${FAKE_BASE}"
export UPGRADER_ETC_DIR="${FAKE_ETC}"
export UPGRADER_TMP_DIR="${FAKE_TMP}"
export UPGRADER_BIN_LINK="${FAKE_BIN_LINK}"
export UPGRADER_SKIP_ROOT_CHECK=1

echo "=== [TEST 0] POSIX shell syntax check ==="
${TEST_SHELL:-/bin/dash} -n "${UPGRADER}"
echo "PASS: syntax clean under ${TEST_SHELL:-/bin/dash}"

echo "=== [TEST 1] install (config.env, sources.conf, BIN_LINK in sysupgrade.conf) ==="
${TEST_SHELL:-/bin/dash} "${UPGRADER}" install
[ -f "${FAKE_BASE}/sources.conf" ]
[ -f "${FAKE_BASE}/config.env" ]
[ -L "${FAKE_BIN_LINK}" ]
grep -qx "${FAKE_BIN_LINK}" "${FAKE_ETC}/sysupgrade.conf"
echo "PASS: install + BIN_LINK managed in sysupgrade.conf"

cat > "${FAKE_BASE}/config.env" <<'EOF'
BOOT_SETTLE_DELAY=0
AUDIT_SETTLE_DELAY=0
WAN_WAIT_TIMEOUT=5
MIN_FREE_TMP_KB=1
MIN_FREE_FLASH_KB=1
EOF

# Кладём custom-vpn версии 2.1-r1 (установленной) и 2.2-r1 (более новой) в custom-apks + .sha256
cat > "${FAKE_BASE}/custom-apks/custom-vpn-2.1-r1.apk" <<'EOF'
name: custom-vpn
version: 2.1-r1
arch: aarch64_cortex-a53
EOF
printf '%s  custom-vpn-2.1-r1.apk\n' "$(sha256_of "${FAKE_BASE}/custom-apks/custom-vpn-2.1-r1.apk")" \
    > "${FAKE_BASE}/custom-apks/custom-vpn-2.1-r1.apk.sha256"

cat > "${FAKE_BASE}/custom-apks/custom-vpn-2.2-r1.apk" <<'EOF'
name: custom-vpn
version: 2.2-r1
arch: aarch64_cortex-a53
EOF
printf '%s  custom-vpn-2.2-r1.apk\n' "$(sha256_of "${FAKE_BASE}/custom-apks/custom-vpn-2.2-r1.apk")" \
    > "${FAKE_BASE}/custom-apks/custom-vpn-2.2-r1.apk.sha256"

echo "=== [TEST 2A] Negative: cross-branch target (26.01.0 / 24.10.8) MUST be blocked by default ==="
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 26.01.0; then
    echo "FAIL: should have rejected cross-branch target 26.01.0!"
    exit 1
fi
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 24.10.8; then
    echo "FAIL: should have rejected cross-branch target 24.10.8!"
    exit 1
fi
echo "PASS: strict 25.12.x branch lock enforced"

echo "=== [TEST 2B] Negative (Critical #1): fake APK without apk adbdump metadata MUST be rejected ==="
# Без sources.conf для kmod-amneziawg проверяем строго custom-apks!
cat > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk" <<'EOF'
CORRUPT_NO_META
EOF
printf '%s  kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk\n' \
    "$(sha256_of "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk")" \
    > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 25.12.7; then
    echo "FAIL: accepted APK without readable metadata by filename!"
    exit 1
fi
echo "PASS: APK without metadata strictly rejected (no filename fallback)"

echo "=== [TEST 2C] Negative (Critical #1): APK with wrong internal name MUST be rejected ==="
cat > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk" <<'EOF'
name: kmod-spoofed-pkg
version: 6.12.115.1.0-r1
arch: aarch64_cortex-a53
depends:
  - kernel=6.12.115~deadbeef-r1
EOF
printf '%s  kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk\n' \
    "$(sha256_of "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk")" \
    > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 25.12.7; then
    echo "FAIL: accepted APK with mismatched internal name!"
    exit 1
fi
echo "PASS: APK with wrong internal name rejected"

echo "=== [TEST 2D] Negative + Positive (Critical #2 + Issue #8): local _v25.12.7_ APK requires valid SHA-256 ==="
cat > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk" <<'EOF'
name: kmod-amneziawg
version: 6.12.115.1.0.20260301-r1
arch: aarch64_cortex-a53
depends:
  - kernel=6.12.115~deadbeef-r1
EOF
# 1) Без .sha256 — должен отклонить!
rm -f "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 25.12.7; then
    echo "FAIL: accepted unverified local APK without SHA-256!"
    exit 1
fi
# 2) С неверным .sha256 — должен отклонить!
printf 'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk\n' \
    > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 25.12.7; then
    echo "FAIL: accepted local APK with wrong SHA-256!"
    exit 1
fi
# 3) С валидным .sha256 — должен найти и принять _v25.12.7_ APK!
printf '%s  kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk\n' \
    "$(sha256_of "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk")" \
    > "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" check -V 25.12.7
echo "PASS: local _v25.12.7_ AWG APK rejected without/with bad SHA-256 and accepted with valid SHA-256!"

# Убираем локальный kmod-amneziawg и подключаем GitHub-источник, чтобы проверить GitHub digest flow
rm -f "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk" \
      "${FAKE_BASE}/custom-apks/kmod-amneziawg_v25.12.7_aarch64_cortex-a53_mediatek_filogic.apk.sha256"
printf 'kmod-amneziawg | github | Slava-Shchipunov/awg-openwrt\n' >> "${FAKE_BASE}/sources.conf"

echo "=== [TEST 2E] Negative: unreleased kmod (only 25.12.6 on GitHub) MUST stop BEFORE firmware build ==="
touch "${MOCK_STATE}/enable_old_kmod"
rm -f "${FAKE_TMP}/firmware.bin" "${MOCK_STATE}/flashed"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --yes --allow-missing-download -V 25.12.7; then
    echo "FAIL: should have aborted BEFORE build when kmod is not updated to 25.12.7!"
    exit 1
fi
[ ! -f "${FAKE_TMP}/firmware.bin" ]
[ ! -f "${MOCK_STATE}/flashed" ]
rm -f "${MOCK_STATE}/enable_old_kmod"
echo "PASS: unreleased kmod stopped BEFORE building firmware"

echo "=== [TEST 2F] Negative: incompatible kmod vermagic MUST abort BEFORE flashing ==="
touch "${MOCK_STATE}/enable_bad_kmod"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --yes --allow-missing-download -V 25.12.7; then
    echo "FAIL: should have aborted on bad vermagic!"
    exit 1
fi
[ ! -f "${FAKE_TMP}/firmware.bin" ]
[ ! -f "${MOCK_STATE}/flashed" ]
rm -f "${MOCK_STATE}/enable_bad_kmod"
echo "PASS: bad vermagic kmod rejected BEFORE flashing & removed firmware image"

echo "=== [TEST 3] start --dry-run (owut --repositories-mode disable, GitHub digest/SHA256SUMS, transitive deps) ==="
: > "${MOCK_STATE}/owut_calls.log"
${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --dry-run -V 25.12.7
[ ! -f "${MOCK_STATE}/flashed" ]
# Проверяем --repositories-mode disable в owut check и download (Issue #5)
grep -q -- '^check .*--repositories-mode disable' "${MOCK_STATE}/owut_calls.log"
grep -q -- '^download .*--repositories-mode disable' "${MOCK_STATE}/owut_calls.log"
# Проверяем все подготовленные APK, включая транзитивную зависимость libnested (Issue #9)
[ -f "${FAKE_BASE}/packages/kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk" ]
[ -f "${FAKE_BASE}/packages/kmod-auto-gh-6.12.115-r1-mediatek-filogic-aarch64_cortex-a53.apk" ]
[ -f "${FAKE_BASE}/packages/zapret-70.2-r1.apk" ]
[ ! -f "${FAKE_BASE}/packages/zapret-71.0-r1.apk" ]
[ -f "${FAKE_BASE}/packages/libcustom-1.0-r1.apk" ]
[ -f "${FAKE_BASE}/packages/libnested-0.3-r1.apk" ]
[ -f "${FAKE_BASE}/packages/custom-vpn-2.1-r1.apk" ]
[ ! -f "${FAKE_BASE}/packages/custom-vpn-2.2-r1.apk" ]
[ -f "${FAKE_BASE}/packages/gh-exact-tool-1.4.0-r1-aarch64_cortex-a53.apk" ]
# Проверяем, что создан локальный манифест packages.sha256 со всеми 7 пакетами (Critical #2)
[ -s "${FAKE_BASE}/state/packages.sha256" ]
[ "$(wc -l < "${FAKE_BASE}/state/packages.sha256" | tr -d ' ')" -eq 7 ]
echo "PASS: --repositories-mode disable, SHA-256 verification, packages.sha256 manifest, and transitive libnested!"

echo "=== [TEST 4] start --yes (verifies real sysupgrade archive unpack + SHA-256 before flash) ==="
${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --yes -V 25.12.7
[ -f "${MOCK_STATE}/flashed" ]
grep -q "STAGE='POST_FLASH_INSTALL'" "${FAKE_BASE}/state/status.env"
grep -q "EXPECTED_BOARD_NAME='glinet,gl-mt6000'" "${FAKE_BASE}/state/status.env"
grep -q "TARGET_KERNEL_PKG_VER='6.12.115~deadbeef-r1'" "${FAKE_BASE}/state/status.env"
echo "PASS: pre-flash archive unpack & SHA-256 verification passed, flashed"

# Сохраняем копию status.env и packages/ для негативных тестов Стадии 2
cp "${FAKE_BASE}/state/status.env" "${TEST_ROOT}/status_post_flash.env"
cp -r "${FAKE_BASE}/packages" "${TEST_ROOT}/packages_backup"
cp "${MOCK_STATE}/installed_pkgs" "${TEST_ROOT}/installed_old.txt"

echo "=== [TEST 4A] Negative (Critical #3): Stage 2 MUST block install if router booted into OLD firmware 25.12.6 ==="
rm -f "${MOCK_STATE}/reboot_called"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume; then
    echo "FAIL: Stage 2 should have blocked installation on old 25.12.6 firmware!"
    exit 1
fi
grep -q "STAGE='POST_FLASH_MISMATCH'" "${FAKE_BASE}/state/status.env"
[ ! -e "${FAKE_ETC}/rc.d/S99openwrt-upgrader" ]
[ ! -f "${MOCK_STATE}/reboot_called" ]
echo "PASS: Stage 2 blocked on old firmware (POST_FLASH_MISMATCH)"

echo "=== [TEST 4B] Negative (Critical #3): Stage 2 MUST block install on board_name or kernel ABI mismatch ==="
printf '25.12.7\n' > "${MOCK_STATE}/version"
printf 'r33400-abcdef1234\n' > "${MOCK_STATE}/revision"
printf '6.12.115\n' > "${MOCK_STATE}/kernel"
printf 'other,wrong-board\n' > "${MOCK_STATE}/board_name"
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1650-r1
dnsmasq 2.93-r1
dropbear 2026.91-r1
kernel 6.12.115~deadbeef-r1
owut 2026.11.08-r1
EOF
cp "${TEST_ROOT}/status_post_flash.env" "${FAKE_BASE}/state/status.env"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume; then
    echo "FAIL: Stage 2 should have blocked on board_name mismatch!"
    exit 1
fi
grep -q "STAGE='POST_FLASH_MISMATCH'" "${FAKE_BASE}/state/status.env"

# Теперь верный board_name, но другой kernel ABI
printf 'glinet,gl-mt6000\n' > "${MOCK_STATE}/board_name"
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1650-r1
dnsmasq 2.93-r1
dropbear 2026.91-r1
kernel 6.12.115~DIFFERENT-r1
owut 2026.11.08-r1
EOF
cp "${TEST_ROOT}/status_post_flash.env" "${FAKE_BASE}/state/status.env"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume; then
    echo "FAIL: Stage 2 should have blocked on TARGET_KERNEL_PKG_VER mismatch!"
    exit 1
fi
grep -q "STAGE='POST_FLASH_MISMATCH'" "${FAKE_BASE}/state/status.env"
echo "PASS: Stage 2 blocked on board_name and TARGET_KERNEL_PKG_VER mismatch"

echo "=== [TEST 4C] Negative (Critical #2): Stage 2 MUST block install if staged APK was tampered after reboot ==="
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1650-r1
dnsmasq 2.93-r1
dropbear 2026.91-r1
kernel 6.12.115~deadbeef-r1
owut 2026.11.08-r1
EOF
cp "${TEST_ROOT}/status_post_flash.env" "${FAKE_BASE}/state/status.env"
printf '# tampered\n' >> "${FAKE_BASE}/packages/zapret-70.2-r1.apk"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume; then
    echo "FAIL: Stage 2 should have blocked on tampered APK SHA-256!"
    exit 1
fi
grep -q "STAGE='APK_CHECKSUM_FAILED'" "${FAKE_BASE}/state/status.env"
[ ! -f "${MOCK_STATE}/reboot_called" ]
# Восстанавливаем неповреждённые .apk
rm -rf "${FAKE_BASE}/packages"
cp -r "${TEST_ROOT}/packages_backup" "${FAKE_BASE}/packages"
echo "PASS: Stage 2 blocked tampered APK after reboot (APK_CHECKSUM_FAILED)"

echo "=== [TEST 4D] Negative (Critical #4): partial install failure MUST cancel 2nd reboot & disable auto-resume ==="
cp "${TEST_ROOT}/status_post_flash.env" "${FAKE_BASE}/state/status.env"
printf 'gh-exact-tool\n' > "${MOCK_STATE}/fail_install_pkg"
rm -f "${MOCK_STATE}/reboot_called"
if ${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume; then
    echo "FAIL: Stage 2 should have returned error on partial install failure!"
    exit 1
fi
grep -q "STAGE='PACKAGE_INSTALL_FAILED'" "${FAKE_BASE}/state/status.env"
[ ! -e "${FAKE_ETC}/rc.d/S99openwrt-upgrader" ]
[ ! -f "${MOCK_STATE}/reboot_called" ]
rm -f "${MOCK_STATE}/fail_install_pkg"
echo "PASS: partial install failure canceled 2nd reboot (PACKAGE_INSTALL_FAILED)"

echo "=== [TEST 4E] Happy path Stage 2 -> Reboot #2 -> Stage 3 Audit ==="
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1650-r1
dnsmasq 2.93-r1
dropbear 2026.91-r1
kernel 6.12.115~deadbeef-r1
owut 2026.11.08-r1
EOF
cp "${TEST_ROOT}/status_post_flash.env" "${FAKE_BASE}/state/status.env"
rm -f "${FAKE_ETC}/rc.d/S50zapret" "${MOCK_STATE}/reboot_called"

${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume
grep -q "STAGE='POST_INSTALL_AUDIT'" "${FAKE_BASE}/state/status.env"
grep -q "INSTALLED_EXTRA_COUNT='7'" "${FAKE_BASE}/state/status.env"
grep -q "FAILED_EXTRA_COUNT='0'" "${FAKE_BASE}/state/status.env"
[ -f "${MOCK_STATE}/reboot_called" ]

# Имитируем 2-ю перезагрузку -> аудит
${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" resume
grep -q "STAGE='COMPLETED'" "${FAKE_BASE}/state/status.env"

REPORT="$(${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" report)"
printf '%s\n' "${REPORT}"
printf '%s\n' "${REPORT}" | grep -q 'Модуль ядра установлен под новое ядро: kmod-amneziawg'
printf '%s\n' "${REPORT}" | grep -q 'Модуль ядра установлен под новое ядро: kmod-auto-gh'
printf '%s\n' "${REPORT}" | grep -q 'Отложенный пакет установлен в исходной версии: zapret (70.2-r1'
printf '%s\n' "${REPORT}" | grep -q 'Отложенный пакет установлен в исходной версии: custom-vpn (2.1-r1'
printf '%s\n' "${REPORT}" | grep -q 'Отложенный пакет установлен в исходной версии: gh-exact-tool (1.4.0-r1'
printf '%s\n' "${REPORT}" | grep -q 'FAIL=0'

echo "=== [TEST 5] Repeat upgrade (Issue #6): old status.env MUST NOT overwrite new -V 25.12.8 ==="
# Даже если в старом status.env (из v1.1.1) осталась строка TARGET_VERSION='25.12.7'
printf "TARGET_VERSION='25.12.7'\n" >> "${FAKE_BASE}/state/status.env"
: > "${MOCK_STATE}/owut_calls.log"
${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --dry-run -V 25.12.8
grep -q -- '--version-to 25.12.8' "${MOCK_STATE}/owut_calls.log"
if grep -q -- '--version-to 25.12.7' "${MOCK_STATE}/owut_calls.log"; then
    echo "FAIL: old status.env overwrote new CLI TARGET_VERSION 25.12.8 with 25.12.7!"
    exit 1
fi
echo "PASS: new CLI target version 25.12.8 preserved across repeat run!"

echo "=== [TEST 6] v1.1.3: github.io feed auto-discovery + apk fetch stderr diagnostics + custom *.list preservation ==="
# Имитируем реальный роутер Zra1Home:
# - В /etc/apk/repositories.d/awg.list есть фид https://slava-shchipunov.github.io/awg-openwrt/25.12.6/mediatek/filogic/packages.adb
# - В sources.conf НЕТ правила для kmod-amneziawg (и apk info -w НЕ содержит github.com)
# - apk fetch на сдвинутом фиде падает с UNTRUSTED signature (ключ не установлен)
# Ожидаем:
#   1) В логе видна причина сбоя apk fetch (UNTRUSTED signature)
#   2) Скрипт автоматически извлекает slava-shchipunov/awg-openwrt из awg.list,
#      скачивает релиз с GitHub, проверяет SHA-256 digest и метаданные apk adbdump
#   3) awg.list добавляется в /etc/sysupgrade.conf
printf '25.12.6\n' > "${MOCK_STATE}/version"
printf 'r33311-981c978eff\n' > "${MOCK_STATE}/revision"
printf '6.12.112\n' > "${MOCK_STATE}/kernel"
printf 'glinet,gl-mt6000\n' > "${MOCK_STATE}/board_name"
cat > "${MOCK_STATE}/installed_pkgs" <<'EOF'
base-files 1640-r1
dnsmasq 2.92-r1
dropbear 2026.90-r1
kernel 6.12.112~oldvermagic-r1
libcustom 1.0-r1
libnested 0.3-r1
owut 2026.11.08-r1
zapret 70.2-r1
custom-vpn 2.1-r1
gh-exact-tool 1.4.0-r1
kmod-amneziawg 6.12.112.1.0.20260101-r1
kmod-auto-gh 6.12.112.0.5-r1
EOF
printf 'https://slava-shchipunov.github.io/awg-openwrt/25.12.6/mediatek/filogic/packages.adb\n' > "${FAKE_ETC}/apk/repositories.d/awg.list"
: > "${FAKE_BASE}/sources.conf"
rm -f "${FAKE_BASE}/custom-apks"/kmod-amneziawg* "${FAKE_BASE}/logs/upgrader.log"

${TEST_SHELL:-/bin/dash} "${FAKE_BASE}/openwrt-upgrader.sh" start --dry-run
grep -q 'UNTRUSTED signature' "${FAKE_BASE}/logs/upgrader.log"
grep -q 'github-auto:slava-shchipunov/awg-openwrt' "${FAKE_BASE}/logs/upgrader.log"
grep -q "${FAKE_ETC}/apk/repositories.d/awg.list" "${FAKE_ETC}/sysupgrade.conf"
grep -q 'kmod-amneziawg_25.12.7_6.12.115_mediatek_filogic_aarch64_cortex-a53.apk' "${FAKE_BASE}/state/packages.sha256"
echo "PASS: github.io feed auto-discovered slava-shchipunov/awg-openwrt, surfaced UNTRUSTED stderr, and registered awg.list!"

echo "=== ALL V1.1.3 TESTS PASSED ==="
