#!/bin/bash
# =====================================================================================
# gh-install.sh - install the latest macOS build of anything published on GitHub Releases
#
# Picks the best asset for this Mac (Apple silicon / Intel / universal), downloads it,
# checks it, and installs whatever is inside:
#   .pkg / .mpkg          -> installer
#   .dmg                  -> pkgs inside, else .app -> /Applications
#   .zip / .tar.* / .tgz  -> same, plus nested dmg/zip, plus bare CLI binaries -> /usr/local/bin
#   bare Mach-O asset     -> /usr/local/bin/<repo name>
#
# Combines: gh-install.sh (Jamf), generic-installer-swiftdialog.sh, GenericGithubInstall.sh
# bash 3.2 compatible (stock macOS /bin/bash, Jamf).
#
# ---- Command line -------------------------------------------------------------------
#   sudo gh-install.sh [options] owner/repo        (or a github.com URL)
#
#   -t, --team ID        require the pkg/app to be signed by this Apple Team ID
#   -m, --match REGEX    only consider assets whose name matches (case-insensitive ERE)
#   -x, --exclude REGEX  ignore assets whose name matches
#   -r, --tag TAG        install this release tag instead of the latest
#   -p, --prerelease     allow pre-releases when picking the latest
#   -a, --app NAME       app name (without .app) for the "already up to date" check + Dock
#   -f, --force          reinstall even if this version is already installed
#   -n, --dry-run        show how every asset scored and what would be picked; install nothing
#   -d, --dock           add the installed app to the console user's Dock
#   -g, --dialog         show a swiftDialog mini progress window (installs swiftDialog if needed)
#       --arch ARCH      pretend to be arm64 or x86_64
#       --no-rosetta     on Apple silicon, never fall back to an Intel-only build
#       --apps-dir DIR   install .apps here (default /Applications)
#       --bin-dir DIR    install CLI binaries here (default /usr/local/bin)
#       --proxy URL      HTTP proxy for curl
#       --file PATH      install a local pkg/dmg/zip/tar the same way (no GitHub lookup)
#       --fix PATH...    just make existing apps/tools open: strip quarantine, ad-hoc sign if
#                        unsigned or broken (e.g. sudo gh-install.sh --fix /Applications/Foo.app)
#       --no-adhoc       never ad-hoc sign; only strip quarantine
#   -q, --quiet          only log errors
#   -h, --help
#
# ---- Jamf Pro -----------------------------------------------------------------------
#   $4 = owner/repo   $5 = Team ID (optional)   $6 = extra options, e.g. "--dock --dialog"
#
# ---- Environment --------------------------------------------------------------------
#   GITHUB_TOKEN   avoids the 60 requests/hour unauthenticated API limit
#
# Examples
#   sudo ./gh-install.sh swiftDialog/swiftDialog --team PWA5E9TQ59
#   sudo ./gh-install.sh rxhanson/Rectangle --dock
#   ./gh-install.sh -n cli/cli                     # dry run: see the scoring, no sudo needed
#   sudo ./gh-install.sh BurntSushi/ripgrep         # CLI tool -> /usr/local/bin/rg
# =====================================================================================

VERSION_SCRIPT="2026.12.15"
SCRIPT_PATH="$0"
SCRIPT_NAME="gh-install"

# ---- defaults -----------------------------------------------------------------------
ORIG_ARGS=("$@"); FIX_PATHS=(); ADHOC=1
LOCAL_FILE=""; REPO=""; TEAM_ID=""; MATCH=""; EXCLUDE=""; WANT_TAG=""; PRERELEASE=0; APP_NAME=""
FORCE=0; DRY_RUN=0; ADD_TO_DOCK=0; USE_DIALOG=0; ARCH=""; ALLOW_ROSETTA=1; QUIET=0
APPS_DIR="/Applications"; BIN_DIR="/usr/local/bin"; PROXY=""; APPS_DIR_SET=0
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
DIALOG_BIN="/usr/local/bin/dialog"
DIALOG_TEAM="PWA5E9TQ59"            # Bart Reardon - swiftDialog
RECEIPTS="/Library/Application Support/gh-install"
LOGFILE="/var/log/gh-install.log"

usage() { /usr/bin/sed -n '3,/^# =====/p' "$SCRIPT_PATH" | /usr/bin/sed -e '$d' -e 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ---- Jamf: $1=/ $2=computer $3=user $4.. = parameters --------------------------------
if [ "${1:-}" = "/" ] && [ $# -ge 4 ]; then
    j_repo="${4:-}"; j_team="${5:-}"; j_opts="${6:-}"
    # shellcheck disable=SC2086  # $6 is deliberately word-split into options
    set -- $j_opts
    [ -n "$j_team" ] && set -- "$@" --team "$j_team"
    set -- "$@" "$j_repo"
fi

# ---- options ------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--team)       TEAM_ID="$2"; shift ;;
        -m|--match)      MATCH="$2"; shift ;;
        -x|--exclude)    EXCLUDE="$2"; shift ;;
        -r|--tag)        WANT_TAG="$2"; shift ;;
        -p|--prerelease) PRERELEASE=1 ;;
        -a|--app)        APP_NAME="${2%.app}"; shift ;;
        -f|--force)      FORCE=1 ;;
        -n|--dry-run)    DRY_RUN=1 ;;
        -d|--dock)       ADD_TO_DOCK=1 ;;
        -g|--dialog)     USE_DIALOG=1 ;;
        --arch)          ARCH="$2"; shift ;;
        --no-rosetta)    ALLOW_ROSETTA=0 ;;
        --apps-dir)      APPS_DIR="${2%/}"; APPS_DIR_SET=1; shift ;;
        --bin-dir)       BIN_DIR="${2%/}"; shift ;;
        --proxy)         PROXY="$2"; shift ;;
        --file)          LOCAL_FILE="$2"; shift ;;
        --no-adhoc)      ADHOC=0 ;;
        --fix)           shift; while [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; do FIX_PATHS+=("$1"); shift; done; continue ;;
        -q|--quiet)      QUIET=1 ;;
        -h|--help)       usage 0 ;;
        -*)              echo "Unknown option: $1" >&2; usage 2 ;;
        *)               REPO="$1" ;;
    esac
    shift
