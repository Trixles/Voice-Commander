#!/usr/bin/env bash
#
# install.sh -- Voice Commander installer
#
# Installs under the voice-commander namespace. 2.0.0 reclaimed that name
# from the retired Vosk build (now the Voice-Commander-Vosk repo); every
# path below derives from core/paths.py APP_NAME, which is what made the
# rename a two-constant change.
#
#   ~/.local/share/voice-commander/app/      -- application code
#   ~/.local/share/voice-commander/venv/     -- Python virtual environment
#   ~/.local/share/voice-commander/icons/    -- tray + service icons
#   ~/.local/share/voice-commander/models/   -- whisper ggml + silero VAD
#   ~/.local/share/kwin/scripts/vc-window-placer/   -- KWin helper script
#   ~/.config/voice-commander/commands.json  -- user-editable config
#   ~/.config/systemd/user/voice-commander.service        -- app unit
#   ~/.config/systemd/user/voice-commander-server.service -- whisper-server unit
#   ~/.local/bin/voice-commander             -- launcher command
#
# Re-running this script is safe: it preserves the existing commands.json
# and uninstalls/reinstalls everything else.

set -euo pipefail

# -- Constants ---------------------------------------------------------------
readonly APP_NAME="voice-commander"
readonly REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/${APP_NAME}"
readonly CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/${APP_NAME}"
readonly BIN_DIR="$HOME/.local/bin"
readonly SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
# Placer Id must match core/paths.py PLACER_ID -- it namespaces the kwinrc
# queue group, keeping the fork's placement queue separate from the parent's.
readonly KWIN_SCRIPT_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/kwin/scripts/vc-window-placer"

readonly APP_DIR="${DATA_DIR}/app"
readonly VENV_DIR="${DATA_DIR}/venv"
readonly ICONS_DIR="${DATA_DIR}/icons"
readonly MODELS_DIR="${DATA_DIR}/models"

# Whisper backend assets. Model name must match the whisper_model config
# default (core/commands.py --emit-defaults).
readonly WHISPER_MODEL_NAME="base.en"
#
# Both downloads are pinned and checksummed. The Whisper URL names a fixed
# HuggingFace commit instead of the moving "main" branch, and each file's
# SHA-256 must match before it's installed. If upstream ever changes a file,
# the install stops with a clear error instead of quietly installing
# something the code wasn't written for (core/vad.py, for one, expects this
# exact Silero model's inputs).
readonly WHISPER_MODEL_REV="5359861c739e955e79d9a303bcbc70fb988958b1"
readonly WHISPER_MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/${WHISPER_MODEL_REV}/ggml-${WHISPER_MODEL_NAME}.bin"
readonly WHISPER_MODEL_SHA256="a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002"
readonly SILERO_VAD_URL="https://github.com/dscripka/openWakeWord/releases/download/v0.5.1/silero_vad.onnx"
readonly SILERO_VAD_SHA256="a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28"

# Extract __version__ from core/__init__.py so we can echo it on success.
# Pure-bash read keeps install.sh self-sufficient (no need to install the
# venv first just to query a version string).
VC_VERSION=$(sed -n 's/^__version__ = "\(.*\)"$/\1/p' "${REPO_DIR}/core/__init__.py")
readonly VC_VERSION

# -- Output helpers ----------------------------------------------------------
c_reset='\033[0m'
c_bold='\033[1m'
c_red='\033[31m'
c_green='\033[32m'
c_yellow='\033[33m'
c_blue='\033[34m'

info()  { printf "${c_blue}==>${c_reset} %s\n" "$*"; }
ok()    { printf "${c_green}\u2713${c_reset} %s\n" "$*"; }
warn()  { printf "${c_yellow}!${c_reset}  %s\n" "$*"; }
err()   { printf "${c_red}\u2717${c_reset} %s\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

# -- Distro detection --------------------------------------------------------
detect_distro() {
    if [[ ! -r /etc/os-release ]]; then
        echo "unknown"
        return
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}:${ID_LIKE:-}" in
        *arch*|*:*arch*)        echo "arch" ;;
        *debian*|*ubuntu*|*:*debian*|*:*ubuntu*) echo "debian" ;;
        *)                      echo "unknown" ;;
    esac
}

