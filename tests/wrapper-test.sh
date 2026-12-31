#!/bin/sh
# Checks which driver and which HDR filters plex-transcoder-wrapper.sh picks, with a
# fake transcoder, driver and GPU. Run at build time: sh tests/wrapper-test.sh plex-transcoder-wrapper.sh
set -u
wrapper=${1:-plex-transcoder-wrapper.sh}
tmp=$(mktemp -d -p /tmp) || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/dri" "$tmp/state" "$tmp/drm/renderD128/device" "$tmp/drm/renderD129/device"
echo 0x1002 > "$tmp/drm/renderD128/device/vendor"
echo 0x8086 > "$tmp/drm/renderD129/device/vendor"

# Fake transcoder. The driver check runs it with -nostdin: answer like FFmpeg
# would with the image's driver (unless $tmp/broken exists), and describe the first
# picture when it opens a real file. The real run prints what it got.
cat > "$tmp/transcoder" <<FAKE
#!/bin/sh
if [ "\$1" = -nostdin ]; then
  [ -e "$tmp/broken" ] && exit 1
  echo "[AVHWDeviceContext] VAAPI driver: Mesa Gallium driver 26.3.3"
  case " \$* " in *" -i /nonexistent "*) exit 1 ;; esac
  case " \$* " in *422*) echo "  Stream #0:0: Video: hevc (Rext), yuv422p10le(tv)"; echo "[Parsed_showinfo_1 @ 0x1] n:   0 fmt:yuv422p10le iskey:1"; exit 0 ;; esac
  fmt=yuv420p10le trc=smpte2084 peak=1000
  echo "  Stream #0:0: Video: hevc (Main 10), yuv420p10le(tv, bt2020nc/bt2020/smpte2084), 3840x2160"
  case " \$* " in
    *damaged*) exit 1 ;;
    *hlg*) trc=arib-std-b67 ;;
    *rotated*) echo "    displaymatrix: rotation of -90.00 degrees" ;;
    *dark*) peak=300 ;;
  esac
  echo "[Parsed_showinfo_1 @ 0x1] n:   0 pts:      0 fmt:\$fmt sar:1/1 s:3840x2160 i:P iskey:1 type:I"
  echo "[Parsed_showinfo_1 @ 0x1] color_range:tv color_space:bt2020nc color_primaries:bt2020 color_trc:\$trc"
  echo "[Parsed_showinfo_1 @ 0x1]   side data - Content light level metadata: MaxCLL=\$peak, MaxFALL=100"
  exit 0
fi
echo "driver=\${LIBVA_DRIVERS_PATH:-plex} args=\$*"
FAKE
chmod +x "$tmp/transcoder"
sed -e "s#^REAL=.*#REAL=$tmp/transcoder#" -e "s#^DRI=.*#DRI=$tmp/dri#" -e "s#^STATE=.*#STATE=$tmp/state#" \
  -e "s#/sys/class/drm/#$tmp/drm/#" "$wrapper" > "$tmp/wrapper"

fail=0
# check NAME EXPECTED ARGS...: EXPECTED is "image" (driver of the image), "plex" (its own
# driver), "image+hdr" (the GPU scales) or "image+colors:<curve>" (and converts the colors)
check() {
  name=$1 want=$2; shift 2
  out=$(sh "$tmp/wrapper" "$@")
  case "$out" in
    "driver=$tmp/dri "*scale_vaapi=*:curve1000*tonemap=*) got="colors converted twice" ;;
    "driver=$tmp/dri "*scale_vaapi=*:curve300*) got=image+colors:300 ;;
    "driver=$tmp/dri "*scale_vaapi=*:curve1000*) got=image+colors:1000 ;;
    "driver=$tmp/dri "*scale_vaapi=*hwdownload*tonemap=*) got=image+hdr ;;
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

# The filters of Plex for HDR films: without subtitles, with text, with pictures.
scale='scale=w=1920:h=1080:force_divisible_by=4'
plain="[0:0]${scale}[0];[0]format=p010,tonemap=hable[1];[1]format=pix_fmts=nv12[2];[2]hwupload[4]"
text="[0:0]${scale}[0];[0]format=p010,tonemap=hable[1];[1]format=pix_fmts=nv12[2];[2]inlineass=x[3];[3]hwupload[4]"
pictures="[0:5]scale=1920:1080[0];[0:0]${scale}[1];[1]format=p010,tonemap=hable[2];[2]format=pix_fmts=nv12[3];[3][0]overlay[4];[4]hwupload[5]"
hdr() { # NAME EXPECTED FILM FILTER
  check "$1" "$2" -codec:0 hevc -hwaccel:0 vaapi -i "$3" $amd -filter_complex "$4" -codec:0 h264_vaapi -segment_format mp4 -f dash out
}
hdr "HDR, no result of the color check" image+hdr /movies/hdr.mkv "$plain"
hdr "HDR, picture subtitles, no result" image+hdr /movies/hdr.mkv "$pictures"
printf 'auto gpu\n150 cpu\n400 curve300\n1000000 curve1000\n' > "$tmp/state/renderD128"
hdr "HDR, colors checked" image+colors:1000 /movies/hdr.mkv "$plain"
hdr "HDR, darker film" image+colors:300 /movies/dark.mkv "$plain"
hdr "HDR, text subtitles" image+colors:1000 /movies/hdr.mkv "$text"
hdr "HDR, picture subtitles" image+colors:1000 /movies/hdr.mkv "$pictures"
hdr "HDR, other tone mapping" image+hdr /movies/hdr.mkv "[0:0]${scale}[0];[0]format=p010,tonemap=mobius[1];[1]format=pix_fmts=nv12[2];[2]hwupload[4]"
hdr "HLG" image+hdr /movies/hlg.mkv "$plain"
hdr "HDR, first picture is damaged" image+hdr /movies/damaged.mkv "$plain"
hdr "4:2:2" image /movies/422.mkv "$plain"
hdr "rotated video" image /movies/rotated.mkv "$plain"
hdr "HDR from the network" image http://x/hdr.mkv "$plain"
echo "off gpu" > "$tmp/state/renderD128"
check "FIX_TRANSCODING_PLAYBACK=off" plex -i /tv/a.mkv $amd -codec:0 h264_vaapi -segment_format mp4 -f dash out
echo "auto off" > "$tmp/state/renderD128"
hdr "CONVERT_HDR_USING=plex" image /movies/hdr.mkv "$plain"
echo "off off" > "$tmp/state/renderD128"
hdr "both off" plex /movies/hdr.mkv "$plain"
rm "$tmp/state/renderD128"
check "software only, no VAAPI device" plex -i /tv/a.mkv -codec:0 libx264 -segment_format matroska -f ssegment out
check "Intel GPU" plex -i /tv/a.mkv -init_hw_device vaapi=vaapi:/dev/dri/renderD129 -codec:0 h264_vaapi -f ssegment out
touch "$tmp/broken"
check "image driver does not open" plex -i /tv/a.mkv $amd -codec:0 h264_vaapi -f ssegment out
rm -f "$tmp/broken" "$tmp/dri/radeonsi_drv_video.so"
check "image driver missing" plex -i /tv/a.mkv $amd -codec:0 h264_vaapi -f ssegment out
exit $fail
