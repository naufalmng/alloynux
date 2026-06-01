#!/usr/bin/env bash
set -Eeuo pipefail

readonly CFG="${ALLOY_CONFIG_PATH:-/etc/alloy/config.alloy}"
readonly SVC="${ALLOY_SERVICE_NAME:-alloy.service}"
readonly INSTALL_URL="${ALLOY_INSTALL_URL:-https://storage.googleapis.com/cloud-onboarding/alloy/scripts/install-linux.sh}"
readonly DROPIN="/etc/systemd/system/alloy.service.d/env.conf"
readonly MARK="// AlloyNux Managed Config"
readonly ENV_KEYS=(ARCH GCLOUD_HOSTED_METRICS_URL GCLOUD_HOSTED_METRICS_ID GCLOUD_SCRAPE_INTERVAL
  GCLOUD_HOSTED_LOGS_URL GCLOUD_HOSTED_LOGS_ID GCLOUD_FM_URL GCLOUD_FM_POLL_FREQUENCY
  GCLOUD_FM_HOSTED_ID GCLOUD_RW_API_KEY)

INSTALL_CMD="" ENV_FILE="" EXTRA_CFG_SOURCE="skipped" APPEND_FILE=""

# ─── UI ───────────────────────────────────────────────────────────────────────
R='\033[0m' B='\033[1m' D='\033[2m' G='\033[32m' Y='\033[33m' RED='\033[31m' C='\033[36m'
die()  { printf "${RED}  ✗ %s${R}\n" "$*" >&2; exit 1; }
ok()   { printf "${G}  ✓ %s${R}\n" "$*"; }
warn() { printf "${Y}  ⚠ %s${R}\n" "$*" >&2; }
trim() { local s="${1//$'\r'/}"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}" ; printf '%s' "$s"; }
mask() { (( ${#1} > 12 )) && printf '%s···%s' "${1:0:6}" "${1: -4}" || printf '********'; }
backup() { [[ -e "$1" ]] || return 0; cp -a "$1" "$1.bak.$(date +%Y%m%d%H%M%S)" && ok "Backup → $1.bak.*"; }

strip_paste() {
  local s="$1"
  s="${s//$'\033[200~'/}"; s="${s//$'\033[201~'/}"
  s="${s//'^[[200~'/}"; s="${s//'^[[201~'/}"
  printf '%s' "$s"
}

# mode: timeout (install cmd) | manual (config, uses Ctrl+D)
prompt_paste() {
  local buf="" line="" mode="${2:-timeout}"
  printf "\n${B}  %s${R}\n" "$1" >/dev/tty
  printf '\033[?2004l' >/dev/tty 2>/dev/null || true

  if [[ "$mode" == "manual" ]]; then
    printf "${D}  (paste, Enter, then Ctrl+D)${R}\n\n" >/dev/tty
    while IFS= read -r line </dev/tty; do buf+="$(strip_paste "${line%$'\r'}")"$'\n'; done
  else
    printf "${D}  (paste, then wait)${R}\n\n" >/dev/tty
    IFS= read -r line </dev/tty || true
    buf="$(strip_paste "${line%$'\r'}")"$'\n'
    while IFS= read -r -t 2 line </dev/tty; do buf+="$(strip_paste "${line%$'\r'}")"$'\n'; done
    line="$(strip_paste "${line%$'\r'}")"; [[ -n "$line" ]] && buf+="$line"$'\n'
    while IFS= read -r -t 0.3 line </dev/tty; do :; done
  fi

  printf '\033[?2004l' >/dev/tty 2>/dev/null || true
  buf="$(strip_paste "$buf")"; buf="${buf%$'\n'}"
  buf="${buf#"${buf%%[![:space:]]*}"}"; buf="${buf%"${buf##*[![:space:]]}"}"
  [[ -n "$buf" ]] || die "Empty input."
  printf '%s' "$buf"
}

confirm() {
  local ans="" default="${2:-y}"
  read -r -t 0.1 -n 10000 ans </dev/tty 2>/dev/null || true; ans=""
  [[ "$default" == "n" ]] && printf "\n${B}  %s${R} ${D}[y/N]${R} " "$1" >/dev/tty \
                          || printf "\n${B}  %s${R} ${D}[Y/n]${R} " "$1" >/dev/tty
  read -r ans </dev/tty || true
  [[ -z "$ans" ]] && { [[ "$default" == "y" ]]; return; }
  [[ "$ans" =~ ^[Yy] ]]
}

# ─── Helpers ──────────────────────────────────────────────────────────────────
check_root() { (( EUID == 0 )) || die "Must run as root."; }
check_deps() {
  local m=()
  for c in curl systemctl sed grep awk mktemp chmod chown install cp mv date cat stat; do
    command -v "$c" &>/dev/null || m+=("$c")
  done
  (( ${#m[@]} == 0 )) || die "Missing: ${m[*]}"
}

extract_val() {
  local key="$1" raw="$2" val=""
  if   [[ "$raw" =~ (^|[[:space:]])${key}=\"([^\"]*)\" ]]; then val="${BASH_REMATCH[2]}"
  elif [[ "$raw" =~ (^|[[:space:]])${key}=\'([^\']*)\' ]]; then val="${BASH_REMATCH[2]}"
  elif [[ "$raw" =~ (^|[[:space:]])${key}=([^[:space:]]+) ]]; then val="${BASH_REMATCH[2]}"
  fi
  val="$(trim "$val")"
  printf '%s' "$val"
}

validate_env() {
  [[ "$ARCH" =~ ^(amd64|arm64|armv[67]|386)$ ]] || die "Invalid ARCH: $ARCH"
  for k in GCLOUD_HOSTED_METRICS_URL GCLOUD_HOSTED_LOGS_URL; do
    [[ "${!k}" == https://* ]] || die "$k must start with https://"
  done
  [[ -z "$GCLOUD_FM_URL" || "$GCLOUD_FM_URL" == https://* ]] || die "GCLOUD_FM_URL must start with https://"
  for k in GCLOUD_HOSTED_METRICS_ID GCLOUD_HOSTED_LOGS_ID; do
    [[ "${!k}" =~ ^[0-9]+$ ]] || die "$k must be numeric"
  done
  [[ -z "$GCLOUD_FM_HOSTED_ID" || "$GCLOUD_FM_HOSTED_ID" =~ ^[0-9]+$ ]] || die "GCLOUD_FM_HOSTED_ID must be numeric"
  for k in GCLOUD_SCRAPE_INTERVAL GCLOUD_FM_POLL_FREQUENCY; do
    [[ -z "${!k}" || "${!k}" =~ ^[0-9]+(ms|s|m|h)$ ]] || die "$k invalid duration"
  done
  [[ "$GCLOUD_RW_API_KEY" == glc_* ]] || die "API key must start with glc_"
}

# Centralize only: url, username, password, poll_frequency, scrape_interval, remotecfg id
centralize_config() {
  local text="$1" out="" line comp="" depth=0 prefix val suffix key
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Track component context
    if [[ "$line" =~ ^[[:space:]]*(remotecfg|prometheus\.remote_write|loki\.write)([[:space:]]+\"[^\"]+\")?[[:space:]]*\{ ]]; then
      comp="${BASH_REMATCH[1]}"; depth=0
    fi
    # Only rewrite if not already sys.env
    if [[ "$line" != *'sys.env('* ]]; then
      if [[ "$line" =~ ^([[:space:]]*url[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ && "${BASH_REMATCH[2]}" == http* ]]; then
        prefix="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[3]}"
        if [[ "$val" == *fleet-management* ]]; then key="GCLOUD_FM_URL"
        elif [[ "$val" == *prom/push* || "$val" == *prometheus* ]]; then key="GCLOUD_HOSTED_METRICS_URL"
        elif [[ "$val" == *loki* || "$val" == *logs-* ]]; then key="GCLOUD_HOSTED_LOGS_URL"
        else key=""; fi
        [[ -n "$key" ]] && line="${prefix}sys.env(\"${key}\")${suffix}"
      elif [[ "$line" =~ ^([[:space:]]*username[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[3]}"
        if [[ "$comp" == "remotecfg" ]]; then key="GCLOUD_FM_HOSTED_ID"
        elif [[ "$comp" == "prometheus.remote_write" ]]; then key="GCLOUD_HOSTED_METRICS_ID"
        elif [[ "$comp" == "loki.write" ]]; then key="GCLOUD_HOSTED_LOGS_ID"
        else key=""; fi
        [[ -n "$key" ]] && line="${prefix}sys.env(\"${key}\")${suffix}"
      elif [[ "$line" =~ ^([[:space:]]*password[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; suffix="${BASH_REMATCH[3]}"
        line="${prefix}sys.env(\"GCLOUD_RW_API_KEY\")${suffix}"
      elif [[ "$comp" == "remotecfg" && "$line" =~ ^([[:space:]]*id[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; suffix="${BASH_REMATCH[3]}"
        line="${prefix}sys.env(\"GCLOUD_FM_HOSTED_ID\")${suffix}"
      elif [[ "$line" =~ ^([[:space:]]*poll_frequency[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[3]}"
        [[ "$val" =~ ^[0-9]+(ms|s|m|h)$ ]] && line="${prefix}sys.env(\"GCLOUD_FM_POLL_FREQUENCY\")${suffix}"
      elif [[ "$line" =~ ^([[:space:]]*scrape_interval[[:space:]]*=[[:space:]]*)[\"\']([^\"\']+)[\"\'](.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[3]}"
        [[ "$val" =~ ^[0-9]+(ms|s|m|h)$ ]] && line="${prefix}sys.env(\"GCLOUD_SCRAPE_INTERVAL\")${suffix}"
      fi
    fi
    out+="$line"$'\n'
    # Depth tracking for component scope
    local o="${line//[^\{]/}" c="${line//[^\}]/}"
    (( depth += ${#o} - ${#c} )) || true
    (( depth <= 0 )) && { comp=""; depth=0; }
  done <<< "$text"
  printf '%s' "${out%$'\n'}"
}

validate_config() {
  local file="$1" strict="${2:-true}"
  if command -v alloy &>/dev/null; then
    if ! alloy validate "$file" >/tmp/alloynux-validate.out 2>&1; then
      cp -f "$file" /tmp/alloynux-candidate.last 2>/dev/null || true
      cat /tmp/alloynux-validate.out >&2
      warn "Candidate: /tmp/alloynux-candidate.last"
      if [[ "$strict" == "true" ]]; then
        die "Config validation failed."
      fi
      return 1
    fi
    ok "Config validation passed."
  else
    warn "alloy not found, skipped validation."
  fi
  return 0
}

# ─── Flow ─────────────────────────────────────────────────────────────────────
do_input() {
  printf "\n${B}${C}"
  printf '  ╔════════════════════════════════════════════════╗\n'
  printf '  ║        AlloyNux -- Grafana Alloy Installer     ║\n'
  printf '  ╚════════════════════════════════════════════════╝\n'
  printf "${R}\n"
  printf "  ${D}Get install command from:${R}\n"
  printf "  ${D}Grafana Cloud > Connections > Collector > Alloy > Linux${R}\n"

  INSTALL_CMD="$(prompt_paste "Paste install command from Grafana Cloud:")"
  INSTALL_CMD="${INSTALL_CMD//$'\r'/}"
  [[ "$INSTALL_CMD" =~ install-linux\.sh ]] || die "Not a valid Alloy install command."
  [[ "$INSTALL_CMD" =~ GCLOUD_RW_API_KEY= ]] || die "GCLOUD_RW_API_KEY not found."
  ok "Install command accepted."

  for key in "${ENV_KEYS[@]}"; do
    local val; val="$(extract_val "$key" "$INSTALL_CMD")"
    [[ -n "$val" ]] || case "$key" in
      GCLOUD_SCRAPE_INTERVAL) val="60s" ;;
      GCLOUD_FM_POLL_FREQUENCY) val="60s" ;;
      GCLOUD_FM_URL|GCLOUD_FM_HOSTED_ID) val="" ;;
      *) die "$key not found in command." ;;
    esac
    printf -v "$key" '%s' "$val"
    export "$key"
  done
  validate_env

  printf "\n${D}  Extracted ENV:${R}\n" >/dev/tty
  for key in "${ENV_KEYS[@]}"; do
    local v="${!key}"; [[ "$key" == GCLOUD_RW_API_KEY ]] && v="$(mask "$v")"
    printf "  ${D}%-30s${R} %s\n" "$key" "$v" >/dev/tty
  done
  confirm "Proceed with installation?" || die "Cancelled."
}

do_install() {
  printf "\n${B}  Installing Alloy...${R}\n\n"
  curl -fsSL "$INSTALL_URL" | env \
    ARCH="$ARCH" GCLOUD_HOSTED_METRICS_URL="$GCLOUD_HOSTED_METRICS_URL" \
    GCLOUD_HOSTED_METRICS_ID="$GCLOUD_HOSTED_METRICS_ID" GCLOUD_SCRAPE_INTERVAL="$GCLOUD_SCRAPE_INTERVAL" \
    GCLOUD_HOSTED_LOGS_URL="$GCLOUD_HOSTED_LOGS_URL" GCLOUD_HOSTED_LOGS_ID="$GCLOUD_HOSTED_LOGS_ID" \
    GCLOUD_FM_URL="$GCLOUD_FM_URL" GCLOUD_FM_POLL_FREQUENCY="$GCLOUD_FM_POLL_FREQUENCY" \
    GCLOUD_FM_HOSTED_ID="$GCLOUD_FM_HOSTED_ID" GCLOUD_RW_API_KEY="$GCLOUD_RW_API_KEY" \
    /bin/sh || die "Installer failed."
  ok "Alloy installed."

  # Write the heredoc config from install command (overrides installer's generated config)
  local heredoc
  heredoc="$(awk '/<<[[:space:]]*EOF/{p=1;next} /^EOF/{p=0} p' <<< "$INSTALL_CMD")"
  heredoc="$(trim "$heredoc")"
  if [[ -z "$heredoc" ]]; then
    # Fallback: use standard base config template (already centralized)
    heredoc='prometheus.exporter.self "alloy_check" { }

discovery.relabel "alloy_check" {
  targets = prometheus.exporter.self.alloy_check.targets

  rule {
    target_label = "instance"
    replacement  = constants.hostname
  }

  rule {
    target_label = "alloy_hostname"
    replacement  = constants.hostname
  }

  rule {
    target_label = "job"
    replacement  = "integrations/alloy-check"
  }
}

prometheus.scrape "alloy_check" {
  targets    = discovery.relabel.alloy_check.output
  forward_to = [prometheus.relabel.alloy_check.receiver]
  scrape_interval = sys.env("GCLOUD_SCRAPE_INTERVAL")
}

prometheus.relabel "alloy_check" {
  forward_to = [prometheus.remote_write.metrics_service.receiver]

  rule {
    source_labels = ["__name__"]
    regex         = "(prometheus_target_sync_length_seconds_sum|prometheus_target_scrapes_.*|prometheus_target_interval.*|prometheus_sd_discovered_targets|alloy_build.*|prometheus_remote_write_wal_samples_appended_total|process_start_time_seconds)"
    action        = "keep"
  }
}

prometheus.remote_write "metrics_service" {
  endpoint {
    url = sys.env("GCLOUD_HOSTED_METRICS_URL")

    basic_auth {
      username = sys.env("GCLOUD_HOSTED_METRICS_ID")
      password = sys.env("GCLOUD_RW_API_KEY")
    }
  }
}

loki.write "grafana_cloud_loki" {
  endpoint {
    url = sys.env("GCLOUD_HOSTED_LOGS_URL")

    basic_auth {
      username = sys.env("GCLOUD_HOSTED_LOGS_ID")
      password = sys.env("GCLOUD_RW_API_KEY")
    }
  }
}'
  fi
  backup "$CFG"
  printf '%s\n' "$heredoc" > "$CFG"
  chmod 0644 "$CFG"; chown root:root "$CFG"
  ok "Config written."
}

do_centralize() {
  [[ -s "$CFG" ]] || die "Config not found: $CFG"
  printf "\n${D}  Centralizing config...${R}\n"

  local original centralized tmp
  original="$(cat "$CFG")"
  centralized="$(centralize_config "$original")"

  if [[ "$centralized" == "$original" ]]; then
    ok "Config already centralized."
    return 0
  fi

  tmp="$(mktemp)"; printf '%s\n' "$centralized" > "$tmp"
  validate_config "$tmp"
  backup "$CFG"
  install -m 0644 -o root -g root "$tmp" "$CFG"; rm -f "$tmp"
  ok "Config centralized: $CFG"
}

do_append() {
  while true; do
    confirm "Append extra config?" || { [[ "$EXTRA_CFG_SOURCE" != "manual" ]] && EXTRA_CFG_SOURCE="skipped"; break; }

    local extra="" tmpfile="/tmp/alloynux-extra-$$.alloy"

    if [[ -n "$APPEND_FILE" && -f "$APPEND_FILE" ]]; then
      extra="$(cat "$APPEND_FILE")"
      ok "Read from: $APPEND_FILE"
      APPEND_FILE=""
    else
      printf "\n${B}  Paste config, then Ctrl+D:${R}\n\n" >/dev/tty
      local refile="/tmp/alloynux-paste-$$.alloy"
      script -q -c "cat > '$refile'" /dev/null </dev/tty >/dev/tty 2>/dev/null
      extra="$(cat "$refile")"
      rm -f "$refile"
      extra="${extra#"${extra%%[![:space:]]*}"}"; extra="${extra%"${extra##*[![:space:]]}"}"
      [[ -n "$extra" ]] || continue

      # Auto-fix truncated lines: if a line is exactly 4094+ chars and doesn't end with closing quote,
      # it was truncated by terminal. Fix by completing the string.
      local fixed="" fixline
      while IFS= read -r fixline || [[ -n "$fixline" ]]; do
        if (( ${#fixline} >= 4094 )) && [[ "$fixline" != *'"'* || "$fixline" =~ =[[:space:]]*\"[^\"]*$ ]]; then
          # Truncated regex line - replace value with match-all
          fixline="$(printf '%s' "$fixline" | sed 's/= *"[^"]*$/= ".*"/')"
          warn "Long line auto-fixed (regex replaced with match-all)."
        fi
        fixed+="$fixline"$'\n'
      done <<< "$extra"
      extra="${fixed%$'\n'}"
    fi

    EXTRA_CFG_SOURCE="manual"

    printf "\n${D}  Appending extra config...${R}\n"
    local base candidate tmp
    base="$(awk -v m="$MARK" '$0==m{exit} {print}' "$CFG")"
    local existing=""
    if grep -q "$MARK" "$CFG" 2>/dev/null; then
      existing="$(awk -v m="$MARK" 'found{print} $0==m{found=1}' "$CFG")"
    fi
    if [[ -n "$existing" ]]; then
      candidate="${base%$'\n'}"$'\n\n'"$MARK"$'\n'"$existing"$'\n\n'"$extra"
    else
      candidate="${base%$'\n'}"$'\n\n'"$MARK"$'\n'"$extra"
    fi

    tmp="$(mktemp)"; printf '%s\n' "$candidate" > "$tmp"
    if validate_config "$tmp" false; then
      backup "$CFG"
      install -m 0644 -o root -g root "$tmp" "$CFG"; rm -f "$tmp"
      ok "Extra config appended."
    else
      rm -f "$tmp"
      warn "Config invalid. Not applied."
    fi
  done
}

do_write_env() {
  printf "\n${D}  Writing environment...${R}\n"

  # Systemd drop-in
  install -d -m 0755 "$(dirname "$DROPIN")"
  backup "$DROPIN"
  { printf '[Service]\n'
    for k in "${ENV_KEYS[@]}"; do
      local a="${k}=${!k}"; a="${a//\\/\\\\}"; a="${a//\"/\\\"}"
      printf 'Environment="%s"\n' "$a"
    done
  } > "$DROPIN"
  systemctl daemon-reload
  ok "Drop-in → $DROPIN"

  # Environment file
  local unit; unit="$(systemctl cat "$SVC" 2>/dev/null)" || die "Service $SVC not found."
  ENV_FILE="$(trim "$(awk '/^[[:space:]]*EnvironmentFile[[:space:]]*=/{sub(/.*=[[:space:]]*[-]*/, ""); gsub(/"/, ""); print; exit}' <<< "$unit")")"
  [[ -n "$ENV_FILE" ]] || ENV_FILE="/etc/default/alloy"
  install -d -m 0755 "$(dirname "$ENV_FILE")"
  [[ -e "$ENV_FILE" ]] || install -m 0644 /dev/null "$ENV_FILE"
  backup "$ENV_FILE"

  local tmp; tmp="$(mktemp)"
  awk '/^# BEGIN MANAGED AlloyNux ENV$/{s=1;next} /^# END MANAGED AlloyNux ENV$/{s=0;next} !s' "$ENV_FILE" > "$tmp"
  { printf '\n# BEGIN MANAGED AlloyNux ENV\n'
    for k in "${ENV_KEYS[@]}"; do printf "%s='%s'\n" "$k" "${!k//\'/\'\\\'\'}"; done
    printf '# END MANAGED AlloyNux ENV\n'
  } >> "$tmp"
  mv -f "$tmp" "$ENV_FILE"
  ok "Env file → $ENV_FILE"
}

do_finalize() {
  printf "\n${D}  Restarting service...${R}\n"
  systemctl reset-failed "$SVC" 2>/dev/null || true
  systemctl restart "$SVC" || die "Failed to restart $SVC."
  [[ "$(systemctl is-active "$SVC" 2>/dev/null)" == "active" ]] || die "$SVC not active."
  ok "$SVC running."
  printf "\n"
  systemctl status "$SVC" --no-pager -l || true
}

do_summary() {
  printf "\n${B}${G}  ✓ Done.${R}\n\n"
  printf "  ${D}config${R}    %s\n" "$CFG"
  printf "  ${D}env${R}       %s\n" "$ENV_FILE"
  printf "  ${D}drop-in${R}   %s\n" "$DROPIN"
  printf "  ${D}service${R}   %s\n" "$SVC"
  printf "  ${D}append${R}    %s\n\n" "$EXTRA_CFG_SOURCE"
}

main() {
  trap 'printf "\n${RED}  ✗ Interrupted.${R}\n" >&2; exit 130' INT TERM

  # Parse args
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --append-file) APPEND_FILE="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  check_root; check_deps
  do_input
  do_install
  do_centralize
  do_append
  do_write_env
  validate_config "$CFG"
  do_finalize
  do_summary
}

main "$@"
