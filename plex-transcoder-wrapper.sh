#!/bin/sh
# Runs in place of "Plex Transcoder". It changes VAAPI transcodes on AMD and
# passes everything else through unchanged:
#  1. Driver: Plex ships Mesa 23.0.2. Its H.264 encoder writes no global header,
#     so MP4 segments are unplayable, its HEVC encoder crashes on exit, and on
#     Vega (Ryzen 5000 "Cezanne" iGPU) the transcoder segfaults right away.
#     Use the Mesa driver of the image for every VAAPI transcode instead, if it
#     opens on this host; otherwise keep Plex's. Recent Mesa versions need
#     kernel 6.11.2 or later.
#  2. HDR to SDR: Plex scales the picture and converts the colors on the CPU. Let the
#     GPU do both, if plex-amd-check.sh found at container start that the colors are
#     right. Otherwise let the GPU at least scale first: same colors as Plex, more
#     than twice as fast.
# Shell builtins only: Plex sets LD_LIBRARY_PATH to musl libraries that break
# external tools.
REAL="/usr/lib/plexmediaserver/Plex Transcoder.orig"
DRI=/usr/lib/plexmediaserver/lib/dri
STATE=/run/plex-amd

hwdecode=0; hwoutput=0; hdr=0; vendor=; device=; decoder=; input=; prev=
for a in "$@"; do
  case "$a" in
    -hwaccel_output_format*) hwoutput=1 ;;
    vaapi=*:/dev/dri/renderD*)
      # 0x1002 is AMD. Other GPUs keep the driver that Plex selected.
      device=$a
      gpu="/sys/class/drm/${a##*/}/device/vendor"
      [ -r "$gpu" ] && read -r vendor < "$gpu" ;;
    "[0:0]scale=w="*":force_divisible_by=4[0];[0]format=p010,tonemap="*) hdr=1 ;;
    # The same with subtitles that are pictures. Plex scales them first.
    "[0:"[0-9]*"]scale="*"[0];[0:0]scale=w="*":force_divisible_by=4[1];[1]format=p010,tonemap="*) hdr=1 ;;
  esac
  [ "$prev=$a" = -hwaccel:0=vaapi ] && hwdecode=1
  if [ -z "$input" ]; then
    [ "$prev" = -codec:0 ] && decoder=$a
    [ "$prev" = -i ] && input=$a
  fi
  prev=$a
done

# The result of plex-amd-check.sh for this card. First line: use the driver of the
# image (auto, off), and who converts HDR colors (gpu, scale, off). Then one line
# "<highest peak brightness in nits> <filter>" for each curve. No file: the defaults.
fix=auto; colors=scale
[ -n "$device" ] && [ -r "$STATE/${device##*/}" ] && read -r fix colors < "$STATE/${device##*/}"

# Open the driver of the image once. For HDR, also decode the first key picture and
# print its data: only key pictures carry the brightness of the film.
look() {
  LIBVA_DRIVERS_PATH="$DRI" LIBVA_DRIVER_NAME=radeonsi \
    "$REAL" -nostdin -hide_banner -loglevel verbose -init_hw_device "$device" "$@" 2>&1 < /dev/null
}
look_hdr() { # <seconds> <input> [options]
  seconds=$1; file=$2; shift 2
  look "$@" -threads 1 -codec:0 "$decoder" -t "$seconds" -i "$file" \
    -map 0:0 -frames:v 1 -vf select=key,showinfo=checksum=0 -f null -
}

