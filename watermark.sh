#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./watermark.sh <positive-job-count> [sw|hw]
       ./watermark.sh --speeds [job-log ...]
       ./watermark.sh clean
       ./watermark.sh --help

Examples
  ./watermark.sh 1
      Watermark one video from source/ using watermark.png and software encoding.
  ./watermark.sh 3 sw
      Run three software encodes of the same video in parallel. Find the videos
      and per-job logs in output/concurrency-3-sw/.
  ./watermark.sh 1 hw
      Run one hardware encode using VideoToolbox on macOS or VA-API on Linux.
  ./watermark.sh --speeds
      Print the last recorded speed from every saved job log.
  ./watermark.sh --speeds output/concurrency-3-sw/encode-job2.log
      Print the last recorded speed for job 2 of the three-job software run.
  ./watermark.sh clean
      Delete all files and job folders under output/ except its .gitkeep file.

After encoding, speeds= lists each job's final speed as a multiple of real time.
The memory= line lists each job's peak resident memory in MiB, in the same order.
EOF
}

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
  usage
  exit 0
fi

if [[ ${1-} == clean ]]; then
  if (( $# != 1 )); then
    usage >&2
    exit 2
  fi
  CDPATH= cd -- "$(dirname -- "$0")"
  if [[ -L output ]]; then
    echo "Cannot clean output/ because it is a symbolic link." >&2
    exit 1
  fi
  if [[ -d output ]]; then
    find output -mindepth 1 ! -path 'output/.gitkeep' -delete
  fi
  exit 0
fi

last_speed() {
  LC_ALL=C awk -F= '
    $1 == "speed" {
      speed = $2
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", speed)
    }
    END { print length(speed) ? speed : "N/A" }
  ' "$1"
}

print_values() {
  local label=$1
  shift
  local IFS=-
  printf '%s=%s\n' "$label" "$*"
}

speeds=()
if [[ ${1-} == --speeds ]]; then
  shift
  logs=("$@")
  if (( $# == 0 )); then
    shopt -s nullglob
    matches=(output/concurrency-*/encode-*job*.log)
    if (( ${#matches[@]} == 0 )); then
      echo "No job logs found under output/." >&2
      exit 1
    fi
    while IFS= read -r log; do
      logs+=("$log")
    done < <(printf '%s\n' "${matches[@]}" | LC_ALL=C sort -V)
  fi
  for log in "${logs[@]}"; do
    speeds+=("$(last_speed "$log")")
  done
  print_values speeds "${speeds[@]%x}"
  exit 0
fi

concurrency=${1-}
mode=${2-sw}
if [[ $# -gt 2 || ! $concurrency =~ ^[1-9][0-9]*$ || ! $mode =~ ^(sw|hw)$ ]]; then
  usage >&2
  exit 2
fi

source_video_bitrate() {
  local video_file=$1 rate
  rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=bit_rate \
    -of default=noprint_wrappers=1:nokey=1 "$video_file") || return 1
  if [[ $rate =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' "$rate"
    return
  fi

  # Some containers omit the video bitrate. Measure only video packets.
  ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,duration_time,size \
    -of csv=p=0 "$video_file" | LC_ALL=C awk -F, '
      $3 ~ /^[0-9]+$/ {
        bytes += $3
        duration = $2 + 0
        summed_duration += duration
        if ($1 != "N/A") {
          pts = $1 + 0
          if (!timed || pts < first) first = pts
          if (!timed || pts + duration > last) last = pts + duration
          timed++
        }
      }
      END {
        seconds = last > first ? last - first : summed_duration
        if (bytes <= 0 || seconds <= 0) exit 1
        printf "%.0f\n", bytes * 8 / seconds
      }'
}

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

ffmpeg_args=(-y -nostdin -loglevel error -stats)
filter='[0:v][1:v]overlay=x=W-w-20:y=H-h-20'
encoder=(-c:v libx264 -crf 18)
if [[ $mode == hw ]]; then
  case "$(uname -s)" in
    Darwin)
      if ! bitrate=$(source_video_bitrate "$video"); then
        echo "Could not determine the video bitrate of $video." >&2
        exit 1
      fi
      echo "Target video bitrate: $bitrate bit/s"
      filter+=',format=nv12'
      encoder=(-c:v h264_videotoolbox -allow_sw 0 -b:v "$bitrate")
      ;;
    Linux)
      ffmpeg_args+=(-init_hw_device vaapi=radeon:/dev/dri/renderD128 -filter_hw_device radeon)
      filter+=',format=nv12,hwupload'
      encoder=(-c:v h264_vaapi -rc_mode CQP -global_quality 18)
      ;;
    *)
      echo "Hardware encoding is supported on macOS and Linux." >&2
      exit 2
      ;;
  esac
fi

output_dir="output/concurrency-${concurrency}-${mode}"
mkdir -p "$output_dir"
results="$output_dir/results.log"
: > "$results"

ffmpeg_command=(ffmpeg)
if command -v python3 >/dev/null; then
  ffmpeg_command=(python3 "$(dirname -- "$0")/measure_ffmpeg.py")
else
  echo "Peak memory reporting requires python3. Each memory value will be N/A." >&2
fi
memory_values=()

for ((i=1; i<=concurrency; i++)); do
  output="$output_dir/watermarked-job${i}.mp4"
  log="$output_dir/encode-job${i}.log"
  memory_logs[i]="$output_dir/memory-job${i}.log"
  : > "$log"
  job_args=(
    "${ffmpeg_args[@]}" -progress "$log"
    -i "$video" -i "$watermark"
    -filter_complex "$filter" "${encoder[@]}" -c:a copy "$output"
  )
  printf -v command_line ' %q' "${job_args[@]}"
  printf 'Starting %s (progress in %s)\nffmpeg%s\n' "$output" "$log" "$command_line"

  "${ffmpeg_command[@]}" "${job_args[@]}" > "${memory_logs[i]}" &
  pids[i]=$!
  outputs[i]=$output
  logs[i]=$log
done

status=0
for ((i=1; i<=concurrency; i++)); do
  code=0
  wait "${pids[i]}" || code=$?
  if ((code != 0)); then
    status=1
  fi
  speed=$(last_speed "${logs[i]}") || speed=N/A
  IFS= read -r memory < "${memory_logs[i]}" || memory=N/A
  speeds+=("$speed")
  memory_values+=("$memory")
  echo "file=${outputs[i]} exit_code=$code speed=$speed peak_rss_mib=$memory" >> "$results"
done
{
  print_values speeds "${speeds[@]%x}"
  print_values memory "${memory_values[@]}"
} | tee -a "$results"
exit "$status"
