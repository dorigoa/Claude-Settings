#!/usr/bin/env bash

set -euo pipefail

PROBE_URL="${CLAUDE_CTX_PROBE_URL:-http://127.0.0.1:8080}"
BASE_URL=""                  # ANTHROPIC_BASE_URL; empty means PROBE_URL
PCT="${CLAUDE_CTX_PCT:-80}"  # percentage of the real context for auto-compact
BASE_SETTINGS=""
DRY_RUN=0
VERBOSE=0
HF_CACHE="${HF_HOME:-$HOME/.cache/huggingface}/hub"
TIMEOUT=10
HTTPS="no"

MODEL=""; SRC_MODEL=""
CTX="";   SRC_CTX=""
PROPS_NAME=""                # basename of model_path: only as last resort

EFFORT=""; SRC_EFFORT=""
EFFORT_LEVELS=""             # levels the chat template accepts, from /props (space separated)

usage() {
  cat <<'EOF'
Usage: claude-ctx.sh [options] [-- arguments for claude]

  -e, --probe-endpoint <host>:<port>  inference endpoint to query
                                      (default: http://127.0.0.1:8080)
  -s, --https                         use https protocol instead of http
  -b, --base-url URL                  value for ANTHROPIC_BASE_URL (default: --probe-url).
                                      Use it when claude talks to an Anthropic-compatible
                                      proxy other than the server you are querying.
  -p, --pct N                         percentage (1-100) of the real context at which to set
                                      the auto-compact window (default 80)
  -c, --ctx N                         force the context size, skip detection
  -m, --model NAME                    force the model name, skip detection
  -S, --base-settings F               base settings.json to merge the overlay onto.
                                      --settings F is accepted as a synonym: do NOT pass it
                                      through to claude, it would override the generated
                                      overlay.
  -f, --effort EFFORT                 explicitly set effort level (default: the one in the
                                      settings). If the server lists the levels it accepts
                                      and this is not one of them, 'high' is used instead.
  -n, --dry-run                       print the overlay, do not launch claude
  -v, --verbose                       show probe attempts on stderr
  -h, --help                          this message

Examples:
  claude-ctx.sh -e 127.0.0.1:8080 -p 75
  claude-ctx.sh -e 192.168.1.200:8000 -s ~/.claude/local-llm.json -n
EOF
}

log()  { if [[ $VERBOSE -eq 1 ]]; then printf '  [probe] %s\n' "$*" >&2; fi; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------- arguments ----
CLAUDE_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--probe-endpoint)               PROBE_URL="${2:?}"; shift 2 ;;
    -b|--base-url)                     BASE_URL="${2:?}"; shift 2 ;;
    -s|--https)                        HTTPS="yes"; shift 1 ;;
    -p|--pct)                          PCT="${2:?}"; shift 2 ;;
    -c|--ctx)                          CTX="${2:?}"; SRC_CTX="command line"; shift 2 ;;
    -m|--model)                        MODEL="${2:?}"; SRC_MODEL="command line"; shift 2 ;;
    -S|--base-settings|--settings)     BASE_SETTINGS="${2:?}"; shift 2 ;;
    --base-settings=*|--settings=*)    BASE_SETTINGS="${1#*=}"; shift ;;
    -f|--effort)                       EFFORT="${2:?}"; SRC_EFFORT="command line"; shift 2 ;;
    -n|--dry-run)                      DRY_RUN=1; shift ;;
    -v|--verbose)                      VERBOSE=1; shift ;;
    -h|--help)                         usage; exit 0 ;;
    --)                                shift; CLAUDE_ARGS+=("$@"); break ;;
    *)                                 CLAUDE_ARGS+=("$1"); shift ;;
  esac
done

for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' not found in PATH"
done
[[ "$PCT" =~ ^[0-9]+$ ]] && (( PCT >= 1 && PCT <= 100 )) \
  || die "--pct must be an integer between 1 and 100 (got: '$PCT')"
[[ -z "$CTX" || "$CTX" =~ ^[0-9]+$ ]] || die "--ctx must be an integer"
[[ -z "$BASE_SETTINGS" || -r "$BASE_SETTINGS" ]] || die "settings file not readable: $BASE_SETTINGS"

if [[ "$PROBE_URL" == "mac" ]]; then
  PROBE_URL="192.168.1.101:8000"
fi

if [[ "$PROBE_URL" == "pc" ]]; then
  PROBE_URL="192.168.1.200:8000"
