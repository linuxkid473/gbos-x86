#!/usr/bin/env python3
"""Patch drivers/power/supply/surface_battery.c so energy-unit Surface batteries
also expose HEALTH, CURRENT_NOW, CHARGE_FULL_DESIGN, CHARGE_FULL, and CHARGE_NOW
for Android's healthd / BatteryManager."""

import sys

if len(sys.argv) != 2:
    sys.exit('usage: surface_battery_android.py <surface_battery.c>')
path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    s = f.read()

if 'SPWR_ANDROID_CHARGE_PROPS' in s:
    print('surface: surface_battery Android props already applied')
    sys.exit(0)

# 1. Include linux/math64.h for div_u64
inc_anchor = '#include <linux/kernel.h>\n'
assert inc_anchor in s, 'linux/kernel.h anchor not found'
if '#include <linux/math64.h>' not in s:
    s = s.replace(inc_anchor, inc_anchor + '#include <linux/math64.h>\n', 1)

# 2. Add HEALTH + CHARGE/CURRENT props to spwr_battery_props_eng[] (and HEALTH to _chg[])
chg_anchor = '\tPOWER_SUPPLY_PROP_STATUS,\n\tPOWER_SUPPLY_PROP_PRESENT,\n'
assert s.count(chg_anchor) == 2, f'expected 2 prop tables, got {s.count(chg_anchor)}'
s = s.replace(
    chg_anchor,
    '\tPOWER_SUPPLY_PROP_STATUS,\n\tPOWER_SUPPLY_PROP_HEALTH,\n\tPOWER_SUPPLY_PROP_PRESENT,\n',
)

eng_anchor = '\tPOWER_SUPPLY_PROP_ENERGY_NOW,\n'
assert s.count(eng_anchor) == 1, 'ENERGY_NOW anchor not found'
s = s.replace(
    eng_anchor,
    eng_anchor +
    '\t/* SPWR_ANDROID_CHARGE_PROPS: derived uA/uAh for Android healthd */\n'
    '\tPOWER_SUPPLY_PROP_CURRENT_NOW,\n'
    '\tPOWER_SUPPLY_PROP_CHARGE_FULL_DESIGN,\n'
    '\tPOWER_SUPPLY_PROP_CHARGE_FULL,\n'
    '\tPOWER_SUPPLY_PROP_CHARGE_NOW,\n',
    1,
)

# 3. Add HEALTH getter + unit conversion for CURRENT_NOW and CHARGE_* when power_unit == mW
status_case = '\tcase POWER_SUPPLY_PROP_STATUS:\n\t\tval->intval = spwr_battery_prop_status(bat);\n\t\tbreak;\n'
assert status_case in s, 'PROP_STATUS case not found'
s = s.replace(
    status_case,
    status_case +
    '\n\tcase POWER_SUPPLY_PROP_HEALTH:\n'
    '\t\tval->intval = POWER_SUPPLY_HEALTH_GOOD;\n'
    '\t\tbreak;\n',
    1,
)

old_getters = '''\tcase POWER_SUPPLY_PROP_CURRENT_NOW:
\tcase POWER_SUPPLY_PROP_POWER_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.present_rate);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN:
\tcase POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN:
\t\tvalue = get_unaligned_le32(&bat->bix.design_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_FULL:
\tcase POWER_SUPPLY_PROP_ENERGY_FULL:
\t\tvalue = get_unaligned_le32(&bat->bix.last_full_charge_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_NOW:
\tcase POWER_SUPPLY_PROP_ENERGY_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.remaining_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;'''

