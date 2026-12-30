#!/bin/sh
# Runs in place of "Plex Transcoder". It changes hardware encodes into segments
# (MP4, Matroska or MPEG-TS) on AMD and passes everything else through unchanged:
#  1. Driver: Plex ships Mesa 23.0.2. Its H.264 encoder writes no global header,
#     so the MP4 segments are unplayable, and its HEVC encoder crashes on exit.
#     On Vega (Ryzen 5000 "Cezanne" iGPU) the transcoder segfaults right away
#     with it when the Android app asks for Matroska segments.
#     Use the Mesa driver of the image instead, if it works on this host. Recent
#     Mesa versions need kernel 6.11.2 or later.
#  2. HDR to H.264: Plex scales the full picture on the CPU before it converts the
#     colors. Let the GPU scale first. Same colors, more than twice as fast.
# Shell builtins only: Plex sets LD_LIBRARY_PATH to musl libraries that break
# external tools.
REAL="/usr/lib/plexmediaserver/Plex Transcoder.orig"
DRI=/usr/lib/plexmediaserver/lib/dri

encoder=0; segments=0; hwdecode=0; hwoutput=0; hdr=0; vendor=; device=; input=; prev=
for a in "$@"; do
  case "$a" in
    h264_vaapi|hevc_vaapi) encoder=1 ;;
    -hwaccel_output_format*) hwoutput=1 ;;
    vaapi=*:/dev/dri/renderD*)
      # 0x1002 is AMD. Other GPUs keep the driver that Plex selected.
      device=$a
      gpu="/sys/class/drm/${a##*/}/device/vendor"
      [ -r "$gpu" ] && read -r vendor < "$gpu" ;;
    "[0:0]scale=w="*":force_divisible_by=4[0];[0]format=p010,tonemap="*) hdr=1 ;;
  esac
  case "$prev=$a" in
    -segment_format=mp4|-segment_format=matroska|-segment_format=mpegts) segments=1 ;;
    -hwaccel:0=vaapi) hwdecode=1 ;;
  esac
  [ "$prev" = -i ] && [ -z "$input" ] && input=$a
  prev=$a
done

if [ $encoder = 1 ] && [ $segments = 1 ] && [ "$vendor" = 0x1002 ] && [ -r "$DRI/radeonsi_drv_video.so" ]; then
  rewrite=0
  if [ $hdr = 1 ] && [ $hwdecode = 1 ] && [ $hwoutput = 0 ]; then
    # Only local files: the check below opens the input a second time.
    case "$input" in /*) rewrite=1 ;; esac
  fi
  [ $rewrite = 1 ] || input=/nonexistent

  # Open the driver once, and read the stream information in the same run.
  info=$(LIBVA_DRIVERS_PATH="$DRI" LIBVA_DRIVER_NAME=radeonsi \
    "$REAL" -nostdin -loglevel verbose -init_hw_device "$device" -i "$input" 2>&1 < /dev/null)
  case "$info" in
    *"VAAPI driver: Mesa"*) export LIBVA_DRIVERS_PATH="$DRI" LIBVA_DRIVER_NAME=radeonsi ;;
    *) rewrite=0 ;;
  esac
  # Only the usual HDR format: the colors of 4:2:2 sources come out wrong.
  # FFmpeg also does not rotate frames that stay on the GPU.
  case "$info" in *yuv420p10le*) ;; *) rewrite=0 ;; esac
  case "$info" in *displaymatrix*) rewrite=0 ;; esac

  if [ $rewrite = 1 ]; then
    n=$#
    while [ "$n" -gt 0 ]; do
      a=$1; shift; n=$((n - 1))
      case "$a" in
        "[0:0]scale=w="*":force_divisible_by=4[0];[0]format=p010,tonemap="*)
          rest=${a#"[0:0]scale="}
          size=${rest%%"[0];"*}
          # hwupload passes GPU frames through and uploads the frames of a
          # decoder that fell back to the CPU.
          a="[0:0]hwupload,scale_vaapi=$size:format=p010,hwdownload[0];${rest#*"[0];"}" ;;
        -hwaccel:0) set -- "$@" -hwaccel_output_format:0 vaapi ;;
      esac
      set -- "$@" "$a"
    done
  fi
fi
exec "$REAL" "$@"