done

# Accept https://github.com/owner/repo[/anything][.git]
REPO="${REPO#http://}"; REPO="${REPO#https://}"; REPO="${REPO#github.com/}"; REPO="${REPO#www.github.com/}"
REPO=$(echo "$REPO" | /usr/bin/awk -F/ '{print $1"/"$2}'); REPO="${REPO%.git}"
if [ -n "$LOCAL_FILE" ]; then
    [ -f "$LOCAL_FILE" ] || { echo "No such file: $LOCAL_FILE" >&2; exit 2; }
    LOCAL_FILE=$(cd "$(dirname "$LOCAL_FILE")" && pwd)/$(basename "$LOCAL_FILE")
    case "$REPO" in */?*) ;; *) REPO="local/$(basename "$LOCAL_FILE" | sed 's/\..*//')" ;; esac
fi
[ ${#FIX_PATHS[@]} -gt 0 ] && REPO="fix/fix"
case "$REPO" in
    */?*) ;;
    *) echo "Need a repo as owner/repo" >&2; usage 2 ;;
esac
REPO_NAME="${REPO#*/}"

# ---- privileges: installing needs root; a dry run does not ----------------------------
if [ ${#FIX_PATHS[@]} -gt 0 ] && [ "$(/usr/bin/id -u)" -ne 0 ]; then
    for f in "${FIX_PATHS[@]}"; do
        if [ ! -w "$f" ] || /usr/bin/find "$f" ! -user "$(/usr/bin/id -un)" -print -quit 2>/dev/null | /usr/bin/grep -q .; then
            echo "Fixing $f needs root, re-running with sudo..." >&2
            exec /usr/bin/sudo /bin/bash "$SCRIPT_PATH" "${ORIG_ARGS[@]}"
        fi
    done
fi
if [ ${#FIX_PATHS[@]} -eq 0 ] && [ "$DRY_RUN" = 0 ] && [ "$(/usr/bin/id -u)" -ne 0 ] && [ "$APPS_DIR_SET" = 0 ]; then
    echo "Installing needs root, re-running with sudo..." >&2
    exec /usr/bin/sudo -E /bin/bash "$SCRIPT_PATH" "$REPO" \
        ${TEAM_ID:+--team "$TEAM_ID"} ${MATCH:+--match "$MATCH"} ${EXCLUDE:+--exclude "$EXCLUDE"} \
        ${WANT_TAG:+--tag "$WANT_TAG"} ${APP_NAME:+--app "$APP_NAME"} ${ARCH:+--arch "$ARCH"} \
        ${PROXY:+--proxy "$PROXY"} ${LOCAL_FILE:+--file "$LOCAL_FILE"} --bin-dir "$BIN_DIR" \
        $([ "$PRERELEASE" = 1 ] && echo --prerelease) $([ "$FORCE" = 1 ] && echo --force) \
        $([ "$ADD_TO_DOCK" = 1 ] && echo --dock) $([ "$USE_DIALOG" = 1 ] && echo --dialog) \
        $([ "$ALLOW_ROSETTA" = 0 ] && echo --no-rosetta) $([ "$QUIET" = 1 ] && echo --quiet) \
        $([ "$ADHOC" = 0 ] && echo --no-adhoc)
fi
IS_ROOT=0; [ "$(/usr/bin/id -u)" -eq 0 ] && IS_ROOT=1

# ---- logging --------------------------------------------------------------------------
log() {
    local line
    line="$(/bin/date '+%Y-%m-%d %H:%M:%S') [$SCRIPT_NAME] $*"
    [ "$QUIET" = 1 ] || echo "$line"
    [ "$IS_ROOT" = 1 ] && [ "$DRY_RUN" = 0 ] && echo "$line" >> "$LOGFILE" 2>/dev/null
    return 0
}
die() { QUIET=0; log "ERROR: $*"; exit 1; }

# ---- console user -----------------------------------------------------------------------
CONSOLE_USER=$(/usr/bin/stat -f%Su /dev/console 2>/dev/null)
case "$CONSOLE_USER" in root|_mbsetupuser|loginwindow|"") CONSOLE_USER="" ;; esac
CONSOLE_UID=""; [ -n "$CONSOLE_USER" ] && CONSOLE_UID=$(/usr/bin/id -u "$CONSOLE_USER")
run_as_user() {
    [ -n "$CONSOLE_USER" ] || return 1
    if [ "$IS_ROOT" = 1 ]; then
        /bin/launchctl asuser "$CONSOLE_UID" /usr/bin/sudo -u "$CONSOLE_USER" "$@"
    else
        "$@"
    fi
}

# ---- CPU ---------------------------------------------------------------------------------
# hw.optional.arm64 is right even when this script runs under Rosetta (uname -m would say x86_64)
if [ -z "$ARCH" ]; then
    if [ "$(/usr/sbin/sysctl -in hw.optional.arm64 2>/dev/null)" = "1" ]; then ARCH=arm64; else ARCH=x86_64; fi
fi
case "$ARCH" in arm64|x86_64) ;; *) die "--arch must be arm64 or x86_64" ;; esac
rosetta_present() { /usr/bin/pgrep -q oahd 2>/dev/null || /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; }

# ---- work dir + cleanup ------------------------------------------------------------------
WORK=$(/usr/bin/mktemp -d "/private/tmp/${SCRIPT_NAME}.XXXXXX") || die "could not create temp dir"
MOUNTS=()
DIALOG_PID=""; DIALOG_CMD="$WORK/dialog.cmd"
cleanup() {
    local rc=$? m
    if [ -n "$DIALOG_PID" ] && /bin/ps -p "$DIALOG_PID" >/dev/null 2>&1; then
        if [ "$rc" -eq 0 ]; then dialog_cmd "progress: complete"; dialog_cmd "progresstext: Done"
        else dialog_cmd "progresstext: Install failed"; fi
        /bin/sleep 2; dialog_cmd "quit:"; wait "$DIALOG_PID" 2>/dev/null
    fi
    for m in ${MOUNTS[@]+"${MOUNTS[@]}"}; do
        /usr/bin/hdiutil detach "$m" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$m" -quiet -force 2>/dev/null
    done
    /bin/rm -rf "$WORK"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

CURL=(/usr/bin/curl --location --fail --silent --show-error --connect-timeout 20 --retry 3)
[ -n "$PROXY" ] && CURL+=(--proxy "$PROXY")

# ---- swiftDialog (optional) ----------------------------------------------------------------
dialog_cmd() { [ -n "$DIALOG_PID" ] && echo "$1" >> "$DIALOG_CMD"; return 0; }
step() { dialog_cmd "progress: $1"; dialog_cmd "progresstext: $2"; log "$2"; }

# Is an enrolment tool already showing progress full screen? Then our window is pointless
# (and would sit behind it). Prints the tool's name.
# Note: Jamf Setup Manager's process is "Setup Manager" (com.jamf.setupmanager),
# not "JamfSetupManager".
onboarding_tool() {
    local name
    for name in "Setup Manager" "DEPNotify" "IBM Notifier"; do
        if /usr/bin/pgrep -x "$name" >/dev/null 2>&1; then echo "$name"; return 0; fi
    done
    if /usr/bin/pgrep -f '/Setup Manager\.app/Contents/MacOS/' >/dev/null 2>&1; then
        echo "Setup Manager"; return 0
    fi
    return 1
}

start_dialog() {
    [ "$USE_DIALOG" = 1 ] && [ "$DRY_RUN" = 0 ] || return 0
    [ -n "$CONSOLE_USER" ] || { log "No one logged in, so no progress window"; return 0; }
    local tool
    if tool=$(onboarding_tool); then
        log "$tool is running and already shows progress, so no swiftDialog window"
        return 0
    fi
    if [ ! -x "$DIALOG_BIN" ]; then
        log "swiftDialog missing, installing it first"
        /bin/bash "$SCRIPT_PATH" swiftDialog/swiftDialog --team "$DIALOG_TEAM" --quiet \
            ${PROXY:+--proxy "$PROXY"} || { log "Could not install swiftDialog, continuing silently"; return 0; }
    fi
    local icon="SF=arrow.down.circle.fill"
    [ -n "$APP_NAME" ] && [ -d "$APPS_DIR/$APP_NAME.app" ] && icon="$APPS_DIR/$APP_NAME.app"
    : > "$DIALOG_CMD"; /bin/chmod 666 "$DIALOG_CMD"
    "$DIALOG_BIN" --title "${APP_NAME:-$REPO_NAME}" --message "Installing..." --icon "$icon" \
        --mini --position bottomright --moveable --ontop --progress 100 \
        --progresstext "Preparing..." --quitkey k --commandfile "$DIALOG_CMD" >/dev/null 2>&1 &
    DIALOG_PID=$!
    /bin/sleep 0.5
    /bin/ps -p "$DIALOG_PID" >/dev/null 2>&1 || DIALOG_PID=""
}

# =====================================================================================
# 1. RELEASE LOOKUP
#    API first (JSON parsed with JavaScript for Automation, so no jq needed);
#    if the API is rate-limited or down, scrape the release page like Installomator does.
# =====================================================================================
TAG=""; A_NAME=(); A_URL=(); A_SIZE=(); A_DIGEST=()

/bin/cat > "$WORK/parse.js" <<'JS'
function run(argv) {
    ObjC.import('Foundation');
    var s = $.NSString.stringWithContentsOfFileEncodingError(argv[0], 4, null).js;
    var j; try { j = JSON.parse(s); } catch (e) { return ''; }
    if (Array.isArray(j)) {
        j = j.filter(function (r) { return !r.draft && (argv[1] === '1' || !r.prerelease); })[0];
    }
    if (!j || !j.tag_name) return '';
    var out = ['TAG\t' + j.tag_name];
    (j.assets || []).forEach(function (a) {
        out.push(['ASSET', a.name, a.browser_download_url, a.size || 0, a.digest || ''].join('\t'));
    });
    return out.join('\n');
}
JS

api_get() {  # api_get <path> <outfile>
    local hdr=(-H "Accept: application/vnd.github+json")
    [ -n "$GITHUB_TOKEN" ] && hdr+=(-H "Authorization: Bearer $GITHUB_TOKEN")
    "${CURL[@]}" "${hdr[@]}" "https://api.github.com/repos/$REPO/$1" -o "$2" 2>/dev/null
}

load_parsed() {  # read TAG + assets from parser output on stdin
    local kind name url size digest
    while IFS=$'\t' read -r kind name url size digest; do
        case "$kind" in
            TAG)   TAG="$name" ;;
            ASSET) A_NAME+=("$name"); A_URL+=("$url"); A_SIZE+=("${size:-0}"); A_DIGEST+=("$digest") ;;
        esac
    done
}

