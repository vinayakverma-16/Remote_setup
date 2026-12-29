#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
#  site-setup.sh  —  Temporary Remote Support Script
#  Run this on the ON-SITE Linux PC so your office PC can SSH in.
#
#  Usage:   sudo bash site-setup.sh
#  Cleanup: Press Ctrl+C when done — everything is auto-removed.
# ──────────────────────────────────────────────────────────────
set -euo pipefail

# ── Config ────────────────────────────────────────────────────
TUNNEL_METHOD="${1:-pinggy}"          # pinggy | ngrok | serveo | bore | tmate
GIVE_SUDO="yes"                    # "yes" = temp user gets sudo
BORE_SERVER="bore.pub"
SESSION_TIMEOUT="${SESSION_TIMEOUT:-7200}"  # Auto-expire session after 2 hours (seconds)
# ──────────────────────────────────────────────────────────────

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# State tracking for cleanup
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || echo "$0")"
TEMP_USER=""
TARGET_USER=""
TARGET_HOME=""
KEY_TAG=""
KEY_FILE=""
AUTH_KEYS_FILE=""
SSHD_DROPIN=""
FAILSAFE_SCRIPT=""
TUNNEL_PID=""
SSHD_WAS_RUNNING=""
BORE_BIN=""
CLEANED_UP=""
declare -A HIST_SNAPSHOT=()

