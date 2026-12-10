#!/usr/bin/env bash
# =============================================================================
#  seerr.sh - Alerte de disponibilité en streaming / VOD des demandes Seerr
#  Portage bash du workflow n8n "Seerr - Alerte disponibilité streaming",
#  avec JustWatch comme source des plateformes (TMDB se met à jour trop
#  rarement : un film peut être en VOD sur JustWatch des jours avant TMDB).
#
#  1. Récupère les demandes Seerr (pending + approved, toutes les pages)
#  2. Ignore les médias déjà disponibles (5) ou supprimés (6)
#  3. Récupère les plateformes (streaming/location/achat) dans le pays configuré :
#     - WATCH_SOURCE=justwatch (défaut) : API GraphQL de JustWatch. Le titre est
#       recherché par son nom (TMDB fournit les titres), puis identifié par
#       correspondance exacte de l'identifiant TMDB. L'identifiant JustWatch
#       trouvé est mis en cache dans le fichier d'état.
#       Les séances de cinéma et (par défaut) les DVD / Blu-ray sont ignorés.
#     - WATCH_SOURCE=tmdb : endpoint watch/providers de TMDB (ancien comportement)
#  4. Compare avec l'état précédent (fichier JSON) et détecte les nouvelles
#     plateformes
#  5. Notifie (e-mail SMTP et/ou ntfy) avec titre, année, affiche et liens
#     (Seerr, JustWatch, TMDB). Titre et affiche viennent toujours de TMDB.
#
#  Fichier d'état (JSON) :
#    { "movie-123": { "flatrate": [...], "rent": [...], "buy": [...] },
#      "tv-456":    { ... },
#      "_justwatch": { "movie-123": "tm1941363", ... } }   <- cache JustWatch
#
#  Dépendances : bash >= 4, curl, jq, base64 (coreutils). flock optionnel.
#  Accès réseau : Seerr, api.themoviedb.org, apis.justwatch.com.
#  L'API JustWatch n'est pas officielle : elle peut changer sans préavis
#  (repli possible avec WATCH_SOURCE=tmdb).
#
#  Usage : seerr.sh [-c fichier.conf] [-n] [-i] [-v] [-h]
#    -c FICHIER  fichier de configuration
#                (défaut : $SEERR_ALERT_CONFIG, sinon seerr.conf à côté du script ;
#                le nom suit celui du script : nom.sh -> nom.conf)
#    -n          simulation : affiche les notifications sans les envoyer ni écrire l'état
#    -i          initialisation : enregistre l'état actuel sans notifier
#                (évite une avalanche d'alertes au premier lancement
#                ou après un changement de WATCH_SOURCE)
#    -v          mode verbeux (recherches JustWatch, plateformes de chaque média)
#    -h          aide
#
#  Planification (équivalent du "Cron 1h" n8n) :
#    0 * * * * /chemin/seerr.sh >/dev/null 2>&1
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "$0")"

# --- Valeurs par défaut (surchargées par le fichier de configuration) ---------
SEERR_URL=""
SEERR_API_KEY=""
SEERR_FILTERS="pending approved"
SEERR_PAGE_SIZE=50
TMDB_API_KEY=""
TMDB_REGION="FR"
TMDB_LANGUAGE=""
TMDB_DELAY=0.1
WATCH_SOURCE="justwatch"          # justwatch | tmdb
JUSTWATCH_COUNTRY=""              # vide = TMDB_REGION
JUSTWATCH_LANGUAGE="fr"
JUSTWATCH_DELAY=0.2
JUSTWATCH_EXCLUDE_PHYSICAL=true   # ignore les offres DVD / Blu-ray
PROVIDER_TYPES="flatrate rent buy" # = monetizationType JustWatch en minuscules
declare -A PROVIDER_LABELS=([flatrate]="Streaming" [rent]="Location" [buy]="Achat")
STATE_FILE=""
NTFY_ENABLED=false
NTFY_URL=""
NTFY_TOPIC=""
NTFY_TOKEN=""
NTFY_PRIORITY=""
NTFY_TAGS=""
EMAIL_ENABLED=false
SMTP_HOST=""
SMTP_PORT=465
SMTP_SECURITY="ssl"
SMTP_USER=""
SMTP_PASSWORD=""
EMAIL_FROM=""
EMAIL_FROM_NAME=""
EMAIL_TO=""
LOG_FILE=""

