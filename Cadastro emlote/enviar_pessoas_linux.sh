#!/usr/bin/env bash
# enviar_pessoas_linux.sh — Bash puro (sem JS/TS) com fallbacks de rede/autenticação
# - Lê XLSX/CSV/TSV
# - Login /api/User/Login (MD5(Hash+senha+Hash))
# - Detecta cookie de sessão no login (usa Cookie se presente; senão Bearer)
# - POST multipart com PeopleJson (texto) e fallback como arquivo application/json
# - Força HTTP/1.0 + Connection: close + sem Expect:, com fallback para HTTP/1.1
# - Retry com backoff e delay entre linhas
#
# Uso:
#   bash enviar_pessoas_linux.sh <entrada.xlsx|csv|tsv> <falhas.xlsx>
#
# Env úteis:
#   SKIP_PHOTO=1        # não baixa/nem envia foto
#   LOGIN_EACH_ROW=0     # 1 = faz login a cada linha
#   FORCE_HTTP=           # 1.0 ou 1.1
#   FORCE_AUTH=           # bearer|cookie|qtoken|tokenhdr|authhdr|none
#   FORCE_JSON=           # text|file|jsonraw
#   JSON_ONLY=1         # não usa multipart; envia application/json
#   BASE_URL="http://10.255.72.218" DEVICE_PASSWORD="0000"
#   REQUEST_TIMEOUT=60 REJECT_UNAUTHORIZED=0 RETRIES=3 PER_ROW_DELAY_MS=700 DEBUG=0
#
# Dica: valide com 1–2 linhas primeiro.

set -euo pipefail

### ===================== CONFIG =====================
BASE_URL="${BASE_URL:-http://10.255.72.218}"
DEVICE_PASSWORD="${DEVICE_PASSWORD:-0000}"
REJECT_UNAUTHORIZED="${REJECT_UNAUTHORIZED:-0}"   # 0 => -k em HTTPS
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-60}"          # segundos
RETRIES="${RETRIES:-3}"
PER_ROW_DELAY_MS="${PER_ROW_DELAY_MS:-300}"
DEBUG="${DEBUG:-0}"

# Limites aceitos pelo leitor (segundos Unix)
EXP_MIN=946659600     # ~2000-01-01
EXP_MAX=4102415999

# Defaults caso vazio na planilha
DEF_Department=""
DEF_QRCode=""
DEF_CardNum="0"
DEF_AccessType=0
DEF_ExpirationDate="$EXP_MAX"
DEF_OpenTimes=65535
DEF_Timegroup=1
DEF_Job=""
### ==================================================

