#!/usr/bin/env bash
set -eu

concurrency=${1-3}
mode=${2-sw}
if [[ $# -gt 2 || ! $concurrency =~ ^[1-9][0-9]*$ || ! $mode =~ ^(sw|hw)$ ]]; then
  echo "Usage: ./watermark.sh [positive-job-count [sw|hw]]" >&2
  exit 2
fi

ffmpeg_args=(-n -nostdin -loglevel error -stats)
filter='[0:v][1:v]overlay=x=W-w-20:y=H-h-20'
encoder=(-c:v libx264 -crf 18)
if [[ $mode == hw ]]; then
  ffmpeg_args+=(-init_hw_device vaapi=radeon:/dev/dri/renderD128 -filter_hw_device radeon)
  filter+=',format=nv12,hwupload'
  encoder=(-c:v h264_vaapi -rc_mode CQP -global_quality 18)
fi

video=
for candidate in source/*; do
  if [[ -f $candidate ]]; then
    video=$candidate
    break
  fi
done
if [[ -z $video ]]; then
  echo "Place an input video in source/ before running this script." >&2
  exit 1
fi
echo "Using source file: $video"
watermark=watermark.png

output_dir="output/concurrency-${concurrency}-${mode}"
mkdir -p "$output_dir"
results="$output_dir/results-c${concurrency}.log"
: > "$results"

for ((i=1; i<=concurrency; i++)); do
  tag="c${concurrency}-job${i}"
  output="$output_dir/watermarked-${tag}.mp4"
  log="$output_dir/encode-${tag}.log"
  echo "Starting $output (progress in $log)"

  ffmpeg "${ffmpeg_args[@]}" -progress "$log" \
    -i "$video" -i "$watermark" \
    -filter_complex "$filter" "${encoder[@]}" -c:a copy "$output" &
  pids[i]=$!
  outputs[i]=$output
done

status=0
for ((i=1; i<=concurrency; i++)); do
  code=0
  wait "${pids[i]}" || code=$?
  if ((code != 0)); then
    status=1
  fi
  result="file=${outputs[i]} exit_code=$code"
  echo "$result"
  echo "$result" >> "$results"
done
exit "$status"
