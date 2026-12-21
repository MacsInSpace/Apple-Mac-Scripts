#!/bin/bash
# =============================================================================
# Microsoft Office 365 Installer (postflight / Jamf script)
# =============================================================================
# Run direct with:
#   sudo bash < <(curl -Ls https://raw.githubusercontent.com/MacsInSpace/Apple-Mac-Scripts/refs/heads/main/Applications/MS%20Office%20365/Install.sh)
#
# Bundle the following in your .pkg payload at /private/var/tmp/ms_office_install:
#   Microsoft_Office_LTSC_2024_VL_Serializer.pkg  (for macOS 15+ / Office 365)
#   Microsoft_Office_LTSC_2021_VL_Serializer.pkg  (for macOS 11-14 / legacy builds)
#
# Notification: SwiftDialog (installed automatically if not present)
#   Falls back to silent/log-only if no console user (DEP/no loginwindow)
#
# OS version matrix:
#   macOS 15+ Sequoia and later  -> latest Office 365 via Microsoft linkid
#   macOS 14  Sonoma             -> SONOMA_LAST_VERSION  (last compatible build)
#   macOS 13  Ventura            -> VENTURA_LAST_VERSION (last compatible build)
#   macOS 12  Monterey           -> MONTEREY_LAST_VERSION (last compatible build)
#   macOS 11  Big Sur            -> BIGSUR_LAST_VERSION  (last compatible build)
#   macOS 10  Catalina and older -> unsupported, exits cleanly
#
# When Microsoft bumps the minimum OS requirement again:
#   1. Update the relevant _LAST_VERSION variable below
#   2. Add a new elif block for the newly-dropped OS using get_url_for_version()
#   3. Bump the top-level >= threshold accordingly
#
# All legacy version URLs are resolved dynamically from the MOFA history feed:
#   https://github.com/cocopuff2u/MOFA
# If a version drops out of that feed, update the variable to the latest
# patch still present, or fall back to a hardcoded CDN URL.
#
# Microsoft stable linkids (macOS 15+ only):
#   525133  = Standard installer (without Teams)
#   2009112 = BusinessPro installer (with Teams)
#
# spctl --master-disable is intentionally omitted - on macOS Sequoia and later
#   it requires System Settings confirmation and cannot be used silently.
#   The Microsoft Office CDN pkg and SwiftDialog are both signed/notarised
#   and do not require Gatekeeper to be disabled.
#
# Jamf parameters (all optional; blank keeps the defaults below):
#   $4  Include Teams: true | false            (default true)
#   $5  Ask the user about Teams: true | false (default true)
#   $6  Apply volume licence (serializer): true | false (default true;
#       false = users sign in with their Microsoft 365 account)
#
# Changed: 2026-12-21 CH - Jamf parameters 4-6; Office and serializer packages
#   must be signed by Microsoft (team UBF8T346G9) before install; MOFA lookup
#   failure now reports its error instead of exiting silently under set -e.
# =============================================================================

set -euo pipefail

# --- Configuration -----------------------------------------------------------
# Default Teams behaviour for unattended/DEP deployments,
# and fallback if the prompt times out
INCLUDE_TEAMS_DEFAULT=true

# Allow a logged-in user to override the Teams default via a prompt
ALLOW_TEAMS_OVERRIDE=true

# Seconds before the Teams prompt auto-dismisses and uses the default
TEAMS_PROMPT_TIMEOUT=15

# Apply the volume licence serializer after install
APPLY_SERIALIZER=true

# Jamf passes "/" computername username first; parameters 4-6 override the above
if [[ "${1:-}" == "/" ]]; then
    [[ "${4:-}" == "true" || "${4:-}" == "false" ]] && INCLUDE_TEAMS_DEFAULT="$4"
    [[ "${5:-}" == "true" || "${5:-}" == "false" ]] && ALLOW_TEAMS_OVERRIDE="$5"
    [[ "${6:-}" == "true" || "${6:-}" == "false" ]] && APPLY_SERIALIZER="$6"
fi

# Microsoft's Apple Developer Team ID - packages must be signed by it
MICROSOFT_TEAM_ID="UBF8T346G9"

WORK_DIR="/private/var/tmp/ms_office_install"