# ── Helpers ───────────────────────────────────────────────────
log()  { echo -e "${GREEN}[✓]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*"; }
banner() {
    echo ""
    echo -e "${CYAN}╔════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}  ${BOLD}$1${NC}"
    echo -e "${CYAN}╚════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

# ── Root check ────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    err "This script must be run as root.  Try:  sudo bash $0"
    exit 1
fi

# ── Cleanup (runs on EXIT / Ctrl+C / terminal close) ─────────
remove_support_user() {
    local user="$1"
    if id "$user" &>/dev/null; then
        rm -f "/etc/sudoers.d/$user" 2>/dev/null || true
        pkill -u "$user" 2>/dev/null || true
        sleep 1
        userdel -r "$user" 2>/dev/null || userdel -f "$user" 2>/dev/null || true
        rm -rf "/tmp/$user" "/home/$user" 2>/dev/null || true
        return 0
    fi
    return 1
}

cleanup_orphaned_users() {
    local force="${1:-no}"
    local found=0
    while IFS=: read -r uname _; do
        if [[ "$uname" == support_* ]]; then
            # Skip users with active processes unless --cleanup was explicitly passed
            if [[ "$force" != "yes" ]] && pgrep -u "$uname" &>/dev/null; then
                continue
            fi
            systemctl stop "cleanup-${uname}.timer" 2>/dev/null || true
            systemctl reset-failed "cleanup-${uname}.service" 2>/dev/null || true
            if remove_support_user "$uname"; then
                log "Removed leftover temp user '$uname'."
                found=$((found + 1))
            fi
        fi
    done < /etc/passwd
    return 0
}

if [[ "$TUNNEL_METHOD" == "--cleanup" ]]; then
    banner "CLEANING UP LEFTOVER SUPPORT USERS"
    cleanup_orphaned_users "yes"
    log "Done."
    exit 0
fi

snapshot_history() {
    local hfile
    for hfile in "${TARGET_HOME}/.bash_history" "${TARGET_HOME}/.zsh_history" "/root/.bash_history" "/root/.zsh_history"; do
        if [[ -f "$hfile" ]]; then
            HIST_SNAPSHOT["$hfile"]=$(wc -l < "$hfile" 2>/dev/null || echo 0)
        else
            HIST_SNAPSHOT["$hfile"]=-1
        fi
    done
}

cleanup_history() {
    [[ ${#HIST_SNAPSHOT[@]} -eq 0 ]] && return 0
    local hfile orig_lines
    for hfile in "${!HIST_SNAPSHOT[@]}"; do
        orig_lines="${HIST_SNAPSHOT[$hfile]}"
        if [[ "$orig_lines" == "-1" ]]; then
            rm -f "$hfile" 2>/dev/null || true
        elif [[ -f "$hfile" ]]; then
            head -n "$orig_lines" "$hfile" > "${hfile}.tmp" 2>/dev/null && mv "${hfile}.tmp" "$hfile" 2>/dev/null || true
            sed -i '/site-setup\.sh/d; /Remote_setup/d' "$hfile" 2>/dev/null || true
            if [[ -n "$TARGET_HOME" ]] && [[ "$hfile" == "${TARGET_HOME}/"* ]]; then
                chown "${TARGET_USER}:${TARGET_USER}" "$hfile" 2>/dev/null || true
            fi
            chmod 600 "$hfile" 2>/dev/null || true
        fi
    done
    log "Session command history cleaned."
}

cleanup() {
    [[ -n "$CLEANED_UP" ]] && return
    CLEANED_UP="yes"

    echo ""
    banner "CLEANING UP..."

    # Kill tunnel
    if [[ -n "$TUNNEL_PID" ]] && kill -0 "$TUNNEL_PID" 2>/dev/null; then
        kill "$TUNNEL_PID" 2>/dev/null && log "Tunnel stopped."
        sleep 1  # allow remote SSH shell to exit and flush history before restoring
    fi

    # Cancel failsafe timer and remove temporary SSH key
    if [[ -n "$KEY_TAG" ]]; then
        systemctl stop "cleanup-${KEY_TAG}.timer" 2>/dev/null || true
        systemctl reset-failed "cleanup-${KEY_TAG}.service" 2>/dev/null || true
        if [[ -n "$AUTH_KEYS_FILE" ]] && [[ -f "$AUTH_KEYS_FILE" ]]; then
            sed -i "/${KEY_TAG}/d" "$AUTH_KEYS_FILE" 2>/dev/null || true
            log "Temporary SSH key removed from $AUTH_KEYS_FILE."
        fi
    fi
    if [[ -n "$KEY_FILE" ]]; then
        rm -f "$KEY_FILE" "${KEY_FILE}.pub" 2>/dev/null || true
    fi
    if [[ -n "$FAILSAFE_SCRIPT" ]]; then
        rm -f "$FAILSAFE_SCRIPT" 2>/dev/null || true
    fi
    if [[ -n "$SSHD_DROPIN" ]] && [[ -f "$SSHD_DROPIN" ]]; then
        rm -f "$SSHD_DROPIN" 2>/dev/null || true
        systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
    fi

    # Restore shell history (removes remote session commands & initial setup cmd)
    cleanup_history

    # Remove downloaded script from /tmp
    if [[ "$SCRIPT_PATH" == /tmp/* ]] && [[ -f "$SCRIPT_PATH" ]]; then
        rm -f "$SCRIPT_PATH" 2>/dev/null && log "Removed $SCRIPT_PATH."
    fi

    # Also remove any legacy temp user if present
    if [[ -n "$TEMP_USER" ]]; then
        systemctl stop "cleanup-${TEMP_USER}.timer" 2>/dev/null || true
        systemctl reset-failed "cleanup-${TEMP_USER}.service" 2>/dev/null || true
        if remove_support_user "$TEMP_USER"; then
            log "Temp user '$TEMP_USER' removed."
        fi
    fi

    # Stop sshd if we started it
    if [[ "$SSHD_WAS_RUNNING" == "no" ]]; then
        systemctl stop sshd 2>/dev/null || systemctl stop ssh 2>/dev/null || true
        log "SSH server stopped (it wasn't running before)."
    fi

    # Remove bore binary if we downloaded it
    if [[ -n "$BORE_BIN" ]] && [[ -f "$BORE_BIN" ]]; then
        rm -f "$BORE_BIN" && log "Bore binary removed."
    fi

    log "All clean. Session ended."
    echo ""
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Clean up any orphaned support_* users from previous unclosed sessions
cleanup_orphaned_users "no"

# ── Detect package manager ────────────────────────────────────
install_pkg() {
    local pkg="$1"
    if command -v apt-get &>/dev/null; then
        apt-get update -qq && apt-get install -y -qq "$pkg"
    elif command -v dnf &>/dev/null; then
        dnf install -y -q "$pkg"
    elif command -v yum &>/dev/null; then
        yum install -y -q "$pkg"
    elif command -v pacman &>/dev/null; then
        pacman -S --noconfirm --quiet "$pkg"
    elif command -v zypper &>/dev/null; then
        zypper install -y "$pkg"
    else
        err "Could not detect package manager. Install '$pkg' manually."
        exit 1
    fi
}

# ══════════════════════════════════════════════════════════════
#  STEP 1: SSH SERVER
# ══════════════════════════════════════════════════════════════
banner "STEP 1: Setting up SSH Server"

# Check if sshd is already running
if systemctl is-active --quiet sshd 2>/dev/null || systemctl is-active --quiet ssh 2>/dev/null; then
    SSHD_WAS_RUNNING="yes"
    log "SSH server is already running."
else
    SSHD_WAS_RUNNING="no"
    warn "SSH server not running. Installing & starting..."

    if ! command -v sshd &>/dev/null; then
        install_pkg openssh-server
    fi

    systemctl start sshd 2>/dev/null || systemctl start ssh 2>/dev/null
    systemctl enable sshd 2>/dev/null || systemctl enable ssh 2>/dev/null
    log "SSH server started."
fi

# Ensure pubkey auth works without creating any new Linux user
if [[ -d /etc/ssh/sshd_config.d ]]; then
    SSHD_DROPIN="/etc/ssh/sshd_config.d/99-temp-support.conf"
    cat > "$SSHD_DROPIN" <<'EOF'
PubkeyAuthentication yes
PermitRootLogin prohibit-password
EOF
    systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
fi

# ══════════════════════════════════════════════════════════════
#  STEP 2: EPHEMERAL SSH KEY (NO NEW USER CREATED)
# ══════════════════════════════════════════════════════════════
banner "STEP 2: Creating temporary SSH key (no user added)"

TARGET_USER="${SUDO_USER:-root}"
if ! id "$TARGET_USER" &>/dev/null; then
    TARGET_USER="root"
fi
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)

# Snapshot history line counts before the remote session begins
snapshot_history

RAND_SUFFIX=$(od -An -tx1 -N4 /dev/urandom | tr -d ' \n')
KEY_TAG="temp-remote-support-${RAND_SUFFIX}"
KEY_FILE="/tmp/${KEY_TAG}"

ssh-keygen -t ed25519 -N "" -C "$KEY_TAG" -f "$KEY_FILE" -q
mkdir -p "${TARGET_HOME}/.ssh"
chmod 700 "${TARGET_HOME}/.ssh"
AUTH_KEYS_FILE="${TARGET_HOME}/.ssh/authorized_keys"
cat "${KEY_FILE}.pub" >> "$AUTH_KEYS_FILE"
chown "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.ssh" "$AUTH_KEYS_FILE" 2>/dev/null || true
chmod 600 "$AUTH_KEYS_FILE"

# Schedule failsafe cleanup via systemd-run in case the script is killed (SIGKILL/crash/reboot)
if command -v systemd-run &>/dev/null; then
    FAILSAFE_SCRIPT="/tmp/cleanup-${KEY_TAG}.sh"
    {
        echo "#!/usr/bin/env bash"
        echo "sed -i '/${KEY_TAG}/d' '${AUTH_KEYS_FILE}' 2>/dev/null || true"
        echo "rm -f '${KEY_FILE}' '${KEY_FILE}.pub' '/etc/ssh/sshd_config.d/99-temp-support.conf' 2>/dev/null || true"
        [[ "$SCRIPT_PATH" == /tmp/* ]] && echo "rm -f '${SCRIPT_PATH}' 2>/dev/null || true"
        for hfile in "${!HIST_SNAPSHOT[@]}"; do
            orig_lines="${HIST_SNAPSHOT[$hfile]}"
            if [[ "$orig_lines" == "-1" ]]; then
                echo "rm -f '${hfile}' 2>/dev/null || true"
            else
                echo "if [[ -f '${hfile}' ]]; then head -n '${orig_lines}' '${hfile}' > '${hfile}.tmp' && mv '${hfile}.tmp' '${hfile}'; sed -i '/site-setup\\.sh/d; /Remote_setup/d' '${hfile}'; chmod 600 '${hfile}'; fi 2>/dev/null || true"
            fi
        done
        echo "rm -f '${FAILSAFE_SCRIPT}' 2>/dev/null || true"
    } > "$FAILSAFE_SCRIPT"
    chmod +x "$FAILSAFE_SCRIPT"
    systemd-run --unit="cleanup-${KEY_TAG}" --on-active="${SESSION_TIMEOUT}s" "$FAILSAFE_SCRIPT" &>/dev/null || true
fi

log "Temporary SSH key authorized for existing user: ${BOLD}${TARGET_USER}${NC}"

# ══════════════════════════════════════════════════════════════
#  STEP 3: TUNNEL
# ══════════════════════════════════════════════════════════════
banner "STEP 3: Opening tunnel ($TUNNEL_METHOD)"

case "$TUNNEL_METHOD" in

# ── PINGGY (default — no download, no signup, uses port 443) ──
pinggy)
    log "Starting SSH reverse tunnel via Pinggy (port 443)..."
    PINGGY_LOG=$(mktemp /tmp/pinggy_log.XXXXXX)

    # Use -t to force TTY which makes pinggy print the URL
    ssh -p 443 \
        -o StrictHostKeyChecking=no \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=3 \
        -o LogLevel=QUIET \
        -R0:localhost:22 \
        tcp@a.pinggy.io >> "$PINGGY_LOG" 2>&1 &
    TUNNEL_PID=$!

    TUNNEL_HOST=""
    TUNNEL_PORT=""
    log "Waiting for tunnel URL..."
    for i in $(seq 1 45); do
        if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
            break
        fi
        if [[ -s "$PINGGY_LOG" ]]; then
            # Try multiple URL patterns pinggy may output
            FULL_URL=$(grep -oP 'tcp://\S+' "$PINGGY_LOG" | head -1)
            if [[ -z "$FULL_URL" ]]; then
                FULL_URL=$(grep -oP '\S+\.pinggy\.(link|online|io):\d+' "$PINGGY_LOG" | head -1)
                [[ -n "$FULL_URL" ]] && FULL_URL="tcp://$FULL_URL"
            fi
            if [[ -n "$FULL_URL" ]]; then
                HOSTPORT=$(echo "$FULL_URL" | sed 's|tcp://||' | tr -d '[:space:]')
                TUNNEL_PORT=$(echo "$HOSTPORT" | grep -oP ':\K\d+$')
                TUNNEL_HOST=$(echo "$HOSTPORT" | sed "s|:${TUNNEL_PORT}||")
                [[ -n "$TUNNEL_PORT" ]] && break
            fi
        fi
        sleep 1
    done

    if [[ -z "$TUNNEL_PORT" ]]; then
        err "Could not get Pinggy tunnel URL. Raw output:"
        echo "--- BEGIN LOG ---"
        cat "$PINGGY_LOG"
        echo "--- END LOG ---"
        rm -f "$PINGGY_LOG"
        exit 1
    fi

    rm -f "$PINGGY_LOG"
    log "Tunnel established via Pinggy!"
    ;;

# ── SERVEO (no download, uses SSH port 22) ────────────────────
serveo)
    log "Starting SSH reverse tunnel via serveo.net..."
    SERVEO_LOG=$(mktemp /tmp/serveo_log.XXXXXX)

    ssh -o StrictHostKeyChecking=no -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
        -R 0:localhost:22 serveo.net > "$SERVEO_LOG" 2>&1 &
    TUNNEL_PID=$!

    TUNNEL_PORT=""
    for i in $(seq 1 30); do
        if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
            break
        fi
        if [[ -s "$SERVEO_LOG" ]]; then
            # serveo outputs: "Forwarding TCP connections from serveo.net:PORT"
            TUNNEL_PORT=$(grep -oP 'serveo\.net:\K\d+' "$SERVEO_LOG" | head -1)
            [[ -n "$TUNNEL_PORT" ]] && break
        fi
        sleep 1
    done

    if [[ -z "$TUNNEL_PORT" ]]; then
        err "Could not establish serveo tunnel. Log:"
        cat "$SERVEO_LOG"
        rm -f "$SERVEO_LOG"
        # Try bore as fallback
        warn "Trying bore as fallback..."
        TUNNEL_METHOD="bore"
        rm -f "$SERVEO_LOG"
        cleanup
        exec bash "$0" bore
    fi

    TUNNEL_HOST="serveo.net"
    rm -f "$SERVEO_LOG"
    log "Tunnel established via serveo.net!"
    ;;

# ── BORE ──────────────────────────────────────────────────────
bore)
    if ! command -v bore &>/dev/null; then
        log "Downloading bore..."
        ARCH=$(uname -m)
        case "$ARCH" in
            x86_64)  BORE_ARCH="x86_64-unknown-linux-musl" ;;
            aarch64) BORE_ARCH="aarch64-unknown-linux-musl" ;;
            armv7l)  BORE_ARCH="armv7-unknown-linux-musleabihf" ;;
            *)       err "Unsupported architecture: $ARCH"; exit 1 ;;
        esac
        # Get latest version tag from GitHub API
        BORE_VERSION=$(curl -sI "https://github.com/ekzhang/bore/releases/latest" | grep -i "^location:" | grep -oP 'tag/\K[^\s\r]+')
        if [[ -z "$BORE_VERSION" ]]; then
            BORE_VERSION="v0.6.0"  # fallback
        fi
        BORE_URL="https://github.com/ekzhang/bore/releases/download/${BORE_VERSION}/bore-${BORE_VERSION}-${BORE_ARCH}.tar.gz"
        BORE_BIN="/tmp/bore"
        BORE_TMP=$(mktemp /tmp/bore_dl.XXXXXX)
        curl -sL "$BORE_URL" -o "$BORE_TMP"
        # Validate it's actually a gzip file
        if file "$BORE_TMP" | grep -q gzip; then
            tar xzf "$BORE_TMP" -C /tmp
            chmod +x "$BORE_BIN"
            log "bore ${BORE_VERSION} downloaded to /tmp/bore"
        else
            err "Download failed (not a valid archive). URL: $BORE_URL"
            rm -f "$BORE_TMP"
            exit 1
        fi
        rm -f "$BORE_TMP"
    else
        BORE_BIN=$(command -v bore)
    fi

    # Start bore in background and capture output
    BORE_LOG=$(mktemp /tmp/bore_log.XXXXXX)
    "$BORE_BIN" local 22 --to "$BORE_SERVER" > "$BORE_LOG" 2>&1 &
    TUNNEL_PID=$!

    # Wait for bore to connect and get the port
    log "Connecting to ${BORE_SERVER}..."
    TUNNEL_PORT=""
    for i in $(seq 1 30); do
        if [[ -s "$BORE_LOG" ]]; then
            TUNNEL_PORT=$(grep -oP 'bore\.pub:(\d+)' "$BORE_LOG" | head -1 | cut -d: -f2)
            if [[ -n "$TUNNEL_PORT" ]]; then
                break
            fi
            # Also try alternate format
            TUNNEL_PORT=$(grep -oP 'remote port \K\d+' "$BORE_LOG" | head -1)
            if [[ -n "$TUNNEL_PORT" ]]; then
                break
            fi
        fi
        sleep 1
    done

    if [[ -z "$TUNNEL_PORT" ]]; then
        # Show log for debugging
        err "Could not detect tunnel port. Bore log:"
        cat "$BORE_LOG"
        exit 1
    fi

    TUNNEL_HOST="$BORE_SERVER"
    log "Tunnel established!"
    rm -f "$BORE_LOG"
    ;;

# ── NGROK ─────────────────────────────────────────────────────
ngrok)
    NGROK_BIN=""
    if command -v ngrok &>/dev/null; then
        NGROK_BIN=$(command -v ngrok)
        log "ngrok found at $NGROK_BIN"
    else
        log "Downloading ngrok..."
        ARCH=$(uname -m)
        case "$ARCH" in
            x86_64)  NGROK_ARCH="amd64" ;;
            aarch64) NGROK_ARCH="arm64" ;;
            armv7l)  NGROK_ARCH="arm" ;;
            *)       err "Unsupported architecture: $ARCH"; exit 1 ;;
        esac
        NGROK_URL="https://bin.equinox.io/c/bNyj1mQVY4c/ngrok-v3-stable-linux-${NGROK_ARCH}.tgz"
        NGROK_TMP=$(mktemp /tmp/ngrok_dl.XXXXXX)
        curl -sL "$NGROK_URL" -o "$NGROK_TMP"
        if file "$NGROK_TMP" | grep -q gzip; then
            tar xzf "$NGROK_TMP" -C /tmp
            chmod +x /tmp/ngrok
            NGROK_BIN="/tmp/ngrok"
            log "ngrok downloaded to /tmp/ngrok"
        else
            err "Failed to download ngrok."
            rm -f "$NGROK_TMP"
            exit 1
        fi
        rm -f "$NGROK_TMP"
    fi

    # Check if auth token is configured
    if ! "$NGROK_BIN" config check &>/dev/null && [[ -z "${NGROK_AUTHTOKEN:-}" ]]; then
        echo ""
        echo -e "${YELLOW}╔════════════════════════════════════════════════════════╗${NC}"
        echo -e "${YELLOW}║  ngrok needs a free auth token (one-time setup)       ║${NC}"
        echo -e "${YELLOW}║                                                        ║${NC}"
        echo -e "${YELLOW}║  1. Go to: https://dashboard.ngrok.com/signup          ║${NC}"
        echo -e "${YELLOW}║  2. Copy your auth token from the dashboard            ║${NC}"
        echo -e "${YELLOW}║  3. Paste it below                                     ║${NC}"
        echo -e "${YELLOW}╚════════════════════════════════════════════════════════╝${NC}"
        echo ""
        read -rp "  Paste your ngrok auth token: " NGROK_TOKEN
        if [[ -n "$NGROK_TOKEN" ]]; then
            "$NGROK_BIN" config add-authtoken "$NGROK_TOKEN"
            log "Auth token saved."
        else
            err "No token provided. Get one at https://dashboard.ngrok.com/signup"
            exit 1
        fi
    fi

    "$NGROK_BIN" tcp 22 --log=stdout --log-format=json > /tmp/ngrok_log.json 2>&1 &
    TUNNEL_PID=$!

    log "Starting ngrok tunnel..."
    TUNNEL_HOST=""
    TUNNEL_PORT=""
    for i in $(seq 1 30); do
        if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
            err "ngrok process died. Check auth token or network."
            cat /tmp/ngrok_log.json 2>/dev/null | tail -5
            exit 1
        fi
        if [[ -s /tmp/ngrok_log.json ]]; then
            URL=$(grep -oP '"url":"tcp://\K[^"]+' /tmp/ngrok_log.json | head -1)
            if [[ -n "$URL" ]]; then
                TUNNEL_HOST=$(echo "$URL" | cut -d: -f1)
                TUNNEL_PORT=$(echo "$URL" | cut -d: -f2)
                break
            fi
        fi
        sleep 1
    done

    if [[ -z "$TUNNEL_PORT" ]]; then
        err "Could not start ngrok tunnel."
        cat /tmp/ngrok_log.json 2>/dev/null | tail -10
        exit 1
    fi
    rm -f /tmp/ngrok_log.json
    log "Tunnel established via ngrok!"
    ;;

# ── TMATE ─────────────────────────────────────────────────────
tmate)
    if ! command -v tmate &>/dev/null; then
        log "Installing tmate..."
        install_pkg tmate
    fi

    # tmate gives a shared terminal, not full SSH
    warn "tmate provides a shared terminal session (not full machine SSH)."
    tmate -F 2>/dev/null &
    TUNNEL_PID=$!

    sleep 3
    TMATE_SSH=$(tmate display -p '#{tmate_ssh}' 2>/dev/null || true)
    TMATE_WEB=$(tmate display -p '#{tmate_web}' 2>/dev/null || true)

    echo ""
    echo -e "${CYAN}╔════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}  ${BOLD}REMOTE SUPPORT SESSION READY (tmate)${NC}"
    echo -e "${CYAN}╠════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}  ${BOLD}SSH command:${NC}"
    echo -e "${CYAN}║${NC}  ${GREEN}$TMATE_SSH${NC}"
    echo -e "${CYAN}║${NC}"
    if [[ -n "$TMATE_WEB" ]]; then
    echo -e "${CYAN}║${NC}  ${BOLD}Web URL:${NC}"
    echo -e "${CYAN}║${NC}  ${GREEN}$TMATE_WEB${NC}"
    echo -e "${CYAN}║${NC}"
    fi
    echo -e "${CYAN}╚════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${YELLOW}Press Ctrl+C to end the session and clean up.${NC}"
    wait "$TUNNEL_PID" 2>/dev/null
    exit 0
    ;;

*)
    err "Unknown tunnel method: $TUNNEL_METHOD"
    err "Use: serveo, bore, ngrok, or tmate"
    exit 1
    ;;
esac

# ══════════════════════════════════════════════════════════════
#  STEP 4: DISPLAY CONNECTION INFO & AUTO-RECONNECT
# ══════════════════════════════════════════════════════════════
show_connection_info() {
    local key_b64 ps_cmd sh_cmd
    key_b64=$(base64 -w0 "$KEY_FILE" 2>/dev/null || base64 "$KEY_FILE" | tr -d '\n')
    ps_cmd="[IO.File]::WriteAllBytes(\"\$env:TEMP\\key_${RAND_SUFFIX}\", [Convert]::FromBase64String(\"${key_b64}\")); ssh -i \"\$env:TEMP\\key_${RAND_SUFFIX}\" -o StrictHostKeyChecking=no ${TARGET_USER}@${TUNNEL_HOST} -p ${TUNNEL_PORT}"
    sh_cmd="echo '${key_b64}' | base64 -d > /tmp/key_${RAND_SUFFIX} && chmod 600 /tmp/key_${RAND_SUFFIX} && ssh -i /tmp/key_${RAND_SUFFIX} -o StrictHostKeyChecking=no ${TARGET_USER}@${TUNNEL_HOST} -p ${TUNNEL_PORT}"
    echo ""
    echo ""
    echo -e "${CYAN}╔════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}                                                        ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   ${BOLD}🔗 REMOTE SUPPORT SESSION READY${NC}                     ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}                                                        ${CYAN}║${NC}"
    echo -e "${CYAN}╠════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}   User: ${BOLD}${TARGET_USER}${NC} (no new user created)"
    echo -e "${CYAN}║${NC}   Host: ${BOLD}${TUNNEL_HOST}${NC}   Port: ${BOLD}${TUNNEL_PORT}${NC}"
    echo -e "${CYAN}╚════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${BOLD}From Windows PowerShell (copy-paste one line):${NC}"
    printf '%b%s%b\n' "${GREEN}" "${ps_cmd}" "${NC}"
    echo ""
    echo -e "${BOLD}From Linux / macOS:${NC}"
    printf '%b%s%b\n' "${GREEN}" "${sh_cmd}" "${NC}"
    echo ""
    echo -e "${YELLOW}  ⏳ Session is active (auto-expires in $((SESSION_TIMEOUT / 60))m). Press Ctrl+C to end & clean up.${NC}"
    echo ""
}

# Function to start/restart bore tunnel
start_bore_tunnel() {
    BORE_LOG=$(mktemp /tmp/bore_log.XXXXXX)
    "$BORE_BIN" local 22 --to "$BORE_SERVER" > "$BORE_LOG" 2>&1 &
    TUNNEL_PID=$!

    TUNNEL_PORT=""
    for i in $(seq 1 30); do
        if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
            break  # process died
        fi
        if [[ -s "$BORE_LOG" ]]; then
            TUNNEL_PORT=$(grep -oP 'bore\.pub:(\d+)' "$BORE_LOG" | head -1 | cut -d: -f2)
            [[ -n "$TUNNEL_PORT" ]] && break
            TUNNEL_PORT=$(grep -oP 'remote port \K\d+' "$BORE_LOG" | head -1)
            [[ -n "$TUNNEL_PORT" ]] && break
        fi
        sleep 1
    done
    rm -f "$BORE_LOG"

    if [[ -n "$TUNNEL_PORT" ]]; then
        TUNNEL_HOST="$BORE_SERVER"
        return 0
    else
        return 1
    fi
}

show_connection_info

# Keep alive with auto-reconnect
MAX_RETRIES=10
RETRY_COUNT=0

while true; do
    # Wait for tunnel to die or session timeout to expire
    while kill -0 "$TUNNEL_PID" 2>/dev/null; do
        if (( SECONDS >= SESSION_TIMEOUT )); then
            warn "Session timeout reached (${SESSION_TIMEOUT}s). Ending session..."
            break 2
        fi
        sleep 5
    done

    if (( SECONDS >= SESSION_TIMEOUT )); then
        warn "Session timeout reached (${SESSION_TIMEOUT}s). Ending session..."
        break
    fi

    if [[ "$TUNNEL_METHOD" != "bore" ]]; then
        err "Tunnel disconnected."
        break
    fi

    RETRY_COUNT=$((RETRY_COUNT + 1))
    if [[ $RETRY_COUNT -gt $MAX_RETRIES ]]; then
        err "Tunnel dropped $MAX_RETRIES times. Giving up."
        break
    fi

    warn "Tunnel dropped! Reconnecting... (attempt $RETRY_COUNT/$MAX_RETRIES)"
    sleep 2

    if start_bore_tunnel; then
        log "Reconnected!"
        show_connection_info
        RETRY_COUNT=0  # reset on successful reconnect
    else
        err "Reconnect failed."
    fi
done


