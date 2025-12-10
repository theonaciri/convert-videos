#!/usr/bin/env bash
set -euo pipefail

QUALITY=35
FILE=""
MAX_H=""
REMOVE_AUDIO=false
OUTPUT_DIR="converted"
TOTAL_IN_BYTES=0
TOTAL_OUT_BYTES=0
FILES_CONVERTED=0
START_TIME=$SECONDS

usage() {
    cat <<EOF
Usage: $0 [path] [-q QUALITY] [-H MAX_HEIGHT] [-a] [-s OUTPUT_DIR] [-h]

Options:
    path            File or directory to process (default: current directory ".").
    -q QUALITY      VP9 CRF quality (integer 0-63). Lower = higher quality.
                        Default: ${QUALITY}
    -H MAX_HEIGHT   Limit output height (pixels). Aspect ratio is preserved.
                        Default: keep original height.
    -a              Remove audio track from output
                        Default: keep audio
    -s OUTPUT_DIR   Output folder for converted files. Use '.' or './' to overwrite original videos.
                        Default: '${OUTPUT_DIR}'
    -h              Show this help and exit

Examples:
    $0                              # Opens interactive mode
    $0 myvideo.mov -s .             # Convert and replace a single file
    $0 /path/to/dir -q 30 -s out -a # Convert all videos in ./videos to 'out/' with quality 30 and no audio

Notes:
    - Supported input extensions: .mp4, .mov, .avi, .mkv, .webm
    - Overwriting originals occurs only when -s '.' or -s './' is explicitly set.
EOF
    exit 1
}

validate_quality() {
  if ! [[ "$QUALITY" =~ ^[0-9]+$ ]] || (( QUALITY < 0 || QUALITY > 63 )); then
    echo "Error: Quality must be 0-63" >&2
    exit 1
  fi
}

sanitize_max_h() {
  [[ -n "$MAX_H" ]] && MAX_H="${MAX_H//[^0-9]/}" || true
}

ORIG_ARGS_COUNT=$#

# Check if first arg is a path (not starting with -)
if [[ $# -gt 0 && "${1:0:1}" != "-" ]]; then
  FILE="$1"
  shift
fi

while getopts "q:H:s:ah" opt; do
  case "$opt" in
    q) QUALITY="$OPTARG" ;;
    H) MAX_H="$OPTARG" ;;
    a) REMOVE_AUDIO=true ;;
    s) OUTPUT_DIR="$OPTARG" ;;
    h|*) usage ;;
  esac
done
shift $((OPTIND-1))

validate_quality
sanitize_max_h

# Interactive mode if no arguments provided
if [[ $ORIG_ARGS_COUNT -eq 0 ]]; then
  read -r -p "-q Quality (CRF) [${QUALITY}]: " _q
  [[ -n "$_q" ]] && QUALITY="$_q" && validate_quality

  read -r -p "Path (file or folder, empty to process all videos in current folder): " _f
  [[ -n "$_f" ]] && FILE="$_f"

  read -r -p "-H Max height (empty to keep original): " _h
  [[ -n "$_h" ]] && MAX_H="$_h" && sanitize_max_h

  read -r -p "-a Remove audio? (y/N): " _a
  [[ "$_a" =~ ^[Yy]$ ]] && REMOVE_AUDIO=true

  read -r -p "-s Output directory [${OUTPUT_DIR}]: " _s
  [[ -n "$_s" ]] && OUTPUT_DIR="$_s"
fi

# Return file size in bytes (integer). Works on macOS and GNU stat.
get_file_size_bytes() {
  [[ -f "$1" ]] && { stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null || echo 0; } || echo 0
}

get_file_size() {
  [[ -f "$1" ]] || { echo "?"; return; }
  awk -v bytes="$(get_file_size_bytes "$1")" 'BEGIN{printf "%.1fMB", bytes/1024/1024}'
}

# Format size comparison between original and output bytes.
format_size_ratio() {
  local orig="$1" out="$2"
  [[ -z "$orig" || -z "$out" || "$out" -le 0 ]] && { echo "?"; return; }
  [[ "$orig" -eq "$out" ]] && { echo "same size"; return; }
  if [[ "$orig" -gt "$out" ]]; then
    awk -v a="$orig" -v b="$out" 'BEGIN{printf "%.1fx smaller", a/b}'
  else
    awk -v a="$orig" -v b="$out" 'BEGIN{printf "%.1fx larger", b/a}'
  fi
}