# Last Office build supporting each legacy OS.
# Update these when Microsoft bumps the minimum OS requirement, or if
# a version drops out of the MOFA history feed.
# Check current feed entries with:
#   curl -LSs https://raw.githubusercontent.com/cocopuff2u/MOFA/main/latest_raw_files/macos_standalone_update_history.json \
#       | grep '"version"'
SONOMA_LAST_VERSION="16.113"
VENTURA_LAST_VERSION="16.101.3"
MONTEREY_LAST_VERSION="16.88.1"
BIGSUR_LAST_VERSION="16.77.1"

# Serializer sources - prefer bundled pkgs in WORK_DIR, else download from GitHub
SERIALIZER_2024_LOCAL="$WORK_DIR/Microsoft_Office_LTSC_2024_VL_Serializer.pkg"
SERIALIZER_2021_LOCAL="$WORK_DIR/Microsoft_Office_LTSC_2021_VL_Serializer.pkg"
SERIALIZER_2024_WEB="https://github.com/MacsInSpace/Apple-Mac-Scripts/raw/refs/heads/main/Applications/MS%20Office%20365/support/serializer/Microsoft_Office_LTSC_2024_VL_Serializer.pkg"
SERIALIZER_2021_WEB="https://github.com/MacsInSpace/Apple-Mac-Scripts/raw/refs/heads/main/Applications/MS%20Office%20365/support/serializer/Microsoft_Office_LTSC_2021_VL_Serializer.pkg"

if [[ -f "$SERIALIZER_2024_LOCAL" ]]; then
    SERIALIZER_2024_SRC="$SERIALIZER_2024_LOCAL"
else
    SERIALIZER_2024_SRC="$SERIALIZER_2024_WEB"
fi

if [[ -f "$SERIALIZER_2021_LOCAL" ]]; then
    SERIALIZER_2021_SRC="$SERIALIZER_2021_LOCAL"
else
    SERIALIZER_2021_SRC="$SERIALIZER_2021_WEB"
fi

OFFICE_PKG="$WORK_DIR/Office.pkg"
CONNECTIVITY_HOST="go.microsoft.com"
DIALOG_BIN="/usr/local/bin/dialog"
DIALOG_CMD_FILE="/var/tmp/office_install_dialog.log"
DIALOG_PID=""
INCLUDE_TEAMS="$INCLUDE_TEAMS_DEFAULT"
SERIALIZER=""
FULL_VERSION_URL=""
VERSION=""
CONTENT_LENGTH=0

# Icon for SwiftDialog
DIALOG_ICON="https://raw.githubusercontent.com/MacsInSpace/Apple-Mac-Scripts/refs/heads/main/Applications/MS%20Office%20365/support/icon.png"

# --- Detect logged-in console user -------------------------------------------
CONSOLE_USER=$(scutil <<< "show State:/Users/ConsoleUser" \
    | awk '/Name :/ && !/loginwindow/ { print $3 }')

has_user() {
    [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "_mbsetupuser" ]]
}

# Run a command in the logged-in user's GUI session (Apple Events to their apps
# and dialogs only work reliably from there, not as root)
run_as_user() {
    has_user || return 1
    launchctl asuser "$(id -u "$CONSOLE_USER")" sudo -u "$CONSOLE_USER" "$@"
}

# --- SwiftDialog install -----------------------------------------------------
install_swiftdialog() {
    echo "INFO: SwiftDialog not found - fetching latest release..." >&2

    local api_url="https://api.github.com/repos/bartreardon/swiftDialog/releases/latest"
    local sd_pkg="$WORK_DIR/swiftdialog.pkg"

    local sd_url
    sd_url=$(curl -LSs "$api_url" \
        | grep -o '"browser_download_url": *"[^"]*\.pkg"' \
        | grep -o 'https://[^"]*' \
        | head -n 1)

    if [[ -z "$sd_url" ]]; then
        echo "ERROR: Could not resolve SwiftDialog download URL" >&2
        return 1
    fi

    echo "INFO: Downloading SwiftDialog from $sd_url" >&2
    if ! curl -L --retry 3 --retry-delay 5 --retry-connrefused \
        "$sd_url" -o "$sd_pkg"; then
        echo "ERROR: SwiftDialog download failed" >&2
        return 1
    fi

    if ! installer -pkg "$sd_pkg" -target /; then
        echo "ERROR: SwiftDialog install failed" >&2
        return 1
    fi

    rm -f "$sd_pkg"
    echo "INFO: SwiftDialog installed at $DIALOG_BIN" >&2
}

