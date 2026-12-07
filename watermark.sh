#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./watermark.sh <positive-job-count> [sw|hw|hwo]
       ./watermark.sh setup
       ./watermark.sh test [mode ...]
       ./watermark.sh fast
       ./watermark.sh clean
       ./watermark.sh --help

Examples
  ./watermark.sh setup
      Download the sample video to source/output.mp4. Reuse it on later runs.
  ./watermark.sh 1
      Watermark one video from source/ using watermark.png and software encoding.
  ./watermark.sh 3 sw
      Run three software encodes of the same video in parallel. Find the videos
      and per-job logs in output/concurrency-3-sw/.
  ./watermark.sh 1 hw
      Run one hardware encode using VideoToolbox on macOS or VA-API on Linux.
  ./watermark.sh 1 hwo
      Blend and encode on the GPU. macOS uses Vulkan and VideoToolbox.
      Linux uses VA-API or CUDA with NVENC. The report names the selected filter.
  ./watermark.sh test
      Run software encoding at 1, 2, and 3 concurrent jobs, then repeat with hardware.
      Print each table as its run finishes and all six together at the end.
  ./watermark.sh fast
      Compare sw, hw, and hwo at 1, 2, and 3 concurrent jobs on the first minute.
      Print all nine reports and remove the temporary clip, encodes, and logs.
  ./watermark.sh clean
      Delete all files and job folders under output/ except its .gitkeep file.

The final table identifies the CPU for sw or the GPU for hardware modes.
Each job has a column with its final speed (multiple of real time) and peak
resident memory (MiB). The table is also saved in results.log.
EOF
}

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
  usage
  exit 0
fi