# Human-readable bytes
human_readable_bytes() {
  local bytes="$1"
  [[ ! "$bytes" =~ ^[0-9]+$ ]] && { echo "?"; return; }
  if command -v numfmt &>/dev/null; then
    numfmt --to=iec-i --suffix=B "$bytes"
  else
    awk -v b="$bytes" 'BEGIN{
      if(b<1024) {printf "%dB", b; exit}
      kb=b/1024; if(kb<1024){printf "%.1fK", kb; exit}
      mb=kb/1024; if(mb<1024){printf "%.1fM", mb; exit}
      printf "%.1fG", mb/1024
    }'
  fi
}

# Progress bar - restores cursor to saved position, draws bar, clears rest of line
draw_progress_bar() {
  local pct=$1 w=30 filled=$((($1 * 30) / 100))
  printf '\e[u[%s%s] %3d%%\e[K' "$(printf '%*s' "$filled" '' | tr ' ' '=')" "$(printf '%*s' "$((w - filled))" '')" "$pct"
}

encode() {
  local in="$1"
  local out="${in%.*}.mp4"
  local tmp="" progress_fifo="/tmp/ffmpeg_progress_$$_${RANDOM}.fifo"
  local ffmpeg_log="/tmp/ffmpeg_log_$$_${RANDOM}.log"
  local listener_pid="" use_tmp=false
  local in_bytes in_size out_bytes out_size ratio_text
  local duration duration_us

  in_bytes=$(get_file_size_bytes "$in")
  in_size=$(get_file_size "$in")

  # Get duration in microseconds (avoid bc dependency)
  duration=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=noprint_wrappers=1:nokey=1 "$in" 2>/dev/null || echo "0")
  duration_us=$(awk -v d="$duration" 'BEGIN{printf "%.0f", d * 1000000}' 2>/dev/null || echo "0")

  # Determine output path
  if [[ -z "$OUTPUT_DIR" || "$OUTPUT_DIR" == "./" || "$OUTPUT_DIR" == "." ]]; then
    out="${in%.*}.mp4"
  else
    mkdir -p "$OUTPUT_DIR"
    out="$OUTPUT_DIR/$(basename "${in%.*}.mp4")"
  fi

  # Use temp file only if output would overwrite input
  if [[ "$(realpath "$in")" == "$(realpath "$out" 2>/dev/null || echo "$out")" ]]; then
    use_tmp=true
    tmp="${out}.tmp.$$.mp4"
  fi

  # Cleanup function
  cleanup_encode() {
    printf '\e[?25h'  # restore cursor
    [[ "$use_tmp" == true && -n "$tmp" ]] && rm -f "$tmp"
    rm -f "$progress_fifo" "$ffmpeg_log"
    [[ -n "$listener_pid" ]] && kill "$listener_pid" 2>/dev/null
  }
  trap cleanup_encode SIGINT SIGTERM

  # Start progress listener if duration known
  if [[ "$duration_us" != "0" && "$duration_us" -gt 0 ]] 2>/dev/null; then
    rm -f "$progress_fifo"
    mkfifo "$progress_fifo"
    printf '\e[?25l'  # hide cursor
    (
      while read -r line; do
        if [[ "$line" =~ out_time_ms=([0-9]+) ]]; then
          local pct
          pct=$(awk -v c="${BASH_REMATCH[1]}" -v t="$duration_us" 'BEGIN{printf "%.0f", (c/t)*100}')
          draw_progress_bar "$pct"
        fi
      done < "$progress_fifo"
    ) &
    listener_pid=$!
  fi

  # Build ffmpeg command
  local cmd=(ffmpeg -y -threads 0 -i "$in" -c:v libvpx-vp9 -threads 0 -tile-columns 2 -row-mt 1)
  [[ -n "$MAX_H" ]] && cmd+=(-vf "scale='if(gt(ih,${MAX_H}),-2,iw)':'if(gt(ih,${MAX_H}),${MAX_H},ih)'")
  cmd+=(-crf "$QUALITY" -b:v 0 -pix_fmt yuv420p)
  [[ "$REMOVE_AUDIO" == true ]] && cmd+=(-an)
  [[ -n "$listener_pid" ]] && cmd+=(-progress "$progress_fifo" -loglevel warning)
  cmd+=(-movflags +faststart)
  [[ "$use_tmp" == true ]] && cmd+=("$tmp") || cmd+=("$out")

  # Print processing message, save cursor position for progress bar updates
  printf '\r\033[2K🔄 Processing: %s (%s) \e[s' "$in" "$in_size"

  local ffmpeg_success=false
  if "${cmd[@]}" </dev/null 2>"$ffmpeg_log"; then
    ffmpeg_success=true
  fi

  # Cleanup progress listener - wait to suppress "Killed" message
  if [[ -n "$listener_pid" ]]; then
    kill "$listener_pid" 2>/dev/null || true
    wait "$listener_pid" 2>/dev/null || true
    printf '\e[?25h'
    rm -f "$progress_fifo"
  fi
  trap - SIGINT SIGTERM

  # Clear the processing/progress line before printing result
  printf '\r\033[2K'

  if [[ "$ffmpeg_success" == true ]]; then
    [[ "$use_tmp" == true ]] && mv -f "$tmp" "$out"
    out_bytes=$(get_file_size_bytes "$out")
    out_size=$(get_file_size "$out")
    TOTAL_IN_BYTES=$((TOTAL_IN_BYTES + in_bytes))
    TOTAL_OUT_BYTES=$((TOTAL_OUT_BYTES + out_bytes))
    ratio_text=$(format_size_ratio "$in_bytes" "$out_bytes")
    ((FILES_CONVERTED++))
    echo "✅ $in → $out ($in_size → $out_size, $ratio_text)"
  else
    [[ "$use_tmp" == true ]] && rm -f "$tmp"
    echo "❌ $in (ffmpeg failed)" >&2
    if [[ -s "$ffmpeg_log" ]]; then
      echo "--- ffmpeg error output ---" >&2
      head -200 "$ffmpeg_log" >&2
      echo "--- end ffmpeg error output ---" >&2
    fi
    rm -f "$ffmpeg_log"
    return 1
  fi
  rm -f "$ffmpeg_log"
}