if [ -n "$device" ] && [ "$vendor" = 0x1002 ] && [ -r "$DRI/radeonsi_drv_video.so" ]; then
  rewrite=0
  if [ $hdr = 1 ] && [ "$colors" != off ] && [ $hwdecode = 1 ] && [ $hwoutput = 0 ] && [ -n "$decoder" ]; then
    # Only local files: the check below opens the input a second time.
    case "$input" in /*) rewrite=1 ;; esac
  fi
  [ $rewrite = 1 ] || [ "$fix" != off ] || exec "$REAL" "$@"

  if [ $rewrite = 1 ]; then
    # The decoder "av1" returns no picture without a GPU.
    [ "$decoder" = av1 ] && decoder=libdav1d
    # Never read the whole film. The time limit counts decoded pictures only, so also
    # stop at the first error. If that was too strict, for example with a cut recording,
    # ignore errors but read only the first 50 MB.
    info=$(look_hdr 3 "$input" -xerror)
    case "$info" in
      *"[Parsed_showinfo"*iskey:1*) ;;
      *"VAAPI driver: Mesa"*)
        info=$(look_hdr 10 "subfile,,start,0,end,50000000,,:$input")
        # Still no picture: the stream information is enough to let the GPU scale.
        case "$info" in *"[Parsed_showinfo"*iskey:1*) ;; *) info=$(look -i "$input") ;; esac ;;
    esac
  else
    info=$(look -i /nonexistent)
  fi

  # Read the result line by line. Cutting one long text is slow in this shell.
  driver=0; format=0; pq=0; cll=; mastering=
  ifs=$IFS; IFS='
'; set -f
  for line in $info; do
    case "$line" in
      *"VAAPI driver: Mesa"*) driver=1 ;;
      # FFmpeg does not rotate frames that stay on the GPU.
      *displaymatrix*) rewrite=0 ;;
      # Only the usual HDR format: the colors of 4:2:2 sources come out wrong.
      "[Parsed_showinfo"*fmt:yuv420p10*|*"Stream #0:0"*yuv420p10le*) format=1 ;;
      # The curves fit HDR10 (PQ) only, not HLG.
      "[Parsed_showinfo"*"color_space:bt2020nc color_primaries:bt2020 color_trc:smpte2084"*) pq=1 ;;
      "[Parsed_showinfo"*MaxCLL=*)
        [ -n "$cll" ] || { cll=${line#*MaxCLL=}; cll=${cll%%[!0-9]*}; } ;;
      "[Parsed_showinfo"*max_luminance=*)
        [ -n "$mastering" ] || { mastering=${line#*max_luminance=}; mastering=${mastering%%[!0-9]*}; } ;;
    esac
  done
  set +f; IFS=$ifs
  [ $format = 1 ] || rewrite=0

  # Choose the curve by the peak brightness, like Plex does: MaxCLL, else the peak of
  # the mastering display, else 10000 nits.
  filter=
  if [ $rewrite = 1 ] && [ $pq = 1 ] && [ "$colors" = gpu ]; then
    peak=$cll
    case "$peak" in ''|0|??????*) peak=$mastering ;; esac
    case "$peak" in ''|0|??????*) peak=10000 ;; esac
    while read -r limit f; do
      [ "$limit" = "$fix" ] && continue
      [ "$peak" -le "$limit" ] && { filter=$f; break; }
    done < "$STATE/${device##*/}"
    [ "$filter" = cpu ] && filter=
  fi

  # The driver must open, and there must be work for it.
  [ $driver = 1 ] && { [ "$fix" != off ] || [ $rewrite = 1 ]; } || exec "$REAL" "$@"
  export LIBVA_DRIVERS_PATH="$DRI" LIBVA_DRIVER_NAME=radeonsi

  if [ $rewrite = 1 ]; then
    n=$#
    while [ "$n" -gt 0 ]; do
      a=$1; shift; n=$((n - 1))
      case "$a" in
        "[0:0]scale=w="*":force_divisible_by=4[0];[0]format=p010,tonemap="*|\
        "[0:"[0-9]*"]scale="*"[0];[0:0]scale=w="*":force_divisible_by=4[1];[1]format=p010,tonemap="*)
          # The part for picture subtitles in front stays, but it shifts the labels.
          subtitles=${a%%"[0:0]scale=w="*}
          if [ -z "$subtitles" ]; then scaled=0; mapped=1; out=2; else scaled=1; mapped=2; out=3; fi
          rest=${a#"${subtitles}[0:0]scale="}
          size=${rest%%"[$scaled];"*}
          # hwupload passes GPU frames through and uploads the frames of a
          # decoder that fell back to the CPU.
          rest=${rest#*"[$scaled];"}
          tail=${rest#"[$scaled]format=p010,tonemap=hable[$mapped];[$mapped]format=pix_fmts=nv12[$out];"}
          a="${subtitles}[0:0]hwupload,scale_vaapi=$size"
          if [ -z "$filter" ] || [ "$tail" = "$rest" ]; then
            a="$a:format=p010,hwdownload[$scaled];$rest"
          else
            case "$tail" in
              # Nothing between the colors and the encoder: stay on the GPU.
              "[2]hwupload[4]") a="$a:${filter}[4]" ;;
              # Subtitles are drawn by the CPU.
              *) a="$a:$filter,hwdownload,format=nv12[$out];$tail" ;;
            esac
          fi ;;
        -hwaccel:0) set -- "$@" -hwaccel_output_format:0 vaapi ;;
      esac
      set -- "$@" "$a"
    done
  fi
fi
exec "$REAL" "$@"
