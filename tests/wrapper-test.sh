#!/bin/sh
# Checks which driver plex-transcoder-wrapper.sh picks, with a fake transcoder,
# driver and GPU. Run at build time: sh tests/wrapper-test.sh plex-transcoder-wrapper.sh
set -u
wrapper=${1:-plex-transcoder-wrapper.sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/dri" "$tmp/drm/renderD128/device" "$tmp/drm/renderD129/device"
echo 0x1002 > "$tmp/drm/renderD128/device/vendor"
echo 0x8086 > "$tmp/drm/renderD129/device/vendor"

# Fake transcoder. The driver check runs it with -nostdin: answer like FFmpeg
# would with the image's driver (unless $tmp/broken exists), and report a
# 10-bit stream when it opens a real file. The real run prints what it got.
cat > "$tmp/transcoder" <<FAKE
#!/bin/sh
if [ "\$1" = -nostdin ]; then
  [ -e "$tmp/broken" ] && exit 1
  echo "[AVHWDeviceContext] VAAPI driver: Mesa Gallium driver 26.3.3"
  case " \$* " in *" -i /nonexistent "*) ;; *) echo "Stream #0:0: Video: hevc (Main 10), yuv420p10le(tv, bt2020nc)" ;; esac
  exit 1
fi
echo "driver=\${LIBVA_DRIVERS_PATH:-plex} args=\$*"
FAKE
chmod +x "$tmp/transcoder"
sed -e "s#^REAL=.*#REAL=$tmp/transcoder#" -e "s#^DRI=.*#DRI=$tmp/dri#" \
  -e "s#/sys/class/drm/#$tmp/drm/#" "$wrapper" > "$tmp/wrapper"

fail=0
# check NAME EXPECTED ARGS...: EXPECTED is "image", "plex" or "image+hdr"
check() {
  name=$1 want=$2; shift 2
  out=$(sh "$tmp/wrapper" "$@")
  case "$out" in
    "driver=$tmp/dri "*scale_vaapi*) got=image+hdr ;;
    "driver=$tmp/dri "*) got=image ;;
    driver=plex*) got=plex ;;
    *) got="unexpected: $out" ;;
  esac
  if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name: want $want, got $got"; fail=1; fi
}

amd="-init_hw_device vaapi=vaapi:/dev/dri/renderD128"
touch "$tmp/dri/radeonsi_drv_video.so"
check "Android, Matroska segments" image -i /tv/a.mkv $amd -codec:0 h264_vaapi -segment_format matroska -f ssegment out
check "web, MP4 segments" image -i /tv/a.mkv $amd -codec:0 h264_vaapi -segment_format mp4 -f dash out
check "HLS, MPEG-TS segments" image -i /tv/a.mkv $amd -codec:0 hevc_vaapi -segment_format mpegts -f ssegment out
check "download, one MP4 file" image -i /tv/a.mkv $amd -codec:0 h264_vaapi -f mp4 out.mp4
check "VAAPI decode, software encode" image -i /tv/a.mkv $amd -hwaccel:0 vaapi -codec:0 libx264 -f ssegment out
check "HDR to H.264, local file" image+hdr -hwaccel:0 vaapi -i /movies/hdr.mkv $amd \
  -filter_complex "[0:0]scale=w=1920:h=1080:force_divisible_by=4[0];[0]format=p010,tonemap=tonemap=hable[1]" \
  -codec:0 h264_vaapi -segment_format mp4 -f dash out
check "software only, no VAAPI device" plex -i /tv/a.mkv -codec:0 libx264 -segment_format matroska -f ssegment out
check "Intel GPU" plex -i /tv/a.mkv -init_hw_device vaapi=vaapi:/dev/dri/renderD129 -codec:0 h264_vaapi -f ssegment out
touch "$tmp/broken"
check "image driver does not open" plex -i /tv/a.mkv $amd -codec:0 h264_vaapi -f ssegment out
rm -f "$tmp/broken" "$tmp/dri/radeonsi_drv_video.so"
check "image driver missing" plex -i /tv/a.mkv $amd -codec:0 h264_vaapi -f ssegment out
exit $fail