# -- Required binaries -------------------------------------------------------
# Format: binary_name=arch_pkg|debian_pkg
# A '-' on either side means "not packaged separately on this distro".
declare -A REQUIRED_BINS=(
    [python3]="python|python3"
    [pactl]="libpulse|pulseaudio-utils"
    [pw-record]="pipewire|pipewire-bin"
    [playerctl]="playerctl|playerctl"
    [kscreen-doctor]="libkscreen|libkscreen-bin"
    [notify-send]="libnotify|libnotify-bin"
    [kwriteconfig6]="kconfig|libkf6config-bin"
    [dbus-send]="dbus|dbus-bin"
    [xdg-open]="xdg-utils|xdg-utils"
    [curl]="curl|curl"
    [systemctl]="systemd|systemd"
)

check_prereqs() {
    info "Checking prerequisites..."
    local distro
    distro=$(detect_distro)

    local missing_bins=()
    local missing_pkgs=()

    for bin in "${!REQUIRED_BINS[@]}"; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            missing_bins+=("$bin")
            local pkgs="${REQUIRED_BINS[$bin]}"
            local pkg
            case "$distro" in
                arch)    pkg="${pkgs%%|*}" ;;
                debian)  pkg="${pkgs##*|}" ;;
                *)       pkg="?" ;;
            esac
            [[ "$pkg" != "-" && "$pkg" != "?" ]] && missing_pkgs+=("$pkg")
        fi
    done

    if [[ ${#missing_bins[@]} -gt 0 ]]; then
        err "Missing required dependencies: ${missing_bins[*]}"
        echo
        case "$distro" in
            arch)
                printf "To install on Arch/CachyOS/Manjaro, run:\n"
                printf "    ${c_bold}sudo pacman -S %s${c_reset}\n" "${missing_pkgs[*]}"
                ;;
            debian)
                printf "To install on Debian/Ubuntu/Kubuntu, run:\n"
                printf "    ${c_bold}sudo apt install %s${c_reset}\n" "${missing_pkgs[*]}"
                ;;
            *)
                printf "Your distro was not auto-detected. Install these binaries via\n"
                printf "your package manager, then re-run this script:\n"
                printf "    ${c_bold}%s${c_reset}\n" "${missing_bins[*]}"
                ;;
        esac
        echo
        die "Re-run ./install.sh after installing."
    fi

    # KDE Plasma 6 version sanity check.
    # kwriteconfig6 already gates this -- Plasma 5 ships kwriteconfig5.
    # If the user has kwriteconfig6 they have Plasma 6.

    ok "All required dependencies present."

    # Optional: ReSpeaker xvf_host. Not a blocker.
    if command -v xvf_host >/dev/null 2>&1; then
        ok "ReSpeaker xvf_host detected -- LED control will be enabled."
        check_respeaker_udev
    else
        info "ReSpeaker xvf_host not found -- LED control disabled (this is normal)."
    fi
}

# -- ReSpeaker udev rule check ----------------------------------------------
# xvf_host needs write access to the USB device (VID 2886 / PID 001A) to
# control the LED ring. Without a udev rule, the device's default permissions
# either deny writes outright (LED stays whatever it booted into) or grant
# them only intermittently via uaccess (works until you replug).
#
# We don't install the rule ourselves -- that requires sudo, and install.sh
# is deliberately a userland install. Instead: detect, and print a clear
# one-liner the user can copy-paste if the rule is missing.
check_respeaker_udev() {
    local rule_file="/etc/udev/rules.d/99-respeaker.rules"
    if [[ -f "${rule_file}" ]] && grep -q '2886' "${rule_file}" 2>/dev/null; then
        ok "ReSpeaker udev rule already installed."
        return
    fi

    warn "ReSpeaker udev rule not found at ${rule_file}."
    printf "   Without it, xvf_host may not be able to write to the device,\n"
    printf "   and the LED won't change to reflect VC state.\n"
    printf "   To install the rule, run:\n"
    printf "\n"
    printf "     ${c_bold}sudo tee ${rule_file} <<'EOF'\n"
    printf "     SUBSYSTEM==\"usb\", ATTR{idVendor}==\"2886\", ATTR{idProduct}==\"001a\", MODE=\"0666\"\n"
    printf "     EOF\n"
    printf "     sudo udevadm control --reload-rules\n"
    printf "     sudo udevadm trigger${c_reset}\n"
    printf "\n"
    printf "   Then unplug and replug the ReSpeaker. (You can do this any\n"
    printf "   time -- install will continue without it.)\n"
}

# -- Python version check ----------------------------------------------------
check_python_version() {
    local pyver
    pyver=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
    local major="${pyver%.*}"
    local minor="${pyver#*.}"
    if (( major < 3 || (major == 3 && minor < 11) )); then
        die "Python 3.11+ required, found ${pyver}"
    fi
    ok "Python ${pyver} detected."
}