TYPES_JSON='[]'   # types d'offres au format JSON (calculé dans main)
CURRENT='{}'      # plateformes du média courant (rempli par *_fetch_providers)
WATCH_URL=""      # lien JustWatch du média courant
STATE='{}'       # état courant (chargé depuis STATE_FILE dans main)

DRY_RUN=false
INIT_MODE=false
VERBOSE=false
# Config par défaut : même nom que le script, extension .conf (seerr.sh -> seerr.conf)
CONFIG_FILE="${SEERR_ALERT_CONFIG:-$SCRIPT_DIR/${SCRIPT_NAME%.sh}.conf}"

# --- Journalisation ------------------------------------------------------------
log() {
  local level="$1"; shift
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$level] $*"
  printf '%s\n' "$line" >&2
  if [[ -n "$LOG_FILE" ]]; then printf '%s\n' "$line" >>"$LOG_FILE"; fi
}
info()  { log INFO "$@"; }
warn()  { log WARN "$@"; }
debug() { if [[ "$VERBOSE" == true ]]; then log DEBUG "$@"; fi; }
die()   { log ERROR "$@"; exit 1; }

usage() { sed -n '/^#  Usage/,/^#    -h/p' "$0" | sed 's/^#  \{0,1\}//'; }

# --- Arguments -----------------------------------------------------------------
while getopts ":c:nivh" opt; do
  case "$opt" in
    c) CONFIG_FILE="$OPTARG" ;;
    n) DRY_RUN=true ;;
    i) INIT_MODE=true ;;
    v) VERBOSE=true ;;
    h) usage; exit 0 ;;
    :) die "L'option -$OPTARG attend un argument" ;;
    *) usage; exit 2 ;;
  esac
done

# Chargé au niveau global (et non dans une fonction) pour que "declare -A"
# du fichier de configuration reste global.
[[ -f "$CONFIG_FILE" ]] || die "Fichier de configuration introuvable : $CONFIG_FILE"
# shellcheck source=/dev/null
source "$CONFIG_FILE"

SEERR_URL="${SEERR_URL%/}"
NTFY_URL="${NTFY_URL%/}"
STATE_FILE="${STATE_FILE:-$SCRIPT_DIR/seerr-streaming-alert.state.json}"
JUSTWATCH_COUNTRY="${JUSTWATCH_COUNTRY:-$TMDB_REGION}"
JUSTWATCH_LANGUAGE="${JUSTWATCH_LANGUAGE:-fr}"

# --- Vérifications -------------------------------------------------------------
check_config() {
  local cmd
  for cmd in curl jq base64; do
    command -v "$cmd" >/dev/null 2>&1 || die "Commande requise introuvable : $cmd"
  done
  [[ -n "$SEERR_URL" ]]     || die "SEERR_URL non défini"
  [[ -n "$SEERR_API_KEY" ]] || die "SEERR_API_KEY non défini"
  [[ -n "$TMDB_API_KEY" ]]  || die "TMDB_API_KEY non défini"
  [[ -n "$PROVIDER_TYPES" ]] || die "PROVIDER_TYPES est vide"
  case "$WATCH_SOURCE" in justwatch|tmdb) ;; *) die "WATCH_SOURCE invalide : $WATCH_SOURCE (justwatch | tmdb)" ;; esac
  if [[ "$NTFY_ENABLED" == true ]]; then
    [[ -n "$NTFY_URL" && -n "$NTFY_TOPIC" ]] || die "NTFY_URL et NTFY_TOPIC requis quand NTFY_ENABLED=true"
  fi
  if [[ "$EMAIL_ENABLED" == true ]]; then
    [[ -n "$SMTP_HOST" && -n "$EMAIL_FROM" && -n "$EMAIL_TO" ]] \
      || die "SMTP_HOST, EMAIL_FROM et EMAIL_TO requis quand EMAIL_ENABLED=true"
    case "$SMTP_SECURITY" in ssl|starttls|none) ;; *) die "SMTP_SECURITY invalide : $SMTP_SECURITY" ;; esac
  fi
  if [[ "$NTFY_ENABLED" != true && "$EMAIL_ENABLED" != true && "$INIT_MODE" != true ]]; then
    warn "Aucun canal de notification activé : seul l'état sera mis à jour"
  fi
}

