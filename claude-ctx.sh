#!/usr/bin/env bash
# claude-ctx.sh — rileva modello e context size dal server di inferenza locale
# e lancia `claude` con le variabili di contesto/auto-compact coerenti.
#
# Nome del modello e context size sono rilevati in modo INDIPENDENTE, perche' le
# fonti migliori sono diverse:
#
#   nome    : la voce canonica di GET /v1/models (id accettato dall'API), oppure
#             il campo .model della risposta a una completion di 1 token.
#             Mai il basename di model_path: e' un file su disco, non un id API.
#   context : GET /props di llama.cpp (il valore con cui il server e' stato
#             lanciato), altrimenti i campi max_model_len/context_length/n_ctx
#             di /v1/models, altrimenti config.json nella cache HuggingFace.
#
# Casi particolari gestiti in /v1/models:
#   - voci con "alias_of": alias dello stesso modello (llama-swap, Strata),
#     scartate per non scegliere un alias al posto dell'id canonico;
#   - voci con status/state diverso da loaded: scartate;
#   - molte voci canoniche e distinte: tipico di mlx_lm.server, che elenca la
#     cache HuggingFace invece del modello caricato. La lista non e' attendibile
#     e si passa al probe con completion.
#
# Il probe con completion NON invia il campo "model": mlx_lm.server caricherebbe
# il modello indicato, sostituendo quello in esecuzione.
#
# Dipendenze: bash 4+, curl, jq. (python3 solo per il fallback sulla cache HF.)

set -euo pipefail

# ---------------------------------------------------------------- default ----
PROBE_URL="${CLAUDE_CTX_PROBE_URL:-http://127.0.0.1:8080}"
BASE_URL=""                 # ANTHROPIC_BASE_URL; se vuoto = PROBE_URL
PCT="${CLAUDE_CTX_PCT:-80}" # percentuale del contesto reale per la finestra
CTX_OVERRIDE=""
MODEL_OVERRIDE=""
BASE_SETTINGS=""
DRY_RUN=0
VERBOSE=0
HF_CACHE="${HF_HOME:-$HOME/.cache/huggingface}/hub"
CURL_TIMEOUT=10

usage() {
  cat <<'EOF'
Uso: claude-ctx.sh [opzioni] [-- argomenti per claude]

  -u, --probe-url URL    endpoint del server di inferenza da interrogare
                         (default: http://127.0.0.1:8080)
  -b, --base-url URL     valore per ANTHROPIC_BASE_URL (default: --probe-url).
                         Usalo se claude parla con un proxy Anthropic-compatibile
                         diverso dal server che stai interrogando.
  -p, --pct N            percentuale (1-100) del contesto reale a cui fissare la
                         finestra di auto-compact (default 80)
  -c, --ctx N            forza la context size, salta il rilevamento
  -m, --model NOME       forza il nome del modello, salta il rilevamento
  -s, --base-settings F  file settings.json di base da fondere con l'overlay
  -n, --dry-run          stampa l'overlay e le variabili, non lancia claude
  -v, --verbose          mostra i tentativi di probe su stderr
  -h, --help             questo messaggio

Esempi:
  claude-ctx.sh -u http://127.0.0.1:8080 -p 75
  claude-ctx.sh -u http://192.168.1.200:8000 -s ~/.claude/local-llm.json -p 75 -n
EOF
}

log()  { [[ $VERBOSE -eq 1 ]] && printf '  [probe] %s\n' "$*" >&2 || true; }
warn() { printf 'attenzione: %s\n' "$*" >&2; }
die()  { printf 'errore: %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ parse ----
CLAUDE_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u|--probe-url)     PROBE_URL="${2:?}"; shift 2 ;;
    -b|--base-url)      BASE_URL="${2:?}"; shift 2 ;;
    -p|--pct)           PCT="${2:?}"; shift 2 ;;
    -c|--ctx)           CTX_OVERRIDE="${2:?}"; shift 2 ;;
    -m|--model)         MODEL_OVERRIDE="${2:?}"; shift 2 ;;
    -s|--base-settings) BASE_SETTINGS="${2:?}"; shift 2 ;;
    -n|--dry-run)       DRY_RUN=1; shift ;;
    -v|--verbose)       VERBOSE=1; shift ;;
    -h|--help)          usage; exit 0 ;;
    --)                 shift; CLAUDE_ARGS=("$@"); break ;;
    *)                  CLAUDE_ARGS+=("$1"); shift ;;
  esac