get_release() {
    local json="$WORK/release.json" parsed=""
    if [ -n "$WANT_TAG" ]; then
        api_get "releases/tags/$WANT_TAG" "$json" && parsed=$(/usr/bin/osascript -l JavaScript "$WORK/parse.js" "$json" 1)
    elif [ "$PRERELEASE" = 1 ]; then
        api_get "releases?per_page=20" "$json" && parsed=$(/usr/bin/osascript -l JavaScript "$WORK/parse.js" "$json" 1)
    else
        api_get "releases/latest" "$json" && parsed=$(/usr/bin/osascript -l JavaScript "$WORK/parse.js" "$json" 0)
        # /latest 404s when a repo only has pre-releases (or marks none as latest): use the list
        if [ -z "$parsed" ] && api_get "releases?per_page=20" "$json"; then
            parsed=$(/usr/bin/osascript -l JavaScript "$WORK/parse.js" "$json" 0)
        fi
    fi
    if [ -n "$parsed" ]; then
        load_parsed <<< "$parsed"
    else
        log "GitHub API unavailable or rate-limited, reading the release page instead"
        if [ -n "$WANT_TAG" ]; then TAG="$WANT_TAG"; else
            TAG=$("${CURL[@]}" -I -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" \
                  | /usr/bin/sed -n 's#.*/releases/tag/##p')
        fi
        [ -n "$TAG" ] || die "could not find a release for $REPO"
        local url
        while IFS= read -r url; do
            [ -n "$url" ] || continue
            A_NAME+=("$(/usr/bin/basename "$url")"); A_URL+=("$url"); A_SIZE+=(0); A_DIGEST+=("")
        done < <("${CURL[@]}" "https://github.com/$REPO/releases/expanded_assets/$TAG" 2>/dev/null \
                 | /usr/bin/grep -Eo 'href="[^"]*/releases/download/[^"]+"' \
                 | /usr/bin/sed -E 's/^href="//; s/"$//; s#^/#https://github.com/#' | /usr/bin/sort -u)
    fi
    [ -n "$TAG" ] || die "could not find a release for $REPO"
    [ ${#A_NAME[@]} -gt 0 ] || die "release $TAG of $REPO has no downloadable assets"
    VERSION=$(echo "$TAG" | /usr/bin/sed -E 's/^[^0-9]*//')
}

# =====================================================================================
# 2. ASSET SCORING
#    Drop anything for another OS, checksums/signatures/debug symbols, and anything we
#    can't install. Then score: CPU match first, then a macOS hint, then the file type.
#      CPU:  this CPU 30, universal 25, no CPU in the name 20, Intel on Apple silicon 5
#            (Rosetta fallback, only if nothing native exists), Apple silicon on Intel: dropped
#      +10 name says mac/macos/osx/darwin/apple
#      type: pkg 8, dmg 6, zip 4, tar 3, bare binary 2
# =====================================================================================
RE_ARM='(arm64|aarch64|apple[-_. ]?silicon|(^|[^a-z0-9])arm([^a-z0-9]|$))'
RE_X86='(x86[-_]?64|(^|[^a-z0-9])x64|amd64|intel|(^|[^a-z0-9])x86([^a-z0-9]|$)|i386)'
RE_UNI='(universal|(^|[^a-z0-9])univ|(^|[^a-z0-9])fat([^a-z0-9]|$))'
RE_MAC='(mac|osx|darwin|apple)'
RE_OTHER_OS='((^|[^a-z0-9])win(dows|32|64)?([^a-z]|$)|linux|ubuntu|debian|fedora|centos|rhel|alpine|android|(^|[^a-z0-9])ios([^a-z]|$)|freebsd|openbsd|netbsd|dragonfly|solaris|illumos|aix|plan9|haiku|wasm|riscv|s390x|ppc64|mips|loong|\.(exe|msi|msix|appx|appimage|deb|rpm|apk|snap|flatpak)$)'
RE_JUNK='(\.(sha(1|256|512)(sum)?|md5|sig|asc|pem|crt|minisig|sbom|spdx|intoto|jsonl|json|blockmap|ya?ml|txt|md|nupkg|whl|jar|zsync|delta|patch|bundle)$|sha256sums|checksums|dsym|debug|symbols|(^|[^a-z])src([^a-z]|$)|source|un-?install)'

S_SCORE=(); S_ARCH=(); S_TYPE=()
BEST=-1; PICK=0

classify_type() {  # echo pkg|dmg|zip|tar|bin|"" for a lower-case asset name
    case "$1" in
        *.pkg|*.mpkg) echo pkg ;;
        *.dmg) echo dmg ;;
        *.zip) echo zip ;;
        *.tar.gz|*.tgz|*.tar.bz2|*.tbz|*.tbz2|*.tar.xz|*.txz|*.tar) echo tar ;;
        *.*) # dots in a bare binary name are usually version numbers: tool-1.2.3-darwin-arm64
             if [[ "$1" =~ $RE_MAC ]] && ! [[ "$1" =~ \.[a-z]{2,5}$ ]]; then echo bin; fi ;;
        *) [[ "$1" =~ $RE_MAC ]] && echo bin ;;
    esac
}