# --- HTTP ----------------------------------------------------------------------
http_get() {
  # http_get URL [options curl...]
  local url="$1"; shift
  curl --silent --show-error --fail --location \
       --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 30 \
       "$@" "$url"
}

tmdb_get() {
  # tmdb_get /chemin [param=valeur...]
  local path="$1"; shift
  local args=(--get --data-urlencode "api_key=$TMDB_API_KEY")
  local p
  for p in "$@"; do args+=(--data-urlencode "$p"); done
  [[ "$TMDB_DELAY" == 0 ]] || sleep "$TMDB_DELAY"
  http_get "https://api.themoviedb.org/3$path" "${args[@]}"
}

# --- Plateformes : TMDB ----------------------------------------------------------
tmdb_fetch_providers() {
  # tmdb_fetch_providers movie|tv tmdbId -> définit CURRENT et WATCH_URL ; 1 si erreur
  local media_type="$1" tmdb_id="$2" providers
  providers="$(tmdb_get "/$media_type/$tmdb_id/watch/providers")" || return 1
  CURRENT="$(jq -c --arg r "$TMDB_REGION" --argjson types "$TYPES_JSON" '
    (.results[$r] // {}) as $d
    | reduce $types[] as $t ({}; .[$t] = [ ($d[$t] // [])[].provider_name ])' <<<"$providers")"
  WATCH_URL=""
}

# --- Plateformes : JustWatch (API GraphQL non officielle) ------------------------
# Celle qu'utilise le site justwatch.com, sans clé API. Deux requêtes :
#   - JW_SEARCH_QUERY : recherche par titre, filtrée par type (MOVIE / SHOW),
#     renvoie l'identifiant JustWatch et l'identifiant TMDB de chaque résultat
#   - JW_OFFERS_QUERY : offres d'un titre (type d'offre, qualité, plateforme)
#     et chemin de sa page JustWatch
JW_API="https://apis.justwatch.com/graphql"
JW_SEARCH_QUERY='query S($f: TitleFilter!, $country: Country!, $language: Language!, $first: Int!) {
  popularTitles(country: $country, filter: $f, first: $first) {
    edges { node { id content(country: $country, language: $language) { externalIds { tmdbId } } } } } }'
JW_OFFERS_QUERY='query N($id: ID!, $country: Country!, $language: Language!) {
  node(id: $id) { ... on MovieOrShow {
    id
    content(country: $country, language: $language) { fullPath }
    offers(country: $country, platform: WEB) { monetizationType presentationType package { clearName } } } } }'

jw_query() {
  # jw_query REQUÊTE VARIABLES_JSON -> réponse JSON ; 1 si erreur
  local payload resp
  payload="$(jq -nc --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}')"
  [[ "$JUSTWATCH_DELAY" == 0 ]] || sleep "$JUSTWATCH_DELAY"
  resp="$(http_get "$JW_API" -H "Content-Type: application/json" -H "Accept: application/json" \
            --data-binary "$payload")" || return 1
  if jq -e '(.errors // []) | length > 0' >/dev/null <<<"$resp"; then
    warn "JustWatch : $(jq -r '.errors[0].message // "erreur inconnue"' <<<"$resp")"
    return 1
  fi
  printf '%s\n' "$resp"
}

jw_find_id() {
  # jw_find_id movie|tv tmdbId -> identifiant JustWatch (vide si introuvable) ; 1 si erreur
  # Recherche par titre (localisé, original, puis langue TMDB) et correspondance
  # exacte sur l'identifiant TMDB connu de JustWatch.
  local media_type="$1" tmdb_id="$2"
  local obj_type lang details q vars resp id tried=$'\n'
  [[ "$media_type" == movie ]] && obj_type=MOVIE || obj_type=SHOW
  for lang in "$JUSTWATCH_LANGUAGE" "${TMDB_LANGUAGE:-en-US}"; do
    details="$(tmdb_get "/$media_type/$tmdb_id" "language=$lang")" || return 1
    while IFS= read -r q; do
      [[ -n "$q" && "$tried" != *$'\n'"$q"$'\n'* ]] || continue
      tried+="$q"$'\n'
      debug "JustWatch : recherche \"$q\" ($obj_type)"
      vars="$(jq -nc --arg q "$q" --arg t "$obj_type" --arg c "$JUSTWATCH_COUNTRY" --arg l "$JUSTWATCH_LANGUAGE" \
        '{f: {searchQuery: $q, objectTypes: [$t]}, country: $c, language: $l, first: 20}')"
      resp="$(jw_query "$JW_SEARCH_QUERY" "$vars")" || return 1
      id="$(jq -r --arg id "$tmdb_id" '
        first(.data.popularTitles.edges[]?.node
              | select((.content.externalIds.tmdbId // "" | tostring) == $id) | .id) // empty' <<<"$resp")"
      if [[ -n "$id" ]]; then printf '%s\n' "$id"; return 0; fi
    done < <(jq -r '(.title // .name // empty), (.original_title // .original_name // empty)' <<<"$details")
  done
  return 0
}

jw_fetch_providers() {
  # jw_fetch_providers clé movie|tv tmdbId -> définit CURRENT et WATCH_URL ; 1 si erreur
  # L'identifiant JustWatch est mis en cache dans l'état (clé "_justwatch").
  # Titre absent de JustWatch : plateformes vides (nouvelle recherche au
  # prochain passage), ce n'est pas une erreur.
  # Plateformes : offres du type voulu (flatrate/rent/buy...), une entrée par
  # plateforme quelle que soit la qualité (SD/HD/4K), DVD/Blu-ray exclus si
  # JUSTWATCH_EXCLUDE_PHYSICAL=true. Le cinéma (CINEMA) n'est jamais retenu.
  local key="$1" media_type="$2" tmdb_id="$3" jw_id vars resp attempt
  for attempt in 1 2; do
    jw_id="$(jq -r --arg k "$key" '._justwatch[$k] // empty' <<<"$STATE")"
    if [[ -z "$jw_id" ]]; then
      jw_id="$(jw_find_id "$media_type" "$tmdb_id")" || return 1
      if [[ -z "$jw_id" ]]; then
        debug "JustWatch : $key introuvable"
        CURRENT="$(jq -nc --argjson types "$TYPES_JSON" 'reduce $types[] as $t ({}; .[$t] = [])')"
        WATCH_URL=""
        return 0
      fi
      debug "JustWatch : $key -> $jw_id"
      STATE="$(jq -c --arg k "$key" --arg v "$jw_id" '._justwatch[$k] = $v' <<<"$STATE")"
    fi

    vars="$(jq -nc --arg id "$jw_id" --arg c "$JUSTWATCH_COUNTRY" --arg l "$JUSTWATCH_LANGUAGE" \
      '{id: $id, country: $c, language: $l}')"
    resp="$(jw_query "$JW_OFFERS_QUERY" "$vars")" || return 1
    if jq -e '.data.node == null' >/dev/null <<<"$resp"; then
      # Identifiant obsolète : on l'oublie et on relance une recherche
      STATE="$(jq -c --arg k "$key" 'del(._justwatch[$k])' <<<"$STATE")"
      continue
    fi

    CURRENT="$(jq -c --argjson types "$TYPES_JSON" --arg physical "$JUSTWATCH_EXCLUDE_PHYSICAL" '
      [ .data.node.offers[]?
        | select($physical != "true" or ((.presentationType // "") | test("DVD|BLURAY") | not)) ] as $o
      | reduce $types[] as $t ({};
          .[$t] = ([ $o[] | select((.monetizationType // "" | ascii_downcase) == $t)
                     | .package.clearName // empty | gsub("^\\s+|\\s+$"; "") ] | unique))' <<<"$resp")"
    WATCH_URL="$(jq -r '.data.node.content.fullPath // "" | if . != "" then "https://www.justwatch.com" + . else "" end' <<<"$resp")"
    return 0
  done
  return 1
}

# --- Étape 1-2 : demandes Seerr -> liste de médias -----------------------------
fetch_seerr_requests() {
  # Émet chaque demande (objet JSON) sur une ligne
  local filter skip total page
  for filter in $SEERR_FILTERS; do
    skip=0
    while :; do
      debug "Seerr : filter=$filter skip=$skip"
      page="$(http_get "$SEERR_URL/api/v1/request" --get \
                --data-urlencode "filter=$filter" \
                --data-urlencode "take=$SEERR_PAGE_SIZE" \
                --data-urlencode "skip=$skip" \
                -H "X-Api-Key: $SEERR_API_KEY" -H "Accept: application/json")" \
        || die "Échec de l'appel Seerr (filter=$filter)"
      jq -c '.results[]?' <<<"$page"
      total="$(jq -r '.pageInfo.results // 0' <<<"$page")"
      skip=$((skip + SEERR_PAGE_SIZE))
      (( skip < total )) || break
    done
  done
}

extract_media_list() {
  # media.status : 1=UNKNOWN 2=PENDING 3=PROCESSING 4=PARTIALLY_AVAILABLE 5=AVAILABLE 6=DELETED
  # Sortie TSV : requestId  tmdbId  mediaType   (dédoublonné par média)
  jq -rs '
    map(select(.media != null and .media.tmdbId != null
               and .media.status != 5 and .media.status != 6))
    | map({ requestId: .id,
            tmdbId:    .media.tmdbId,
            mediaType: (if .media.mediaType == "movie" then "movie" else "tv" end) })
    | unique_by([.mediaType, .tmdbId])
    | .[] | [.requestId, .tmdbId, .mediaType] | @tsv'
}

# --- Notifications ---------------------------------------------------------------
send_ntfy() {
  # send_ntfy titre message affiche url_clic [url_justwatch]
  # Clic -> page Seerr ; bouton "JustWatch" si un lien JustWatch est connu
  local title="$1" message="$2" poster="$3" click="$4" watch_url="${5:-}"
  local payload
  payload="$(jq -nc \
    --arg topic "$NTFY_TOPIC" --arg title "$title" --arg message "$message" \
    --arg attach "$poster" --arg click "$click" --arg watch "$watch_url" \
    --arg priority "$NTFY_PRIORITY" --arg tags "$NTFY_TAGS" '
    { topic: $topic, title: $title, message: $message, click: $click }
    + (if $attach   != "" then { attach: $attach } else {} end)
    + (if $watch    != "" then { actions: [ { action: "view", label: "JustWatch", url: $watch } ] } else {} end)
    + (if $priority != "" then { priority: ($priority | tonumber) } else {} end)
    + (if $tags     != "" then { tags: ($tags | split(",") | map(gsub("^\\s+|\\s+$"; ""))) } else {} end)')"

  local headers=(-H "Content-Type: application/json")
  [[ -z "$NTFY_TOKEN" ]] || headers+=(-H "Authorization: Bearer $NTFY_TOKEN")

  curl --silent --show-error --fail --connect-timeout 10 --max-time 30 \
       -X POST "${headers[@]}" --data-binary "$payload" "$NTFY_URL" >/dev/null
}

encode_header() {
  # Encodage RFC 2047 (accents dans le sujet / le nom)
  printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 | tr -d '\n')"
}

send_email() {
  local subject="$1" html="$2"
  local tmp scheme rcpt from_header
  local rcpt_args=() to_list=()

  for rcpt in ${EMAIL_TO//,/ }; do
    rcpt_args+=(--mail-rcpt "$rcpt"); to_list+=("$rcpt")
  done
  if [[ -n "$EMAIL_FROM_NAME" ]]; then
    from_header="$(encode_header "$EMAIL_FROM_NAME") <$EMAIL_FROM>"
  else
    from_header="$EMAIL_FROM"
  fi

  tmp="$(mktemp)"
  {
    printf 'From: %s\r\n' "$from_header"
    printf 'To: %s\r\n' "$(IFS=,; echo "${to_list[*]}")"
    printf 'Subject: %s\r\n' "$(encode_header "$subject")"
    printf 'Date: %s\r\n' "$(LC_ALL=C date -R)"
    printf 'Message-ID: <%s.%s@%s>\r\n' "$(date +%s)" "$RANDOM$RANDOM" "${EMAIL_FROM#*@}"
    printf 'MIME-Version: 1.0\r\n'
    printf 'Content-Type: text/html; charset=UTF-8\r\n'
    printf 'Content-Transfer-Encoding: base64\r\n'
    printf '\r\n'
    printf '%s' "$html" | base64 | sed 's/$/\r/'
  } >"$tmp"

  case "$SMTP_SECURITY" in
    ssl)      scheme="smtps" ;;
    starttls) scheme="smtp"; rcpt_args+=(--ssl-reqd) ;;
    none)     scheme="smtp" ;;
  esac

  local rc=0
  # Identifiants passés via stdin (-K -) pour ne pas apparaître dans "ps"
  if [[ -n "$SMTP_USER" ]]; then
    local u="$SMTP_USER:$SMTP_PASSWORD"
    u="${u//\\/\\\\}"; u="${u//\"/\\\"}"
    printf 'user = "%s"\n' "$u" | curl --silent --show-error --fail \
      --connect-timeout 10 --max-time 60 -K - \
      --url "$scheme://$SMTP_HOST:$SMTP_PORT" --mail-from "$EMAIL_FROM" \
      "${rcpt_args[@]}" --upload-file "$tmp" || rc=$?
  else
    curl --silent --show-error --fail --connect-timeout 10 --max-time 60 \
      --url "$scheme://$SMTP_HOST:$SMTP_PORT" --mail-from "$EMAIL_FROM" \
      "${rcpt_args[@]}" --upload-file "$tmp" || rc=$?
  fi
  rm -f "$tmp"
  return "$rc"
}

notify() {
  # notify title platforms poster tmdb_url seerr_url [watch_url] -> 0 si au moins un canal a réussi (ou aucun canal)
  local title="$1" platforms="$2" poster="$3" tmdb_url="$4" seerr_url="$5" watch_url="${6:-}"
  local text="Status : AVAILABLE"$'\n'"Platform : $platforms"
  local sent=0 failed=0

  if [[ "$DRY_RUN" == true ]]; then
    info "[simulation] $title -> $platforms | $seerr_url"
    return 0
  fi

  if [[ "$NTFY_ENABLED" == true ]]; then
    if send_ntfy "$title" "$text" "$poster" "$seerr_url" "$watch_url"; then
      sent=$((sent + 1)); debug "ntfy envoyé : $title"
    else
      failed=$((failed + 1)); warn "Échec ntfy : $title"
    fi
  fi

  if [[ "$EMAIL_ENABLED" == true ]]; then
    local html
    html="$(jq -rn --arg t "$title" --arg p "$platforms" --arg img "$poster" --arg url "$tmdb_url" --arg jw "$watch_url" '
      (if $img != "" then
         "<img src=\"\($img | @html)\" alt=\"\($t | @html)\" style=\"max-width:300px;display:block;margin-bottom:12px;\">"
       else "" end)
      + "<p><strong>Status :</strong> AVAILABLE</p>"
      + "<p><strong>Platform :</strong> \($p | @html)</p>"
      + (if $jw != "" then "<p><a href=\"\($jw | @html)\">Voir sur JustWatch</a></p>" else "" end)
      + "<p><a href=\"\($url | @html)\">Voir sur TMDB</a></p>"')"
    if send_email "$title disponible" "$html"; then
      sent=$((sent + 1)); debug "E-mail envoyé : $title"
    else
      failed=$((failed + 1)); warn "Échec e-mail : $title"
    fi
  fi

  (( failed == 0 || sent > 0 ))
}

# --- État ------------------------------------------------------------------------
save_state() {
  local tmp="$STATE_FILE.tmp.$$"
  printf '%s\n' "$STATE" >"$tmp" && mv -f "$tmp" "$STATE_FILE"
}

# --- Programme principal -------------------------------------------------------
main() {
  check_config

  # Verrou : évite deux exécutions simultanées
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_FILE.lock"
    flock -n 9 || die "Une autre exécution est en cours"
  fi

  if [[ -s "$STATE_FILE" ]]; then
    STATE="$(jq -c '.' "$STATE_FILE")" || die "Fichier d'état corrompu : $STATE_FILE"
  else
    STATE='{}'
    [[ "$INIT_MODE" == true ]] \
      || warn "Aucun état existant : toutes les plateformes actuelles seront notifiées (utilisez -i pour initialiser sans notifier)"
  fi

  # Types et libellés au format JSON pour jq
  local labels_json t
  TYPES_JSON="$(jq -nc '$ARGS.positional' --args $PROVIDER_TYPES)"
  local types_json="$TYPES_JSON"
  labels_json='{}'
  for t in $PROVIDER_TYPES; do
    labels_json="$(jq -c --arg k "$t" --arg v "${PROVIDER_LABELS[$t]:-$t}" '.[$k] = $v' <<<"$labels_json")"
  done

  local media_list
  media_list="$(fetch_seerr_requests | extract_media_list)"
  local count=0 notified=0 errors=0
  [[ -z "$media_list" ]] || count="$(grep -c . <<<"$media_list")"
  if [[ "$WATCH_SOURCE" == justwatch ]]; then
    info "$count média(s) à vérifier (JustWatch, pays $JUSTWATCH_COUNTRY)"
  else
    info "$count média(s) à vérifier (TMDB, région $TMDB_REGION)"
  fi

  local request_id tmdb_id media_type key current previous new_providers has_new
  local details title poster platforms tmdb_url seerr_url detail_args
  while IFS=$'\t' read -r -u 3 request_id tmdb_id media_type; do
    [[ -n "$tmdb_id" ]] || continue
    key="$media_type-$tmdb_id"

    # Étape 3 : plateformes (JustWatch ou TMDB)
    if [[ "$WATCH_SOURCE" == justwatch ]]; then
      if ! jw_fetch_providers "$key" "$media_type" "$tmdb_id"; then
        warn "JustWatch en échec pour $key (demande $request_id)"
        errors=$((errors + 1)); continue
      fi
    elif ! tmdb_fetch_providers "$media_type" "$tmdb_id"; then
      warn "TMDB watch/providers en échec pour $key (demande $request_id)"
      errors=$((errors + 1)); continue
    fi
    current="$CURRENT"
    debug "$key : $current"

    # Étape 4 : comparaison avec l'état précédent (seules les plateformes
    # absentes du dernier passage sont notifiées)
    previous="$(jq -c --arg k "$key" '.[$k] // {}' <<<"$STATE")"
    new_providers="$(jq -nc --argjson p "$previous" --argjson c "$current" \
      '$c | with_entries(.value -= ($p[.key] // []))')"
    has_new="$(jq -r 'any(.[]; length > 0)' <<<"$new_providers")"

    if [[ "$has_new" == true && "$INIT_MODE" != true ]]; then
      # Étape 5 : détails TMDB du média (titre, année, affiche) + notification
      detail_args=()
      [[ -z "$TMDB_LANGUAGE" ]] || detail_args+=("language=$TMDB_LANGUAGE")
      if ! details="$(tmdb_get "/$media_type/$tmdb_id" ${detail_args[@]+"${detail_args[@]}"})"; then
        warn "TMDB détails en échec pour $key, nouvel essai au prochain passage"
        errors=$((errors + 1)); continue
      fi
      title="$(jq -r --arg id "$tmdb_id" '
        (.title // .name // ("TMDB " + $id)) as $t
        | ((.release_date // .first_air_date // "")[0:4]) as $y
        | if $y != "" then "\($t) (\($y))" else $t end' <<<"$details")"
      poster="$(jq -r 'if .poster_path then "https://image.tmdb.org/t/p/w500" + .poster_path else "" end' <<<"$details")"
      platforms="$(jq -rn --argjson n "$new_providers" --argjson types "$types_json" --argjson l "$labels_json" '
        [ $types[] as $t | ($n[$t] // [])[] | "\(.) (\($l[$t]))" ] | join(", ")')"
      tmdb_url="https://www.themoviedb.org/$media_type/$tmdb_id"
      seerr_url="$SEERR_URL/$media_type/$tmdb_id"

      info "Nouveauté : $title -> $platforms"
      if ! notify "$title" "$platforms" "$poster" "$tmdb_url" "$seerr_url" "$WATCH_URL"; then
        # État non mis à jour : la notification sera retentée au prochain passage
        errors=$((errors + 1)); continue
      fi
      notified=$((notified + 1))
    fi

    STATE="$(jq -c --arg k "$key" --argjson v "$current" '.[$k] = $v' <<<"$STATE")"
  done 3<<<"$media_list"

  if [[ "$DRY_RUN" == true ]]; then
    info "Simulation : état non enregistré"
  else
    save_state
  fi
  info "Terminé : $notified notification(s), $errors erreur(s)"
  (( errors == 0 ))
}

main "$@"