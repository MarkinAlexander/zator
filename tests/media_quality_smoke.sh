#!/usr/bin/env bash

# Тест выбора качества видеопотока для медиапроверок (lib/youtube_media.sh):
# селекторы jq/jsonfilter (low/mid/high, mid = прежнее поведение), диалог
# z2r_media_ask_quality (контракт stdout), проводка качества в точках опроса.
# Работает во временной директории в /tmp, без сети. jq/jsonfilter —
# опционально: нет парсера — соответствующие блоки пропускаются (CI Linux
# гоняет jq; jsonfilter живёт на роутерах — полный прогон на OpenWRT-ВМ).

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

fail() { echo "FAIL: $*" >&2; exit 1; }

TMP_DIR="$(mktemp -d /tmp/zator-media-quality.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

# --- 0. Синтаксис -------------------------------------------------------------

bash -n "$REPO_DIR/lib/youtube_media.sh" || fail "bash -n youtube_media.sh"
for f in lib/strategies.sh lib/netcheck.sh lib/quic_media.sh lib/supersweep.sh; do
  bash -n "$REPO_DIR/$f" || fail "bash -n $f"
done

# --- 1. Статическая проводка ---------------------------------------------------

YM="$(tr -d '\r' < "$REPO_DIR/lib/youtube_media.sh")"
ST="$(tr -d '\r' < "$REPO_DIR/lib/strategies.sh")"
NC="$(tr -d '\r' < "$REPO_DIR/lib/netcheck.sh")"
QM="$(tr -d '\r' < "$REPO_DIR/lib/quic_media.sh")"
SS="$(tr -d '\r' < "$REPO_DIR/lib/supersweep.sh")"

grep -q '^z2r_media_ask_quality()' <<<"$YM" || fail "нет диалога z2r_media_ask_quality"
n="$( { grep -c 'z2r_media_ask_quality' <<<"$ST"; grep -c 'z2r_media_ask_quality' <<<"$NC";
       grep -c 'z2r_media_ask_quality' <<<"$QM"; grep -c 'z2r_media_ask_quality' <<<"$SS"; } | awk '{s+=$1} END{print s}')"
[ "$n" -ge 6 ] || fail "ask_quality подключён в $n точках (нужно 6: профиль 2/5, автопрогон, меню 01, QUIC-ран, супер-свип)"

grep -q 'chooseq("video"; $q)' <<<"$YM" || fail "jq-селектор не использует chooseq"
grep -q '\$q == "low"' <<<"$YM" || fail "jq-селектор без ветки low"
grep -q '\$q == "high"' <<<"$YM" || fail "jq-селектор без ветки high"
# mid = прежняя логика: фильтр >=8МБ для видео на месте
grep -qF 'if $kind=="video" then 8388608 else 1048576 end' <<<"$YM" \
  || fail "jq-селектор потерял прежний порог 8МБ (mid)"
grep -q 'quality" = high' <<<"$YM" || fail "jsonfilter-селектор без ветки high"
grep -q 'quality" = low' <<<"$YM" || fail "jsonfilter-селектор без ветки low"
grep -q 'video_quality' <<<"$YM" || fail "meta.json не несёт video_quality"
grep -q 'Видеопоток для проверок' <<<"$YM" || fail "prepare не печатает выбранное качество"

# --- 2. Диалог: контракт stdout ----------------------------------------------

source "$REPO_DIR/lib/ui.sh" >/dev/null 2>&1 || true
source "$REPO_DIR/lib/youtube_media.sh" >/dev/null 2>&1

out="$(printf '3\n' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ "$out" = "high" ] || fail "ask_quality: 3 должно давать high (получено: $out)"
out="$(printf '1\n' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ "$out" = "low" ] || fail "ask_quality: 1 должно давать low"
out="$(printf '\n' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ "$out" = "mid" ] || fail "ask_quality: Enter должно давать mid"
out="$(printf '0\n' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ -z "$out" ] || fail "ask_quality: 0 должно давать пусто (отмена)"
out="$(printf 'хлам\n2\n' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ "$out" = "mid" ] || fail "ask_quality: мусор должен переспросить (2 -> mid)"
out="$(printf '' | z2r_media_ask_quality 2>/dev/null)" || out=""
[ -z "$out" ] || fail "ask_quality: EOF должен давать пусто"

