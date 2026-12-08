#!/bin/bash
set -u
OPTS=/data/options.json
RET_H=$(jq -r .retention_hours $OPTS)
SEG=$(jq -r .segment_seconds $OPTS)
REMOTE=$(jq -r .drive_remote $OPTS)
DPATH=$(jq -r .drive_path $OPTS)
INT=$(jq -r .upload_interval_seconds $OPTS)
RET_MIN=$((RET_H*60))
BASE=/media/cameras
export RCLONE_CONFIG=/config/rclone.conf   # add-on's own config dir (addon_config)

if [ ! -f "$RCLONE_CONFIG" ]; then
  echo "WARN: $RCLONE_CONFIG missing - recording locally only until you add it."
fi

# ---- motion-saved clips (kept permanently, outside the 72h cleanup) ----
# Saved under HA's www folder so the dashboard can link to them (/local/...).
# The folder name contains a random secret so the links cannot be guessed.
[ -f /data/secret ] || tr -d '-' < /proc/sys/kernel/random/uuid > /data/secret
SECRET=$(cat /data/secret)
WEBDIR="cam_saved_$SECRET"
SAVED_ROOT="/homeassistant/www/$WEBDIR"
SAVED_REMOTE="${DPATH}_Saved"
EVENTS=/data/events.json
[ -f "$EVENTS" ] || echo '[]' > "$EVENTS"
API="http://supervisor/core/api"
AUTH="Authorization: Bearer ${SUPERVISOR_TOKEN:-}"
echo "[motion] saved clips -> $SAVED_ROOT (www exists: $([ -d /homeassistant/www ] && echo yes || echo NO)), token: $([ -n "${SUPERVISOR_TOKEN:-}" ] && echo yes || echo NO)"

# One-time cleanup: option "purge_saved" lists camera folders whose saved event clips are deleted
# (local copy + Drive copy, which goes to the Drive trash) and whose entries leave the event list.
for c in $(jq -r '.purge_saved[]?' "$OPTS"); do
  echo "[purge] deleting saved event clips for $c"
  rm -rf "${SAVED_ROOT:?}/$c"
  jq -c --arg c "$c" 'map(select(.cam != $c))' "$EVENTS" > "$EVENTS.tmp" && mv "$EVENTS.tmp" "$EVENTS"
  if [ -f "$RCLONE_CONFIG" ]; then
    rclone purge "$REMOTE:$SAVED_REMOTE/$c" && echo "[purge] Drive copy of $c deleted" || echo "[purge] Drive delete failed or nothing there"
  fi
done

want_kf() {  # $1=camera -> prints 1 if its keyframes switch is on (keyframe-only recording)
  local sw st
  [ -n "${SUPERVISOR_TOKEN:-}" ] || { echo 0; return; }
  sw=$(jq -r --arg c "$1" '[.motion[]? | select(.cameras | index($c)) | .keyframes // empty][0] // empty' "$OPTS")
  [ -n "$sw" ] || { echo 0; return; }
  st=$(curl -s -m 5 -H "$AUTH" "$API/states/$sw" | jq -r '.state // empty' 2>/dev/null)
  [ "$st" = "on" ] && echo 1 || echo 0
}

want_human() {  # $1=stream name -> prints 1 when person detection wants the picture of this *_sub stream
  local base sw en
  case "$1" in *_sub) base=${1%_sub} ;; *) echo 0; return ;; esac
  [ -n "${SUPERVISOR_TOKEN:-}" ] || { echo 0; return; }
  sw=$(jq -r --arg c "$base" '[.human[]? | select(.camera == $c) | .switch][0] // empty' "$OPTS")
  [ -n "$sw" ] || { echo 0; return; }
  [ "$(curl -s -m 5 -H "$AUTH" "$API/states/$sw" | jq -r '.state // empty' 2>/dev/null)" = "on" ] || { echo 0; return; }
  en=$(jq -r --arg c "$base" '[.motion[]? | select(.cameras | index($c)) | .enabled // empty][0] // empty' "$OPTS")
  if [ -n "$en" ] && [ "$(curl -s -m 5 -H "$AUTH" "$API/states/$en" | jq -r '.state // empty' 2>/dev/null)" = "off" ]; then echo 0; return; fi
  echo 1
}

