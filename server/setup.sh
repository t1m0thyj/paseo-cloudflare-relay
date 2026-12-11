#!/usr/bin/env bash
# Paseo self-hosted relay: server-side setup.
#
# Installs the Paseo daemon for the current (non-root) user, points it at your own
# Cloudflare relay, detects Claude Code and Codex, runs the daemon as a systemd
# service, and prints the pairing QR code for the Paseo phone app.
#
# Run `server/setup.sh --help` for usage. See README.md for the full walkthrough.
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"

MIN_NODE="22.16.0"
MIN_PASEO="0.7.0"   # first Apache-2.0 release; earlier releases were AGPL/MIT
NVM_VERSION="v0.40.3"
NODE_MAJOR="22"
AGENTS=(claude codex)
declare -A AGENT_PACKAGE=([claude]="@anthropic-ai/claude-code" [codex]="@openai/codex")
declare -A AGENT_LABEL=([claude]="Claude Code" [codex]="Codex")

# Environment variables copied into the service's environment file when set.
PASSTHROUGH_VARS=(
  HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy NODE_EXTRA_CA_CERTS
  CLAUDE_CODE_USE_VERTEX CLOUD_ML_REGION ANTHROPIC_VERTEX_PROJECT_ID GOOGLE_APPLICATION_CREDENTIALS
  ANTHROPIC_API_KEY OPENAI_API_KEY CLAUDE_CONFIG_DIR CODEX_HOME PASEO_HOME
)

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'; C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_BLUE=$'\e[34m'; C_RESET=$'\e[0m'
else
  C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RESET=""
fi
step() { printf '\n%s==> %s%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '    %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '\n%sError:%s %s\n' "$C_RED$C_BOLD" "$C_RESET" "$*" >&2; exit 1; }
cmd()  { printf '        %s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }

usage() {
  cat <<EOF
Paseo self-hosted relay: server setup

Usage: $(basename "$0") [command] [options]

Commands for your normal (non-root) user:
  install            Full setup (default). Safe to re-run; it also updates Paseo.
  check              Test that this machine can reach the relay.
  pair               Print the pairing QR code and link for the Paseo app.
  status             Show daemon, relay, service, and agent status.

Commands for root:
  create-user NAME   Create a non-root user to run Paseo, and install a root-owned
                     copy of this script at $SYSTEM_REPO_DIR/server/setup.sh.
  install-service NAME
                     Install and start the systemd service for NAME
                     (run after '$(basename "$0") install' as NAME).

Options:
  --relay HOST[:PORT]       Your relay Worker, e.g. paseo-relay.you.workers.dev
                            (port defaults to 443). Remembered after the first run.
  --install-node            Install Node.js $NODE_MAJOR with nvm if it is missing or too old.
  --install-agents LIST     Install missing agent CLIs: claude, codex, or all (comma-separated).
  --proxy URL               HTTP(S) proxy for outbound traffic, e.g. http://proxy.corp:3128
  --ca-cert PATH            Extra CA certificate (PEM), for networks that inspect TLS.
  --no-service              Don't use systemd; start the daemon in the background instead.
  --migrate-root-state      (create-user) Copy root's ~/.paseo to the new user, keeping
                            the pairing, and disable a root-owned paseo.service.
  -h, --help                Show this help.

Examples:
  # As root, on a VM where root is the only user:
  $(basename "$0") create-user dev --migrate-root-state

  # As your normal user:
  $(basename "$0") install --relay paseo-relay.you.workers.dev --install-agents claude
  $(basename "$0") pair
EOF
}

# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }
have() { command -v "$1" >/dev/null 2>&1; }
extract_version() { grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1; }
is_systemd() { [[ -d /run/systemd/system ]] && have systemctl; }
can_sudo() { [[ $EUID -ne 0 ]] && have sudo && sudo -n true 2>/dev/null; }
# Only prompt for a sudo password if the user is in an admin group; otherwise sudo
# would ask for a password the user may not even have.
can_sudo_interactive() {
  [[ $EUID -ne 0 ]] && have sudo && [[ -t 0 ]] || return 1
  id -nG | tr ' ' '\n' | grep -qxE 'sudo|wheel|admin|google-sudoers' || return 1
  sudo -v
}
# Where create-user installs a root-owned copy of this repo.
SYSTEM_REPO_DIR="/opt/paseo-relay"

require_non_root() {
  [[ $EUID -ne 0 ]] && return 0
  cat >&2 <<EOF

${C_RED}${C_BOLD}Error:${C_RESET} don't run '$COMMAND' as root.

Claude Code refuses to run as root, and an agent running as root can change anything
on this machine. Run Paseo as a normal user instead. To create one:

    $SCRIPT_PATH create-user dev --migrate-root-state
    su - dev
    $SYSTEM_REPO_DIR/server/setup.sh install --relay <your-relay-host>

EOF
  exit 1
}

require_root() {
  [[ $EUID -eq 0 ]] || die "'$COMMAND' must be run as root (try: sudo $SCRIPT_PATH $COMMAND ...)."
}

validate_username() {
  [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid user name: '$1'"
}

# Per-user paths (always under the user's home, independent of XDG variables).
state_dir_for() { printf '%s/.config/paseo-relay' "$1"; }
paseo_home() { printf '%s' "${PASEO_HOME:-$HOME/.paseo}"; }
service_name_for() { printf 'paseo-%s.service' "$1"; }

# ---------------------------------------------------------------------------
# Relay endpoint and network settings
# ---------------------------------------------------------------------------
load_saved_settings() {
  local file
  file="$(state_dir_for "$HOME")/settings"
  [[ -f "$file" ]] || return 0
  # Parsed, not sourced: values are only ever used as data.
  local key value
  while IFS='=' read -r key value; do
    case "$key" in
      RELAY_ENDPOINT) RELAY_ENDPOINT="${RELAY_ENDPOINT:-$value}" ;;
      PROXY_URL)      PROXY_URL="${PROXY_URL:-$value}" ;;
      CA_CERT)        CA_CERT="${CA_CERT:-$value}" ;;
    esac
  done <"$file"
  return 0
}

save_settings() {
  local dir
  dir="$(state_dir_for "$HOME")"
  mkdir -p "$dir" && chmod 700 "$dir"
  {
    printf 'RELAY_ENDPOINT=%s\n' "$RELAY_ENDPOINT"
    if [[ -n "${PROXY_URL:-}" ]]; then printf 'PROXY_URL=%s\n' "$PROXY_URL"; fi
    if [[ -n "${CA_CERT:-}" ]]; then printf 'CA_CERT=%s\n' "$CA_CERT"; fi
  } >"$dir/settings"
  chmod 600 "$dir/settings"
}

normalize_relay() {
  local raw="${RELAY_ENDPOINT:-}"
  [[ -n "$raw" ]] || die "no relay given. Pass --relay HOST, e.g. --relay paseo-relay.you.workers.dev"
  raw="${raw#*://}"   # drop https:// or wss://
  raw="${raw%%/*}"    # drop any path
  [[ "$raw" == *:* ]] || raw="$raw:443"
  RELAY_ENDPOINT="$raw"
  RELAY_HOST="${raw%:*}"
  RELAY_PORT="${raw##*:}"
  [[ "$RELAY_PORT" =~ ^[0-9]+$ ]] || die "invalid relay port in '$RELAY_ENDPOINT'"
  if [[ "$RELAY_PORT" == "443" ]]; then
    RELAY_URL="https://$RELAY_HOST"
  else
    RELAY_URL="https://$RELAY_HOST:$RELAY_PORT"
  fi
}

apply_network_env() {
  CURL_ARGS=(-sS --max-time 10)
  if [[ -n "${PROXY_URL:-}" ]]; then
    export HTTPS_PROXY="$PROXY_URL" HTTP_PROXY="$PROXY_URL" https_proxy="$PROXY_URL" http_proxy="$PROXY_URL"
    # Keep the local daemon off the proxy.
    export NO_PROXY="${NO_PROXY:-localhost,127.0.0.1,::1}" no_proxy="${no_proxy:-localhost,127.0.0.1,::1}"
  fi
  if [[ -n "${CA_CERT:-}" ]]; then
    [[ -r "$CA_CERT" ]] || die "CA certificate not readable: $CA_CERT"
    CA_CERT="$(readlink -f "$CA_CERT")"
    export NODE_EXTRA_CA_CERTS="$CA_CERT"
    CURL_ARGS+=(--cacert "$CA_CERT")
  fi
}

# ---------------------------------------------------------------------------
# check: can this machine reach the relay?
# ---------------------------------------------------------------------------
cmd_check() {
  require_non_root
  have curl || die "curl is not installed. As root: apt-get install -y curl (or your distro's equivalent)."
  normalize_relay
  apply_network_env

  step "Checking the relay at $RELAY_URL"
  local body
  if ! body="$(curl "${CURL_ARGS[@]}" "$RELAY_URL/health" 2>&1)"; then
    warn "Request failed: $body"
    die "can't reach $RELAY_URL/health. Your network may block this host. Try a custom domain on
       the Worker, or --proxy / --ca-cert if your network requires a proxy. See README → Troubleshooting."
  fi
  if [[ "$body" != *'"ok"'* ]]; then
    die "unexpected /health response: $body
       Is $RELAY_HOST really your relay Worker? (Proxies sometimes return their own pages.)"
  fi
  ok "HTTPS works ($RELAY_URL/health → ok)"

  # A WebSocket upgrade with a dummy server ID (not your daemon's, so it can't disturb it). 101 means it went through;
  # 403 means the allowlist rejected the dummy ID, which also proves the Worker was reached.
  local status ws_args=(-sS -i --http1.1 --max-time 5)
  if [[ -n "${CA_CERT:-}" ]]; then ws_args+=(--cacert "$CA_CERT"); fi
  status="$(curl "${ws_args[@]}" \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "$RELAY_URL/ws?serverId=setup-probe&role=client&v=2" 2>/dev/null | head -n1 | tr -d '\r' || true)"
  case "$status" in
    *" 101"*) ok "WebSocket upgrade works" ;;
    *" 403"*) ok "WebSocket request reached the relay (allowlist is on)" ;;
    "") die "no response to the WebSocket request. A proxy may be blocking WebSockets." ;;
    *) die "WebSocket upgrade failed (got: $status). A proxy may be blocking WebSockets." ;;
  esac

  local issuer
  issuer="$(curl "${CURL_ARGS[@]}" -v -o /dev/null "$RELAY_URL/health" 2>&1 | sed -n 's/^\*  *issuer: //p' | head -n1 || true)"
  if [[ -n "$issuer" ]]; then
    info "TLS certificate issuer: $issuer"
    if [[ "$issuer" != *"Google Trust Services"* && "$issuer" != *"Let's Encrypt"* \
       && "$issuer" != *"Cloudflare"* && "$issuer" != *"SSL.com"* && "$issuer" != *"DigiCert"* \
       && -z "${CA_CERT:-}" ]]; then
      warn "That issuer isn't one Cloudflare normally uses. If your network inspects TLS,"
      warn "re-run with --ca-cert /path/to/corporate-ca.pem so the daemon trusts it."
    fi
  fi
}