# --- 3. Фикстура плеера: три качества видео + аудио ---------------------------

FIX="$TMP_DIR/player.json"
cat > "$FIX" <<'JSON'
{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"M7lc1UVf-VE"},
 "streamingData":{"adaptiveFormats":[
  {"url":"https://rr1---sn-qa.example.googlevideo.com/videoplayback?expire=4102444800&clen=1048576&itag=160","itag":160,"mimeType":"video/mp4; codecs=avc1","contentLength":"1048576","bitrate":120000},
  {"url":"https://rr1---sn-qb.example.googlevideo.com/videoplayback?expire=4102444800&clen=16777216&itag=137","itag":137,"mimeType":"video/mp4; codecs=avc1","contentLength":"16777216","bitrate":2200000},
  {"url":"https://rr1---sn-qc.example.googlevideo.com/videoplayback?expire=4102444800&clen=41943040&itag=315","itag":315,"mimeType":"video/webm; codecs=vp9","contentLength":"41943040","bitrate":18000000},
  {"url":"https://rr1---sn-qd.example.googlevideo.com/videoplayback?expire=4102444800&clen=2097152&itag=140","itag":140,"mimeType":"audio/mp4; codecs=mp4a","contentLength":"2097152","bitrate":129000}
 ]}}
JSON

sel_field() { # $1=файл вывода, $2=номер строки
  sed -n "$2p" "$1"
}

# --- 4. jq-селектор (если jq есть) ---------------------------------------------

if command -v jq >/dev/null 2>&1; then
  for q in low:160 mid:137 high:315; do
    quality="${q%%:*}"; want="${q##*:}"
    _z2r_media_select_jq "$FIX" "$quality" > "$TMP_DIR/sel.$quality" 2>/dev/null \
      || fail "jq-селектор упал на $quality"
    itag="$(sel_field "$TMP_DIR/sel.$quality" 9)"
    [ "$itag" = "$want" ] || fail "jq $quality: itag=$itag, ожидался $want"
    atag="$(sel_field "$TMP_DIR/sel.$quality" 5)"
    [ "$atag" = "140" ] || fail "jq $quality: audio itag=$atag, ожидался 140 (audio не трогаем)"
  done
  # битрейт — 13-е поле
  br="$(sel_field "$TMP_DIR/sel.high" 12)"
  [ "$br" = "18000000" ] || fail "jq: битрейт видео не в выводе ($br)"
else
  echo "skip: jq недоступен — прогон jq-веток оставлен CI/роутеру"
fi

# --- 5. jsonfilter-селектор (если есть — на роутерах) ---------------------------

if command -v jsonfilter >/dev/null 2>&1; then
  mkdir -p "$TMP_DIR/jf.dir"
  for q in low:160 mid:137 high:315; do
    quality="${q%%:*}"; want="${q##*:}"
    _z2r_media_select_jsonfilter "$FIX" "$TMP_DIR/jf.dir" "$quality" > "$TMP_DIR/jsel.$quality" 2>/dev/null \
      || fail "jsonfilter-селектор упал на $quality"
    itag="$(sel_field "$TMP_DIR/jsel.$quality" 9)"
    [ "$itag" = "$want" ] || fail "jsonfilter $quality: itag=$itag, ожидался $want"
    atag="$(sel_field "$TMP_DIR/jsel.$quality" 5)"
    [ "$atag" = "140" ] || fail "jsonfilter $quality: audio itag=$atag, ожидался 140"
  done
else
  echo "skip: jsonfilter недоступен — прогон веток оставлен OpenWRT-ВМ"
fi

echo "media quality smoke ok"
