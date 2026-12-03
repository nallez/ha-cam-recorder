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

record() {  # $1=name $2=url
  mkdir -p "$BASE/$1"
  while true; do
    CODEC=$(ffprobe -v error -rtsp_transport tcp -select_streams v:0       -show_entries stream=codec_name -of csv=p=0 "$2" 2>/dev/null | head -n1)
    OUT="$BASE/$1/$1_%Y-%m-%d_%H-%M-%S.mkv"
    case "$1" in
      *_sub|Etuovi*) VOPT="-c copy" ;;                 # sub streams and Etuovi (plays as-is): copy
      *) if [ "$CODEC" = "hevc" ]; then                # H.265 full-quality: convert to H.264
           VOPT="-vf scale=1280:-2 -c:v libx264 -preset ultrafast -crf 27 -pix_fmt yuv420p -c:a aac"
           echo "[$1] H.265 detected - converting to H.264"
         else VOPT="-c copy"; fi ;;
    esac
    ffmpeg -hide_banner -loglevel warning -rtsp_transport tcp -i "$2"       $VOPT -f segment -segment_time "$SEG" -segment_atclocktime 1       -reset_timestamps 1 -strftime 1 "$OUT"
    echo "[$1] ffmpeg exited, retrying in 10s"; sleep 10
  done
}

for i in $(seq 0 $(( $(jq '.cameras|length' $OPTS) - 1 ))); do
  N=$(jq -r ".cameras[$i].name" $OPTS); U=$(jq -r ".cameras[$i].url" $OPTS)
  record "$N" "$U" &
done

while true; do
  sleep "$INT"
  # local retention
  find "$BASE" -name '*.mkv' -mmin +"$RET_MIN" -delete
  [ -f "$RCLONE_CONFIG" ] || continue
  # skip files still being written (modified in last 2 min)
  rclone copy "$BASE" "$REMOTE:$DPATH" --min-age 2m --max-age "${RET_H}h" --transfers 2 \
    || echo "upload failed, will retry"
  rclone delete "$REMOTE:$DPATH" --min-age "${RET_H}h" || true
done