# -- App code ----------------------------------------------------------------
install_app() {
    info "Installing application code to ${APP_DIR}..."
    rm -rf "${APP_DIR}"
    mkdir -p "${APP_DIR}"
    cp -r "${REPO_DIR}/core"           "${APP_DIR}/"
    cp -r "${REPO_DIR}/hardware"       "${APP_DIR}/"
    cp    "${REPO_DIR}/voice_commander.py" "${APP_DIR}/"
    # Strip __pycache__ if any snuck in from local dev
    find "${APP_DIR}" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
    ok "Application code installed."
}

# -- Venv --------------------------------------------------------------------
install_venv() {
    # Rebuilding re-downloads every dependency (PySide6 alone is hundreds of
    # MB), so only rebuild when something the venv depends on changed:
    # requirements.txt, or the system Python's major.minor version (a Python
    # upgrade breaks an existing venv). The stamp is written LAST, so a build
    # that died halfway has no stamp and gets rebuilt next time.
    local stamp_file="${VENV_DIR}/.vc-build-stamp"
    local stamp
    stamp="python $(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")') requirements $(sha256sum "${REPO_DIR}/requirements.txt" | cut -d' ' -f1)"
    if [[ -x "${VENV_DIR}/bin/python" && -f "${stamp_file}" \
          && "$(cat "${stamp_file}")" == "${stamp}" ]]; then
        ok "Virtual environment up to date (nothing it depends on changed)."
        return
    fi

    info "Creating Python virtual environment..."
    rm -rf "${VENV_DIR}"
    python3 -m venv "${VENV_DIR}"
    "${VENV_DIR}/bin/pip" install --quiet --upgrade pip
    "${VENV_DIR}/bin/pip" install --quiet -r "${REPO_DIR}/requirements.txt"
    # Named interpreter symlink: the service and launcher exec through
    # this so the process shows up as "voice-commander" in ps/System
    # Monitor instead of an anonymous "python" (the kernel names a
    # process after the path it was exec'd as). "voice-commander" is
    # exactly 15 chars -- the kernel's comm limit -- so it fits untruncated.
    # venv detection still works: pyvenv.cfg resolves relative to the
    # symlink's directory.
    ln -sf python "${VENV_DIR}/bin/voice-commander"
    echo "${stamp}" > "${stamp_file}"
    ok "Virtual environment ready."
}

# -- Icons -------------------------------------------------------------------
install_icons() {
    info "Installing tray icons to ${ICONS_DIR}..."
    mkdir -p "${ICONS_DIR}"
    cp "${REPO_DIR}/icons/"vc-*.svg "${ICONS_DIR}/"
    ok "Icons installed."
}

# -- KWin script -------------------------------------------------------------
install_kwin_script() {
    info "Installing KWin window-placer script..."
    rm -rf "${KWIN_SCRIPT_DIR}"
    mkdir -p "${KWIN_SCRIPT_DIR}"
    cp -r "${REPO_DIR}/vc-window-placer/." "${KWIN_SCRIPT_DIR}/"

    # CRITICAL: KWin refuses to start() a script whose plugin Id matches an
    # installed package that isn't enabled in [Plugins] -- loadScript returns
    # a valid id and start() succeeds, but the script is silently discarded.
    # (Found the hard way: every placement no-oped. The parent install only
    # worked because Tyler had enabled its plugin by hand years ago.)
    kwriteconfig6 --file "${XDG_CONFIG_HOME:-$HOME/.config}/kwinrc" \
        --group Plugins --key "vc-window-placerEnabled" true

    # Tell KWin to reload its script list.
    if command -v dbus-send >/dev/null 2>&1; then
        dbus-send --session --print-reply \
            --dest=org.kde.KWin /KWin \
            org.kde.KWin.reconfigure >/dev/null 2>&1 || true
    fi
    ok "KWin script installed."
}