# Find videos in directory, excluding output dir
find_videos() {
  local dir="$1"
  local prune_path=""
  if [[ "$OUTPUT_DIR" != "./" && -n "$OUTPUT_DIR" ]]; then
    [[ "$OUTPUT_DIR" = /* ]] && prune_path="$OUTPUT_DIR/*" || prune_path="$dir/$OUTPUT_DIR/*"
    find "$dir" \( -path "$prune_path" -prune \) -o -type f \( -iname "*.mp4" -o -iname "*.mov" -o -iname "*.avi" -o -iname "*.mkv" -o -iname "*.webm" \) -print0
  else
    find "$dir" -type f \( -iname "*.mp4" -o -iname "*.mov" -o -iname "*.avi" -o -iname "*.mkv" -o -iname "*.webm"\) -print0
  fi
}

process_videos() {
  local target="$1"
  if [[ -f "$target" ]]; then
    encode "$target"
  elif [[ -d "$target" ]]; then
    while IFS= read -r -d '' f; do
      encode "$f"
    done < <(find_videos "$target")
  else
    echo "Path not found: $target" >&2
    exit 2
  fi
}

if [[ -n "$FILE" ]]; then
  process_videos "$FILE"
else
  process_videos "."
fi

# Print summary
if [[ $TOTAL_IN_BYTES -gt 0 ]]; then
  ELAPSED=$((SECONDS - START_TIME))
  MINUTES=$((ELAPSED / 60))
  SECS=$((ELAPSED % 60))
  TIME_STR=$(printf '%dmin %02ds' "$MINUTES" "$SECS")
  echo ""
  echo "$FILES_CONVERTED files converted: $(human_readable_bytes "$TOTAL_IN_BYTES") → $(human_readable_bytes "$TOTAL_OUT_BYTES") ($(format_size_ratio "$TOTAL_IN_BYTES" "$TOTAL_OUT_BYTES")) in $TIME_STR."
fi