fi

if [[ "${HTTPS,,}" == "yes" || "${HTTPS,,}" == "1" ]]; then
  PROBE_URL="https://${PROBE_URL%/}"
else
  PROBE_URL="http://${PROBE_URL%/}"
fi

#PROBE_URL="${PROBE_URL%/}"
BASE_URL="${BASE_URL:-$PROBE_URL}"; BASE_URL="${BASE_URL%/}"

# key for servers that insist on one; locally any string will do
KEY="${ANTHROPIC_AUTH_TOKEN:-${OPENAI_API_KEY:-dummy}}"

# ----------------------------------------------------------------- probes ----
# req URL [json-body] : GET, or POST when a body is given
req() {
  if [[ $# -gt 1 ]]; then
    curl -fsS --max-time "$TIMEOUT" -H 'Content-Type: application/json' \
         -H "Authorization: Bearer $KEY" --data-binary "$2" "$1" 2>/dev/null
  else
    curl -fsS --max-time "$TIMEOUT" -H "Authorization: Bearer $KEY" "$1" 2>/dev/null
  fi
}
jqf() { jq -r "$2 // empty" <<<"$1" 2>/dev/null | head -n1; }

set_model() { if [[ -z "$MODEL" && -n "${1:-}" ]]; then MODEL="$1"; SRC_MODEL="$2"; fi; }
set_ctx()   { if [[ -z "$CTX"   && -n "${1:-}" ]]; then CTX="$1";   SRC_CTX="$2";   fi; }

# llama.cpp /props: the most reliable source for the context size
probe_props() {
  local body path
  log "GET $PROBE_URL/props"
  body=$(req "$PROBE_URL/props") || return 1
  path=$(jqf "$body" '.model_path, .default_generation_settings.model, .model | strings')
  if [[ -n "$path" ]]; then PROPS_NAME=$(basename -- "$path"); fi
  set_ctx "$(jqf "$body" '.n_ctx, .default_generation_settings.n_ctx | numbers')" \
          ' /props (n_ctx)'
  # only templates with a fixed set of levels list them; others leave this empty
  EFFORT_LEVELS=$(jq -r '.chat_template_caps.reasoning_effort_levels? // [] | join(" ")' \
                  <<<"$body" 2>/dev/null) || EFFORT_LEVELS=""
}

# fields in which the various engines expose the context size in a model entry
CTX_FIELDS='.max_model_len, .context_length, .max_context_length,
            .loaded_context_length, .meta.n_ctx?, .limit.context? | numbers'

# model listings: /v1/models (the id the API accepts) and /api/v0/models (LM Studio)
probe_models() {
  local path="$1" body entry n
  log "GET $PROBE_URL$path"
  body=$(req "$PROBE_URL$path") || return 1
  body=$(jq -c '
    [ (.data? // .) | if type == "array" then .[] else empty end
      | select(.alias_of? == null)
      | select(((.status.value? // .state? // .status? // "loaded")
                | tostring | ascii_downcase) as $s
               | $s == "loaded" or $s == "ready" or $s == "active" or $s == "running") ]
    | unique_by(.id)' <<<"$body" 2>/dev/null) || return 1
  n=$(jq -r 'length' <<<"$body" 2>/dev/null) || return 1
  if [[ "$n" != 1 ]]; then
    log "$path: $n distinct canonical entries loaded, listing unreliable"
    return 1
  fi
  entry=$(jq -c '.[0]' <<<"$body")
  set_ctx "$(jqf "$entry" "$CTX_FIELDS")" \
          "$path (canonical entry)"
  set_model "$(jqf "$entry" '.id | strings')" "$path (canonical entry)"
  [[ -n "$MODEL" ]]
}

# /v1/models again, context size only: for engines without /props (e.g. Splash)
# whose listing was discarded by probe_models. Uses the entry of the detected
# model if there is one, otherwise the first entry of the listing.
probe_models_ctx() {
  local body entry val id
  log "GET $PROBE_URL/v1/models (context size only)"
  body=$(req "$PROBE_URL/v1/models") || return 1
  entry=$(jq -c --arg m "$MODEL" '
    [ (.data? // .) | if type == "array" then .[] else empty end | objects ]
    | (map(select($m != "" and .id == $m)) + .)[0] // empty' <<<"$body" 2>/dev/null) || return 1
  [[ -n "$entry" ]] || return 1
  val=$(jqf "$entry" "$CTX_FIELDS") || true
  [[ -n "$val" ]] || return 1
  id=$(jqf "$entry" '.id | strings') || true
  if [[ -n "$MODEL" && "$id" != "$MODEL" ]]; then
    warn "'$MODEL' is not listed in /v1/models: using the context size of the first entry ('$id'). Check it with --ctx."
  fi
  set_ctx "$val" "/v1/models (entry '$id')"
  set_model "$id" "/v1/models (first entry)"
}

# 1-token completion: the name the server actually reports
probe_completion() {
  local payload body model ep
  payload=$(jq -nc '{messages:[{role:"user",content:"x"}],max_tokens:1,stream:false,temperature:0}')
  for ep in /v1/chat/completions /v1/completions; do
    log "POST $PROBE_URL$ep (1 token, no model field)"
    body=$(req "$PROBE_URL$ep" "$payload") || continue
    model=$(jqf "$body" '.model | strings')
    if [[ -n "$model" ]]; then set_model "$model" "completion $ep"; return 0; fi
  done
  return 1
}

# HuggingFace cache: last resort for the context size (MLX)
probe_hf_config() {
  local cfg val
  [[ -n "$MODEL" && -d "$HF_CACHE" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  cfg=$(find "$HF_CACHE/models--${MODEL//\//--}/snapshots" -maxdepth 2 \
             -name config.json -print -quit 2>/dev/null) || return 1
  [[ -r "${cfg:-}" ]] || return 1
  log "reading $cfg"
  val=$(python3 -I -c '
import json, sys
try:
    c = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
t = c.get("text_config") or c
for k in ("max_position_embeddings", "max_sequence_length", "n_positions"):
    v = t.get(k) or c.get(k)
    if isinstance(v, int) and v > 0:
        print(v); break
else:
    sys.exit(1)
' "$cfg" 2>/dev/null) || return 1
  set_ctx "$val" 'config.json in the HF cache (max_position_embeddings)'
}

printf 'Querying %s ...\n' "$PROBE_URL" >&2
probe_props                  || true   # context size
probe_models /v1/models      || true   # canonical id (+ context if still missing)
probe_models /api/v0/models  || true   # LM Studio: fills in whatever is missing
[[ -n "$MODEL" ]] || probe_completion || true
[[ -n "$CTX"   ]] || probe_models_ctx || true   # engines without /props (Splash)
[[ -n "$CTX"   ]] || probe_hf_config  || true

if [[ -z "$MODEL" && -n "$PROPS_NAME" ]]; then
  set_model "$PROPS_NAME" 'basename of model_path in /props'
  warn "no API id detected: using '$PROPS_NAME', which is a file name and the server may reject it. Check it with --model."
fi

[[ -n "$MODEL" ]] || die "model name not detected on $PROBE_URL: use --model NAME"
if [[ -z "$CTX" ]]; then
  printf 'model detected: %s\n' "$MODEL" >&2
  die "context size not detected on $PROBE_URL (the engine does not expose it): use --ctx N"
fi
[[ "$CTX" =~ ^[0-9]+$ ]] || die "context size is not numeric: '$CTX'"

# CLAUDE_CODE_MAX_CONTEXT_TOKENS only applies on its own when the id is not
# recognised by Claude Code and does not contain [1m].
case "$MODEL" in
  *'[1m]'*|*'[1M]'*) warn "the name contains [1m]: Claude Code assumes 1M and ignores the declared value (CLAUDE_CODE_DISABLE_1M_CONTEXT=1 is also needed)." ;;
  claude-*)          warn "the name starts with claude-: it may resolve to a known model and ignore the declared value." ;;
esac

# ----------------------------------------------------------------- effort ----
# A level the chat template does not know makes every request fail with a 400
# (e.g. Mistral 5 Nano: low, high, max but no medium). --effort is passed only
# when given by the user or needed to replace such a level.
if [[ -n "$EFFORT_LEVELS" ]]; then
  WANT="$EFFORT"; SRC_WANT="$SRC_EFFORT"
  if [[ -z "$WANT" && -n "$BASE_SETTINGS" ]]; then
    WANT=$(jq -r '.effortLevel // empty' "$BASE_SETTINGS" 2>/dev/null) || WANT=""
    SRC_WANT="$BASE_SETTINGS"
  fi
  if [[ -z "$WANT" && -r "$HOME/.claude/settings.json" ]]; then
    WANT=$(jq -r --arg m "$MODEL" '.modelSettings[$m].effortLevel? // .effortLevel // empty' \
           "$HOME/.claude/settings.json" 2>/dev/null) || WANT=""
    SRC_WANT="$HOME/.claude/settings.json"
  fi
  if [[ -z "$WANT" ]]; then
    warn "no effort level configured; the server accepts only: $EFFORT_LEVELS. Set one with --effort."
  elif [[ " $EFFORT_LEVELS " != *" $WANT "* ]]; then
    if [[ " $EFFORT_LEVELS " == *" high "* ]]; then EFFORT="high"; else EFFORT="${EFFORT_LEVELS##* }"; fi
    SRC_EFFORT="replaces '$WANT'"
    warn "effort '$WANT' (from $SRC_WANT) is not accepted by the server (accepted: $EFFORT_LEVELS): using '$EFFORT'."
  fi
fi

# ---------------------------------------------------------------- overlay ----
# Auto-compact window at the requested percentage of the real context.
# No CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: the two would multiply, and the window is
# the only one of the two with unconditionally documented behaviour.
# Below 100000 tokens the window is not allowed: keep the model's real limit.
WINDOW=$(( CTX * PCT / 100 ))
if (( WINDOW < 100000 )); then
  WINDOW=0
  printf 'note: %s%% of %s is below 100000 tokens, the minimum the window accepts.\n' "$PCT" "$CTX" >&2
  printf '      Omitting CLAUDE_CODE_AUTO_COMPACT_WINDOW: compaction happens at the model limit.\n' >&2
fi

OVERLAY=$(jq -nc \
  --arg base "$BASE_URL" --arg model "$MODEL" --arg ctx "$CTX" \
  --arg win "$WINDOW" --arg tok "${ANTHROPIC_AUTH_TOKEN:-}" '
  { env: ({ANTHROPIC_BASE_URL: $base, ANTHROPIC_MODEL: $model,
            CLAUDE_CODE_MAX_CONTEXT_TOKENS: $ctx}
          + (if ($win | tonumber) > 0 then {CLAUDE_CODE_AUTO_COMPACT_WINDOW: $win} else {} end)
          + (if $tok == "" then {} else {ANTHROPIC_AUTH_TOKEN: $tok} end)) }')

if [[ -n "$BASE_SETTINGS" ]]; then
  jq -e . "$BASE_SETTINGS" >/dev/null 2>&1 || die "invalid JSON: $BASE_SETTINGS"
  # '*' merges recursively: the overlay wins over same-named fields of the base
  OVERLAY=$(jq -c -s '.[0] * .[1]' "$BASE_SETTINGS" <(printf '%s' "$OVERLAY"))
fi

SETTINGS_FILE=$(mktemp -t claude-ctx-settings.XXXXXX.json)
trap 'rm -f "$SETTINGS_FILE"' EXIT
printf '%s\n' "$OVERLAY" >"$SETTINGS_FILE"

printf 'model  : %s (source: %s)\n' "$MODEL" "${SRC_MODEL:-unknown}"
printf 'context: %s tokens (source: %s)\n' "$CTX" "${SRC_CTX:-unknown}"
if (( WINDOW > 0 )); then
  printf 'window : %s tokens (%s%% of %s); compaction starts ~33K earlier\n' "$WINDOW" "$PCT" "$CTX"
else
  printf 'window : not set, compaction happens at the model limit\n'
fi

if [[ -n "$EFFORT" ]]; then
  printf 'effort : %s (%s)\n' "$EFFORT" "$SRC_EFFORT"
fi

# declare -A effort
# effort["qwen3"]="medium"
# effort["qwen4"]="low"
# effort[""]



# The variables go in the env block of the file passed with --settings, not
# exported in the shell: a value in env overrides the same-named export, and
# --settings takes precedence over user/project/local settings.
command -v claude >/dev/null 2>&1 || die "'claude' not found in PATH"
cmd=(
  claude
  ${EFFORT:+--effort "$EFFORT"}
  --settings "$SETTINGS_FILE"
  "${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}"
)

{ printf '%q ' "${cmd[@]}"; printf '\n'; }

#echo claude ${EFFORT} --settings "$SETTINGS_FILE" "${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}"

if (( DRY_RUN == 1 )); then
  printf -- '--- settings overlay ---\n'
  jq . "$SETTINGS_FILE"
  exit 0
fi

"${cmd[@]}"

#claude ${EFFORT} --settings "$SETTINGS_FILE" "${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}"