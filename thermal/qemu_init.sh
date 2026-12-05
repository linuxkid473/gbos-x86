#!/bin/busybox sh
# PID 1 of thermal/qemu_test.sh's guest. Mounts Google's system image (system-as-root), vendor image and the runtime APEX
# read-only from three NVMe drives, then runs Android's own servicemanager and our HAL inside a chroot, and the test client.
# Prints "QEMU_*" markers that the host script checks.
export PATH=/bin:/sbin
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
# this kernel has no devtmpfs: a tmpfs /dev filled from sysfs by busybox mdev (block devices, binder, null, urandom ...)
mount -t tmpfs tmpfs /dev
mknod /dev/console c 5 1
exec >/dev/console 2>&1
mdev -s
echo "QEMU_BOOT $(uname -r)"
fail() { echo "QEMU_SETUP_FAIL $*"; poweroff -f; sleep 60; }
n=0; while [ ! -d /sys/block/nvme2n1 ] && [ $n -lt 60 ]; do sleep 1; n=$((n+1)); done
mdev -s
ls /dev/nvme*n1 /dev/binder 2>&1 | tr '\n' ' '; echo
# the NVMe controllers probe in no fixed order: find each drive by the serial qemu_test.sh gave it
for c in /sys/class/nvme/nvme*; do
  case "$(tr -d ' ' < $c/serial)" in
    sys0) SYS=/dev/${c##*/}n1;; ven0) VEN=/dev/${c##*/}n1;; apx0) APX=/dev/${c##*/}n1;;
  esac
done
echo "QEMU_DRIVES system=$SYS vendor=$VEN apex=$APX"
mkdir -p /sysroot
mount -t erofs -o ro $SYS /sysroot || fail system
mount -t erofs -o ro $VEN /sysroot/vendor || fail vendor
mount -t tmpfs tmpfs /sysroot/apex || fail apex-tmpfs
mkdir /sysroot/apex/com.android.runtime
mount -t erofs -o ro $APX /sysroot/apex/com.android.runtime || fail runtime-apex
# binderfs makes /dev/binderfs/{binder,hwbinder,vndbinder} (CONFIG_ANDROID_BINDER_DEVICES); Android's /dev/binder is a link to it
mkdir -p /dev/binderfs && mount -t binder binder /dev/binderfs || echo "QEMU_NOTE no binderfs"
for d in binder hwbinder vndbinder; do ln -sf /dev/binderfs/$d /dev/$d; done
mount --rbind /dev /sysroot/dev
mount -t proc proc /sysroot/proc
mount -t sysfs sysfs /sysroot/sys
mount -t selinuxfs selinuxfs /sysroot/sys/fs/selinux 2>&1 || echo "QEMU_NOTE no selinuxfs"
mount -t tmpfs tmpfs /sysroot/data || fail data
cp /gbos_thermal_hal /thermal_test_client /thermal_test_props /sysroot/data/
chmod 755 /sysroot/data/gbos_thermal_hal /sysroot/data/thermal_test_client /sysroot/data/thermal_test_props
mkdir -p /sysroot/data/empty /sysroot/data/fake
# the same fake tree as test_zones.cpp case 2: a skin zone with trips, a CPU zone above its defaults, a policy-only zone, a fan
f=/sysroot/data/fake
mkdir -p $f/thermal_zone0 $f/thermal_zone1 $f/thermal_zone2 $f/cooling_device0 $f/cooling_device1
echo "INT3400 Thermal" > $f/thermal_zone0/type
echo TSKN > $f/thermal_zone1/type;   echo 38050 > $f/thermal_zone1/temp
echo passive > $f/thermal_zone1/trip_point_0_type; echo 45050 > $f/thermal_zone1/trip_point_0_temp
echo hot > $f/thermal_zone1/trip_point_1_type;     echo 83050 > $f/thermal_zone1/trip_point_1_temp
echo TCPU > $f/thermal_zone2/type;   echo 112500 > $f/thermal_zone2/temp
echo critical > $f/thermal_zone2/trip_point_0_type; echo 125050 > $f/thermal_zone2/trip_point_0_temp
echo Processor > $f/cooling_device0/type; echo 0 > $f/cooling_device0/cur_state
echo Fan > $f/cooling_device1/type;       echo 3 > $f/cooling_device1/cur_state
echo "QEMU_SYSTEM_READY"

# servicemanager asks SELinux whether a process may add a service; with no policy loaded the class is unknown and every
# add is refused. Load the image's own precompiled policy as init would (the kernel stays permissive: it only has to know the classes).
P=/sysroot/vendor/etc/selinux/precompiled_sepolicy
dd if=$P of=/sysroot/sys/fs/selinux/load bs=$(wc -c < $P) count=1 2>&1 | tail -1 && echo "QEMU_POLICY_LOADED $(cat /sysroot/sys/fs/selinux/enforce 2>&1)" || echo "QEMU_NOTE policy load failed"
# no Android init here: make the system-property area libbinder waits in (see test_props.c)
chroot /sysroot /data/thermal_test_props && echo "QEMU_PROPS_OK" || echo "QEMU_NOTE property helper failed"
chroot /sysroot /system/bin/servicemanager &
SM=$!
sleep 3
kill -0 $SM 2>/dev/null && echo "QEMU_SERVICEMANAGER_UP" || { echo "QEMU_SETUP_FAIL servicemanager exited"; poweroff -f; sleep 60; }

cpu_ticks() { set -- $(cat /proc/$1/stat); echo $((${14} + ${15})); }  # utime + stime, in clock ticks

run() { # name, hal args...
  name=$1; shift
  echo "QEMU_CASE_BEGIN $name"
  GBOS_THERMAL_TRACE=1 chroot /sysroot /data/gbos_thermal_hal "$@" &
  HAL=$!
  # The client waits for the service, so this also covers the HAL's start-up; give up after 40 s.
  timeout 40 chroot /sysroot /data/thermal_test_client
  echo "QEMU_CLIENT_EXIT $?"
  # a quiet HAL burns no CPU: ticks it uses in 4 s of idling after the client is done (start-up cost under emulation is not counted)
  if kill -0 $HAL 2>/dev/null; then
    t0=$(cpu_ticks $HAL); sleep 4; t1=$(cpu_ticks $HAL)
    echo "QEMU_HAL_IDLE ticks=$((t1 - t0))"
  else
    echo "QEMU_HAL_DIED"
  fi
  kill $HAL 2>/dev/null; wait $HAL 2>/dev/null
  echo "QEMU_CASE_END $name"
}
run empty /data/empty
run fake /data/fake
run realsysfs
echo "QEMU_ALL_DONE"
poweroff -f
sleep 60