red()   { printf "\e[31m%s\e[0m" "$*"; }
green() { printf "\e[32m%s\e[0m" "$*"; }
yellow(){ printf "\e[33m%s\e[0m" "$*"; }

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "❌ Comando '$1' não encontrado."; exit 1; }; }
csv_escape() { local s="${1//\"/\"\"}"; printf '"%s"' "$s"; }
upper() { echo -n "$1" | tr '[:lower:]' '[:upper:]'; }
sleep_ms() {
  python3 - <<PY 2>/dev/null || { usleep "$1" 2>/dev/null || sleep $(( ($1+999)/1000 ))s; }
import time; time.sleep(${1}/1000.0)
PY
}
trim_trailing_slash() { echo -n "${1%/}"; }
is_http_url() { [[ "$1" =~ ^https?:// ]]; }

require_cmd curl
require_cmd jq
require_cmd uuidgen
require_cmd md5sum
require_cmd awk

if [[ $# -ne 2 ]]; then
  echo "Uso: bash $0 <entrada.xlsx|csv|tsv> <falhas.xlsx>"
  exit 1
fi
INPUT_FILE="$1"
OUTPUT_XLSX="$2"
[[ -f "$INPUT_FILE" ]] || { echo "❌ Arquivo não encontrado: $INPUT_FILE"; exit 1; }

BASE_URL="$(trim_trailing_slash "$BASE_URL")"

CURL_INSECURE=()
if [[ "$BASE_URL" =~ ^https:// ]] && [[ "${REJECT_UNAUTHORIZED}" == "0" ]]; then
  CURL_INSECURE=(-k)
fi
# Perfis de HTTP
CURL_COMMON_10=(-sS -m "$REQUEST_TIMEOUT" "${CURL_INSECURE[@]}" --http1.0 -H 'Connection: close' -H 'Expect:')
CURL_COMMON_11=(-sS -m "$REQUEST_TIMEOUT" "${CURL_INSECURE[@]}" --http1.1 -H 'Connection: close' -H 'Expect:')

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT
TSV_FILE="$TMPDIR/sheet.tsv"

# ---------- Conversão para TSV ----------
convert_input_to_tsv() {
  case "$INPUT_FILE" in
    *.tsv|*.TSV)
      cp "$INPUT_FILE" "$TSV_FILE"
      return 0
      ;;
    *.csv|*.CSV)
      awk -v FPAT='([^,]*)|(\"([^\"]|\"\")*\")' -v OFS="\t" '
        { for(i=1;i<=NF;i++){ gsub(/^"|"$/, "", $i); gsub(/""/,"\"",$i);} print }' \
        "$INPUT_FILE" > "$TSV_FILE"
      return 0
      ;;
    *.xlsx|*.XLSX)
      if command -v xlsx2csv >/dev/null 2>&1; then
        xlsx2csv -d $'\t' "$INPUT_FILE" "$TSV_FILE"
        return 0
      fi
      if command -v ssconvert >/dev/null 2>&1; then
        local csv="$TMPDIR/sheet.csv"
        ssconvert "$INPUT_FILE" "$csv" >/dev/null 2>&1
        awk -v FPAT='([^,]*)|(\"([^\"]|\"\")*\")' -v OFS="\t" '
          { for(i=1;i<=NF;i++){ gsub(/^"|"$/, "", $i); gsub(/""/,"\"",$i);} print }' "$csv" > "$TSV_FILE"
        return 0
      fi
      if command -v libreoffice >/dev/null 2>&1; then
        local csv="$TMPDIR/sheet.csv"
        libreoffice --headless --convert-to csv --outdir "$TMPDIR" "$INPUT_FILE" >/dev/null 2>&1
        awk -v FPAT='([^,]*)|(\"([^\"]|\"\")*\")' -v OFS="\t" '
          { for(i=1;i<=NF;i++){ gsub(/^"|"$/, "", $i); gsub(/""/,"\"",$i);} print }' "$csv" > "$TSV_FILE"
        return 0
      fi
      echo "❌ Instale um conversor: xlsx2csv (recomendado) ou ssconvert/libreoffice — ou exporte para CSV."
      exit 1
      ;;
    *)
      echo "❌ Extensão não suportada: $(basename "$INPUT_FILE"). Use .xlsx, .csv ou .tsv"
      exit 1
      ;;
  esac
}
convert_input_to_tsv

# ---------- Login (com captura de headers p/ cookie) ----------
LOGIN_HEADERS="$TMPDIR/login.hdr"
login() {
  local Hash password http_code
  Hash="$(uuidgen)"
  password="$(printf '%s' "${Hash}${DEVICE_PASSWORD}${Hash}" | md5sum | awk '{print toupper($1)}')"

  http_code="$(
    curl "${CURL_COMMON_10[@]}" -D "$LOGIN_HEADERS" -o "$TMPDIR/login.json" -w "%{http_code}" \
      -X POST -H "Content-Type: application/json; charset=utf-8" \
      -d "$(jq -nc --arg p "$password" --arg h "$Hash" '{password:$p, Hash:$h}')" \
      "$BASE_URL/api/User/Login"
  )"

  # Se falhar em 1.0, tenta 1.1
  if [[ "$http_code" == "000" || "$http_code" == "0" ]]; then
    http_code="$(
      curl "${CURL_COMMON_11[@]}" -D "$LOGIN_HEADERS" -o "$TMPDIR/login.json" -w "%{http_code}" \
        -X POST -H "Content-Type: application/json; charset=utf-8" \
        -d "$(jq -nc --arg p "$password" --arg h "$Hash" '{password:$p, Hash:$h}')" \
        "$BASE_URL/api/User/Login"
    )"
  fi

  local token
  token="$(jq -r 'select(.result==true) | .content.token // empty' "$TMPDIR/login.json" || true)"
  if [[ "$DEBUG" == "1" ]]; then
    echo "[DEBUG] login http=$http_code body=$(cat "$TMPDIR/login.json")" >&2
    echo "[DEBUG] headers:" >&2; sed -n '1,120p' "$LOGIN_HEADERS" >&2 || true
  fi

  if [[ "$http_code" != "200" || -z "$token" ]]; then
    echo "❌ Falha no login (HTTP $http_code): $(cat "$TMPDIR/login.json")"
    return 1
  fi
  echo -n "$token"
}

echo "🔐 Fazendo login..."
if ! TOKEN="$(login)"; then
  exit 1
fi

# Extrai cookies, se houver
COOKIE_STR="$(awk 'BEGIN{IGNORECASE=1} /^Set-Cookie:/{sub(/\r$/,"",$0); print $0}' "$LOGIN_HEADERS" | sed 's/^Set-Cookie:[[:space:]]*//I' | cut -d';' -f1 | paste -sd'; ' - )"
[[ "$DEBUG" == "1" ]] && echo "[DEBUG] cookies: $COOKIE_STR" >&2

AUTH_MODE="bearer"
if [[ -n "$COOKIE_STR" ]]; then
  AUTH_MODE="cookie"
fi

# ---------- Cabeçalhos e aliases ----------
read -r HEADER < "$TSV_FILE" || { echo "❌ Planilha vazia."; exit 1; }
IFS=$'\t' read -r -a HEAD_ARR <<< "${HEADER%$'\r'}"

norm() { echo -n "$1" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

declare -A IDXMAP
for i in "${!HEAD_ARR[@]}"; do
  key="$(norm "${HEAD_ARR[$i]%$'\r'}")"
  IDXMAP["$key"]=$i
done

get_idx() {
  for k in "$@"; do
    local nk; nk="$(norm "$k")"
    if [[ -n "${IDXMAP[$nk]+x}" ]]; then echo -n "${IDXMAP[$nk]}"; return 0; fi
  done
  echo -n ""
}

# Obrigatórios
IDX_UserID="$(get_idx "UserID" "user id" "id" "matricula" "matrícula")"
IDX_Name="$(get_idx "Name" "nome")"
[[ -n "$IDX_UserID" ]] || { echo "❌ Coluna obrigatória não encontrada: UserID"; exit 1; }
[[ -n "$IDX_Name"   ]] || { echo "❌ Coluna obrigatória não encontrada: Name";   exit 1; }

# Opcionais
IDX_Department="$(get_idx "Department" "departamento" "setor")"
IDX_Photo="$(get_idx "Photo" "foto" "imagem" "photo url" "foto url" "image")"
IDX_QRCode="$(get_idx "QRCode" "qr code" "qr")"
IDX_CardNum="$(get_idx "CardNum" "card num" "cartao" "cartão" "nº cartao" "nº cartão")"
IDX_AccessType="$(get_idx "AccessType" "access type" "tipoacesso" "tipo de acesso")"
IDX_ExpirationDate="$(get_idx "ExpirationDate" "expiration date" "expiracao" "expiração" "validade")"
IDX_OpenTimes="$(get_idx "OpenTimes" "open times" "aberturas" "limite de abertura")"
IDX_Timegroup="$(get_idx "Timegroup" "time group" "grupo de horario" "grupo de horário" "grupo")"
IDX_Job="$(get_idx "Job" "cargo" "funcao" "função" "posição" "posicao")"

# Leitura segura para set -u
read_col() {
  local idx="$1"
  if [[ -n "$idx" && -n "${COLS[$idx]+x}" ]]; then
    echo -n "${COLS[$idx]}"
  else
    echo -n ""
  fi
}

sanitize_int() { local v="$1" fb="$2"; [[ "$v" =~ ^-?[0-9]+$ ]] && echo "$v" || echo "$fb"; }
normalize_access_type() {
  # Accepts numbers or text (pt/en). Clamps to 0..2.
  local v="$1" def="${2:-0}" lc
  lc="$(echo -n "$v" | tr '[:upper:]' '[:lower:]')"
  case "$lc" in
    ""|"null"|"na"|"n/a") echo "$def"; return ;;
    normal|"0") echo 0; return ;;
    blacklist|blacklisted|negado|bloqueado|"1") echo 1; return ;;
    visitor|visitante|"2") echo 2; return ;;
  esac
  if [[ "$v" =~ ^-?[0-9]+$ ]]; then
    local n="$v"
    (( n < 0 )) && n=0
    (( n > 2 )) && n=2
    echo "$n"; return
  fi
  echo "$def"
}
sanitize_exp() {
  local n="$1"; [[ "$n" =~ ^[0-9]+$ ]] || n="$DEF_ExpirationDate"
  (( n < EXP_MIN )) && n="$EXP_MIN"
  (( n > EXP_MAX )) && n="$EXP_MAX"
  echo "$n"
}

