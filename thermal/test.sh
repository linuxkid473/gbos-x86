#!/bin/sh
# Host test for the thermal HAL's sysfs logic (zones.cpp) against fake /sys/class/thermal trees.
# Needs only a C++17 compiler on the machine (c++ / clang++ / g++); no Android, no Docker.
set -eu
D=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CXX=${CXX:-c++}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
$CXX -std=c++17 -O1 -Wall -Wextra -Werror -I"$D" "$D/zones.cpp" "$D/test_zones.cpp" -o "$T/test_zones"
"$T/test_zones" "$T/tree" | tee "$T/out"
grep -q THERMAL_ZONES_TEST_PASS "$T/out"