new_getters = '''\tcase POWER_SUPPLY_PROP_CURRENT_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.present_rate);
\t\tif (value == SPWR_BATTERY_VALUE_UNKNOWN) {
\t\t\tstatus = -ENODATA;
\t\t} else if (get_unaligned_le32(&bat->bix.power_unit) == SAM_BATTERY_POWER_UNIT_mW) {
\t\t\tu32 volt = get_unaligned_le32(&bat->bst.present_voltage);
\t\t\tif (!volt || volt == SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\t\tvolt = get_unaligned_le32(&bat->bix.design_voltage);
\t\t\tif (volt && volt != SPWR_BATTERY_VALUE_UNKNOWN) {
\t\t\t\tint ua = (int)div_u64((u64)value * 1000000ULL, volt);
\t\t\t\tif (get_unaligned_le32(&bat->bst.state) & SAM_BATTERY_STATE_DISCHARGING)
\t\t\t\t\tua = -ua;
\t\t\t\tval->intval = ua;
\t\t\t} else {
\t\t\t\tstatus = -ENODATA;
\t\t\t}
\t\t} else {
\t\t\tval->intval = value * 1000;
\t\t}
\t\tbreak;

\tcase POWER_SUPPLY_PROP_POWER_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.present_rate);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN:
\t\tvalue = get_unaligned_le32(&bat->bix.design_cap);
\t\tif (value == SPWR_BATTERY_VALUE_UNKNOWN) {
\t\t\tstatus = -ENODATA;
\t\t} else if (get_unaligned_le32(&bat->bix.power_unit) == SAM_BATTERY_POWER_UNIT_mW) {
\t\t\tu32 volt = get_unaligned_le32(&bat->bix.design_voltage);
\t\t\tif (volt && volt != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\t\tval->intval = (int)div_u64((u64)value * 1000000ULL, volt);
\t\t\telse
\t\t\t\tstatus = -ENODATA;
\t\t} else {
\t\t\tval->intval = value * 1000;
\t\t}
\t\tbreak;

\tcase POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN:
\t\tvalue = get_unaligned_le32(&bat->bix.design_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_FULL:
\t\tvalue = get_unaligned_le32(&bat->bix.last_full_charge_cap);
\t\tif (value == SPWR_BATTERY_VALUE_UNKNOWN) {
\t\t\tstatus = -ENODATA;
\t\t} else if (get_unaligned_le32(&bat->bix.power_unit) == SAM_BATTERY_POWER_UNIT_mW) {
\t\t\tu32 volt = get_unaligned_le32(&bat->bix.design_voltage);
\t\t\tif (volt && volt != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\t\tval->intval = (int)div_u64((u64)value * 1000000ULL, volt);
\t\t\telse
\t\t\t\tstatus = -ENODATA;
\t\t} else {
\t\t\tval->intval = value * 1000;
\t\t}
\t\tbreak;

\tcase POWER_SUPPLY_PROP_ENERGY_FULL:
\t\tvalue = get_unaligned_le32(&bat->bix.last_full_charge_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;

\tcase POWER_SUPPLY_PROP_CHARGE_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.remaining_cap);
\t\tif (value == SPWR_BATTERY_VALUE_UNKNOWN) {
\t\t\tstatus = -ENODATA;
\t\t} else if (get_unaligned_le32(&bat->bix.power_unit) == SAM_BATTERY_POWER_UNIT_mW) {
\t\t\tu32 volt = get_unaligned_le32(&bat->bix.design_voltage);
\t\t\tif (volt && volt != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\t\tval->intval = (int)div_u64((u64)value * 1000000ULL, volt);
\t\t\telse
\t\t\t\tstatus = -ENODATA;
\t\t} else {
\t\t\tval->intval = value * 1000;
\t\t}
\t\tbreak;

\tcase POWER_SUPPLY_PROP_ENERGY_NOW:
\t\tvalue = get_unaligned_le32(&bat->bst.remaining_cap);
\t\tif (value != SPWR_BATTERY_VALUE_UNKNOWN)
\t\t\tval->intval = value * 1000;
\t\telse
\t\t\tstatus = -ENODATA;
\t\tbreak;'''

assert old_getters in s, 'getters anchor not found in surface_battery.c'
s = s.replace(old_getters, new_getters, 1)

with open(path, 'w', encoding='utf-8') as f:
    f.write(s)
print('surface: patched surface_battery.c for Android HEALTH/CURRENT_NOW/CHARGE_*')