# ---------- Falhas ----------
FAIL_CSV="$TMPDIR/falhas.csv"
{
  echo "_line,UserID,Name,Photo,error,httpStatus,errCode,errMessage,raw,sent_at"
} > "$FAIL_CSV"

OK=0; FAIL=0; SENT=0; LINE=0

# ---------- POST (com estratégias) ----------


do_post() {
  local httpver="$1" authmode="$2" jsonmode="$3" json_file="$4" photo_file="$5"
  local http_code curl_rc url="$BASE_URL/api/People/New"
  local -a CARR
  if [[ "$httpver" == "1.0" ]]; then CARR=("${CURL_COMMON_10[@]}"); else CARR=("${CURL_COMMON_11[@]}"); fi

  local AUTH_HDRS=()
  case "$authmode" in
    cookie) [[ -n "$COOKIE_STR" ]] && AUTH_HDRS+=(-H "Cookie: $COOKIE_STR") ;;
    bearer) AUTH_HDRS+=(-H "Authorization: Bearer $TOKEN") ;;
    tokenhdr) AUTH_HDRS+=(-H "token: $TOKEN") ;;
    authhdr) AUTH_HDRS+=(-H "Authorization: $TOKEN") ;;
    qtoken) url="$url?token=$TOKEN" ;;
    none) ;;
  esac

  if [[ "$jsonmode" == "jsonraw" ]]; then
    # envia aplicação/json com o conteúdo do arquivo (People JSON puro)
    http_code="$(curl "${CARR[@]}" -o "$TMPDIR/resp.json" -w "%{http_code}" \
      "${AUTH_HDRS[@]}" -H "Content-Type: application/json; charset=utf-8" -H "Accept: */*" \
      --data-binary @"$json_file" \
      "$url")"; curl_rc=$?
  elif [[ "$jsonmode" == "text" ]]; then
    # multipart, PeopleJson como campo texto
    if [[ -n "$photo_file" ]]; then
      http_code="$(curl "${CARR[@]}" -o "$TMPDIR/resp.json" -w "%{http_code}" \
        "${AUTH_HDRS[@]}" -H "Accept: */*" \
        --form-string "PeopleJson=$(cat "$json_file")" \
        -F "Photo=@${photo_file};type=image/jpeg;filename=$(basename "${photo_file}")" \
        "$url")"; curl_rc=$?
    else
      http_code="$(curl "${CARR[@]}" -o "$TMPDIR/resp.json" -w "%{http_code}" \
        "${AUTH_HDRS[@]}" -H "Accept: */*" \
        --form-string "PeopleJson=$(cat "$json_file")" \
        "$url")"; curl_rc=$?
    fi
  else
    # multipart, PeopleJson como arquivo application/json
    if [[ -n "$photo_file" ]]; then
      http_code="$(curl "${CARR[@]}" -o "$TMPDIR/resp.json" -w "%{http_code}" \
        "${AUTH_HDRS[@]}" -H "Accept: */*" \
        -F "PeopleJson=@${json_file};type=application/json;filename=people.json" \
        -F "Photo=@${photo_file};type=image/jpeg;filename=$(basename "${photo_file}")" \
        "$url")"; curl_rc=$?
    else
      http_code="$(curl "${CARR[@]}" -o "$TMPDIR/resp.json" -w "%{http_code}" \
        "${AUTH_HDRS[@]}" -H "Accept: */*" \
        -F "PeopleJson=@${json_file};type=application/json;filename=people.json" \
        "$url")"; curl_rc=$?
    fi
  fi

  echo -n "$http_code"
  return $curl_rc
}


# ---------- Loop principal ----------
while IFS=$'\t' read -r -a COLS; do
  if [[ "${LOGIN_EACH_ROW:-0}" == "1" ]]; then
    sleep_ms 200
    [[ "$DEBUG" == "1" ]] && echo "[DEBUG] re-login before row" >&2
    if ! TOKEN="$(login)"; then
      echo "❌ Login falhou dentro do loop."; exit 1
    fi
  fi
  LINE=$((LINE+1))
  UserID="$(read_col "$IDX_UserID")"
  Name="$(read_col "$IDX_Name")"
  if [[ -z "${UserID// /}" && -z "${Name// /}" ]]; then
    continue
  fi

  Department="$(read_col "$IDX_Department")"; [[ -z "$Department" ]] && Department="$DEF_Department"
  Photo="$(read_col "$IDX_Photo")"
  QRCode="$(read_col "$IDX_QRCode")"; [[ -z "$QRCode" ]] && QRCode="$DEF_QRCode"
  CardNum="$(read_col "$IDX_CardNum")"; [[ -z "$CardNum" ]] && CardNum="$DEF_CardNum"
  AccessType="$(normalize_access_type "$(read_col "$IDX_AccessType")" "$DEF_AccessType")"
  OpenTimes="$(sanitize_int "$(read_col "$IDX_OpenTimes")" "$DEF_OpenTimes")"
  Timegroup="$(sanitize_int "$(read_col "$IDX_Timegroup")" "$DEF_Timegroup")"
  ExpirationDate="$(sanitize_exp "$(read_col "$IDX_ExpirationDate")")"
  Job="$(read_col "$IDX_Job")"; [[ -z "$Job" ]] && Job="$DEF_Job"

  JSON_BASE="$TMPDIR/people_${LINE}.json"
  jq -nc \
    --arg UserID "$UserID" \
    --arg Name "$Name" \
    --arg Department "$Department" \
    --arg QRCode "$QRCode" \
    --arg CardNum "$CardNum" \
    --arg Job "$Job" \
    --argjson AccessType "$AccessType" \
    --argjson ExpirationDate "$ExpirationDate" \
    --argjson OpenTimes "$OpenTimes" \
    --argjson Timegroup "$Timegroup" '
    {
      UserID:$UserID, Name:$Name, Department:$Department, QRCode:$QRCode, CardNum:$CardNum,
      AccessType:$AccessType, ExpirationDate:$ExpirationDate, OpenTimes:$OpenTimes, Timegroup:$Timegroup, Job:$Job,
      IdentityCard:"", Password:"", Attachment:"", KeepOpen:0, Elevators:"", Holidays:"",
      Fingerprints:[], Palmveins:[], FaceFeature:"", Photo:""
    }' > "$JSON_BASE"

  PHOTO_FILE=""
  if [[ "${SKIP_PHOTO:-0}" == "1" ]]; then
    : # pular download de foto
  elif [[ -n "${Photo// /}" ]] && is_http_url "$Photo"; then
    PHOTO_FILE="$TMPDIR/photo_${LINE}"
    if ! curl "${CURL_COMMON_10[@]}" -L -o "$PHOTO_FILE" "$Photo"; then
      PHOTO_FILE=""
    fi
  fi

  # Estratégias (ordem): http1.0/cookie/text -> file ; depois http1.0/bearer ; depois http1.1 com as mesmas
  declare -a TRY_LIST=()
  JSON_ONLY_MODE="${JSON_ONLY:-0}"
  FORCE_HTTP="${FORCE_HTTP:-}"
  FORCE_AUTH="${FORCE_AUTH:-}"
  FORCE_JSON="${FORCE_JSON:-}"

  if [[ "$AUTH_MODE" == "cookie" ]]; then
    TRY_LIST+=( "1.0 cookie text" "1.0 cookie file" "1.1 cookie text" "1.1 cookie file" "1.0 bearer text" "1.0 bearer file" "1.1 bearer text" "1.1 bearer file" "1.0 tokenhdr text" "1.0 authhdr text" )
  else
    TRY_LIST+=( "1.0 bearer text" "1.0 bearer file" "1.1 bearer text" "1.1 bearer file" "1.0 cookie text" "1.0 cookie file" "1.1 cookie text" "1.1 cookie file" "1.0 tokenhdr text" "1.0 authhdr text" )
  fi

  ATTEMPT=0
  SENT=$((SENT+1))
  SUCCESS=0
  for combo in "${TRY_LIST[@]}"; do
    httpv="${combo%% *}"; rest="${combo#* }"; auth="${rest%% *}"; jsonm="${rest#* }"
    ATTEMPT=$((ATTEMPT+1))
    [[ "$DEBUG" == "1" ]] && echo "[DEBUG] try#$ATTEMPT http=$httpv auth=$auth json=$jsonm" >&2

    set +e
    HTTP="$(do_post "$httpv" "$auth" "$jsonm" "$JSON_BASE" "${PHOTO_FILE:-}")"
    CURL_RC=$?
    set -e

    [[ "$DEBUG" == "1" ]] && echo "[DEBUG] line=$LINE try#$ATTEMPT http=$httpv auth=$auth json=$jsonm rc=$CURL_RC http_code=$HTTP body=$(cat "$TMPDIR/resp.json" 2>/dev/null || true)" >&2

    if [[ $CURL_RC -eq 0 && $HTTP =~ ^2 ]]; then
      RESULT="$(jq -r '.result // empty' "$TMPDIR/resp.json" 2>/dev/null || true)"
      if [[ "$RESULT" == "true" ]]; then
        OK=$((OK+1)); SUCCESS=1; break
      fi
      # resposta HTTP ok mas API falhou -> registra e para
      ERR_CODE="$(jq -r '.errCode // empty' "$TMPDIR/resp.json" 2>/dev/null || true)"
      ERR_MSG="$(jq -r '.error   // "Falha na criação"' "$TMPDIR/resp.json" 2>/dev/null || echo "Falha na criação")"
      RAW="$(cat "$TMPDIR/resp.json" 2>/dev/null || echo "")"
      {
        csv_escape "$LINE"; printf ","
        csv_escape "$UserID"; printf ","
        csv_escape "$Name"; printf ","
        csv_escape "$Photo"; printf ","
        csv_escape ""; printf ","
        csv_escape "$HTTP"; printf ","
        csv_escape "$ERR_CODE"; printf ","
        csv_escape "$ERR_MSG"; printf ","
        csv_escape "$RAW"; printf ","
        csv_escape "$(date '+%Y-%m-%d %H:%M:%S')"; printf "\n"
      } >> "$FAIL_CSV"
      FAIL=$((FAIL+1))
      SUCCESS=0
      break
    else
      # erro de rede; tenta próxima estratégia até esgotar (sem backoff aqui; usamos delay entre linhas)
      continue
    fi
  done

  if [[ $SUCCESS -eq 0 ]]; then
    # última chance: registra erro genérico da última tentativa
    {
      csv_escape "$LINE"; printf ","
      csv_escape "$UserID"; printf ","
      csv_escape "$Name"; printf ","
      csv_escape "$Photo"; printf ","
      csv_escape "erro de rede (todas estratégias falharam)"; printf ","
      csv_escape "$HTTP"; printf ","
      csv_escape ""; printf ","
      csv_escape ""; printf ","
      csv_escape ""; printf ","
      csv_escape "$(date '+%Y-%m-%d %H:%M:%S')"; printf "\n"
    } >> "$FAIL_CSV"
    FAIL=$((FAIL+1))
  fi

  echo -ne "\rEnviados: $SENT | OK: $(green $OK) | Falhas: $(red $FAIL)      "
  sleep_ms "$PER_ROW_DELAY_MS"
done < <(tail -n +2 "$TSV_FILE")

echo
echo "📄 Gerando falhas.xlsx..."

FAIL_XLSX_TMP="$TMPDIR/falhas.xlsx"
CONVERTED=0
if command -v ssconvert >/dev/null 2>&1; then
  ssconvert "$FAIL_CSV" "$FAIL_XLSX_TMP" >/dev/null 2>&1 && CONVERTED=1
elif command -v libreoffice >/dev/null 2>&1; then
  libreoffice --headless --convert-to xlsx --outdir "$TMPDIR" "$FAIL_CSV" >/dev/null 2>&1 && CONVERTED=1
fi

if [[ $CONVERTED -eq 1 ]]; then
  mv -f "$FAIL_XLSX_TMP" "$OUTPUT_XLSX"
  echo "✅ Fim. Sucesso: $OK | Falhas: $FAIL | Planilha de falhas: $OUTPUT_XLSX"
else
  cp -f "$FAIL_CSV" "$OUTPUT_XLSX"
  echo "⚠️ Não consegui gerar .xlsx (ssconvert/libreoffice ausentes). Salvei CSV em: $OUTPUT_XLSX"
fi