# --- SwiftDialog helpers -----------------------------------------------------
dialog_update() {
    if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
        echo "$1" >> "$DIALOG_CMD_FILE"
    fi
}

dialog_start() {
    has_user || return 0
    [[ -x "$DIALOG_BIN" ]] || return 0
    is_overlay_running && return 0

    rm -f "$DIALOG_CMD_FILE"

    launchctl asuser "$(id -u "$CONSOLE_USER")" \
        sudo -u "$CONSOLE_USER" \
        "$DIALOG_BIN" \
        --title "Microsoft Office Installer" \
        --message "Starting installation..." \
        --icon "$DIALOG_ICON" \
        --progress 6 \
        --progresstext "Initialising..." \
        --position centre \
        --moveable \
        --width 550 \
        --height 220 \
        --commandfile "$DIALOG_CMD_FILE" \
        --no-buttons \
        &>/dev/null &

    DIALOG_PID=$!
    sleep 1
}

dialog_close() {
    dialog_update "quit:"
    sleep 1
    if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
        kill "$DIALOG_PID" &>/dev/null || true
    fi
    rm -f "$DIALOG_CMD_FILE"
}

# --- Notification helper -----------------------------------------------------
notify() {
    local message="$1"
    local progress="${2:-}"

    echo "INFO: $message" >&2

    if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
        dialog_update "progresstext: $message"
        dialog_update "message: $message"
        [[ -n "$progress" ]] && dialog_update "progress: $progress"
    fi
}

# --- Teams pre-flight prompt -------------------------------------------------
prompt_teams() {
    if [[ "$ALLOW_TEAMS_OVERRIDE" != true ]]; then
        echo "INFO: Teams override disabled - using default: INCLUDE_TEAMS=$INCLUDE_TEAMS_DEFAULT" >&2
        INCLUDE_TEAMS="$INCLUDE_TEAMS_DEFAULT"
        return 0
    fi

    if ! has_user || [[ ! -x "$DIALOG_BIN" ]] || is_overlay_running; then
        echo "INFO: No console user, no SwiftDialog or enrolment tool on screen - using default: INCLUDE_TEAMS=$INCLUDE_TEAMS_DEFAULT" >&2
        INCLUDE_TEAMS="$INCLUDE_TEAMS_DEFAULT"
        return 0
    fi

    local checkbox_flag=""
    [[ "$INCLUDE_TEAMS_DEFAULT" == true ]] && checkbox_flag=",checked"

    local result
    result=$(launchctl asuser "$(id -u "$CONSOLE_USER")" \
        sudo -u "$CONSOLE_USER" \
        "$DIALOG_BIN" \
        --title "Microsoft Office Installer" \
        --message "Microsoft Office will be downloaded and installed.\n\nThis may take several minutes depending on your internet connection.\n\nInstallation will begin automatically if no selection is made." \
        --icon "$DIALOG_ICON" \
        --checkbox "Include Microsoft Teams${checkbox_flag}" \
        --button1text "Install" \
        --button2text "Cancel" \
        --timer "$TEAMS_PROMPT_TIMEOUT" \
        --buttontimer "Install" \
        --width 550 \
        --height 360 \
        --position centre \
        --json \
        2>/dev/null) || true

    local button
    button=$(echo "$result" | grep -o '"termination reason" *: *"[^"]*"' \
        | grep -o '[^"]*"$' | tr -d '"') || true

    if [[ "$button" == "cancelled" ]]; then
        echo "INFO: User cancelled installation" >&2
        exit 0
    fi

    local teams_checked
    teams_checked=$(echo "$result" \
        | grep -o '"Include Microsoft Teams" *: *[^,}]*' \
        | awk -F': ' '{print $2}' \
        | tr -d ' "') || true

    if [[ "$teams_checked" == "true" ]]; then
        INCLUDE_TEAMS=true
    else
        INCLUDE_TEAMS=false
    fi

    echo "INFO: User selected INCLUDE_TEAMS=$INCLUDE_TEAMS" >&2
}