score_assets() {
    local i n t arch s native=0
    for ((i = 0; i < ${#A_NAME[@]}; i++)); do
        n=$(echo "${A_NAME[i]}" | /usr/bin/tr '[:upper:]' '[:lower:]')
        S_SCORE[i]=-1; S_ARCH[i]="-"; S_TYPE[i]="-"
        if [ -n "$MATCH" ] && ! echo "${A_NAME[i]}" | /usr/bin/grep -Eiq -- "$MATCH"; then S_ARCH[i]="no --match"; continue; fi
        if [ -n "$EXCLUDE" ] && echo "${A_NAME[i]}" | /usr/bin/grep -Eiq -- "$EXCLUDE"; then S_ARCH[i]="--exclude"; continue; fi
        [[ "$n" =~ $RE_JUNK ]]     && { S_ARCH[i]="skip"; continue; }
        [[ "$n" =~ $RE_OTHER_OS ]] && { S_ARCH[i]="other OS"; continue; }
        t=$(classify_type "$n"); [ -n "$t" ] || { S_ARCH[i]="not installable"; continue; }
        S_TYPE[i]=$t

        if [[ "$n" =~ $RE_UNI ]] || { [[ "$n" =~ $RE_ARM ]] && [[ "$n" =~ $RE_X86 ]]; }; then arch=universal
        elif [[ "$n" =~ $RE_ARM ]]; then arch=arm64
        elif [[ "$n" =~ $RE_X86 ]]; then arch=x86_64
        else arch=any; fi
        S_ARCH[i]=$arch

        if   [ "$arch" = "$ARCH" ];     then s=30
        elif [ "$arch" = universal ];   then s=25
        elif [ "$arch" = any ];         then s=20
        elif [ "$ARCH" = arm64 ];       then s=5     # Intel build on Apple silicon
        else S_SCORE[i]=-1; S_ARCH[i]="arm64 (can't run)"; continue; fi
        [ "$s" -ge 20 ] && native=1

        [[ "$n" =~ $RE_MAC ]] && s=$((s + 10))
        case "$t" in pkg) s=$((s+8));; dmg) s=$((s+6));; zip) s=$((s+4));; tar) s=$((s+3));; bin) s=$((s+2));; esac
        S_SCORE[i]=$s
    done

    # If the release clearly ships Mac builds (a pkg/dmg, or "mac" in a name), an archive or
    # binary with no Mac hint is almost always Linux or source code: drop it.
    local strong=0
    for ((i = 0; i < ${#A_NAME[@]}; i++)); do
        [ "${S_SCORE[i]}" -ge 0 ] || continue
        case "${S_TYPE[i]}" in pkg|dmg) strong=1 ;; esac
        echo "${A_NAME[i]}" | /usr/bin/grep -Eiq "$RE_MAC" && strong=1
    done
    if [ "$strong" = 1 ]; then
        for ((i = 0; i < ${#A_NAME[@]}; i++)); do
            [ "${S_SCORE[i]}" -ge 0 ] || continue
            case "${S_TYPE[i]}" in pkg|dmg) continue ;; esac
            echo "${A_NAME[i]}" | /usr/bin/grep -Eiq "$RE_MAC" && continue
            S_SCORE[i]=-1; S_ARCH[i]="no mac hint"
        done
    fi

    # Intel-only fallback on Apple silicon needs Rosetta and must be allowed
    if [ "$ARCH" = arm64 ] && [ "$native" = 0 ]; then
        if [ "$ALLOW_ROSETTA" = 0 ] || ! rosetta_present; then
            for ((i = 0; i < ${#A_NAME[@]}; i++)); do
                [ "${S_ARCH[i]}" = x86_64 ] && { S_SCORE[i]=-1; S_ARCH[i]="x86_64 (no Rosetta)"; }
            done
        fi
    fi

    for ((i = 0; i < ${#A_NAME[@]}; i++)); do
        [ "${S_SCORE[i]}" -gt "$BEST" ] && { BEST=${S_SCORE[i]}; PICK=$i; }   # ties keep the earlier asset
    done
}

print_scores() {
    local i mark size
    printf '\n  %-5s %-6s %-20s %8s  %s\n' SCORE TYPE CPU SIZE ASSET
    for ((i = 0; i < ${#A_NAME[@]}; i++)); do
        mark=" "; [ "$BEST" -ge 0 ] && [ "$i" = "$PICK" ] && mark="*"
        size="${A_SIZE[i]:-0}"
        if [ "$size" -gt 0 ] 2>/dev/null; then size="$(( size / 1048576 ))MB"; else size="?"; fi
        printf '%s %5s %-6s %-20s %8s  %s\n' "$mark" "$([ "${S_SCORE[i]}" -ge 0 ] && echo "${S_SCORE[i]}" || echo "-")" \
            "${S_TYPE[i]}" "${S_ARCH[i]}" "$size" "${A_NAME[i]}"
    done
    echo
}

# =====================================================================================
# 3. INSTALLERS
# =====================================================================================
INSTALLED=()   # paths we put on disk, for the receipt
FIRST_APP=""

signer_team() {  # signer_team <pkg|app> -> Team ID or empty
    case "$1" in
        *.pkg|*.mpkg) /usr/sbin/pkgutil --check-signature "$1" 2>/dev/null \
                        | /usr/bin/sed -nE '/^ *1\. /s/.*\(([A-Z0-9]{10})\)$/\1/p' | /usr/bin/head -1 ;;
        *)            /usr/bin/codesign -dv --verbose=2 "$1" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p' ;;
    esac
}

check_team() {
    local team; team=$(signer_team "$1")
    if [ -n "$TEAM_ID" ]; then
        [ "$team" = "$TEAM_ID" ] || die "$(/usr/bin/basename "$1") is signed by '${team:-nobody}', expected $TEAM_ID"
        log "Signature OK: Team ID $team"
    elif [ -n "$team" ]; then
        log "Signed by Team ID $team (pass --team $team to require it)"
    else
        log "WARNING: $(/usr/bin/basename "$1") is not signed by a developer"
    fi
}

# make_runnable <app or binary>: make sure macOS will open it
#   1. strip com.apple.quarantine, so Gatekeeper never shows "can't be opened" / "damaged"
#   2. if the code signature is missing or broken, ad-hoc sign it (Apple silicon kills
#      unsigned arm64 code outright). A valid developer signature is never touched:
#      re-signing would break keychain access and privacy (TCC) permissions.
make_runnable() {
    local p="$1" n; n=$(/usr/bin/basename "$p")
    [ -e "$p" ] || return 0
    if /usr/bin/xattr -r "$p" 2>/dev/null | /usr/bin/grep -q 'com.apple.quarantine'; then
        /usr/bin/xattr -dr com.apple.quarantine "$p" 2>/dev/null && log "Removed quarantine from $n"
    fi
    if ! /usr/bin/codesign --verify --deep --strict "$p" >/dev/null 2>&1; then
        if [ "$ADHOC" = 1 ]; then
            if /usr/bin/codesign --force --deep --sign - "$p" >/dev/null 2>&1; then
                log "$n had no valid signature: ad-hoc signed it so it will run"
            else
                log "WARNING: $n has no valid signature and ad-hoc signing failed; it may not open"
            fi
        else
            log "WARNING: $n has no valid signature (ad-hoc signing is off)"
        fi
    elif [ -d "$p" ] && ! /usr/sbin/spctl -a -t exec "$p" >/dev/null 2>&1; then
        log "$n isn't notarized; it will still open because it isn't quarantined"
    fi
    return 0
}

# Apps a pkg put on disk: read the receipts it wrote (newer than our stamp file)
pkg_apps() {
    local r id vol loc f
    /usr/bin/find /var/db/receipts -name '*.plist' -newer "$WORK/stamp" 2>/dev/null | while IFS= read -r r; do
        id=$(/usr/bin/basename "$r" .plist)
        vol=$(/usr/sbin/pkgutil --pkg-info "$id" 2>/dev/null | /usr/bin/sed -n 's/^volume: //p')
        loc=$(/usr/sbin/pkgutil --pkg-info "$id" 2>/dev/null | /usr/bin/sed -n 's/^location: //p')
        /usr/sbin/pkgutil --only-dirs --files "$id" 2>/dev/null | /usr/bin/grep -E '\.app$' | /usr/bin/grep -v '\.app/' \
            | while IFS= read -r f; do
                f="${vol%/}/${loc:+${loc#/}/}$f"; f=$(echo "$f" | /usr/bin/sed 's#//*#/#g')
                [ -d "$f" ] && echo "$f"
            done
    done | /usr/bin/sort -u
}

install_pkg() {
    [ "$IS_ROOT" = 1 ] || die "installing a .pkg needs root"
    check_team "$1"
    step 80 "Running installer: $(/usr/bin/basename "$1")"
    /usr/bin/touch "$WORK/stamp"; /bin/sleep 1
    /usr/sbin/installer -pkg "$1" -target / || die "installer failed for $(/usr/bin/basename "$1")"
    INSTALLED+=("pkg:$(/usr/bin/basename "$1")")
    local app
    while IFS= read -r app; do
        [ -n "$app" ] || continue
        make_runnable "$app"
        [ -n "$FIRST_APP" ] || FIRST_APP="$app"
    done < <(pkg_apps)
}

plist_val() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }

quit_app() {  # politely quit a running app, then force it. Returns 0 if it had been running.
    local exe bid tries=0
    exe=$(plist_val "$1" CFBundleExecutable); bid=$(plist_val "$1" CFBundleIdentifier)
    [ -n "$exe" ] && /usr/bin/pgrep -xq "$exe" || return 1
    log "Asking $exe to quit"
    run_as_user /usr/bin/osascript -e "tell application id \"$bid\" to quit" >/dev/null 2>&1
    while /usr/bin/pgrep -xq "$exe" && [ $tries -lt 10 ]; do /bin/sleep 1; tries=$((tries + 1)); done
    if /usr/bin/pgrep -xq "$exe"; then
        log "$exe did not quit, killing it"
        /usr/bin/pkill -x "$exe"; /bin/sleep 2; /usr/bin/pkill -9 -x "$exe" 2>/dev/null
    fi
    return 0
}

install_app() {
    local src="$1" name dest was_running=0
    name=$(/usr/bin/basename "$src"); dest="$APPS_DIR/$name"
    case "$name" in "Install "*|*Installer.app) log "NOTE: $name looks like an installer app, copying it anyway" ;; esac
    check_team "$src"
    [ -d "$dest" ] && quit_app "$dest" && was_running=1
    step 85 "Copying $name to $APPS_DIR"
    /bin/rm -rf "$dest"                                   # never copy over an existing bundle
    /usr/bin/ditto --noqtn "$src" "$dest" || die "copy to $dest failed"
    if [ "$IS_ROOT" = 1 ]; then
        /usr/sbin/chown -R root:wheel "$dest"; /bin/chmod -R go-w "$dest"
    fi
    make_runnable "$dest"
    log "Installed $name $(plist_val "$dest" CFBundleShortVersionString)"
    INSTALLED+=("$dest"); [ -n "$FIRST_APP" ] || FIRST_APP="$dest"
    [ "$was_running" = 1 ] && { log "Reopening $name"; run_as_user /usr/bin/open "$dest"; }
}

install_bin() {
    local src="$1" name="${2:-$(/usr/bin/basename "$1")}"
    /bin/mkdir -p "$BIN_DIR" || die "cannot create $BIN_DIR"
    /usr/bin/install -m 755 "$src" "$BIN_DIR/$name" || die "copy to $BIN_DIR failed"
    make_runnable "$BIN_DIR/$name"
    log "Installed $BIN_DIR/$name"
    INSTALLED+=("$BIN_DIR/$name")
}

is_macho() { /usr/bin/file -b "$1" 2>/dev/null | /usr/bin/grep -q '^Mach-O'; }

MNT_OUT=""
mount_dmg() {  # mount_dmg <dmg> -> sets MNT_OUT (no subshell, so MOUNTS is kept for cleanup)
    local mnt; mnt=$(/usr/bin/mktemp -d "$WORK/mnt.XXXX")
    # piped "Y" accepts licence agreements embedded in some dmgs
    echo Y | /usr/bin/hdiutil attach "$1" -nobrowse -readonly -noverify -noautoopen -mountpoint "$mnt" -quiet >/dev/null \
        || die "could not mount $(/usr/bin/basename "$1")"
    MOUNTS+=("$mnt"); MNT_OUT="$mnt"
}

extract() {  # extract <archive> -> prints folder
    local out; out=$(/usr/bin/mktemp -d "$WORK/x.XXXX")
    case "$1" in
        *.zip|*.ZIP) /usr/bin/ditto -x -k "$1" "$out" || die "could not unzip $(/usr/bin/basename "$1")" ;;
        *)           /usr/bin/tar -xf "$1" -C "$out" || die "could not extract $(/usr/bin/basename "$1")" ;;
    esac
    /bin/rm -rf "$out/__MACOSX"; echo "$out"
}

FINDX=(-not -name '._*' -not -path '*/__MACOSX/*')

# Uninstallers and removal tools ship inside lots of dmgs/zips: never run or copy them.
# Checks the file name, an app's bundle name + id, and a pkg's own title.
#   names/titles: "Uninstall Foo", "Foo Uninstaller", "Remove Foo", "Foo Remover", "Foo Removal Tool"
#   bundle ids:   ending in uninstall / uninstaller / remover (com.foo.FooUninstaller)
#   ("Background Remover Pro" is left alone: "remover" must be the last word)
RE_UNINSTALL_NAME='(un-?install|^remove[-_ ]|[-_ ]remover$|^remover$|removal[-_ ]?tool|clean-?up[-_ ]?tool)'
RE_UNINSTALL_ID='(un-?install|remover)(er|-?tool|-?app)?$'   # the bundle id must END with it
is_uninstaller() {
    local base names=() n
    base=$(/usr/bin/basename "$1"); base="${base%.*}"
    names=("$base")
    case "$1" in
        *.app) names+=("$(plist_val "$1" CFBundleName)" "$(plist_val "$1" CFBundleDisplayName)")
               plist_val "$1" CFBundleIdentifier | /usr/bin/grep -Eiq "$RE_UNINSTALL_ID" && names+=("uninstall") ;;
        *.pkg|*.mpkg) names+=("$(/usr/sbin/installer -pkginfo -pkg "$1" 2>/dev/null | /usr/bin/head -1)") ;;
    esac
    for n in "${names[@]}"; do
        [ -n "$n" ] || continue
        if echo "$n" | /usr/bin/grep -Eiq "$RE_UNINSTALL_NAME"; then
            log "Skipping uninstaller: $(/usr/bin/basename "$1")"
            return 0
        fi
    done
    return 1
}

# install_from <folder> [depth]: pkgs win; else apps; else nested dmg/zip/tar; else CLI binaries
install_from() {
    local dir="$1" depth="${2:-0}" item found=0
    while IFS= read -r item; do
        [ -n "$item" ] || continue; is_uninstaller "$item" && continue; found=1; install_pkg "$item"
    done < <(/usr/bin/find "$dir" -maxdepth 3 \( -name '*.pkg' -o -name '*.mpkg' \) "${FINDX[@]}" -prune 2>/dev/null)
    [ "$found" = 1 ] && return 0

    while IFS= read -r item; do
        [ -n "$item" ] || continue; is_uninstaller "$item" && continue; found=1; install_app "$item"
    done < <(/usr/bin/find "$dir" -maxdepth 3 -type d -name '*.app' "${FINDX[@]}" -prune 2>/dev/null)
    [ "$found" = 1 ] && return 0

    if [ "$depth" -lt 2 ]; then
        while IFS= read -r item; do
            [ -n "$item" ] || continue; is_uninstaller "$item" && continue; found=1
            log "Opening nested $(/usr/bin/basename "$item")"
            case "$item" in
                *.dmg) mount_dmg "$item"; install_from "$MNT_OUT" $((depth + 1)) ;;
                *)     install_from "$(extract "$item")" $((depth + 1)) ;;
            esac
        done < <(/usr/bin/find "$dir" -maxdepth 3 -type f \( -iname '*.dmg' -o -iname '*.zip' -o -iname '*.tar.gz' \
                    -o -iname '*.tgz' -o -iname '*.tar.xz' -o -iname '*.tar.bz2' \) "${FINDX[@]}" 2>/dev/null)
        [ "$found" = 1 ] && return 0
    fi

    # Command-line tools: executable Mach-O files (skip libraries and anything inside bundles)
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        is_macho "$item" || continue
        is_uninstaller "$item" && continue
        /usr/bin/file -b "$item" | /usr/bin/grep -q 'dynamically linked shared library\|bundle' && continue
        found=1; install_bin "$item"
    done < <(/usr/bin/find "$dir" -maxdepth 4 -type f -perm +111 "${FINDX[@]}" -not -path '*.app/*' \
                -not -path '*.framework/*' -not -name '*.dylib' 2>/dev/null)
    [ "$found" = 1 ] && return 0
    return 1
}

# =====================================================================================
# 4. RECEIPT: remembers which tag we installed and what it put on disk, so re-runs
#    (e.g. a recurring Jamf policy) skip the download when nothing has changed.
# =====================================================================================
RECEIPT="$RECEIPTS/$(echo "$REPO" | /usr/bin/tr '/' '_').txt"

up_to_date() {
    [ "$FORCE" = 1 ] && return 1
    if [ -n "$APP_NAME" ] && [ -d "$APPS_DIR/$APP_NAME.app" ]; then
        local have; have=$(plist_val "$APPS_DIR/$APP_NAME.app" CFBundleShortVersionString)
        [ -n "$have" ] && [ "$have" = "$VERSION" ] && { log "$APP_NAME $have is already the latest"; return 0; }
    fi
    [ -f "$RECEIPT" ] || return 1
    [ "$(/usr/bin/head -1 "$RECEIPT")" = "$TAG" ] || return 1
    local p
    while IFS= read -r p; do
        case "$p" in pkg:*|"") ;; *) [ -e "$p" ] || return 1 ;; esac
    done < <(/usr/bin/tail -n +2 "$RECEIPT")
    log "$REPO $TAG is already installed (use --force to reinstall)"
    return 0
}

