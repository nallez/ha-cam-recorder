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

# One-time cleanup (2026-12-03): delete clips recorded before the timestamp fix (before 21:53)
MARK="$BASE/.cleaned_20261203"
if [ ! -f "$MARK" ] && [ -d "$BASE" ]; then
  find "$BASE" -name '*.mkv' | while read -r f; do
    stamp=$(basename "$f" .mkv | awk -F_ '{print $(NF-1)"_"$NF}')
    if [[ "$stamp" < "2026-12-03_21-53-00" ]]; then rm -f "$f"; fi
  done
  for d in cam1 cam1_pt cam1_sub cam1_pt_sub cam2 cam2_sub; do rmdir "$BASE/$d" 2>/dev/null; done
  touch "$MARK"; echo "one-time cleanup of old clips done"
fi

record() {  # $1=name $2=url
  mkdir -p "$BASE/$1"
  while true; do
    OUT="$BASE/$1/$1_%Y-%m-%d_%H-%M-%S.mkv"
    IOPT="-use_wallclock_as_timestamps 1 -fflags +genpts"   # rebuild timestamps (cameras send broken ones)
    VOPT="-c copy"                                          # plain copy, no conversion (low CPU)
    echo "[$1] STREAMINFO $(ffprobe -v error -rtsp_transport tcp -show_entries stream=codec_type,codec_name,profile,width,height,avg_frame_rate,pix_fmt,sample_rate,channels -of compact=p=0:nk=0 "$2" 2>&1 | tr '
' ' ')"
    ffmpeg -hide_banner -loglevel warning -rtsp_transport tcp $IOPT -i "$2"       $VOPT -f segment -segment_time "$SEG" -segment_atclocktime 1       -reset_timestamps 1 -strftime 1 "$OUT"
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