if [[ ${1-} == setup ]]; then
  if (( $# != 1 )); then
    usage >&2
    exit 2
  fi
  CDPATH= cd -- "$(dirname -- "$0")"
  url='https://dev.cdn.thesumm.it/assets/video/3c2bf9dc-85d3-566a-9016-e297c5747154/mp4/output.mp4'
  destination=source/output.mp4
  if [[ -f $destination && -s $destination ]]; then
    printf 'Already downloaded: %s\n' "$destination"
    exit 0
  fi
  if [[ -d $destination ]]; then
    printf 'Expected a video file at %s, found a directory.\n' "$destination" >&2
    exit 1
  fi
  mkdir -p source
  download=$(mktemp source/.download.XXXXXXXX)
  trap 'rm -f -- "$download"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  curl -L --fail --retry 2 --output "$download" "$url"
  if [[ ! -s $download ]]; then
    echo "The downloaded video is empty." >&2
    exit 1
  fi
  mv -f -- "$download" "$destination"
  printf 'Downloaded %s\n' "$destination"
  exit 0
fi

first_source_video() {
  local candidate
  for candidate in source/*; do
    if [[ -f $candidate ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  echo "Place an input video in source/ before running this script." >&2
  return 1
}

valid_modes='^(sw|hw|hwo)$'
if [[ ${1-} == fast ]]; then
  if (( $# != 1 )); then
    usage >&2
    exit 2
  fi
  video=$(first_source_video)

  script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
  fast_dir=$(mktemp -d "$PWD/source/.watermark-fast.XXXXXXXX")
  trap 'rm -rf -- "$fast_dir"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mkdir "$fast_dir/source"
  ln -s "$PWD/watermark.png" "$fast_dir/watermark.png"
  printf 'Cutting the first minute of %s for the test runs.\n' "$video" >&2
  ffmpeg -nostdin -v error -i "$video" -t 60 -map 0:v:0 -map '0:a?' -c copy "$fast_dir/source/clip.mkv"
  cd -- "$fast_dir"
  "$BASH" "$script_dir/${0##*/}" test sw hw hwo
  exit 0
fi

if [[ ${1-} == test ]]; then
  trap 'exit 130' INT
  reports=()
  modes=(sw hw)
  if (( $# > 1 )); then modes=("${@:2}"); fi
  for mode in "${modes[@]}"; do
    if [[ ! $mode =~ $valid_modes ]]; then
      usage >&2
      exit 2
    fi
  done
  status=0
  for mode in "${modes[@]}"; do
    for count in 1 2 3; do
      title="$mode encoding, concurrency $count"
      printf 'Running %s\n' "$title" >&2
      if table=$(WATERMARK_TEST_RUN=1 "$BASH" "$0" "$count" "$mode"); then
        report="$title"$'\n'"$table"
      else
        code=$?
        report="$title (failed, exit $code)"$'\n'"${table:-No table produced.}"
        status=1
      fi
      reports+=("$report")
      printf '\n%s\n' "$report"
    done
  done
  printf '\nAll test results\n'
  printf '\n%s\n' "${reports[@]}"
  exit "$status"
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

device_model() {
  local model device_dir slot
  case "$platform/${overlay_filter:-$mode}" in
    Darwin/sw)
      sysctl -n machdep.cpu.brand_string && return
      LC_ALL=C system_profiler -detailLevel mini SPHardwareDataType |
        sed -nE 's/^[[:space:]]*(Chip|Processor Name): (.*)/\2/p'
      ;;
    Darwin/overlay_vulkan)
      printf '%s\n' "$vulkan_model"
      ;;
    Darwin/hw)
      LC_ALL=C system_profiler -detailLevel mini SPDisplaysDataType |
        awk -F ': ' '/^[[:space:]]*Chipset Model:/ { models = models (count++ ? ", " : "") $2 }
          END { print models (count > 1 ? " (detected)" : "") }'
      ;;
    Linux/sw)
      if model=$(LC_ALL=C lscpu | sed -nE 's/^Model name:[[:space:]]*(.+)/\1/p') && [[ -n $model ]]; then
        printf '%s\n' "$model"
        return
      fi
      awk -F ':[[:space:]]*' '/^model name[[:space:]]*:/ && !seen++ { print $2 }' /proc/cpuinfo
      ;;
    Linux/hw|Linux/overlay_vaapi)
      device_dir="/sys/class/drm/${vaapi_device##*/}/device"
      if [[ -r $device_dir/product_name ]] && IFS= read -r model < "$device_dir/product_name" && [[ -n $model ]]; then
        printf '%s\n' "$model"
        return
      fi
      slot=$(sed -n 's/^PCI_SLOT_NAME=//p' "$device_dir/uevent")
      if [[ -n $slot ]] &&
        model=$(LC_ALL=C lspci -vmm -s "$slot" | awk -F '\t' '$1 == "Device:" { print $2 }') &&
        [[ -n $model ]]; then
        printf '%s\n' "$model"
        return
      fi
      udevadm info -q property -p "$device_dir" | sed -n 's/^ID_MODEL_FROM_DATABASE=//p'
      ;;
    Linux/overlay_cuda)
      model=$(nvidia-smi --query-gpu=name --format=csv,noheader) || model=
      if [[ -n $model && $model != *$'\n'* ]]; then
        printf '%s\n' "$model"
      else
        printf 'NVIDIA CUDA device 0\n'
      fi
      ;;
  esac
}