write_receipt() {
    /bin/mkdir -p "$RECEIPTS" 2>/dev/null || return 0
    { echo "$TAG"; printf '%s\n' ${INSTALLED[@]+"${INSTALLED[@]}"}; } > "$RECEIPT" 2>/dev/null
}

# =====================================================================================
# 5. DOCK (optional)
# =====================================================================================
add_to_dock() {
    [ "$ADD_TO_DOCK" = 1 ] || return 0
    local app="${FIRST_APP}"
    [ -z "$app" ] && [ -n "$APP_NAME" ] && app="$APPS_DIR/$APP_NAME.app"
    [ -n "$app" ] && [ -d "$app" ] || { log "No app to add to the Dock"; return 0; }
    [ -n "$CONSOLE_USER" ] || { log "No one logged in, skipping the Dock"; return 0; }
    if run_as_user /usr/bin/defaults read com.apple.dock persistent-apps 2>/dev/null | /usr/bin/grep -qF "$app"; then
        log "Already in the Dock: $(/usr/bin/basename "$app")"; return 0
    fi
    run_as_user /usr/bin/defaults write com.apple.dock persistent-apps -array-add \
        "<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>${app}</string><key>_CFURLStringType</key><integer>0</integer></dict></dict></dict>"
    run_as_user /usr/bin/killall Dock
    log "Added to the Dock: $(/usr/bin/basename "$app")"
}