done

for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "manca '$cmd' nel PATH"
done
[[ "$PCT" =~ ^[0-9]+$ ]] && (( PCT >= 1 && PCT <= 100 )) \
  || die "--pct deve essere un intero tra 1 e 100 (ricevuto: '$PCT')"
[[ -z "$CTX_OVERRIDE" || "$CTX_OVERRIDE" =~ ^[0-9]+$ ]] || die "--ctx deve essere un intero"
[[ -z "$BASE_SETTINGS" || -r "$BASE_SETTINGS" ]] || die "settings di base non leggibile: $BASE_SETTINGS"

PROBE_URL="${PROBE_URL%/}"
BASE_URL="${BASE_URL:-$PROBE_URL}"
BASE_URL="${BASE_URL%/}"

# chiave per i server che la pretendono; qualsiasi stringa va bene in locale
PROBE_KEY="${ANTHROPIC_AUTH_TOKEN:-${OPENAI_API_KEY:-dummy}}"

# ------------------------------------------------------------------ probe ----
MODEL=""        ; SRC_MODEL=""
CTX=""          ; SRC_CTX=""
PROPS_NAME=""   # basename di model_path: solo come ultima risorsa

http_get() {
  curl -fsS --max-time "$CURL_TIMEOUT" \
       -H "Authorization: Bearer ${PROBE_KEY}" \
       "$1" 2>/dev/null
}

http_post_json() {
  curl -fsS --max-time "$CURL_TIMEOUT" \
       -H 'Content-Type: application/json' \
       -H "Authorization: Bearer ${PROBE_KEY}" \
       --data-binary "$2" \
       "$1" 2>/dev/null
}

# jq_first <json> <filtro> : primo valore non nullo, altrimenti stringa vuota
jq_first() { jq -r "$2 // empty" <<<"$1" 2>/dev/null | head -n1; }

set_ctx()   { [[ -n "$CTX"   || -z "$1" ]] && return 0; CTX="$1";   SRC_CTX="$2"; }
set_model() { [[ -n "$MODEL" || -z "$1" ]] && return 0; MODEL="$1"; SRC_MODEL="$2"; }

# --- llama.cpp /props: la fonte piu' attendibile per la context size --------
probe_props() {
  local body ctx path
  log "GET ${PROBE_URL}/props"
  body="$(http_get "${PROBE_URL}/props")" || return 1
  # n_ctx e' top-level nelle build recenti, in default_generation_settings nelle vecchie
  ctx="$(jq_first "$body" '.n_ctx, .default_generation_settings.n_ctx | numbers')"
  path="$(jq_first "$body" '.model_path, .default_generation_settings.model, .model | strings')"
  [[ -n "$path" ]] && PROPS_NAME="$(basename -- "$path")"
  [[ -n "$ctx" ]] || return 1
  set_ctx "$ctx" "llama.cpp /props (n_ctx)"
  return 0
}