# ---------------------------------------------------------------------------
# Node.js and npm
# ---------------------------------------------------------------------------
load_nvm() {
  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  if [[ -s "$NVM_DIR/nvm.sh" ]]; then
    set +eu
    # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh"
    set -eu
  fi
}

ensure_node() {
  step "Checking Node.js (need $MIN_NODE or newer)"
  load_nvm
  local current=""
  have node && current="$(node -v 2>/dev/null | extract_version || true)"
  if [[ -n "$current" ]] && version_ge "$current" "$MIN_NODE"; then
    ok "Node.js $current ($(command -v node))"
    return
  fi
  if [[ -n "$current" ]]; then warn "Node.js $current is too old."; else warn "Node.js is not installed."; fi
  if [[ "${INSTALL_NODE:-0}" != 1 ]]; then
    die "Node.js $MIN_NODE+ is required. Re-run with --install-node to install Node.js $NODE_MAJOR
       with nvm for this user, or install it system-wide yourself."
  fi
  info "Installing nvm $NVM_VERSION and Node.js $NODE_MAJOR for $USER..."
  curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/$NVM_VERSION/install.sh" | bash >/dev/null
  load_nvm
  set +eu
  nvm install "$NODE_MAJOR" >/dev/null && nvm alias default "$NODE_MAJOR" >/dev/null
  local rc=$?
  set -eu
  [[ $rc -eq 0 ]] || die "nvm failed to install Node.js $NODE_MAJOR."
  current="$(node -v | extract_version)"
  version_ge "$current" "$MIN_NODE" || die "installed Node.js $current is still older than $MIN_NODE."
  ok "Node.js $current installed with nvm"
}