# =====================================================================================
# 6. DOWNLOAD
# =====================================================================================
download() {  # download <url> <file> <expected size>
    local url="$1" out="$2" expected="${3:-0}" pid got
    "${CURL[@]}" "$url" -o "$out" &
    pid=$!
    while /bin/ps -p "$pid" >/dev/null 2>&1; do
        if [ -n "$DIALOG_PID" ] && [ -f "$out" ] && [ "$expected" -gt 0 ] 2>/dev/null; then
            got=$(/usr/bin/stat -f%z "$out")
            dialog_cmd "progress: $(( 10 + got * 55 / expected ))"
            dialog_cmd "progresstext: Downloading $(( got / 1048576 )) of $(( expected / 1048576 )) MB"
        fi
        /bin/sleep 1
    done
    wait "$pid"
}

verify_digest() {  # GitHub publishes sha256 digests for release assets
    local want="$1" file="$2" got
    case "$want" in
        sha256:*) got=$(/usr/bin/shasum -a 256 "$file" | /usr/bin/awk '{print $1}')
                  [ "$got" = "${want#sha256:}" ] || die "checksum mismatch for $(/usr/bin/basename "$file")"
                  log "Checksum OK (sha256)" ;;
        *) log "No checksum published for this asset" ;;
    esac
}