# --- /v1/models: la fonte dell'id accettato dall'API ------------------------
probe_openai_models() {
  local body canon count entry
  log "GET ${PROBE_URL}/v1/models"
  body="$(http_get "${PROBE_URL}/v1/models")" || return 1

  # accetta sia {"data":[...]} sia un array nudo; scarta alias e voci non caricate
  canon="$(jq -c '
    ((.data? // .) | if type == "array" then . else empty end)
    | map(select(has("alias_of") | not))
    | map(select(
        ((.status.value? // .state? // .status? // "loaded") | tostring | ascii_downcase)
        as $s | $s == "loaded" or $s == "ready" or $s == "active" or $s == "running"
      ))
    | unique_by(.id)
  ' <<<"$body" 2>/dev/null)" || return 1
  [[ -n "$canon" && "$canon" != "null" ]] || return 1

  count="$(jq -r 'length' <<<"$canon" 2>/dev/null || echo 0)"
  [[ "$count" =~ ^[0-9]+$ ]] && (( count > 0 )) || return 1
  if (( count > 1 )); then
    # piu' modelli canonici e caricati: tipico di mlx_lm.server, che elenca la
    # cache HF. Non si puo' dedurre quale sia attivo: serve il probe reale.
    log "/v1/models elenca ${count} modelli canonici distinti: lista non attendibile"
    return 1
  fi

  entry="$(jq -c '.[0]' <<<"$canon")"
  set_model "$(jq_first "$entry" '.id | strings')" "/v1/models (voce canonica)"
  set_ctx   "$(jq_first "$entry" '.max_model_len, .context_length, .max_context_length, .meta.n_ctx, .limit.context | numbers')" \
            "/v1/models (voce canonica)"
  [[ -n "$MODEL" ]] || return 1
  return 0
}

# --- LM Studio -------------------------------------------------------------
probe_lmstudio() {
  local body entry
  log "GET ${PROBE_URL}/api/v0/models"
  body="$(http_get "${PROBE_URL}/api/v0/models")" || return 1
  entry="$(jq -c '[.data[]? | select((.state? // "") == "loaded")] | first // empty' <<<"$body" 2>/dev/null)"
  [[ -n "$entry" ]] || return 1
  set_model "$(jq_first "$entry" '.id | strings')" "LM Studio (state=loaded)"
  set_ctx   "$(jq_first "$entry" '.loaded_context_length, .max_context_length | numbers')" \
            "LM Studio (state=loaded)"
  return 0
}

# --- probe con completion: il nome che il server dichiara davvero -----------
probe_completion() {
  local payload body model ep
  payload="$(jq -nc '{messages:[{role:"user",content:"x"}],max_tokens:1,stream:false,temperature:0}')"
  for ep in /v1/chat/completions /v1/completions; do
    log "POST ${PROBE_URL}${ep} (1 token, senza campo model)"
    if body="$(http_post_json "${PROBE_URL}${ep}" "$payload")"; then
      model="$(jq_first "$body" '.model | strings')"
      if [[ -n "$model" ]]; then
        set_model "$model" "probe completion ${ep}"
        return 0
      fi
    fi
  done
  return 1
}

# --- cache HuggingFace: ultima risorsa per la context size (MLX) ------------
probe_hf_config() {
  local model="$1" dir cfg val
  [[ -n "$model" && -d "$HF_CACHE" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  dir="models--${model//\//--}"
  cfg="$(find "$HF_CACHE/$dir/snapshots" -maxdepth 2 -name config.json -print -quit 2>/dev/null || true)"
  [[ -n "$cfg" && -r "$cfg" ]] || return 1
  log "lettura $cfg"
  val="$(python3 -I -c '
import json,sys
try:
    c = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
t = c.get("text_config") or c
for k in ("max_position_embeddings","max_sequence_length","n_positions"):
    v = t.get(k) or c.get(k)
    if isinstance(v,int) and v > 0:
        print(v); break
else:
    sys.exit(1)
' "$cfg" 2>/dev/null)" || return 1
  set_ctx "$val" "config.json in cache HF (max_position_embeddings)"
  return 0
}

echo "Interrogo ${PROBE_URL} ..." >&2
probe_props          || true   # context size
probe_openai_models  || true   # id canonico (+ context se manca)
probe_lmstudio       || true   # riempie cio' che manca
[[ -n "$MODEL" ]] || probe_completion || true
[[ -n "$CTX"   ]] || probe_hf_config "$MODEL" || true

if [[ -z "$MODEL" && -n "$PROPS_NAME" ]]; then
  set_model "$PROPS_NAME" "basename di model_path in /props"
  warn "nessun id API rilevato: uso '$PROPS_NAME', che e' un nome di file e il server potrebbe rifiutarlo. Verifica con --model."
fi

[[ -n "$MODEL_OVERRIDE" ]] && { MODEL="$MODEL_OVERRIDE"; SRC_MODEL="override da riga di comando"; }
[[ -n "$CTX_OVERRIDE"   ]] && { CTX="$CTX_OVERRIDE";     SRC_CTX="override da riga di comando"; }

[[ -n "$MODEL" ]] || die "nome del modello non rilevato su ${PROBE_URL}: usa --model NOME"
if [[ -z "$CTX" ]]; then
  printf 'modello rilevato: %s\n' "$MODEL" >&2
  die "context size non rilevata su ${PROBE_URL} (mlx_lm.server non la espone): usa --ctx N"
fi
[[ "$CTX" =~ ^[0-9]+$ ]] || die "context size non numerica: '$CTX'"

# CLAUDE_CODE_MAX_CONTEXT_TOKENS si applica da sola solo se l'ID non e'
# riconosciuto da Claude Code e non contiene [1m].
case "$MODEL" in
  *'[1m]'*|*'[1M]'*) warn "il nome contiene [1m]: Claude Code assume 1M e ignora il valore dichiarato (serve anche CLAUDE_CODE_DISABLE_1M_CONTEXT=1)." ;;
  claude-*)          warn "il nome inizia per claude-: potrebbe risolversi a un modello noto e ignorare il valore dichiarato." ;;
esac

# ----------------------------------------------------------------- overlay ----
ENV_JSON="$(jq -nc \
  --arg base  "$BASE_URL" \
  --arg model "$MODEL" \
  --arg ctx   "$CTX" \
  '{ANTHROPIC_BASE_URL:$base, ANTHROPIC_MODEL:$model,
    CLAUDE_CODE_MAX_CONTEXT_TOKENS:$ctx}')"

# Finestra di auto-compact alla percentuale richiesta del contesto reale.
# Niente CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: le due si moltiplicherebbero, e la
# finestra e' l'unica delle due con un comportamento documentato senza condizioni.
# Il minimo ammesso e' 100000 token: sotto quella soglia la ometto e lascio in
# piedi il limite reale del modello.
WINDOW=$(( CTX * PCT / 100 ))
if (( WINDOW >= 100000 )); then
  ENV_JSON="$(jq -c --arg w "$WINDOW" '. + {CLAUDE_CODE_AUTO_COMPACT_WINDOW:$w}' <<<"$ENV_JSON")"
else
  WINDOW=0
  printf 'nota: %s%% di %s fa meno di 100000 token, minimo ammesso per la finestra.\n' "$PCT" "$CTX" >&2
  printf '      Ometto CLAUDE_CODE_AUTO_COMPACT_WINDOW: si compatta al limite del modello.\n' >&2
fi

[[ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]] && \
  ENV_JSON="$(jq -c --arg t "$ANTHROPIC_AUTH_TOKEN" '. + {ANTHROPIC_AUTH_TOKEN:$t}' <<<"$ENV_JSON")"

OVERLAY="$(jq -nc --argjson env "$ENV_JSON" '{env:$env}')"
if [[ -n "$BASE_SETTINGS" ]]; then
  jq -e . "$BASE_SETTINGS" >/dev/null 2>&1 || die "JSON non valido: $BASE_SETTINGS"
  # '*' fonde ricorsivamente: l'overlay vince sui campi omonimi del file di base
  OVERLAY="$(jq -c -s '.[0] * .[1]' "$BASE_SETTINGS" <(printf '%s' "$OVERLAY"))"
fi

SETTINGS_FILE="$(mktemp -t claude-ctx-settings.XXXXXX.json)"
trap 'rm -f "$SETTINGS_FILE"' EXIT
printf '%s\n' "$OVERLAY" >"$SETTINGS_FILE"

printf 'modello : %s (fonte: %s)\n' "$MODEL" "${SRC_MODEL:-sconosciuta}"
printf 'context : %s token (fonte: %s)\n' "$CTX" "${SRC_CTX:-sconosciuta}"
if (( WINDOW > 0 )); then
  printf 'finestra: %s token (%s%% di %s); la compattazione scatta ~33K prima\n' "$WINDOW" "$PCT" "$CTX"
else
  printf 'finestra: non impostata, si compatta al limite del modello\n'
fi

if (( DRY_RUN == 1 )); then
  printf -- '--- settings overlay ---\n'
  jq . "$SETTINGS_FILE"
  exit 0
fi

# Le variabili vanno nel blocco env di un file passato con --settings, non
# esportate nella shell: un valore in env sovrascrive l'export omonimo, e
# --settings ha precedenza sui settings utente/progetto/locali.
command -v claude >/dev/null 2>&1 || die "'claude' non trovato nel PATH"
claude --settings "$SETTINGS_FILE" "${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}"