# --- Fetch URL for a specific version from MOFA history ----------------------
# Used for OS versions no longer supported by the latest Office release.
# Matches on version prefix so "16.101.3" matches "16.101.3 (25100321)".
get_url_for_version() {
    local version_prefix="$1"
    local teams="$2"

    local field
    [[ "$teams" == true ]] && field="businesspro_suite_download" || field="suite_download"

    local url
    url=$(curl -LSs \
        "https://raw.githubusercontent.com/cocopuff2u/MOFA/main/latest_raw_files/macos_standalone_update_history.json" \
        | grep -A10 "\"version\": \"${version_prefix}" \
        | grep "\"${field}\"" \
        | grep -o 'https://[^"]*' \
        | head -n 1) || true

    echo "$url"
}

# --- Package signature check -----------------------------------------------
# True when the package is signed by a Developer ID Installer certificate for
# the given team and the signature is valid.
pkg_signed_by() {
    local sig
    sig=$(pkgutil --check-signature "$1" 2>&1) || return 1
    printf '%s\n' "$sig" | grep -q "Developer ID Installer: .*($2)"
}

# --- Human-readable byte sizes -----------------------------------------------
human_mb() {
    echo "$(( ${1:-0} / 1048576 )) MB"
}

# --- Download Office pkg with resume and retry -------------------------------
download_office_pkg() {
    local attempt=0
    local max_attempts=5
    local bytes_before bytes_after

    rm -f "$OFFICE_PKG"

    while [[ $attempt -lt $max_attempts ]]; do
        (( attempt++ )) || true
        echo "INFO: Download attempt $attempt of $max_attempts" >&2

        local curl_pid bytes msg

        # --continue-at - resumes from current file size on retry
        # Only added from attempt 2 onwards - first attempt starts fresh
        local resume_flag=""
        [[ $attempt -gt 1 && -f "$OFFICE_PKG" ]] && resume_flag="--continue-at -"

        bytes_before=$(stat -f%z "$OFFICE_PKG" 2>/dev/null || echo 0)

        # shellcheck disable=SC2086
        curl -fL \
            --connect-timeout 10 \
            --max-time 7200 \
            --retry 2 \
            --retry-delay 5 \
            --retry-connrefused \
            $resume_flag \
            -o "$OFFICE_PKG" \
            "$FULL_VERSION_URL" &
        curl_pid=$!

        while kill -0 "$curl_pid" 2>/dev/null; do
            sleep 10
            bytes=$(stat -f%z "$OFFICE_PKG" 2>/dev/null || echo 0)

            if [[ -n "${CONTENT_LENGTH//[[:space:]]/}" && "${CONTENT_LENGTH//[[:space:]]/}" -gt 0 ]]; then
                pct=$(awk -v b="$bytes" -v t="${CONTENT_LENGTH//[[:space:]]/}" \
                    'BEGIN { if (t > 0) printf "%d", (b * 100) / t; else print 0 }')
                msg="Downloading Office $VERSION... $(human_mb "$bytes") / $(human_mb "$CONTENT_LENGTH") (${pct}%)"
            else
                msg="Downloading Office $VERSION... $(human_mb "$bytes")"
            fi

            echo "INFO: $msg" >&2

            if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
                dialog_update "progresstext: $msg"
            fi
        done

        if wait "$curl_pid"; then
            if [[ -s "$OFFICE_PKG" ]]; then
                echo "INFO: Download complete" >&2
                return 0
            else
                echo "ERROR: Downloaded file is empty" >&2
                rm -f "$OFFICE_PKG"
                return 1
            fi
        fi

        # curl failed - check if we made any progress
        bytes_after=$(stat -f%z "$OFFICE_PKG" 2>/dev/null || echo 0)
        echo "WARNING: Download interrupted at $(human_mb "$bytes_after") - retrying in 10 seconds..." >&2

        # If no progress was made the CDN may have rejected the range request
        # wipe the partial file and start fresh next attempt
        if [[ "$bytes_after" -le "$bytes_before" ]]; then
            echo "WARNING: No progress made - will restart download" >&2
            rm -f "$OFFICE_PKG"
        fi

        sleep 10
    done

    echo "ERROR: Download failed after $max_attempts attempts" >&2
    rm -f "$OFFICE_PKG"
    return 1
}

