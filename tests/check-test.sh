#!/bin/bash
# Checks plex-amd-check.sh with a fake transcoder and GPU. Run at build time:
# bash tests/check-test.sh plex-amd-check.sh hdr-curves.txt
set -u
script=${1:-plex-amd-check.sh}; curves=${2:-hdr-curves.txt}
tmp=$(mktemp -d -p /tmp) || exit 1
trap 'pkill -KILL -f "$tmp/hang" 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/dri" "$tmp/drm/renderD128/device" "$tmp/drm/renderD129/device"
touch "$tmp/dri/renderD128" "$tmp/dri/renderD129"
echo 0x1002 > "$tmp/drm/renderD128/device/vendor"
echo 0x8086 > "$tmp/drm/renderD129/device/vendor"

# Fake transcoder: writes the picture that a good card gives, four colors in a row for
# each curve. $tmp/mode: ok, wrong (one color is too bright), tint (one color has a wrong
# tint but the right brightness), error or hang.
cat > "$tmp/transcoder" <<FAKE
#!/bin/bash
unset LD_LIBRARY_PATH  # the libraries of Plex break cat and cp
out=\${!#}
case "\$(cat "$tmp/mode")" in error) echo "no such filter"; printf 'in %05000d\\n' 0; exit 1 ;; hang) exec -a "$tmp/hang" sleep 60 ;; esac
cp "$tmp/picture-\$(cat "$tmp/mode")" "\$out"
FAKE
chmod +x "$tmp/transcoder"
picture() { # <line without cpu, from 0> <number of the value in this line, from 0> <is off by>
  perl -e '
    my ($line, $value, $off, @w) = @ARGV; my ($y, $c) = ("", "");
    for my $i (0 .. $#w) { my @v = split /,/, $w[$i]; $v[$value] += $off if $i == $line;
      $y .= join("", map { chr($v[3 * $_]) x 128 } 0 .. 3) x 128;
      $c .= join("", map { (chr($v[3 * $_ + 1]) . chr($v[3 * $_ + 2])) x 64 } 0 .. 3) x 64; }
    binmode STDOUT; print $y, $c' "$@" $(awk '$3 != "cpu" { print $2 }' "$curves")
}
picture 0 0 0 > "$tmp/picture-ok"; picture 3 0 9 > "$tmp/picture-wrong"; picture 5 11 9 > "$tmp/picture-tint"
wrong_color() { # <line> <first value of the color> <Y, Cb and Cr are off by>: the message for it
  awk -v line="$1" -v v="$2" -v off="$3" '$3 != "cpu" && n++ == line { split($2, w, ","); split(off, o, ",")
    printf "  wrong color for films up to %d nits: expected %d,%d,%d, got %d,%d,%d", $1, w[v + 1], w[v + 2], w[v + 3],
      w[v + 1] + o[1], w[v + 2] + o[2], w[v + 3] + o[3] }' "$curves"
}
echo "#!/bin/sh" > "$tmp/wrapper"
sed -e "s#^REAL=.*#REAL=$tmp/transcoder#" -e "s#^WRAPPER=.*#WRAPPER=$tmp/wrapper#" -e "s#^CURVES=.*#CURVES=$curves#" -e "s#^STATE=.*#STATE=$tmp/state#" \
  -e "s#^DRM=.*#DRM=$tmp/drm#" -e "s#^NODES=.*#NODES=$tmp/dri#" "$script" > "$tmp/check"

fail=0
check() { # NAME MODE EXPECTED [VARIABLE=VALUE...]: EXPECTED is the first line of the result
  local name=$1 want=$3 got start=$SECONDS; echo "$2" > "$tmp/mode"; shift 3
  env "$@" bash "$tmp/check" > "$tmp/log" 2>&1 || { echo "FAIL $name: exit code"; fail=1; }
  got=$(head -n 1 "$tmp/state/renderD128" 2>/dev/null)
  [ $((SECONDS - start)) -le 20 ] || got="too slow"
  [ -e "$tmp/state/renderD129" ] && got="Intel card checked"
  if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name: want $want, got $got"; cat "$tmp/log"; fail=1; fi
}
logged() { # The log of the last check contains this text, so that the reason is clear.
  grep -qF "[plex-amd] $1" "$tmp/log" || grep -qF ". HDR: $1" "$tmp/log" || { echo "FAIL no message: $1"; cat "$tmp/log"; fail=1; }
}
check "colors are right" ok "auto gpu"
[ "$(tail -n +2 "$tmp/state/renderD128")" = "$(cut -d' ' -f1,3- "$curves")" ] || { echo "FAIL the curves are not complete"; fail=1; }
check "one color is wrong" wrong "auto scale"
logged "color check failed, the GPU scales"
logged "$(wrong_color 3 0 9,0,0)"
check "one color has a wrong tint" tint "auto scale"
logged "$(wrong_color 5 9 0,0,9)"
check "the card refuses the filters" error "auto scale"
logged "color check failed, the GPU scales"
logged "  no such filter"
logged "  in 00000"
[ "$(wc -L < "$tmp/log")" -le 250 ] || { echo "FAIL the log contains the whole filter"; fail=1; }
check "the card hangs: Plex still starts" hang "auto scale"
logged "color check timed out, the GPU scales"
! grep -q "color check failed" "$tmp/log" || { echo "FAIL a timeout is logged as wrong colors"; fail=1; }
check "CONVERT_HDR_USING=gpu-with-plex-colors" ok "auto scale" CONVERT_HDR_USING=gpu-with-plex-colors
check "CONVERT_HDR_USING=plex" ok "auto off" CONVERT_HDR_USING=plex
check "FIX_TRANSCODING_PLAYBACK=off: Plex keeps its driver, also for HDR" ok "off off" FIX_TRANSCODING_PLAYBACK=off
check "  but not if CONVERT_HDR_USING asks for the GPU" ok "off gpu" FIX_TRANSCODING_PLAYBACK=off CONVERT_HDR_USING=gpu
! grep -v '^ *#' "$script" | grep -q /tmp || { echo "FAIL the check uses /tmp, which can be read-only"; fail=1; }
check "capital letters and spaces" ok "off off" FIX_TRANSCODING_PLAYBACK=" OFF" CONVERT_HDR_USING="Plex "
check "typing error: default, and a note" ok "auto gpu" CONVERT_HDR_USING=gpuu
grep -q "unknown value" "$tmp/log" || { echo "FAIL no note about the typing error"; fail=1; }
# Without a file, the wrapper uses its defaults. A file with a missing line would be wrong.
echo() { case "$1" in "$no_space"*) return 1 ;; esac; builtin echo "$@"; }; export -f echo
for no_space in "auto " "$(sed -n '5s/ .*/ /p' "$curves")"; do
  export no_space
  check "the disk is full at the line \"$no_space...\"" ok ""
  logged "cannot write the result"
done
unset -f echo
printf '\177ELF' > "$tmp/wrapper"
check "an update of Plex replaced the wrapper" ok ""
logged "The wrapper of the image is gone"
echo "#!/bin/sh" > "$tmp/wrapper"; rm "$tmp/transcoder"
check "the program of Plex is missing" ok ""
logged "The wrapper of the image is gone"
exit $fail
