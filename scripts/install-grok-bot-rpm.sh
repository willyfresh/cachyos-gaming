#!/usr/bin/env bash
# Install a Grok Bot RPM as grok-bot-bin when the AUR package is behind.
#
# Upstream publishes an RPM (and a .deb) before grok-bot-bin on the AUR
# moves. Drop the RPM in ~/Downloads, or pass its path. This builds an
# Arch package with the AUR fontconfig wrapper, the apparmor profile,
# and the sand symlink. It does not inject packages/grok-bot/linux-tray.cjs.
# Grok Bot 1.4.0 registers its own StatusNotifier icon when Waybar is
# running, and that wrapper added a second one. paru replaces this build
# once the AUR version is newer.
#
# Usage:
#   ./scripts/install-grok-bot-rpm.sh [--build-only] [rpm]

set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

HELPERS="$REPO_ROOT/packages/grok-bot"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/cachyos-gaming"

build_only=0
rpm=""

usage() {
  cat <<EOF
usage: $0 [--build-only] [rpm]

With no path, the newest ~/Downloads/grok-bot-*-x86_64.rpm is used.
--build-only writes the pacman package and does not install it.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --build-only) build_only=1 ;;
    -h|--help) usage; exit 0 ;;
    --) ;;
    -*) die "unknown option: $arg" ;;
    *)
      [[ -z "$rpm" ]] || die "unexpected argument: $arg"
      rpm="$arg"
      ;;
  esac
done

# A non-interactive shell cannot ask for the sudo password. Prefer a
# dialog over a terminal. Fall back to kitty when zenity is missing.
if (( ! build_only )) && [[ ! -t 0 ]] && ! sudo -n true 2>/dev/null; then
  if [[ -x "$HELPERS/askpass.sh" ]] && command -v zenity >/dev/null 2>&1; then
    export SUDO_ASKPASS="$HELPERS/askpass.sh"
    log "password dialog will open"
  else
    need_cmd kitty
    log "opening a terminal for the sudo password"
    quoted=()
    for arg in "$@"; do
      quoted+=("$(printf '%q' "$arg")")
    done
    exec kitty --title "Grok Bot password" --class grok-bot-install \
      -e env GROK_BOT_RPM_HOLD=1 bash -lc \
      "cd $(printf '%q' "$REPO_ROOT") && exec $(printf '%q' "$0") ${quoted[*]:-}"
  fi
fi

work=""
on_exit() {
  local status=$?
  if [[ -n "$work" && -d "$work" ]]; then
    rm -rf "$work"
  fi
  if [[ "${GROK_BOT_RPM_HOLD:-}" == 1 && -t 0 && -t 1 ]]; then
    printf '\n'
    if (( status == 0 )); then
      printf 'Grok Bot %s is installed.\n' "${ver:-}"
    else
      printf 'Install failed (exit %s).\n' "$status"
    fi
    read -r -p "Press Enter to close..." _
  fi
  exit "$status"
}
trap on_exit EXIT

need_cmd bsdtar
need_cmd makepkg
need_cmd python3
need_cmd sha256sum
need_cmd vercmp
need_cmd pacman

[[ -f "$HELPERS/grok-bot.sh" ]] || die "missing $HELPERS/grok-bot.sh"

parse_rpm_ver() {
  local base="$1"
  if [[ ! "$base" =~ ^grok-bot-(.+)-([0-9]+)\.x86_64\.rpm$ ]]; then
    die "expected grok-bot-<version>-<release>.x86_64.rpm, got: $base"
  fi
  RPM_PKGVER="${BASH_REMATCH[1]}"
  RPM_PKGREL="${BASH_REMATCH[2]}"
  if [[ "$RPM_PKGVER" == *-* ]]; then
    die "rpm version contains a hyphen, which pacman rejects: $RPM_PKGVER"
  fi
}