# -- Whisper backend models ---------------------------------------------------
# Download $1 (url) to $2 (dest) unless dest already exists with SHA-256 $3.
# $4 is a human-readable label for messages.
#
# The download lands in "<dest>.part" and is only moved into place after its
# checksum matches. Downloading straight to dest meant an interrupted
# download left a truncated file that every later run "found" and skipped.
# Checking existing files too means a truncated file from before this fix
# gets replaced instead of trusted.
fetch_verified() {
    local url="$1" dest="$2" sha="$3" label="$4"
    if [[ -f "${dest}" ]]; then
        if echo "${sha}  ${dest}" | sha256sum -c --status; then
            ok "${label} already present and verified."
            return
        fi
        warn "${label} on disk doesn't match its checksum -- downloading a fresh copy."
    fi
    info "Downloading ${label}..."
    if ! curl -fL --progress-bar -o "${dest}.part" "${url}"; then
        rm -f "${dest}.part"
        die "Failed to download ${label} from ${url}"
    fi
    if ! echo "${sha}  ${dest}.part" | sha256sum -c --status; then
        rm -f "${dest}.part"
        die "Downloaded ${label} doesn't match its expected checksum. Not installing it."
    fi
    mv -f "${dest}.part" "${dest}"
    ok "${label} installed and verified."
}

install_whisper_models() {
    mkdir -p "${MODELS_DIR}/whisper"

    fetch_verified "${WHISPER_MODEL_URL}" \
        "${MODELS_DIR}/whisper/ggml-${WHISPER_MODEL_NAME}.bin" \
        "${WHISPER_MODEL_SHA256}" "Whisper model ${WHISPER_MODEL_NAME} (~142 MB)"

    fetch_verified "${SILERO_VAD_URL}" \
        "${MODELS_DIR}/silero_vad.onnx" \
        "${SILERO_VAD_SHA256}" "Silero VAD model (~2 MB)"

    # whisper-server is a system binary (pacman: whisper-cpp), not something
    # we install. Only the whisper backend needs it, so warn instead of die.
    if ! command -v whisper-server >/dev/null 2>&1; then
        warn "whisper-server not found on PATH. The whisper backend needs it: install the 'whisper-cpp' package."
    fi
}

# -- Config ------------------------------------------------------------------
install_config() {
    mkdir -p "${CONFIG_DIR}"
    local config="${CONFIG_DIR}/commands.json"
    # -s = exists AND is non-empty. An empty commands.json isn't a config
    # anyone wrote -- older installers could leave one behind (see below) --
    # so it gets regenerated rather than "preserved".
    if [[ -s "${config}" ]]; then
        ok "Existing commands.json preserved (not overwritten)."
    else
        info "Generating default commands.json..."
        # Generate the default config by running core.commands as a module.
        # This keeps the default command list defined in ONE place (Python),
        # used by both the installer and the in-app 'Restore Defaults' button.
        #
        # Generate into a temp file and only move it into place once it parses
        # as JSON. Redirecting straight into commands.json created the file
        # before Python even ran, and because of `set -e` a failure exited the
        # script before any cleanup -- leaving an empty commands.json that
        # later runs preserved and the app refused to load. Errors are no
        # longer sent to /dev/null, so a failure shows its actual cause.
        local tmp="${config}.tmp"
        if ! (cd "${APP_DIR}" && "${VENV_DIR}/bin/python" -m core.commands --emit-defaults) > "${tmp}" \
           || ! "${VENV_DIR}/bin/python" -m json.tool "${tmp}" >/dev/null; then
            rm -f "${tmp}"
            die "Failed to generate default config (see the error above)."
        fi
        mv -f "${tmp}" "${config}"
        ok "Default commands.json installed."
    fi
}

# -- README ------------------------------------------------------------------
# Copy README.md to the data dir so the default 'open_readme' command has
# something to open. Overwritten on every install so README changes propagate.
install_readme() {
    info "Installing README to ${DATA_DIR}..."
    cp "${REPO_DIR}/README.md" "${DATA_DIR}/README.md"
    ok "README installed."
}

# -- Service file ------------------------------------------------------------
install_service() {
    info "Generating systemd user service file..."
    mkdir -p "${SYSTEMD_USER_DIR}"
    local service_file="${SYSTEMD_USER_DIR}/${APP_NAME}.service"
    local venv_python="${VENV_DIR}/bin/voice-commander"

    sed -e "s|@VENV_PYTHON@|${venv_python}|g" \
        -e "s|@APP_DIR@|${APP_DIR}|g" \
        "${REPO_DIR}/voice-commander.service.in" > "${service_file}"

    # whisper-server companion unit: BindsTo the app unit (never outlives
    # it). The app starts it on demand (core/whisper_server.py).
    #
    # The binary path is filled in from wherever whisper-server actually is
    # (e.g. /usr/local/bin for a from-source build). Hardcoding /usr/bin
    # passed the PATH check above and then failed at start with a generic
    # "Transcription unavailable". If it's missing entirely, fall back to
    # the distro-package location; the warning above already told the user.
    local server_unit="${SYSTEMD_USER_DIR}/${APP_NAME}-server.service"
    local whisper_bin
    whisper_bin="$(command -v whisper-server || echo /usr/bin/whisper-server)"
    sed -e "s|@APP_NAME@|${APP_NAME}|g" \
        -e "s|@WHISPER_SERVER@|${whisper_bin}|g" \
        "${REPO_DIR}/vc-whisper-server.service.in" > "${server_unit}"

    systemctl --user daemon-reload
    ok "Service units installed at ${service_file} and ${server_unit}"
}