ensure_user_bin_on_path() {
  # shellcheck disable=SC2016  # written literally into the shell rc file
  local line='export PATH="$HOME/.local/bin:$PATH"'
  local rc
  for rc in "$HOME/.profile" "$HOME/.bashrc"; do
    [[ -f "$rc" ]] || touch "$rc"
    grep -qF "$line" "$rc" || printf '\n# Added by paseo-relay setup.sh\n%s\n' "$line" >>"$rc"
  done
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
}

ensure_npm_prefix() {
  local prefix
  prefix="$(npm prefix -g)"
  if [[ -w "$prefix/lib/node_modules" || ( ! -e "$prefix/lib/node_modules" && -w "$prefix" ) ]]; then
    return
  fi
  info "npm's global folder ($prefix) needs root; using ~/.local for this user instead."
  npm config set prefix "$HOME/.local" >/dev/null
  mkdir -p "$HOME/.local/bin"
  ensure_user_bin_on_path
}

npm_install_global() {
  local pkg="$1" out
  if ! out="$(npm install -g --no-fund --no-audit "$pkg" 2>&1)"; then
    printf '%s\n' "$out" | tail -n 15 >&2
    die "npm install -g $pkg failed. If you're behind a proxy, re-run with --proxy URL."
  fi
}

# ---------------------------------------------------------------------------
# Paseo and agents
# ---------------------------------------------------------------------------
ensure_paseo() {
  step "Installing or updating the Paseo CLI"
  npm_install_global "@getpaseo/cli@latest"
  hash -r
  have paseo || die "paseo isn't on PATH after installing. Open a new shell and re-run."
  PASEO_BIN="$(command -v paseo)"
  local version
  version="$(paseo --version 2>/dev/null | extract_version || true)"
  [[ -n "$version" ]] || die "couldn't read the Paseo version from '$PASEO_BIN --version'."
  version_ge "$version" "$MIN_PASEO" || die "Paseo $version is older than $MIN_PASEO (the first Apache-2.0 release)."
  ok "Paseo $version ($PASEO_BIN)"
}