if [[ -z "$rpm" ]]; then
  shopt -s nullglob
  candidates=("$HOME/Downloads"/grok-bot-*.x86_64.rpm)
  shopt -u nullglob
  ((${#candidates[@]})) || die "no grok-bot RPM in ~/Downloads. Pass a path."
  best=""
  bestver=""
  for candidate in "${candidates[@]}"; do
    parse_rpm_ver "$(basename "$candidate")"
    ver="${RPM_PKGVER}-${RPM_PKGREL}"
    if [[ -z "$best" ]] || (( $(vercmp "$ver" "$bestver") > 0 )); then
      best="$candidate"
      bestver="$ver"
    fi
  done
  rpm="$best"
  log "using $rpm"
fi

[[ -f "$rpm" ]] || die "rpm not found: $rpm"
rpm="$(readlink -f "$rpm")"
parse_rpm_ver "$(basename "$rpm")"
ver="${RPM_PKGVER}-${RPM_PKGREL}"

# 1.4.0 draws its own tray when a StatusNotifier host (Waybar) is running.
# Refuse an RPM that has no menubar tray, because this recipe no longer
# adds the AUR wrapper that used to supply one.
python3 - "$rpm" <<'PY'
import json, struct, subprocess, sys
rpm = sys.argv[1]
proc = subprocess.Popen(
    ["bsdtar", "-xOf", rpm, "./opt/Grok Bot/resources/app.asar"],
    stdout=subprocess.PIPE,
)
prefix = proc.stdout.read(8)
if len(prefix) < 8:
    proc.kill()
    sys.exit("rpm has no app.asar header")
pickle_size = struct.unpack("<I", prefix[4:8])[0]
header = proc.stdout.read(pickle_size)
proc.kill()
proc.wait()
json_len = struct.unpack_from("<I", header, 4)[0]
data = json.loads(header[8:8 + json_len])
electron = (
    data.get("files", {})
    .get("dist", {})
    .get("files", {})
    .get("electron-main", {})
    .get("files", {})
)
if "menubar-tray" not in electron or "package.json" not in data.get("files", {}):
    sys.exit("this RPM has no menubar tray; the AUR wrapper was left out on purpose")
PY

mkdir -p "$CACHE"
pkgfile="$CACHE/grok-bot-bin-${ver}-x86_64.pkg.tar.zst"
stamp="$CACHE/grok-bot-bin-${ver}.stamp"
installed_stamp="$CACHE/grok-bot-bin.installed"
identity="$(
  {
    printf '%s\n' 'recipe=app-tray'
    sha256sum "$rpm" "$HELPERS/grok-bot.sh"
  } | sha256sum | awk '{print $1}'
)"

installed=""
if pacman -Q grok-bot-bin &>/dev/null; then
  installed="$(pacman -Q grok-bot-bin | awk '{print $2}')"
  installed_id=""
  [[ -f "$installed_stamp" ]] && installed_id="$(<"$installed_stamp")"
  cmp="$(vercmp "$ver" "$installed")"
  if (( cmp < 0 )); then
    die "installed grok-bot-bin $installed is newer than $ver"
  fi
  if (( cmp == 0 )) && [[ "$installed_id" == "$ver $identity" ]]; then
    log "grok-bot-bin $installed already matches this RPM"
    exit 0
  fi
  if (( cmp == 0 )); then
    log "reinstalling grok-bot-bin $ver without the extra tray wrapper"
  else
    log "upgrading grok-bot-bin $installed -> $ver"
  fi
else
  log "installing grok-bot-bin $ver"
fi

if [[ -f "$pkgfile" && -f "$stamp" && "$(<"$stamp")" == "$identity" ]]; then
  log "reusing built package $pkgfile"
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/grok-bot-rpm.XXXXXX")"

  cp -a "$rpm" "$HELPERS/grok-bot.sh" "$work/"
  rpm_sum="$(sha256sum "$work/$(basename "$rpm")" | awk '{print $1}')"
  sh_sum="$(sha256sum "$work/grok-bot.sh" | awk '{print $1}')"
  rpm_name="$(basename "$rpm")"

  cat > "$work/PKGBUILD" <<EOF
# Built by scripts/install-grok-bot-rpm.sh from a local RPM.
# Fontconfig wrapper, apparmor profile, and sand symlink match the AUR
# package. The AUR tray inject is omitted.
pkgname=grok-bot-bin
pkgver=${RPM_PKGVER}
pkgrel=${RPM_PKGREL}
pkgdesc='Grok Bot desktop agent'
arch=('x86_64')
url='https://cursor.com'
license=('LicenseRef-Proprietary')
depends=(
    gtk3
    libnotify
    nss
    libxss
    libxtst
    xdg-utils
    at-spi2-core
    util-linux-libs
    libsecret
    hicolor-icon-theme
    alsa-lib
    libappindicator
    libxkbcommon
    libdrm
    mesa
)
optdepends=('apparmor: load the shipped userns profile')
provides=('sand' 'grok-bot')
conflicts=('sand' 'grok-bot' 'grokbot-linux-port' 'grokbot-linux-port-bin')
replaces=('grok-bot')
options=('!strip' '!debug')
source=(
    '${rpm_name}'
    grok-bot.sh
)
sha256sums=(
    '${rpm_sum}'
    '${sh_sum}'
)
noextract=('${rpm_name}')

package() {
    bsdtar -C "\${pkgdir}" -xf "\${srcdir}/${rpm_name}"

    local _res="\${pkgdir}/opt/Grok Bot/resources"
    install -Dm644 "\${_res}/apparmor-profile" \\
        "\${pkgdir}/etc/apparmor.d/\${pkgname%-bin}"

    install -Dm755 grok-bot.sh "\${pkgdir}/usr/bin/grok-bot"
    ln -s grok-bot "\${pkgdir}/usr/bin/sand"

    sed -i 's|^Exec=.*|Exec=grok-bot %U|' \\
        "\${pkgdir}/usr/share/applications/grok-bot.desktop"

    install -Dm644 "\${pkgdir}/opt/Grok Bot/LICENSE.electron.txt" \\
        "\${pkgdir}/usr/share/licenses/\${pkgname}/LICENSE.electron.txt"
    install -Dm644 "\${pkgdir}/opt/Grok Bot/LICENSES.chromium.html" \\
        "\${pkgdir}/usr/share/licenses/\${pkgname}/LICENSES.chromium.html"

    rm -rf "\${pkgdir}/usr/share/doc"
    rm -rf "\${pkgdir}/usr/lib/.build-id"

    if ! { [[ -L /proc/self/ns/user ]] && unshare --user true; }; then
        chmod 4755 "\${pkgdir}/opt/Grok Bot/chrome-sandbox"
    fi
}
EOF

  log "building grok-bot-bin $ver"
  (
    cd "$work"
    PKGDEST="$work" makepkg -sf --noconfirm --noprogressbar
  )
  mv "$work/grok-bot-bin-${ver}-x86_64.pkg.tar.zst" "$pkgfile"
  printf '%s\n' "$identity" > "$stamp"
  rm -rf "$work"
  work=""
  log "built $pkgfile"
fi

if (( build_only )); then
  log "build only; not installing"
  exit 0
fi

log "installing $pkgfile"
sudo_cmd=(sudo)
if [[ -n "${SUDO_ASKPASS:-}" ]]; then
  sudo_cmd=(sudo -A)
  notify-send -u critical -a "Grok Bot" "Type your password" \
    "A box titled Grok Bot password is open. It is not a terminal." || true
else
  printf '\n%s\n\n' "Password for grok-bot-bin ${ver}. Type it at the prompt below."
fi
if ! "${sudo_cmd[@]}" -p $'Grok Bot password: ' -v; then
  die "sudo was not accepted"
fi
"${sudo_cmd[@]}" pacman -U --noconfirm "$pkgfile"
printf '%s %s\n' "$ver" "$identity" > "$installed_stamp"

journal_append "updated grok-bot from RPM" "$(cat <<EOF
- rpm: $rpm
- package: grok-bot-bin ${installed:-not installed} -> $ver
- left out the AUR linux-tray.cjs wrapper; this Grok Bot registers its own tray icon
EOF
)"
log "installed grok-bot-bin $ver"

# The running process keeps the old asar, including the extra tray icon.
if pgrep -x grok-bot >/dev/null; then
  log "restarting Grok Bot so the extra tray icon goes away"
  pkill -x grok-bot || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x grok-bot >/dev/null || break
    sleep 0.3
  done
  env -u ELECTRON_RUN_AS_NODE -u ELECTRON_NO_ATTACH_CONSOLE \
    setsid /usr/bin/grok-bot >/dev/null 2>&1 &
  disown || true
fi
