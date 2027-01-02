#!/system/bin/sh
# SP9 SSAM HID sensor hub defaults to 200 Hz (5 ms), generating ~210 IRQ/s on IRQ 16 and blocking deeper C-states.
# Throttle ALS to 2 Hz (auto-brightness uses 4s/8s debounce) and other 200 Hz IIO sensors (accel/gyro/magn/rot) to 10 Hz.
for d in /sys/bus/iio/devices/iio:device*; do
  [ -r "$d/name" ] || continue
  name=$(cat "$d/name" 2>/dev/null)
  if [ "$name" = als ]; then
    [ -w "$d/in_illuminance_hysteresis_relative" ] && echo 0 > "$d/in_illuminance_hysteresis_relative"
    for f in "$d"/in_*_sampling_frequency; do
      [ -w "$f" ] && echo 2 > "$f" 2>/dev/null
    done
  else
    for f in "$d"/in_*_sampling_frequency; do
      [ -w "$f" ] || continue
      cur=$(cat "$f" 2>/dev/null)
      case "$cur" in
        200*) echo 10 > "$f" 2>/dev/null ;;
      esac
    done
  fi
done