paseo_config_set() {
  local out
  if ! out="$(paseo daemon config set "$@" 2>&1)"; then
    printf '%s\n' "$out" >&2
    die "'paseo daemon config set $*' failed."
  fi
}

agent_signin_hint() {
  case "$1" in
    claude)
      [[ -n "${ANTHROPIC_API_KEY:-}" || -n "${CLAUDE_CODE_USE_VERTEX:-}" ]] && return 0
      [[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]] && return 0
      warn "Couldn't find a saved Claude Code sign-in. If it isn't signed in, run 'claude' once and sign in."
      ;;
    codex)
      [[ -n "${OPENAI_API_KEY:-}" ]] && return 0
      [[ -f "${CODEX_HOME:-$HOME/.codex}/auth.json" ]] && return 0
      warn "Couldn't find a saved Codex sign-in. If it isn't signed in, run 'codex login'."
      ;;
  esac
}

setup_agents() {
  step "Detecting agent CLIs"
  FOUND_AGENTS=()
  local agent path
  for agent in "${AGENTS[@]}"; do
    path="$(command -v "$agent" 2>/dev/null || true)"
    if [[ -z "$path" ]] && [[ ",${INSTALL_AGENTS:-}," == *",$agent,"* || "${INSTALL_AGENTS:-}" == all ]]; then
      info "Installing ${AGENT_LABEL[$agent]} (${AGENT_PACKAGE[$agent]})..."
      npm_install_global "${AGENT_PACKAGE[$agent]}"
      hash -r
      path="$(command -v "$agent" 2>/dev/null || true)"
    fi
    if [[ -n "$path" ]]; then
      local version
      version="$("$agent" --version 2>/dev/null | extract_version || true)"
      ok "${AGENT_LABEL[$agent]} ${version:-?} ($path)"
      paseo_config_set "agents.providers.$agent.enabled" true
      FOUND_AGENTS+=("$agent")
      agent_signin_hint "$agent"
    else
      warn "${AGENT_LABEL[$agent]} not found. Paseo won't offer it. Install with: --install-agents $agent"
    fi
  done
  if [[ ${#FOUND_AGENTS[@]} -eq 0 ]]; then
    warn "No agent CLI found. Paseo needs at least one. Re-run with --install-agents claude (or codex)."
  fi
}

configure_relay() {
  step "Pointing the daemon at your relay"
  paseo_config_set daemon.relay.endpoint "$RELAY_ENDPOINT" --string
  paseo_config_set daemon.relay.useTls true
  paseo_config_set daemon.relay.enabled true
  ok "daemon.relay.endpoint = $RELAY_ENDPOINT (TLS on)"
}

# ---------------------------------------------------------------------------
# Service environment
# ---------------------------------------------------------------------------
build_service_path() {
  local dirs=() d seen=":" out=""
  local bin
  for bin in node paseo "${FOUND_AGENTS[@]}" git gh; do
    if have "$bin"; then dirs+=("$(dirname "$(command -v "$bin")")"); fi
  done
  IFS=':' read -r -a rest <<<"$PATH"
  dirs+=("${rest[@]}" /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin)
  for d in "${dirs[@]}"; do
    [[ -n "$d" && "$seen" != *":$d:"* ]] || continue
    seen+="$d:"
    out+="${out:+:}$d"
  done
  printf '%s' "$out"
}

env_quote() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  printf '"%s"' "$v"
}

write_env_file() {
  step "Writing the service environment"
  local dir file local_file var
  dir="$(state_dir_for "$HOME")"
  file="$dir/paseo.env"
  local_file="$dir/paseo.local.env"
  mkdir -p "$dir" && chmod 700 "$dir"
  (
    umask 077
    {
      printf '# Generated by paseo-relay server/setup.sh. Re-running setup overwrites this file.\n'
      printf '# Put your own additions in paseo.local.env next to it.\n'
      printf 'HOME=%s\n' "$(env_quote "$HOME")"
      printf 'PATH=%s\n' "$(env_quote "$(build_service_path)")"
      for var in "${PASSTHROUGH_VARS[@]}"; do
        if [[ -n "${!var:-}" ]]; then printf '%s=%s\n' "$var" "$(env_quote "${!var}")"; fi
      done
    } >"$file"
    if [[ ! -f "$local_file" ]]; then
      printf '# Extra environment for the Paseo service (kept across re-runs), e.g.\n# CLAUDE_CODE_USE_VERTEX=1\n' >"$local_file"
    fi
  )
  ok "$file"
  if grep -qE '^(ANTHROPIC_API_KEY|OPENAI_API_KEY)=' "$file"; then
    info "(contains API keys; readable only by $USER)"
  fi
}

# ---------------------------------------------------------------------------
# Daemon lifecycle
# ---------------------------------------------------------------------------
health_url() { printf '%s' "${PASEO_HEALTH_URL:-http://127.0.0.1:6767/api/health}"; }

wait_for_daemon() {
  local _
  for _ in $(seq 1 60); do
    curl -fsS --max-time 2 --noproxy '*' "$(health_url)" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

service_installed() { is_systemd && systemctl cat "$(service_name_for "$USER")" >/dev/null 2>&1; }
service_active() { is_systemd && systemctl is-active --quiet "$(service_name_for "$USER")"; }

root_script_path() {
  # Prefer the root-owned copy, so root never runs a script the agents' user can edit.
  if [[ -x "$SYSTEM_REPO_DIR/server/setup.sh" && "$(stat -c %U "$SYSTEM_REPO_DIR/server/setup.sh")" == root ]]; then
    printf '%s' "$SYSTEM_REPO_DIR/server/setup.sh"
  else
    printf '%s' "$SCRIPT_PATH"
  fi
}

handoff_to_root() {
  cat <<EOF

${C_BOLD}One step needs root.${C_RESET} To run Paseo as a service that survives reboots, run this as root:

    bash $(root_script_path) install-service $USER

Then, back as $USER:

    $SCRIPT_PATH pair

EOF
}

start_daemon() {
  step "Starting the Paseo daemon"
  local unit
  unit="$(service_name_for "$USER")"

  # Note: this runs inside `if start_daemon`, where bash ignores `set -e`,
  # so every step that can fail is checked explicitly.
  if [[ "${NO_SERVICE:-0}" == 1 ]] || ! is_systemd; then
    is_systemd || warn "systemd isn't available, so the daemon won't restart after a reboot."
    paseo daemon stop >/dev/null 2>&1 || true
    paseo daemon start >/dev/null || die "'paseo daemon start' failed. Try: paseo daemon run (to see errors)"
    ok "Daemon started in the background (paseo daemon start)"
    return 0
  fi

  if service_installed; then
    if can_sudo || can_sudo_interactive; then
      sudo systemctl restart "$unit" || die "couldn't restart $unit. Logs: journalctl -u $unit -e"
      ok "Restarted $unit"
    elif service_active; then
      paseo daemon restart >/dev/null 2>&1 || warn "'paseo daemon restart' failed; as root: systemctl restart $unit"
      ok "Asked the running daemon to reload its settings"
      warn "If you changed --proxy, --ca-cert or installed agents, also run as root: systemctl restart $unit"
    else
      warn "$unit is installed but not running. As root: systemctl start $unit"
      return 1
    fi
    return 0
  fi

  # A manually started daemon would block the service from starting.
  paseo daemon stop >/dev/null 2>&1 || true
  if can_sudo || can_sudo_interactive; then
    sudo bash "$(root_script_path)" install-service "$USER" || die "installing the service failed (see above)."
    return 0
  fi
  handoff_to_root
  return 1
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_install() {
  require_non_root
  [[ "$(uname -s)" == Linux ]] || die "this script is for Linux servers."
  have curl || die "curl is not installed. As root: apt-get install -y curl git"
  have git || warn "git isn't installed. Agents will want it. As root: apt-get install -y git"

  cmd_check
  ensure_node
  ensure_npm_prefix
  ensure_paseo
  setup_agents
  configure_relay
  save_settings
  write_env_file

  if start_daemon; then
    post_start
  fi
}

post_start() {
  step "Waiting for the daemon"
  wait_for_daemon || die "the daemon didn't become ready within 60s. Check: $SCRIPT_PATH status"
  ok "Daemon is up"
  local agent
  for agent in "${FOUND_AGENTS[@]}"; do
    step "Paseo's view of ${AGENT_LABEL[$agent]}"
    paseo provider diagnostic "$agent" || warn "diagnostic for $agent failed"
  done
  do_pair
}

do_pair() {
  step "Pairing"
  paseo daemon pair --relay
  local id_file
  id_file="$(paseo_home)/server-id"
  if [[ -f "$id_file" ]]; then
    local id
    id="$(tr -d '[:space:]' <"$id_file")"
    cat <<EOF

${C_BOLD}In the Paseo app:${C_RESET} Add host → Scan QR code (or Paste pairing link).
Check that "Relay" on the confirmation screen shows ${RELAY_ENDPOINT:-your relay}.

${C_BOLD}Recommended:${C_RESET} lock the relay to this daemon. On the machine where you deployed the Worker:

    cd worker && npx wrangler secret put ALLOWED_SERVER_IDS
    # paste: $id

EOF
  fi
}

cmd_pair() {
  require_non_root
  load_nvm
  have paseo || die "paseo isn't installed for $USER. Run: $SCRIPT_PATH install --relay HOST"
  step "Waiting for the daemon"
  wait_for_daemon || die "the daemon isn't running. Check: $SCRIPT_PATH status"
  ok "Daemon is up"
  do_pair
}

cmd_status() {
  require_non_root
  load_nvm
  have paseo || die "paseo isn't installed for $USER. Run: $SCRIPT_PATH install --relay HOST"
  step "Daemon"
  paseo daemon status || true
  step "Relay settings"
  paseo daemon config get daemon.relay || true
  if is_systemd; then
    step "Service"
    systemctl status "$(service_name_for "$USER")" --no-pager --lines=5 2>/dev/null \
      || info "$(service_name_for "$USER") is not installed."
  fi
  local agent
  for agent in "${AGENTS[@]}"; do
    if have "$agent"; then
      step "${AGENT_LABEL[$agent]}"
      paseo provider diagnostic "$agent" || true
    fi
  done
}

cmd_install_service() {
  require_root
  local name="${POSITIONAL[0]:-}"
  [[ -n "$name" ]] || die "usage: $(basename "$0") install-service USER"
  validate_username "$name"
  is_systemd || die "systemd isn't available on this machine."

  local entry uid home group
  entry="$(getent passwd "$name")" || die "user '$name' doesn't exist."
  uid="$(cut -d: -f3 <<<"$entry")"
  home="$(cut -d: -f6 <<<"$entry")"
  [[ "$uid" -ne 0 ]] || die "refusing to run the Paseo service as root."
  group="$(id -gn "$name")"

  # Root is about to act on this script's instructions: make sure the agents' user
  # (or anyone but root) couldn't have edited it.
  local owner
  owner="$(stat -c %U "$SCRIPT_PATH")"
  if [[ "$owner" != root ]] || [[ -n "$(find "$SCRIPT_PATH" -perm /022 2>/dev/null)" ]]; then
    warn "This script is owned or writable by someone other than root ($owner)."
    warn "An agent running as that user could have changed it. Prefer the root-owned copy:"
    warn "  $SCRIPT_PATH create-user $name   (installs $SYSTEM_REPO_DIR)"
  fi

  local env_file
  env_file="$(state_dir_for "$home")/paseo.env"
  [[ -f "$env_file" ]] || die "$env_file not found. First run, as $name: $SCRIPT_PATH install --relay HOST"

  local unit
  unit="$(service_name_for "$name")"
  step "Installing /etc/systemd/system/$unit"
  # The unit is generated here, by root, from fixed values. The only user-controlled
  # input is the environment file, which applies to the unprivileged service process.
  cat >"/etc/systemd/system/$unit" <<EOF
# Installed by paseo-relay server/setup.sh
[Unit]
Description=Paseo daemon ($name)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$name
Group=$group
WorkingDirectory=$home
EnvironmentFile=$env_file
EnvironmentFile=-$(state_dir_for "$home")/paseo.local.env
ExecStart=/usr/bin/env paseo daemon run
Restart=on-failure
RestartSec=5
# Agents can't gain privileges through sudo or setuid binaries.
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "/etc/systemd/system/$unit"

  local other
  for other in $(systemctl list-unit-files --no-legend 'paseo*.service' 2>/dev/null | awk '{print $1}'); do
    [[ "$other" == "$unit" ]] && continue
    warn "Another Paseo service exists: $other. If it runs as root, disable it: systemctl disable --now $other"
  done

  systemctl daemon-reload
  systemctl enable "$unit" >/dev/null 2>&1
  systemctl restart "$unit"
  sleep 2
  if systemctl is-active --quiet "$unit"; then
    ok "$unit is running as $name"
  else
    systemctl status "$unit" --no-pager --lines=20 || true
    die "$unit failed to start. Logs: journalctl -u $unit -e"
  fi
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" == "$name" ]]; then
    return 0   # called from 'install' via sudo, which carries on with pairing
  fi
  cat <<EOF

Next, as $name:

    su - $name -c '$SCRIPT_PATH pair'

EOF
}

install_system_copy() {
  # Only the script is needed on the server; the Worker is deployed from elsewhere.
  local target="$SYSTEM_REPO_DIR/server/setup.sh"
  step "Installing a root-owned copy of this script at $target"
  if [[ "$SCRIPT_PATH" == "$target" ]]; then
    ok "Already running from $target"
    return 0
  fi
  install -d -o root -g root -m 755 "$SYSTEM_REPO_DIR" "$SYSTEM_REPO_DIR/server"
  install -o root -g root -m 755 "$SCRIPT_PATH" "$target"
  ok "Users can run it but only root can change it"
}

cmd_create_user() {
  require_root
  local name="${POSITIONAL[0]:-}"
  [[ -n "$name" ]] || die "usage: $(basename "$0") create-user NAME [--migrate-root-state]"
  validate_username "$name"

  step "Creating user $name"
  if id "$name" >/dev/null 2>&1; then
    ok "User $name already exists"
  else
    useradd -m -s /bin/bash "$name"
    ok "Created $name (no password; switch to it from root with: su - $name)"
  fi
  local home
  home="$(getent passwd "$name" | cut -d: -f6)"
  [[ "$(id -u "$name")" -ne 0 ]] || die "'$name' is root."

  install_system_copy

  if [[ "${MIGRATE_ROOT_STATE:-0}" == 1 ]]; then
    step "Moving root's Paseo setup to $name"
    if have paseo; then paseo daemon stop >/dev/null 2>&1 || true; fi
    if is_systemd && systemctl cat paseo.service >/dev/null 2>&1; then
      if systemctl cat paseo.service | grep -qE '^User=' && ! systemctl cat paseo.service | grep -qE '^User=root'; then
        info "paseo.service doesn't run as root; leaving it alone."
      else
        systemctl disable --now paseo.service >/dev/null 2>&1 || true
        ok "Disabled root's paseo.service"
      fi
    fi
    if [[ -d /root/.paseo ]]; then
      if [[ -e "$home/.paseo" ]]; then
        warn "$home/.paseo already exists; not overwriting it with /root/.paseo."
      else
        cp -a /root/.paseo "$home/.paseo"
        chown -R "$name:$(id -gn "$name")" "$home/.paseo"
        ok "Copied /root/.paseo → $home/.paseo (keeps the phone pairing and server ID)"
      fi
    else
      info "No /root/.paseo to migrate."
    fi
  fi

  cat <<EOF

${C_BOLD}Next steps${C_RESET}
  1. Move any repos you work on out of /root (the new user can't read /root):
         mv /root/my-repo $home/ && chown -R $name: $home/my-repo
     and copy git settings if you want them: cp /root/.gitconfig $home/ && chown $name: $home/.gitconfig
  2. Switch to the new user and run the setup:
         su - $name
         $SYSTEM_REPO_DIR/server/setup.sh install --relay <your-relay-host> --install-node --install-agents claude
  3. When it asks, type 'exit' to get back to root and run:
         $SYSTEM_REPO_DIR/server/setup.sh install-service $name
  4. Then pair your phone:
         su - $name -c '$SYSTEM_REPO_DIR/server/setup.sh pair'

EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
COMMAND="install"
POSITIONAL=()
if [[ $# -gt 0 && "$1" != -* ]]; then
  COMMAND="$1"
  shift
fi
while [[ $# -gt 0 ]]; do
  case "$1" in
    --relay) RELAY_ENDPOINT="${2:?--relay needs a value}"; shift 2 ;;
    --relay=*) RELAY_ENDPOINT="${1#*=}"; shift ;;
    --install-node) INSTALL_NODE=1; shift ;;
    --install-agents) INSTALL_AGENTS="${2:?--install-agents needs a value}"; shift 2 ;;
    --install-agents=*) INSTALL_AGENTS="${1#*=}"; shift ;;
    --proxy) PROXY_URL="${2:?--proxy needs a value}"; shift 2 ;;
    --proxy=*) PROXY_URL="${1#*=}"; shift ;;
    --ca-cert) CA_CERT="${2:?--ca-cert needs a value}"; shift 2 ;;
    --ca-cert=*) CA_CERT="${1#*=}"; shift ;;
    --no-service) NO_SERVICE=1; shift ;;
    --migrate-root-state) MIGRATE_ROOT_STATE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
INSTALL_AGENTS="${INSTALL_AGENTS:-}"
INSTALL_AGENTS="${INSTALL_AGENTS// /}"
FOUND_AGENTS=()

case "$COMMAND" in
  install|check|pair|status)
    if [[ $EUID -ne 0 ]]; then load_saved_settings; fi
    ;;
esac

case "$COMMAND" in
  install) cmd_install ;;
  check) cmd_check ;;
  pair) cmd_pair ;;
  status) cmd_status ;;
  install-service) cmd_install_service ;;
  create-user) cmd_create_user ;;
  help) usage ;;
  *) usage >&2; die "unknown command: $COMMAND" ;;
esac