print_job_table() {
  local device=$1 memory_label='memory (MiB)'
  local headers=()
  local label_width=${#device} format divider width header i
  if (( ${#memory_label} > label_width )); then label_width=${#memory_label}; fi
  format="| %-${label_width}s"
  for ((i=0; i<${#speeds[@]}; i++)); do
    header="Job $((i+1))"
    headers+=("$header")
    width=${#header}
    if (( ${#speeds[i]} > width )); then width=${#speeds[i]}; fi
    if (( ${#memory_values[i]} > width )); then width=${#memory_values[i]}; fi
    format+=" | %${width}s"
  done
  format+=' |'
  # Format empty cells so every divider meets its column boundary.
  printf -v divider "$format" ''
  divider=${divider//|/+}
  divider=${divider// /-}
  printf '%s\n' "$divider"
  printf "$format\n$divider\n" "$device" "${headers[@]}" \
    Speed "${speeds[@]}" "$memory_label" "${memory_values[@]}"
}

concurrency=${1-}
mode=${2-sw}
if [[ $# -gt 2 || ! $concurrency =~ ^[1-9][0-9]*$ || ! $mode =~ $valid_modes ]]; then
  usage >&2
  exit 2
fi

# Keep the table on the original stdout while test runs stream progress to stderr.
exec 3>&1
if [[ ${WATERMARK_TEST_RUN:-} == 1 ]]; then
  exec >&2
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

probe_hwo_pipeline() {
  ffmpeg -hide_banner -nostdin -v error "$@" -i "$video" -i "$watermark" \
    -filter_complex "$filter" -frames:v 1 -an "${encoder[@]}" -f null -
}

select_macos_hwo_pipeline() {
  local sizes width height logo_w logo_h x y crop_x crop_y diagnostic loader_prefix
  local logo='[1:v]settb=AVTB,format=rgba'
  local device_args=(-init_hw_device vulkan=gpu:0 -filter_hw_device gpu)
  overlay_filter=overlay_vulkan
  if ! ffmpeg -hide_banner -filters | awk '$2 == "overlay_vulkan" { found=1 } END { exit !found }'; then
    echo 'This FFmpeg build lacks overlay_vulkan. See the macOS hwo setup in README.md.' >&2
    return 1
  fi
  # Homebrew FFmpeg opens libvulkan by name. Set its search path after shell startup.
  if command -v brew >/dev/null && loader_prefix=$(brew --prefix vulkan-loader) &&
      [[ -f $loader_prefix/lib/libvulkan.1.dylib ]]; then
    export DYLD_FALLBACK_LIBRARY_PATH="${DYLD_FALLBACK_LIBRARY_PATH:+$DYLD_FALLBACK_LIBRARY_PATH:}$loader_prefix/lib"
    export WATERMARK_VULKAN_DYLD_PATH="$DYLD_FALLBACK_LIBRARY_PATH"
  fi

  # Vulkan takes integer offsets. Measure decoded frames so display rotation is included.
  sizes=$(ffmpeg -nostdin -v error -i "$video" -i "$watermark" -map 0:v:0 -map 1:v:0 \
    -frames:v:0 1 -frames:v:1 1 -c:v wrapped_avframe -f framecrc - |
    awk '$1 == "#dimensions" { sub(/x/, " ", $3); printf "%s ", $3 }') || return 1
  if [[ ! $sizes =~ ^([1-9][0-9]*[[:space:]]){4}$ ]]; then
    echo 'Could not determine the video and watermark dimensions for overlay_vulkan.' >&2
    return 1
  fi
  read -r width height logo_w logo_h <<< "$sizes"
  x=$((width - logo_w - 20))
  y=$((height - logo_h - 20))
  if (( width <= 20 || height <= 20 )); then
    x=$width  # The watermark is entirely outside this frame.
    y=0
  elif (( x < 0 || y < 0 )); then
    crop_x=$((x < 0 ? -x : 0))
    crop_y=$((y < 0 ? -y : 0))
    logo+=",crop=iw-$crop_x:ih-$crop_y:$crop_x:$crop_y"
    x=$((x + crop_x))
    y=$((y + crop_y))
  fi
  filter="[0:v]settb=AVTB,format=rgba,hwupload[main];$logo,hwupload[logo];"
  filter+="[main][logo]overlay_vulkan=x=$x:y=$y,hwdownload,format=rgba,format=nv12"
  if ! diagnostic=$(probe_hwo_pipeline -loglevel verbose "${device_args[@]}" 2>&1); then
    printf '%s\n' "$diagnostic" >&2
    echo 'The overlay_vulkan + h264_videotoolbox probe failed. Check the MoltenVK driver and VideoToolbox encoder.' >&2
    return 1
  fi
  vulkan_model=$(sed -nE 's/^.*Device 0 selected: (.+) \((integrated|discrete|virtual)\).*$/\1/p' <<< "$diagnostic")
  if [[ -z $vulkan_model ]]; then
    echo 'Could not confirm a Vulkan GPU for hwo. Select the MoltenVK driver using VK_DRIVER_FILES.' >&2
    return 1
  fi
  ffmpeg_args+=("${device_args[@]}")
  echo "hwo selected $overlay_filter + ${encoder[1]} ($vulkan_model)"
}

# Choose a working overlay/encoder pair before starting any measured jobs.
select_linux_hwo_pipeline() {
  local node vendor vendor_file candidate diagnostic
  local candidates=() other_nodes=() failures=()
  local device_args
  local logo='[1:v]format=rgba,pad=ceil(iw/2)*2:ceil(ih/2)*2:0:0:color=black@0'
  if [[ -n ${VAAPI_DEVICE:-} ]]; then
    candidates=("$VAAPI_DEVICE")
  else
    for node in /dev/dri/renderD*; do
      [[ -c $node && -r $node && -w $node ]] || continue
      vendor_file="/sys/class/drm/${node##*/}/device/vendor"
      vendor=
      if [[ -r $vendor_file ]]; then IFS= read -r vendor < "$vendor_file" || :; fi
      case "$vendor" in
        0x1002) candidates+=("$node") ;;   # Radeon
        0x10de) ;;                        # NVIDIA uses the CUDA device API
        *) other_nodes+=("$node") ;;
      esac
    done
    candidates+=(cuda)
    if (( ${#other_nodes[@]} )); then candidates+=("${other_nodes[@]}"); fi
  fi

  for candidate in "${candidates[@]}"; do
    if [[ $candidate == cuda ]]; then
      overlay_filter=overlay_cuda
      device_args=(-init_hw_device cuda=gpu:0 -filter_hw_device gpu)
      filter="[0:v]format=yuv420p,hwupload[main];$logo,format=yuva420p,hwupload[logo];"
      encoder=(-c:v h264_nvenc -rc constqp -qp 18)
    else
      overlay_filter=overlay_vaapi
      vaapi_device=$candidate
      device_args=(-init_hw_device "vaapi=gpu:$vaapi_device" -filter_hw_device gpu)
      # VA-API blends premultiplied alpha. PNG and CUDA use straight alpha.
      filter="[0:v]format=nv12,hwupload[main];$logo,format=gbrap,premultiply=inplace=1,format=bgra,hwupload[logo];"
      encoder=(-c:v h264_vaapi -rc_mode CQP -global_quality 18)
    fi
    filter+="[main][logo]${overlay_filter}=x=W-w-20:y=H-h-20"
    if diagnostic=$(probe_hwo_pipeline "${device_args[@]}" 2>&1); then
      ffmpeg_args+=("${device_args[@]}")
      printf 'hwo selected %s + %s (%s)\n' "$overlay_filter" "${encoder[1]}" "$candidate"
      return 0
    fi
    failures+=("$overlay_filter ($candidate): $diagnostic")
  done
  printf 'hwo could not initialize a GPU overlay and H.264 encoder. Check GPU access, drivers and FFmpeg support.\n' >&2
  printf '%s\n' "${failures[@]}" >&2
  return 1
}

video=$(first_source_video)
echo "Using source file: $video"
watermark=watermark.png

ffmpeg_args=(-y -nostdin -loglevel error -stats)
platform=$(uname -s)
filter='[0:v][1:v]overlay=x=W-w-20:y=H-h-20'
encoder=(-c:v libx264 -crf 18)
overlay_filter=
if [[ $mode != sw ]]; then
  case "$platform" in
    Darwin)
      if ! bitrate=$(source_video_bitrate "$video"); then
        echo "Could not determine the video bitrate of $video." >&2
        exit 1
      fi
      echo "Target video bitrate: $bitrate bit/s"
      encoder=(-c:v h264_videotoolbox -allow_sw 0 -b:v "$bitrate")
      if [[ $mode == hwo ]]; then
        select_macos_hwo_pipeline
      else
        filter+=',format=nv12'
      fi
      ;;
    Linux)
      if [[ $mode == hwo ]]; then
        select_linux_hwo_pipeline
      else
        vaapi_device=${VAAPI_DEVICE:-/dev/dri/renderD128}
        ffmpeg_args+=(-init_hw_device "vaapi=gpu:$vaapi_device" -filter_hw_device gpu)
        filter+=',format=nv12,hwupload'
        encoder=(-c:v h264_vaapi -rc_mode CQP -global_quality 18)
      fi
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
speeds=()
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
device_type=CPU
if [[ $mode != sw ]]; then device_type=GPU; fi
model=$(device_model 2>/dev/null) || model=
device_label="$device_type: ${model:-unknown}"
if [[ $mode == hwo ]]; then device_label+=" ($overlay_filter + ${encoder[1]})"; fi
print_job_table "$device_label" | tee -a "$results" >&3
exit "$status"