record() {  # $1=name $2=url
  mkdir -p "$BASE/$1"
  local KF HM
  while true; do
    KF=$(want_kf "$1")
    HM=$(want_human "$1")
    FRAMEOUT=()
    if [ "$HM" = 1 ]; then
      # second output of the same ffmpeg: newest 300x300 picture, ~3 per second, for the person detector
      mkdir -p /tmp/frames
      FRAMEOUT=(-map 0:v:0 -an -vf "fps=3,scale=300:300" -c:v ppm -f image2 -update 1 -atomic_writing 1 "/tmp/frames/${1%_sub}.ppm")
      echo "[$1] also feeding the person detector"
    fi
    OUT="$BASE/$1/$1_%Y-%m-%d_%H-%M-%S.mkv"
    IOPT="-use_wallclock_as_timestamps 1 -fflags +genpts"   # rebuild timestamps (cameras send broken ones)
    VOPT="-c copy"                                          # plain copy, no conversion (low CPU)
    # keyframe-only: still a plain copy, but every non-keyframe packet is dropped (~1 fps, ~90% smaller)
    [ "$KF" = 1 ] && { VOPT="-c copy -bsf:v noise=drop=not(key)"; echo "[$1] keyframe-only recording"; }
    echo "[$1] STREAMINFO $(ffprobe -v error -rtsp_transport tcp -show_entries stream=codec_type,codec_name,profile,width,height,avg_frame_rate,pix_fmt,sample_rate,channels -of compact=p=0:nk=0 "$2" 2>&1 | tr '\n' ' ')"
    ffmpeg -hide_banner -loglevel warning -rtsp_transport tcp $IOPT -i "$2" $VOPT -f segment -segment_time "$SEG" -segment_atclocktime 1 -reset_timestamps 1 -strftime 1 "$OUT" "${FRAMEOUT[@]}" &
    FP=$!
    # watchdog: a stalled stream keeps ffmpeg alive without writing anything (this left Etuovi empty for days)
    sleep 60
    while kill -0 $FP 2>/dev/null; do
      if [ -z "$(find "$BASE/$1" -name '*.mkv' -mmin -2 2>/dev/null)" ]; then
        echo "[$1] no new data for 2 min, restarting ffmpeg"; kill $FP 2>/dev/null; sleep 3; kill -9 $FP 2>/dev/null; break
      fi
      if [ "$(want_human "$1")" != "$HM" ]; then
        echo "[$1] person-detection mode changed, restarting ffmpeg"; kill $FP 2>/dev/null; sleep 3; kill -9 $FP 2>/dev/null; break
      fi
      if [ "$(want_kf "$1")" != "$KF" ]; then
        echo "[$1] recording mode changed, restarting ffmpeg"; kill $FP 2>/dev/null; sleep 3; kill -9 $FP 2>/dev/null; break
      fi
      sleep 30
    done
    wait $FP 2>/dev/null
    echo "[$1] ffmpeg exited, retrying in 10s"; sleep 10
  done
}

clip_epoch() {  # $1 = clip path -> epoch of its start (read from the file name)
  local b d; b=$(basename "$1" .mkv); d=${b: -19}
  date -d "${d:0:10} ${d:11:2}:${d:14:2}:${d:17:2}" +%s 2>/dev/null
}

add_event() {  # $1=camera folder, $2=epoch, $3=sensor label
  local t obj
  t=$(date -d "@$2" '+%d.%m. %H:%M:%S')${3:+ ($3)}
  obj=$(jq -cn --arg id "$1_$2" --arg cam "$1" --argjson ep "$2" --arg t "$t" \
    '{id:$id,cam:$cam,ep:$ep,time:$t,status:"pending",url:""}')
  jq -c --argjson e "$obj" '([$e] + .)[0:50]' "$EVENTS" > "$EVENTS.tmp" && mv "$EVENTS.tmp" "$EVENTS"
  echo "[motion] event $1 at $t"
}