# -- Launcher ----------------------------------------------------------------
install_launcher() {
    info "Installing launcher to ${BIN_DIR}/${APP_NAME}..."
    mkdir -p "${BIN_DIR}"
    local launcher="${BIN_DIR}/${APP_NAME}"
    cat > "${launcher}" <<EOF
#!/usr/bin/env bash
# Voice Commander launcher (installed by install.sh -- do not edit).
exec "${VENV_DIR}/bin/voice-commander" "${APP_DIR}/voice_commander.py" "\$@"
EOF
    chmod +x "${launcher}"
    ok "Launcher installed."

    # Warn if ~/.local/bin is not on PATH.
    case ":${PATH}:" in
        *":${BIN_DIR}:"*) ;;
        *) warn "${BIN_DIR} is not on your PATH. Add it to your shell config to use the '${APP_NAME}' command directly." ;;
    esac
}

# -- Desktop entry (app-menu launcher) ---------------------------------------
install_desktop_file() {
    local apps_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
    local desktop_file="${apps_dir}/${APP_NAME}.desktop"
    info "Installing app-menu entry to ${desktop_file}..."
    mkdir -p "${apps_dir}"
    cat > "${desktop_file}" <<EOF
[Desktop Entry]
Type=Application
Name=Voice Commander (Whisper)
Comment=Hands-free voice control for your desktop
Exec=${BIN_DIR}/${APP_NAME} --activate
Icon=${ICONS_DIR}/vc-sleeping.svg
Terminal=false
Categories=Utility;AudioVideo;
StartupNotify=false
EOF
    # Refresh the menu cache so the entry appears without a re-login.
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database "${apps_dir}" >/dev/null 2>&1 || true
    fi
    ok "App-menu entry installed."
}

# -- Start (autostart is opt-in; the installer does NOT enable) --------------
start_service() {
    # 0.9.0: autostart is OPT-IN. The installer no longer enables the service at
    # login -- that's the user's choice via Settings -> Options ("Launch on
    # login") or `systemctl --user enable voice-commander.service`. We only
    # start it now so it's usable immediately. On re-install over a running
    # instance, restart to pick up new code.
    if systemctl --user is-active --quiet "${APP_NAME}.service"; then
        info "Service is already running -- restarting to pick up new code..."
        systemctl --user restart "${APP_NAME}.service"
        ok "Service restarted."
    else
        info "Starting service..."
        systemctl --user start "${APP_NAME}.service"
        ok "Service started."
    fi
}

# -- Main --------------------------------------------------------------------
main() {
    printf "${c_bold}Voice Commander installer${c_reset}\n"
    printf "Repo:    %s\n" "${REPO_DIR}"
    printf "Install: %s\n" "${DATA_DIR}"
    echo

    check_prereqs
    check_python_version
    install_app
    install_venv
    install_icons
    install_kwin_script
    install_whisper_models
    install_readme
    install_config
    install_service
    install_launcher
    install_desktop_file
    start_service

    echo
    printf "${c_green}${c_bold}Voice Commander (Whisper) ${VC_VERSION} is installed and running.${c_reset}\n"
    echo
    printf "Check status:   ${c_bold}systemctl --user status %s${c_reset}\n" "${APP_NAME}"
    printf "View logs:      ${c_bold}journalctl --user -u %s -f${c_reset}\n" "${APP_NAME}"
    printf "Restart:        ${c_bold}systemctl --user restart %s${c_reset}\n" "${APP_NAME}"
    printf "Open settings:  right-click the tray icon, or say your wake word followed by \"open settings\"\n"
    printf "Launch on login: ${c_bold}off by default${c_reset} -- turn it on in Settings -> Options\n"
    printf "Uninstall:      ${c_bold}./uninstall.sh${c_reset}\n"
    echo
}

main "$@"