# --- Serializer fetch --------------------------------------------------------
fetch_serializer() {
    local src="$1"
    local dest="$2"

    if [[ "$src" == http* ]]; then
        echo "INFO: Downloading serializer from $src" >&2
        if ! curl -L --retry 3 --retry-delay 5 --retry-connrefused \
            "$src" -o "$dest"; then
            echo "ERROR: Serializer download failed" >&2
            return 1
        fi
    elif [[ -f "$src" ]]; then
        echo "INFO: Copying serializer from $src" >&2
        cp "$src" "$dest"
    else
        echo "INFO: Serializer not found at $src - skipping" >&2
        return 1
    fi
}

# --- Overlay detection -------------------------------------------------------
# Returns true if a fullscreen enrolment tool is running. It already shows
# progress, and any dialog of ours would sit hidden behind it, so we stay silent.
# Note: Jamf Setup Manager's process is "Setup Manager" (com.jamf.setupmanager),
# NOT "JamfSetupManager" - the old check never matched.
is_overlay_running() {
    pgrep -x "Setup Manager" &>/dev/null || \
    pgrep -f '/Setup Manager\.app/Contents/MacOS/' &>/dev/null || \
    pgrep -x "DEPNotify" &>/dev/null || \
    pgrep -x "IBM Notifier" &>/dev/null
}

# --- Quit Office apps gracefully then force ----------------------------------
# "process name|bundle id|display name"
# The process name is the app's CFBundleExecutable - new Teams runs as "MSTeams",
# so matching "Microsoft Teams" never found it.
OFFICE_APPS=(
    "Microsoft Word|com.microsoft.Word|Microsoft Word"
    "Microsoft Excel|com.microsoft.Excel|Microsoft Excel"
    "Microsoft PowerPoint|com.microsoft.Powerpoint|Microsoft PowerPoint"
    "Microsoft Outlook|com.microsoft.Outlook|Microsoft Outlook"
    "Microsoft OneNote|com.microsoft.onenote.mac|Microsoft OneNote"
    "MSTeams|com.microsoft.teams2|Microsoft Teams"
    "Microsoft Teams classic|com.microsoft.teams|Microsoft Teams classic"
)

# Seconds the "please close Office" prompt waits before carrying on anyway
CLOSE_PROMPT_TIMEOUT=300

office_running() {
    local entry proc
    for entry in "${OFFICE_APPS[@]}"; do
        proc="${entry%%|*}"
        if pgrep -x "$proc" &>/dev/null; then
            echo "$entry"
        fi
    done
}