set_status() {  # $1=id $2=status $3=url
  jq -c --arg id "$1" --arg s "$2" --arg u "$3" \
    'map(if .id==$id then .status=$s | .url=$u else . end)' "$EVENTS" > "$EVENTS.tmp" && mv "$EVENTS.tmp" "$EVENTS"
}

finish_event() {  # $1=id $2=camera folder $3=epoch of the motion
  local id=$1 cam=$2 ep=$3 now f s i n ci=-1 li=-1 from to off
  local -a F=() S=()
  now=$(date +%s)
  while read -r f; do
    [ -n "$f" ] || continue
    s=$(clip_epoch "$f") || continue
    F+=("$f"); S+=("$s")
  done < <(ls "$BASE/$cam"/*.mkv 2>/dev/null | sort)
  n=${#F[@]}
  for ((i=0;i<n;i++)); do
    [ "${S[i]}" -le "$ep" ] && ci=$i
    [ "${S[i]}" -le $((ep-5)) ] && li=$i
  done
  if [ $ci -lt 0 ] || [ $((ep-S[ci])) -gt $((SEG+120)) ]; then
    [ $((now-ep)) -gt $((3*SEG)) ] && set_status "$id" nofile ""
    return
  fi
  # wait until the clip after the one containing the motion is complete
  [ $now -ge $((S[ci]+2*SEG+20)) ] || [ $((now-ep)) -gt $((3*SEG)) ] || return
  [ $li -ge 0 ] || li=$ci
  from=$ci; [ $ci -gt 0 ] && from=$((ci-1))
  to=$ci;   [ $((ci+1)) -lt $n ] && to=$((ci+1))
  [ $li -lt $from ] && from=$li
  mkdir -p "$SAVED_ROOT/$cam"
  for ((i=from;i<=to;i++)); do cp -n "${F[i]}" "$SAVED_ROOT/$cam/"; done
  off=$((ep-5-S[li])); [ $off -lt 0 ] && off=0
  set_status "$id" saved "/local/$WEBDIR/$cam/$(basename "${F[li]}")#t=$off"
  echo "[motion] saved $((to-from+1)) clips for $cam, link starts at ${off}s"
}

process_events() {
  local id cam ep
  while IFS=$'\t' read -r id cam ep; do
    [ -n "$id" ] && finish_event "$id" "$cam" "$ep"
  done < <(jq -r '.[] | select(.status=="pending") | [.id,.cam,.ep] | @tsv' "$EVENTS")
}

publish_events() {
  [ -n "${SUPERVISOR_TOKEN:-}" ] || return 0
  jq -c '{state:(length|tostring), attributes:{friendly_name:"Camera motion clips", icon:"mdi:motion-sensor", events:.}}' "$EVENTS" \
    | curl -s -m 10 -o /dev/null -X POST -H "$AUTH" -H "Content-Type: application/json" -d @- "$API/states/sensor.camera_motion_clips" \
    || true
}

resolve() {  # $1=entity_id prefix -> motion/human/person type sensors of that device
  curl -s -m 15 -H "$AUTH" "$API/states" | jq -r --arg p "$1" \
    '.[] | .entity_id | select(startswith($p))
     | select(test("motion|human|person|people|alarm|intrusion|detect|pir|body|vehicle|cross";"i"))
     | select(test("storage|failure|tamper|connect|battery|power|signal|disk";"i")|not)' 2>/dev/null
}

poll_motion() {
  local i=0 m pat cams ents ent cf new resp st lc ep now cam last lbl en off
  while read -r m; do
    i=$((i+1))
    pat=$(jq -r .entity <<<"$m")
    cams=$(jq -r '.cameras[]' <<<"$m")
    # optional on/off switch in HA (input_boolean): when "off", events from these cameras are ignored
    off=0
    en=$(jq -r '.enabled // empty' <<<"$m")
    if [ -n "$en" ]; then
      [ "$(curl -s -m 5 -H "$AUTH" "$API/states/$en" | jq -r '.state // empty' 2>/dev/null)" = "off" ] && off=1
    fi
    if [[ "$pat" == *'*' ]]; then
      # "binary_sensor.xxx_*": watch every motion/human sensor that starts with this; list refreshed every minute
      cf="/data/ents_$i"
      if [ -z "$(find "$cf" -mmin -1 2>/dev/null)" ]; then
        new=$(resolve "${pat%\*}")
        if [ -n "$new" ]; then
          [ "$new" != "$(cat "$cf" 2>/dev/null)" ] && echo "[motion] watching ${pat}: $(echo $new)"
          printf '%s\n' "$new" > "$cf"
        else
          touch "$cf"
        fi
      fi
      ents=$(cat "$cf" 2>/dev/null)
    else
      ents=$pat
    fi
    for ent in $ents; do
      resp=$(curl -s -m 5 -H "$AUTH" "$API/states/$ent") || continue
      st=$(jq -r '.state // empty' <<<"$resp" 2>/dev/null)
      lc=$(jq -r '.last_changed // empty' <<<"$resp" 2>/dev/null)
      [ "$st" = "on" ] && [ -n "$lc" ] || continue
      [ "$(cat "/data/seen_$ent" 2>/dev/null)" = "$lc" ] && continue
      echo "$lc" > "/data/seen_$ent"
      [ "$off" = 1 ] && continue                          # switched off in HA
      ep=$(date -d "$lc" +%s) || continue
      now=$(date +%s)
      [ $((now-ep)) -gt $((2*SEG)) ] && continue          # old, from before the add-on started
      lbl=${ent#*.}
      for cam in $cams; do
        last=$(cat "/data/last_$cam" 2>/dev/null || echo 0)
        [ $((ep-last)) -lt 60 ] && continue               # merge bursts / several sensors into one event
        echo "$ep" > "/data/last_$cam"
        add_event "$cam" "$ep" "$lbl"
      done
    done
  done < <(jq -c '.motion[]?' "$OPTS")
}

probe_events() {  # $1=camera name: diagnostic, logs what the camera's local ISAPI event feed sends (15 min)
  local url u pw host base
  url=$(jq -r --arg n "$1" '.cameras[] | select(.name==$n) | .url' "$OPTS")
  u=$(sed -E 's#rtsp://([^:]+):.*#\1#' <<<"$url")
  pw=$(sed -E 's#rtsp://[^:]+:(.*)@[^@]+$#\1#' <<<"$url")
  host=$(sed -E 's#.*@([^:/]+).*#\1#' <<<"$url")
  base="http://$host/ISAPI"
  echo "[probe $1] device: $(curl -s -m 8 --digest -u "$u:$pw" "$base/System/deviceInfo" | grep -oE '<(model|firmwareVersion)>[^<]*' | tr '\n' ' ')"
  echo "[probe $1] supported event triggers: $(curl -s -m 8 --digest -u "$u:$pw" "$base/Event/triggers" | grep -oE '<eventType>[^<]*' | sed 's/<eventType>//' | tr '\n' ' ')"
  echo "[probe $1] listening to $base/Event/notification/alertStream for 15 min"
  curl -sN --digest -u "$u:$pw" -m 900 "$base/Event/notification/alertStream" 2>&1 | grep --line-buffered -oE '<(eventType|eventState|channelID|targetType|dateTime)>[^<]*|curl: .*' | sed -u "s/^/[probe $1] /"
  echo "[probe $1] listening ended"
}

human_cam() {  # $1=camera $2=picture file $3=human switch $4=event-recording switch: person detection -> events
  local line tag cam ep sc last
  /opt/venv/bin/python /detect.py "$1" "$2" "$3" "$4" 2>&1 | while IFS= read -r line; do
    case "$line" in
      TRIGGER\ *)
        read -r tag cam ep sc <<<"$line"
        last=$(cat "/data/last_$cam" 2>/dev/null || echo 0)
        [ $((ep-last)) -lt 60 ] && continue
        echo "$ep" > "/data/last_$cam"
        add_event "$cam" "$ep" "person $sc"
        ;;
      *) echo "$line" ;;
    esac
  done
}

start_human() {  # one detector per camera listed under "human" (camera + its on/off switch)
  local cam sw en
  while IFS=$'\t' read -r cam sw; do
    [ -n "$cam" ] || continue
    en=$(jq -r --arg c "$cam" '[.motion[]? | select(.cameras | index($c)) | .enabled // empty][0] // empty' "$OPTS")
    human_cam "$cam" "/tmp/frames/$cam.ppm" "$sw" "$en" &
  done < <(jq -r '.human[]? | [.camera, .switch] | @tsv' "$OPTS")
}

motion_loop() {
  local n=0
  publish_events
  while true; do
    poll_motion
    n=$((n+1))
    if [ $((n%6)) -eq 0 ]; then process_events; publish_events; fi
    sleep 5
  done
}

for i in $(seq 0 $(( $(jq '.cameras|length' $OPTS) - 1 ))); do
  N=$(jq -r ".cameras[$i].name" $OPTS); U=$(jq -r ".cameras[$i].url" $OPTS)
  record "$N" "$U" &
done
motion_loop &
start_human
for N in $(jq -r '.probe_events[]?' "$OPTS"); do probe_events "$N" & done

# Per-camera quality mode. Each "motion" entry may name a switch (full_quality). When that switch is OFF
# the camera's full-quality (main) clips are "events only": they are not backed up to Drive and are
# kept on the Pi for only BUF_MIN minutes (long enough to be saved when a motion event happens).
# The low-resolution (_sub) clips are always recorded and backed up.
BUF_MIN=90
EXCL=(); BUFDIRS=()
refresh_modes() {
  local m sw st cam
  EXCL=(); BUFDIRS=()
  [ -n "${SUPERVISOR_TOKEN:-}" ] || return 0
  while read -r m; do
    sw=$(jq -r '.full_quality // empty' <<<"$m")
    [ -n "$sw" ] || continue
    st=$(curl -s -m 5 -H "$AUTH" "$API/states/$sw" | jq -r '.state // empty' 2>/dev/null)
    if [ "$st" = "off" ]; then
      for cam in $(jq -r '.cameras[]' <<<"$m"); do
        EXCL+=(--exclude "/$cam/**"); BUFDIRS+=("$cam")
      done
    fi
  done < <(jq -c '.motion[]?' "$OPTS")
  [ ${#BUFDIRS[@]} -gt 0 ] && echo "[quality] events-only (not backed up to Drive): ${BUFDIRS[*]}"
  return 0
}

while true; do
  sleep "$INT"
  refresh_modes
  # local retention
  find "$BASE" -name '*.mkv' -mmin +"$RET_MIN" -delete
  for d in "${BUFDIRS[@]}"; do find "$BASE/$d" -name '*.mkv' -mmin +"$BUF_MIN" -delete; done
  [ -f "$RCLONE_CONFIG" ] || continue
  # skip files still being written (modified in last 2 min)
  rclone copy "$BASE" "$REMOTE:$DPATH" --min-age 2m --max-age "${RET_H}h" --transfers 2 "${EXCL[@]}" \
    || echo "upload failed, will retry"
  rclone delete "$REMOTE:$DPATH" --min-age "${RET_H}h" --drive-use-trash=false || true   # permanent: do not fill Drive trash
  # motion-saved clips: copied to their own Drive folder, never deleted
  if [ -d "$SAVED_ROOT" ]; then
    rclone copy "$SAVED_ROOT" "$REMOTE:$SAVED_REMOTE" --min-age 30s --transfers 2 \
      || echo "saved-clip upload failed, will retry"
  fi
done
