#!/usr/bin/with-contenv bash
# shellcheck shell=bash
# Runs once at every container start, before Plex. Checks on each AMD card if the GPU
# converts HDR colors correctly, and writes the result for plex-transcoder-wrapper.sh
# to /run/plex-amd/<render node>. No file means: the wrapper uses its safe defaults.
# Plex must always start: no test on the GPU may block this script.
#
# Two variables of the container control the wrapper:
#  FIX_TRANSCODING_PLAYBACK  auto  use the AMD driver of the image (default)
#                            off   leave the driver to Plex, also for HDR films unless
#                                  CONVERT_HDR_USING is set
#  CONVERT_HDR_USING         gpu   the GPU scales HDR films and converts the colors, if
#                                  the check below succeeds (default)
#                            gpu-with-plex-colors  the GPU scales, Plex converts the
#                                  colors on the CPU
#                            plex  Plex does both on the CPU
PLEX=/usr/lib/plexmediaserver
WRAPPER="$PLEX/Plex Transcoder"
REAL="$PLEX/Plex Transcoder.orig"
CURVES=/usr/share/plex-amd/hdr-curves.txt
STATE=/run/plex-amd
DRM=/sys/class/drm
NODES=/dev/dri
say() { echo "[plex-amd] $*"; }

# Read a variable into "chosen". The first allowed value is the default.
choose() { # <variable> <allowed values...>
  local name=$1 value=${!1} allowed; shift
  value=${value#"${value%%[![:space:]]*}"}; value=${value%"${value##*[![:space:]]}"}
  for allowed in "$@"; do
    [ "${value,,}" = "$allowed" ] && { chosen=$allowed; return; }
  done
  chosen=$1
  [ -z "$value" ] || say "$name has the unknown value ${value@Q}. Allowed: $*. Using $1."
}
choose FIX_TRANSCODING_PLAYBACK auto off; fix=$chosen
choose CONVERT_HDR_USING gpu gpu-with-plex-colors plex; convert=$chosen
# The GPU converts HDR films only with the driver of the image. Without it, Plex does all.
[ $fix = off ] && [ -z "${CONVERT_HDR_USING//[[:space:]]}" ] && convert=plex

rm -rf "$STATE"
# An update of Plex replaces the wrapper with its own program, but leaves the .orig file.
IFS= read -r -n 2 start 2>/dev/null < "$WRAPPER"
if [ "$start" != "#!" ] || [ ! -e "$REAL" ]; then
  say "The wrapper of the image is gone, probably after an update of Plex inside the container. Set VERSION=docker."
  exit 0
fi
# Not in /tmp: it is read-only in a read-only container.
mkdir -p "$STATE" && WORK="$(mktemp -d "$STATE/work.XXXXXX")" || { say "Cannot write to $STATE. Using the defaults."; exit 0; }
trap 'rm -rf "$WORK"' EXIT

# Seconds since boot. A correction of the clock during the start does not change it.
uptime() { read -r now _ < /proc/uptime; now=${now%.*}; }
uptime; deadline=$((now + 30))  # for all cards together

# Run the transcoder with a time limit. A process that hangs inside the kernel does not
# even react to SIGKILL, so never wait for it to end. Exit code 124: the time is over.
transcoder() {
  local pid end
  uptime; end=$((now + 12)); [ $end -gt $deadline ] && end=$deadline
  env LIBVA_DRIVERS_PATH="$PLEX/lib/dri" LIBVA_DRIVER_NAME=radeonsi LD_LIBRARY_PATH="$PLEX/lib" \
    "$REAL" -nostdin -y -loglevel error "$@" > "$WORK/log" 2>&1 < /dev/null &
  pid=$!
  while [ -n "$(jobs -rp)" ]; do
    uptime
    if [ "$now" -ge "$end" ]; then
      kill -KILL $pid 2>/dev/null
      disown $pid
      return 124
    fi
    sleep 0.1
  done
  wait $pid
}

# The AMD driver has no tone mapping: it cuts off everything above 203 nits. The filters
# in hdr-curves.txt stay inside the value range instead. Each step reads the values with
# another curve than the one they were written with, and one or two mixes of the steps
# follow. Together they give the "hable" curve that Plex uses on the CPU, with one filter
# for each range of peak brightness. The step through BGRA goes around a rounding error of
# the driver: https://gitlab.freedesktop.org/mesa/mesa/-/work_items/17613
#
# Send four test colors through all filters in one run, and compare the result with the
# values in the file. A new Mesa version or another card can give other colors. Then the
# CPU does the work, as before.
#
# tools/hdr-curves.py explains the filters. It checks and rebuilds them without a GPU.
colors_work() { # <render node>. Exit code 124: the time is over.
  local limit want filter k=0 split="" body="" outs="" row x n diff luma chroma got
  local -a expected limits w
  while read -r limit want filter; do
    [ "$filter" = cpu ] && continue
    split+="[i$k]"; outs+="[o$k]"; expected+=("$want"); limits+=("$limit")
    body+=";[i$k]scale_vaapi=w=512:h=128:${filter//hdr/k$k},hwdownload,format=nv12[o$k]"
    k=$((k + 1))
  done < "$CURVES"
  [ $k -ge 2 ] || return 1
  transcoder -init_hw_device "vaapi=v:$1" -filter_hw_device v -filter_complex \
    "color=c=0x606060:s=128x128:r=1:d=1[a];color=c=0x909090:s=128x128:r=1:d=1[b];color=c=0xC8C8C8:s=128x128:r=1:d=1[c];color=c=0x508060:s=128x128:r=1:d=1[d];[a][b][c][d]hstack=4,format=p010,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv,hwupload,split=$k$split$body;${outs}vstack=${k}[out]" \
    -map "[out]" -frames:v 1 -f rawvideo "$WORK/colors" || return
  [ "$(stat -c %s "$WORK/colors")" = $((k * 512 * 128 * 3 / 2)) ] || return 1
  for ((row = 0; row < k; row++)); do
    # One line of pixels through the middle of the four colors.
    read -ra luma < <(od -An -v -tu1 -w512 -j $(((row * 128 + 64) * 512)) -N 512 "$WORK/colors")
    read -ra chroma < <(od -An -v -tu1 -w512 -j $(((k * 128 + row * 64 + 32) * 512)) -N 512 "$WORK/colors")
    IFS=, read -ra w <<< "${expected[row]}"
    [ ${#w[@]} = 12 ] || return 1
    for ((n = 0; n < 4; n++)); do
      x=$((n * 128 + 64)); want=${w[*]:n * 3:3}; got="${luma[x]} ${chroma[x]} ${chroma[x + 1]}"
      for diff in $((luma[x] - w[n * 3])) $((chroma[x] - w[n * 3 + 1])) $((chroma[x + 1] - w[n * 3 + 2])); do
        [ "${diff#-}" -le 5 ] && continue
        echo "wrong color for films up to ${limits[row]} nits: expected ${want// /,}, got ${got// /,}" > "$WORK/log"
        return 1
      done
    done
  done
}

result() { # The file for the wrapper. Stop at the first line that cannot be written.
  echo "$fix $colors" || return
  [ $colors = gpu ] || return 0
  while read -r limit _ filter; do echo "$limit $filter" || return; done < "$CURVES"
}

for node in "$NODES"/renderD*; do
  name=${node##*/}
  [ "$(cat "$DRM/$name/device/vendor" 2>/dev/null)" = 0x1002 ] || continue
  colors=scale; note="the GPU scales, Plex converts the colors on the CPU"
  if [ "$convert" = plex ]; then
    colors=off; note="Plex converts HDR films on the CPU"
  elif [ "$convert" = gpu ]; then
    colors_work "$node"; code=$?
    if [ $code = 0 ]; then
      colors=gpu; note="the GPU scales and converts the colors"
    else
      [ $code = 124 ] && note="color check timed out, $note" || note="color check failed, $note"
      # An error message can contain all filters, so cut long lines.
      [ -s "$WORK/log" ] && cut -c 1-200 "$WORK/log" | sed 's/^/[plex-amd]   /;5q'
    fi
  fi
  result 2>/dev/null > "$STATE/new" \
    && chmod 644 "$STATE/new" && mv "$STATE/new" "$STATE/$name" || { rm -f "$STATE/new"; note="cannot write the result, using the defaults"; }
  say "$name: driver of the image: $fix. HDR: $note."
done
exit 0