quit_office_apps() {
    local running=() entry proc rest bid name

    while IFS= read -r entry; do
        [[ -n "$entry" ]] && running+=("$entry")
    done < <(office_running)

    [[ ${#running[@]} -eq 0 ]] && return 0

    # Show close prompt only if user is present AND no fullscreen overlay.
    # Runs as the user (root can't reliably show dialogs in their session) and
    # gives up after CLOSE_PROMPT_TIMEOUT so an unattended Mac never hangs here.
    if has_user && ! is_overlay_running; then
        local app_list=""
        for entry in "${running[@]}"; do
            name="${entry##*|}"
            app_list="${app_list}- ${name}"$'\n'
        done
        dialog_update "progresstext: Waiting for you to close Office apps..."

        run_as_user /usr/bin/osascript <<EOF &>/dev/null || true
display dialog "The following Microsoft apps are open and must be closed before installation:

${app_list}
Please save your work and quit them, then click OK to continue." \
    buttons {"OK"} default button "OK" \
    with title "Microsoft Office Installer" \
    giving up after ${CLOSE_PROMPT_TIMEOUT}
EOF
    else
        echo "INFO: Overlay active or no console user - skipping close prompt, quitting silently" >&2
    fi

    # Graceful quit, sent from the user's session and addressed by bundle id
    for entry in "${running[@]}"; do
        proc="${entry%%|*}"; rest="${entry#*|}"; bid="${rest%%|*}"; name="${entry##*|}"
        pgrep -x "$proc" &>/dev/null || continue
        echo "INFO: Requesting graceful quit of $name" >&2
        run_as_user /usr/bin/osascript -e "tell application id \"$bid\" to quit" &>/dev/null || true
    done

    # Wait up to 15 seconds for graceful close
    local waited=0
    while [[ $waited -lt 15 ]]; do
        [[ -z "$(office_running)" ]] && break
        sleep 1
        waited=$((waited + 1))   # not (( waited++ )): returns 1 at 0, which kills set -e under bash 4.1+
    done

    # Ask nicely once more with SIGTERM, then force kill anything still open
    for entry in "${running[@]}"; do
        proc="${entry%%|*}"; name="${entry##*|}"
        if pgrep -x "$proc" &>/dev/null; then
            echo "INFO: $name did not quit - terminating" >&2
            pkill -x "$proc" &>/dev/null || true
        fi
    done
    sleep 3
    for entry in "${running[@]}"; do
        proc="${entry%%|*}"; name="${entry##*|}"
        if pgrep -x "$proc" &>/dev/null; then
            echo "INFO: Force killing $name" >&2
            pkill -9 -x "$proc" &>/dev/null || true
        fi
    done
}

# --- Cleanup on exit (success or failure) ------------------------------------
cleanup() {
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
            dialog_update "progresstext: Installation failed - please contact IT support."
            dialog_update "progress: complete"
            sleep 4
        fi
    fi
    dialog_close
    rm -rf "$WORK_DIR"
    exit $exit_code
}
trap cleanup EXIT

# --- Working directory -------------------------------------------------------
mkdir -p "$WORK_DIR"

# --- Install SwiftDialog if needed -------------------------------------------
# Not while Setup Manager / DEPNotify / IBM Notifier is on screen: they already
# show progress, and our windows would only sit behind them.
if is_overlay_running; then
    echo "INFO: Enrolment tool on screen - running without SwiftDialog" >&2
elif [[ ! -x "$DIALOG_BIN" ]]; then
    install_swiftdialog || echo "WARNING: SwiftDialog unavailable - continuing without GUI" >&2
fi

# --- Teams prompt (before progress window opens) -----------------------------
prompt_teams

# --- Launch progress window --------------------------------------------------
dialog_start

notify "Checking connectivity..." 1

# --- Connectivity check ------------------------------------------------------
if ! /usr/bin/nc -z "$CONNECTIVITY_HOST" 443 &>/dev/null; then
    notify "No connection to Microsoft. Check your internet connection."
    echo "ERROR: Cannot reach $CONNECTIVITY_HOST:443" >&2
    exit 1
fi

# --- Quit any running Office apps --------------------------------------------
quit_office_apps

# --- Determine OS version and set download URL and serializer ----------------
OS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)

# macOS 15+ Sequoia and later -------------------------------------------------
if [[ "$OS_MAJOR" -ge 15 ]]; then
    notify "Checking for latest Office version..." 2
    if [[ "$INCLUDE_TEAMS" == true ]]; then
        LINKID="2009112"    # BusinessPro (with Teams)
    else
        LINKID="525133"     # Standard (without Teams)
    fi
    FULL_VERSION_URL=$(curl -fsSLI \
        --connect-timeout 5 \
        --max-time 20 \
        -o /dev/null \
        -w '%{url_effective}' \
        "https://go.microsoft.com/fwlink/?linkid=${LINKID}")
    if [[ -z "$FULL_VERSION_URL" || "$FULL_VERSION_URL" == *"GatewayException"* ]]; then
        echo "ERROR: Could not resolve Office 365 download URL" >&2
        exit 1
    fi
    SERIALIZER="$SERIALIZER_2024_SRC"

# macOS 14 Sonoma -------------------------------------------------------------
elif [[ "$OS_MAJOR" -eq 14 ]]; then
    notify "macOS Sonoma detected - using last compatible Office version..." 2
    FULL_VERSION_URL=$(get_url_for_version "$SONOMA_LAST_VERSION" "$INCLUDE_TEAMS")
    if [[ -z "$FULL_VERSION_URL" ]]; then
        echo "ERROR: Could not resolve Office URL for version $SONOMA_LAST_VERSION from MOFA history" >&2
        exit 1
    fi
    SERIALIZER="$SERIALIZER_2024_SRC"

# macOS 13 Ventura ------------------------------------------------------------
elif [[ "$OS_MAJOR" -eq 13 ]]; then
    notify "macOS Ventura detected - using last compatible Office version..." 2
    FULL_VERSION_URL=$(get_url_for_version "$VENTURA_LAST_VERSION" "$INCLUDE_TEAMS")
    if [[ -z "$FULL_VERSION_URL" ]]; then
        echo "ERROR: Could not resolve Office URL for version $VENTURA_LAST_VERSION from MOFA history" >&2
        exit 1
    fi
    SERIALIZER="$SERIALIZER_2021_SRC"

# macOS 12 Monterey -----------------------------------------------------------
elif [[ "$OS_MAJOR" -eq 12 ]]; then
    notify "macOS Monterey detected - using last compatible Office version..." 2
    FULL_VERSION_URL=$(get_url_for_version "$MONTEREY_LAST_VERSION" "$INCLUDE_TEAMS")
    if [[ -z "$FULL_VERSION_URL" ]]; then
        echo "ERROR: Could not resolve Office URL for version $MONTEREY_LAST_VERSION from MOFA history" >&2
        exit 1
    fi
    SERIALIZER="$SERIALIZER_2021_SRC"

# macOS 11 Big Sur ------------------------------------------------------------
elif [[ "$OS_MAJOR" -eq 11 ]]; then
    notify "macOS Big Sur detected - using last compatible Office version..." 2
    FULL_VERSION_URL=$(get_url_for_version "$BIGSUR_LAST_VERSION" "$INCLUDE_TEAMS")
    if [[ -z "$FULL_VERSION_URL" ]]; then
        echo "ERROR: Could not resolve Office URL for version $BIGSUR_LAST_VERSION from MOFA history" >&2
        exit 1
    fi
    SERIALIZER="$SERIALIZER_2021_SRC"

# macOS 10 Catalina and older - unsupported -----------------------------------
else
    echo "ERROR: macOS $OS_MAJOR is unsupported. Minimum supported version is macOS 11 Big Sur." >&2
    notify "macOS version is unsupported. Minimum supported version is macOS 11 Big Sur."
    exit 1
fi

# --- Extract version from URL ------------------------------------------------
VERSION=$(echo "$FULL_VERSION_URL" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)

if [[ -z "$VERSION" ]]; then
    echo "ERROR: Could not parse version from URL: $FULL_VERSION_URL" >&2
    exit 1
fi

# --- Get content length for download progress --------------------------------
CONTENT_LENGTH=$(curl -fsSLI \
    --connect-timeout 5 \
    --max-time 20 \
    "$FULL_VERSION_URL" 2>/dev/null \
    | awk 'tolower($1) == "content-length:" { gsub(/\r/, "", $2); print $2; exit }')
CONTENT_LENGTH=${CONTENT_LENGTH:-0}

# --- Download ----------------------------------------------------------------
notify "Downloading Office $VERSION..." 3

if ! download_office_pkg; then
    exit 1
fi

# --- Install Office ----------------------------------------------------------
if ! pkg_signed_by "$OFFICE_PKG" "$MICROSOFT_TEAM_ID"; then
    echo "ERROR: Office package is not signed by Microsoft ($MICROSOFT_TEAM_ID) - not installing" >&2
    exit 1
fi

notify "Installing Office $VERSION - this may take a while..." 4

if ! installer -pkg "$OFFICE_PKG" -target /; then
    echo "ERROR: Office installer failed" >&2
    rm -f "$OFFICE_PKG"
    exit 1
fi

# --- Apply VL Serializer (optional) ------------------------------------------
SERIALIZER_DEST="$WORK_DIR/serializer.pkg"

if [[ "$APPLY_SERIALIZER" != true ]]; then
    echo "INFO: Volume licence turned off - users sign in to activate" >&2
elif fetch_serializer "$SERIALIZER" "$SERIALIZER_DEST"; then
    if ! pkg_signed_by "$SERIALIZER_DEST" "$MICROSOFT_TEAM_ID"; then
        echo "ERROR: Serializer package is not signed by Microsoft ($MICROSOFT_TEAM_ID) - not installing" >&2
        exit 1
    fi
    notify "Applying Volume Licence..." 5
    if ! installer -pkg "$SERIALIZER_DEST" -target /; then
        echo "ERROR: VL Serializer failed" >&2
        exit 1
    fi
    rm -f "$SERIALIZER_DEST"
else
    echo "INFO: No serializer available - skipping VL activation" >&2
fi

# --- Done --------------------------------------------------------------------
notify "Office $VERSION installed successfully." 6

if [[ -n "$DIALOG_PID" ]] && kill -0 "$DIALOG_PID" 2>/dev/null; then
    dialog_update "progresstext: Office $VERSION installed successfully."
    dialog_update "progress: complete"
    sleep 3
fi

# cleanup trap handles dialog close and WORK_DIR removal
exit 0
