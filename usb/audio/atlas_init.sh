#!/bin/sh
# atlas_init.sh: initialize Intel AVS ALSA mixer controls on Google Pixelbook Go (Atlas)
# Applies unmute/volume settings across card MAX98373 (speakers), DMIC (internal mic), and DA7219 (headset).
G=${1:-/postinstall/gbos}
A=$G/a11y

amix() {
  _card=$1
  shift
  ALSA_CONFIG_DIR="$A/share/alsa" \
  ALSA_CONFIG_PATH="$A/share/alsa/alsa.conf" \
    "$A/lib/ld-musl-x86_64.so.1" --library-path "$A/lib" "$A/bin/amixer" -D "hw:$_card" cset "$@" 2>&1 || true
}

if [ ! -x "$A/lib/ld-musl-x86_64.so.1" ] || [ ! -x "$A/bin/amixer" ]; then
  echo "atlas_init: bundled amixer unavailable under $A"
  exit 0
fi

for d in /proc/asound/card[0-9]*; do
  [ -d "$d" ] || continue
  c=${d##*/card}
  cid=$(cat "$d/id" 2>/dev/null)
  case "$cid" in
    MAX98373)
      echo "== init card $c ($cid)"
      amix "$c" "name='DSP Volume'" 1073741823
      amix "$c" "name='Left Output Voltage'" "9.65V"
      amix "$c" "name='Right Output Voltage'" "9.65V"
      amix "$c" "name='Left DAI Sel Mux'" "Left"
      amix "$c" "name='Right DAI Sel Mux'" "Right"
      amix "$c" "name='Left Digital Volume'" 127
      amix "$c" "name='Right Digital Volume'" 127
      amix "$c" "name='Left Speaker Volume'" 8
      amix "$c" "name='Right Speaker Volume'" 8
      amix "$c" "name='Left DHT Switch'" on
      amix "$c" "name='Right DHT Switch'" on
      amix "$c" "name='Left BDE Switch'" on
      amix "$c" "name='Right BDE Switch'" on
      amix "$c" "name='Left Spk Switch'" on
      amix "$c" "name='Right Spk Switch'" on
      ;;
    DMIC)
      echo "== init card $c ($cid)"
      amix "$c" "name='DMIC Volume'" 2147483647
      ;;
    DA7219)
      echo "== init card $c ($cid)"
      amix "$c" "name='Headphone Jack Switch'" on
      amix "$c" "name='Headphone Switch'" on,on
      amix "$c" "name='Playback Digital Switch'" on,on
      amix "$c" "name='Mixer Out FilterL DACL Switch'" on
      amix "$c" "name='Mixer Out FilterR DACR Switch'" on
      amix "$c" "name='Headset Mic Switch'" on
      amix "$c" "name='Mic Switch'" on
      amix "$c" "name='Mic Volume'" 3
      amix "$c" "name='Mixin Switch'" on
      amix "$c" "name='Mixer In Mic Switch'" on
      amix "$c" "name='Capture Digital Switch'" on
      ;;
  esac
done
echo "atlas_init: done"
