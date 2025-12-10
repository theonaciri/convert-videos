# convert-videos
Bash script to convert videos in batches.
Videos will be VP9 and saved as .mp4.

## Features:
- Interactive or direct call with arguments
- Batch convert all videos in a folder recursively or a single file
- Can replace original videos instead of writing into a different folder
- Accurate progress bar
- Stats: Time to encode, file sizes before/after, gains ratio
- Safely Interruptable

## Usage:
    convert-videos.sh [path] [-q QUALITY] [-H MAX_HEIGHT] [-a] [-s OUTPUT_DIR] [-h]

## Options:
    path            File or directory to process (default: current directory ".").
    -q QUALITY      VP9 CRF quality (integer 0-63). Lower = higher quality.
                        Default: 35
    -H MAX_HEIGHT   Limit output height (pixels). Aspect ratio is preserved.
                        Default: keep original height.
    -a              Remove audio track from output
                        Default: keep audio
    -s OUTPUT_DIR   Output folder for converted files. Use '.' or './' to overwrite original videos.
                        Default: 'converted'
    -h              Show this help and exit

## Examples:
    /home/naciri_t/projects/convert-videos.sh                              # Opens interactive mode
    /home/naciri_t/projects/convert-videos.sh myvideo.mov -s .             # Convert and replace a single file
    /home/naciri_t/projects/convert-videos.sh /path/to/dir -q 30 -s out -a # Convert all videos in ./videos to 'out/' with quality 30 and no audio

## Notes:
    - Supported input extensions: .mp4, .mov, .avi, .mkv, .webm
    - Overwriting originals occurs only when -s '.' or -s './' is explicitly set