# =====================================================================================
# MAIN
# =====================================================================================
log "gh-install $VERSION_SCRIPT: $REPO on $ARCH$([ "$DRY_RUN" = 1 ] && echo ', dry run')"
if [ ${#FIX_PATHS[@]} -gt 0 ]; then
    for f in "${FIX_PATHS[@]}"; do
        [ -e "$f" ] || { log "Not found: $f"; continue; }
        make_runnable "$f"
        log "Checked $f"
    done
    exit 0
fi
if [ -n "$LOCAL_FILE" ]; then
    TAG="local"; A_NAME=("$(/usr/bin/basename "$LOCAL_FILE")"); A_URL=("file://$LOCAL_FILE"); A_SIZE=(0); A_DIGEST=("")
    S_TYPE=("$(classify_type "$(echo "${A_NAME[0]}" | /usr/bin/tr '[:upper:]' '[:lower:]')")"); S_ARCH=(local); S_SCORE=(1)
    [ -n "${S_TYPE[0]}" ] || die "don't know how to install ${A_NAME[0]}"
    FORCE=1; BEST=1; PICK=0
else
get_release
log "Release: $TAG (${#A_NAME[@]} assets)"
score_assets
fi

if [ "$DRY_RUN" = 1 ]; then
    print_scores
    if [ "$BEST" -ge 0 ]; then
        log "Would install: ${A_NAME[PICK]}"
        up_to_date >/dev/null && log "(already up to date, so a real run would skip it)"
    else
        log "Nothing suitable for $ARCH macOS in $TAG"
    fi
    exit 0
fi

if [ "$BEST" -lt 0 ]; then
    print_scores
    die "no asset in $REPO $TAG suits macOS on $ARCH (try --match, --prerelease or --tag)"
fi
[ "$QUIET" = 1 ] || print_scores
[ "${S_ARCH[PICK]}" = x86_64 ] && [ "$ARCH" = arm64 ] && log "NOTE: only an Intel build exists, it will run under Rosetta"

up_to_date && exit 0
start_dialog

FILE="$WORK/dl/${A_NAME[PICK]}"; /bin/mkdir -p "$WORK/dl"
step 10 "Downloading ${A_NAME[PICK]}"
download "${A_URL[PICK]}" "$FILE" "${A_SIZE[PICK]}" || die "download failed: ${A_URL[PICK]}"
[ -s "$FILE" ] || die "downloaded file is empty"
verify_digest "${A_DIGEST[PICK]}" "$FILE"

is_uninstaller "$FILE" && die "${A_NAME[PICK]} is an uninstaller, not installing it"
step 70 "Installing ${A_NAME[PICK]}"
case "${S_TYPE[PICK]}" in
    pkg) install_pkg "$FILE" ;;
    dmg) mount_dmg "$FILE"; install_from "$MNT_OUT" 1 || die "nothing installable inside the dmg" ;;
    zip|tar) install_from "$(extract "$FILE")" || die "nothing installable inside the archive" ;;
    bin) is_macho "$FILE" || die "${A_NAME[PICK]} is not a macOS program"
         install_bin "$FILE" "$(echo "$REPO_NAME" | /usr/bin/tr '[:upper:]' '[:lower:]')" ;;
esac

step 95 "Finishing up"
add_to_dock
write_receipt
log "Done: $REPO $TAG"
exit 0
