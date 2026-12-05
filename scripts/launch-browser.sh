#!/usr/bin/env bash
# Open a link in the default browser and focus that window.
# The desktop portal starts the browser with no activation token, so a new
# tab in an already-open Chrome never comes forward. Hyprland focuses a
# window only when something asks. This handler asks.
# usage: launch-browser.sh [url...]
set -euo pipefail

# mimeapps.list names the browser. The Hyprland list names this script.
browser="$(env -u BROWSER XDG_CURRENT_DESKTOP= xdg-mime query default x-scheme-handler/https 2>/dev/null || true)"
if [[ -z $browser || $browser == novalis-browser.desktop ]]; then
  browser="$(env -u BROWSER XDG_CURRENT_DESKTOP= xdg-mime query default x-scheme-handler/http 2>/dev/null || true)"
fi
if [[ -z $browser || $browser == novalis-browser.desktop ]]; then
  browser="google-chrome.desktop"
fi

bin=""
for dir in "${XDG_DATA_HOME:-$HOME/.local/share}" "$HOME/.nix-profile/share" /usr/share; do
  desktop="$dir/applications/$browser"
  if [[ -f $desktop ]]; then
    bin="$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$desktop" | head -1)"
    [[ -n $bin ]] && break
  fi
done

if [[ -z $bin ]] && command -v google-chrome-stable >/dev/null 2>&1; then
  bin="google-chrome-stable"
fi

if [[ -z $bin ]]; then
  echo "launch-browser: no browser for $browser" >&2
  exit 1
fi

case "$(basename "$bin")" in
  google-chrome | google-chrome-stable) class_rx='^google-chrome$' ;;
  chromium | chromium-browser) class_rx='^chromium$' ;;
  brave | brave-browser) class_rx='^brave-browser$' ;;
  microsoft-edge | microsoft-edge-stable) class_rx='^microsoft-edge$' ;;
  firefox | firefox-bin) class_rx='^firefox$' ;;
  *) class_rx="^$(basename "$bin")$" ;;
esac

# An ordinary window in the webapp profile uses the same class as the
# default browser. A URL joins that window only when it names the same
# user-data-dir. App windows are a different class and are not the target.
# A default-profile window wins when both are open.
webapp_dir="${BORG_CHROME_WEBAPP_DIR:-$HOME/.local/share/borg/chrome-webapps}"

# Three lines: window address, user-data-dir, profile-directory.
# The last two are empty for the default profile. No match prints nothing.
window_target() {
  CLASS_RX="$class_rx" WEBAPP_DIR="$webapp_dir" python3 - <<'PY' || true
import json, os, re, subprocess, sys

try:
    rx = re.compile(os.environ["CLASS_RX"], re.I)
    windows = json.loads(subprocess.check_output(["hyprctl", "clients", "-j"], text=True))
except (OSError, subprocess.CalledProcessError, json.JSONDecodeError, re.error):
    sys.exit(1)

webapp = os.environ.get("WEBAPP_DIR", "")

def cmdline(pid):
    if not isinstance(pid, int) or pid <= 0:
        return []
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return []
    return [part.decode(errors="replace") for part in raw.split(b"\0") if part]

def flag(parts, name):
    # Chrome rewrites its command line into one string, so the flag is
    # not always its own argument.
    blob = " ".join(parts)
    prefix = name + "="
    start = blob.find(prefix)
    if start < 0:
        return ""
    rest = blob[start + len(prefix):]
    return rest.split(" ", 1)[0]

found = []
for window in windows:
    if not rx.fullmatch(window.get("class") or ""):
        continue
    parts = cmdline(window.get("pid"))
    blob = " ".join(parts)
    found.append((window, parts, bool(webapp) and webapp in blob))

if not found:
    sys.exit(1)

default = [item for item in found if not item[2]]
pool = default or found
pool.sort(key=lambda item: item[0].get("focusHistoryID") if isinstance(item[0].get("focusHistoryID"), int) else 10**9)
window, parts, _webapp = pool[0]
address = window.get("address") or ""
if not address:
    sys.exit(1)
print(address)
print(flag(parts, "--user-data-dir"))
print(flag(parts, "--profile-directory"))
PY
}

focus_address() {
  local address="$1"
  [[ -n $address ]] || return 1
  hyprctl dispatch "hl.dsp.focus({ window = \"address:${address}\" })" >/dev/null
}

# Same user-data-dir as the open window, so Chrome adds a tab there
# instead of starting another window. A cold start has no directory yet.
launch_url() {
  local -a extra=()
  [[ -n $data_dir ]] && extra+=("--user-data-dir=$data_dir")
  [[ -n $profile_dir ]] && extra+=("--profile-directory=$profile_dir")
  setsid -f "$bin" "${extra[@]}" "$@" >/dev/null 2>&1 || true
}

read_target() {
  local target="$1"
  existing="$(printf '%s\n' "$target" | sed -n '1p')"
  data_dir="$(printf '%s\n' "$target" | sed -n '2p')"
  profile_dir="$(printf '%s\n' "$target" | sed -n '3p')"
}

existing=""
data_dir=""
profile_dir=""
read_target "$(window_target)"

# The open Chrome takes the URL and the helper exits. Focus that window.
# A cold start keeps running. Focus its window once it maps.
if [[ -n $existing ]]; then
  if (($#)); then
    launch_url "$@"
  fi
  focus_address "$existing" || true
  exit 0
fi

launch_url "$@"
for _ in $(seq 1 60); do
  read_target "$(window_target)"
  if [[ -n $existing ]]; then
    focus_address "$existing" || true
    exit 0
  fi
  sleep 0.05
done
exit 0
