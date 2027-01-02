#!/usr/bin/env python3
"""Make a replacement-kernel .config for a Whiskey Lake laptop (i5-8365U, UHD 620).

  configure_whl.py RECOVERY_KERNEL.config OUT.config

Starts from the Googlebook recovery kernel's embedded config and applies the
overrides below, adapted from GBRUNCH's AMD replacement-kernel profile
(tools/build_amd_replacement_kernel.py). Run `make olddefconfig` afterwards.
"""
import re
import sys

OVERRIDES = {
    'LOCALVERSION': '"-gbos-whl"', 'LOCALVERSION_AUTO': 'n',
    # Gen9.5 graphics: xe.ko only supports Gen12+, so build i915.
    'DRM_I915': 'm', 'DRM_SIMPLEDRM': 'y', 'SYSFB_SIMPLEFB': 'y',
    # Let rebuilt modules use any export (GBRUNCH found the trimmed list too small).
    'TRIM_UNUSED_KSYMS': 'n', 'MODULE_SIG_PROTECT': 'n', 'MODULE_SIG_PROTECT_LIST': '""',
    # No Rust toolchain is pinned here, so use the C binder like GBRUNCH.
    'RUST': 'n', 'ANDROID_BINDER_IPC': 'y', 'ANDROID_BINDERFS': 'y',
    'ANDROID_BINDER_DEVICES': '"binder,hwbinder,vndbinder"', 'DMABUF_HEAPS_SYSTEM': 'y',
    # Smaller, faster build.
    'DEBUG_INFO_NONE': 'y', 'DEBUG_INFO': 'n', 'DEBUG_INFO_BTF': 'n',
    'DEBUG_INFO_BTF_MODULES': 'n', 'IKHEADERS': 'n',
    'DEBUG_INFO_DWARF4': 'n', 'DEBUG_INFO_DWARF5': 'n', 'DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT': 'n',
    # Boot-critical laptop hardware built in.
    'BLK_DEV_NVME': 'y', 'NVME_CORE': 'y', 'SATA_AHCI': 'y', 'ATA': 'y',
    'SCSI': 'y', 'BLK_DEV_SD': 'y',
    'USB_XHCI_HCD': 'y', 'USB_XHCI_PCI': 'y', 'USB_STORAGE': 'y', 'USB_UAS': 'y',
    'HID_GENERIC': 'y', 'USB_HID': 'y', 'HID_MULTITOUCH': 'y',
    'I2C_HID': 'y', 'I2C_HID_ACPI': 'y', 'I2C_DESIGNWARE_CORE': 'y', 'I2C_DESIGNWARE_PLATFORM': 'y',
    'PINCTRL_CANNONLAKE': 'y', 'KEYBOARD_ATKBD': 'y', 'MOUSE_PS2': 'y',
    'BLK_DEV_DM': 'y', 'DM_VERITY': 'y', 'EXT4_FS': 'y', 'EROFS_FS': 'y',
    # Intel Wi-Fi (the Latitude 5300 has a CNVi 9560, 8086:9df0).
    'CFG80211': 'm', 'MAC80211': 'm', 'WLAN_VENDOR_INTEL': 'y', 'IWLWIFI': 'm', 'IWLMVM': 'm',
    # Battery/AC: Google builds these as modules, which won't load on this kernel.
    # ACPI_SBS: Smart Battery System (ACPI0001/ACPI0002), how an Apple MacBookAir8,1 reports its battery.
    'ACPI_BATTERY': 'y', 'ACPI_AC': 'y', 'ACPI_SBS': 'y',
    # Touchpad: the I2C controllers (8086:9de8/9de9) are LPSS PCI devices. Without this the touchpad
    # is only its PS/2 fallback (no scrolling or gestures).
    'MFD_INTEL_LPSS': 'y', 'MFD_INTEL_LPSS_PCI': 'y',
    # Audio: legacy HDA + Realtek ALC3254 (ALC269 family) + HDMI, instead of Google's SOF modules.
    # Needs snd_intel_dspcfg.dsp_driver=1 on the cmdline (isa_emu_patch/debug_cmdline.txt). The internal
    # mic is on the codec (pin 0x12), so it works with this driver too.
    'SND_HDA_INTEL': 'y', 'SND_HDA_GENERIC': 'y', 'SND_HDA_CODEC_REALTEK': 'y', 'SND_HDA_CODEC_ALC269': 'y',
    'SND_HDA_CODEC_HDMI': 'y', 'SND_HDA_CODEC_HDMI_INTEL': 'y', 'SND_HDA_I915': 'y',
    # Pin overrides from gbos.cfg (HDA_PINS, usb/hwdetect.sh): /sys/class/sound/hwCxDy/{user_pin_configs,reconfig}.
    # The driver is built in, so its patch= / model= module options cannot be given through MODOPTS.
    'SND_HDA_RECONFIG': 'y', 'SND_HDA_HWDEP': 'y',
    # Bluetooth: the 9560's Bluetooth is USB (8087:0aaa); Google's kernel only has PCIe Bluetooth.
    'BT_HCIBTUSB': 'm', 'BT_HCIBTUSB_AUTOSUSPEND': 'y',
    # KernelSU (tiann/KernelSU, GPL-2.0) built into the kernel: root for apps, driven by the
    # official manager app. kernel/kernelsu/apply.sh puts the sources in drivers/kernelsu.
    # KSU_X86_PATCH_SYSCALL_DISPATCHER: since 6.9 x86 dispatches syscalls through a switch
    # statement (arch/x86/entry/syscall_64.c), so patching sys_call_table[] has no effect;
    # with this option KernelSU patches the x64_sys_call dispatcher itself at runtime
    # (upstream's mechanism, no kernel source patch needed).
    'KSU': 'y',
    'KSU_X86_PATCH_SYSCALL_DISPATCHER': 'y',
}

# Generic Intel gen6+ laptop support (kernel #31). Everything is a module, loaded at boot by modalias coldplug
# (usb/hwdetect.sh), so one image covers many machines. The Latitude 5300 built-ins above stay built in.
GENERIC = {}
def _m(*names):
    for n in names:
        GENERIC[n] = 'm'
def _y(*names):
    for n in names:
        GENERIC[n] = 'y'
def _n(*names):
    for n in names:
        GENERIC[n] = 'n'
# Screen reader for the stage0 boot menu and installer (usb/a11y/, tools/fetch_a11y_tools.sh): Speakup built in with the userspace
# "soft" synthesizer (/dev/softsynth, driven by espeakup); selected by speakup.synth=soft on the command line. Needs the console (VT).
_y('ACCESSIBILITY', 'SPEAKUP', 'SPEAKUP_SYNTH_SOFT')
# Wi-Fi: Intel (old DVM + new MVM), Realtek, MediaTek, Qualcomm Atheros, Broadcom.
_y('WLAN_VENDOR_REALTEK', 'WLAN_VENDOR_MEDIATEK', 'WLAN_VENDOR_ATH', 'WLAN_VENDOR_BROADCOM', 'WLAN_VENDOR_MARVELL')
# Marvell 88W8897 (Surface Pro 4/Book, PCIe 11ab:2b38; firmware mrvl/pcie8897_uapsta.bin, picked up by fw_wanted.py).
# MWIFIEX_SDIO: Google Pixelbook (2017, "Eve") Wi-Fi is an SDIO 88W8897 (UNCONFIRMED): hwdetect shows no network device on PCI or USB.
_m('MWIFIEX', 'MWIFIEX_PCIE', 'MWIFIEX_USB', 'MWIFIEX_SDIO')
_m('IWLDVM', 'RTW88', 'RTW88_PCI', 'RTW88_8822BE', 'RTW88_8822CE', 'RTW88_8723DE', 'RTW88_8821CE',
   'RTW89', 'RTW89_PCI', 'RTW89_8852AE', 'RTW89_8852BE', 'RTW89_8852BTE', 'RTW89_8852CE', 'RTW89_8851BE', 'RTW89_8922AE',
   'MT76_CORE', 'MT7921E', 'MT7921U', 'MT7925E', 'MT7615E', 'MT76x2E',
   'ATH10K', 'ATH10K_PCI', 'ATH11K', 'ATH11K_PCI', 'ATH12K', 'BRCMFMAC')
# BRCMFMAC_PCIE is a Kconfig bool: =m leaves it off. BRCMFMAC_USB (a bool too) stays off: the driver waits without a limit for a helper module
# (brcmfmac-wcc, -cyw or -bca) that usb/hwdetect.sh loads only for a PCIe card, and unplugging the device then blocks its USB hub.
_y('BRCMFMAC_PCIE')
_n('BRCMFMAC_USB')
# Bluetooth (USB btusb covers Intel/Realtek/MediaTek/Qualcomm/Broadcom; Intel 8087:* on USB, newer on PCIe).
_m('BT_INTEL', 'BT_RTL', 'BT_MTK', 'BT_QCA', 'BT_BCM', 'BT_INTEL_PCIE', 'BT_HCIBTUSB')
_y('BT_HCIBTUSB_BCM', 'BT_HCIBTUSB_MTK', 'BT_HCIBTUSB_RTL', 'BT_HCIBTUSB_INTEL')
# Apple T2 Macs (kernel/t2linux/apply.sh): BCE core/DMA, VHCI (keyboard, trackpad), audio, AVE (video encoder), Apple SMC (fan,
# sensors, charge limit); the HID drivers of the keyboard and the trackpad.
_m('T2BCE_CORE', 'T2BCE_DMA', 'T2BCE_VHCI', 'T2BCE_AUDIO', 'T2BCE_AVE', 'SENSORS_APPLESMC')
_y('HID_APPLE', 'HID_MAGICMOUSE')
# Graphics/brightness: i915 handles gen6..Raptor Lake; ACPI video + backlight class give brightness keys.
_m('DRM_I915')
_y('ACPI_VIDEO', 'BACKLIGHT_CLASS_DEVICE', 'DRM_I915_BACKLIGHT_HELPER')
_m('DRM_XE', 'DRM_ACCEL_IVPU')  # Lunar Lake / Arrow Lake GPU and Intel NPU (intel_vpu)
# Touchpad / keyboard / sensors / ISH
_y('PINCTRL_AMD', 'PINCTRL_INTEL', 'PINCTRL_SUNRISEPOINT', 'PINCTRL_ICELAKE', 'PINCTRL_TIGERLAKE', 'PINCTRL_ALDERLAKE',
   'PINCTRL_METEORLAKE', 'PINCTRL_JASPERLAKE', 'PINCTRL_ELKHARTLAKE', 'PINCTRL_LAKEFIELD', 'PINCTRL_GEMINILAKE',
   'PINCTRL_BROXTON', 'PINCTRL_CEDARFORK', 'PINCTRL_EMMITSBURG', 'PINCTRL_LEWISBURG', 'PINCTRL_TIGERLAKE',
   'INTEL_PCH_THERMAL', 'SERIAL_8250_DW', 'SPI_PXA2XX', 'SPI_PXA2XX_PCI')
_m('INTEL_ISH_HID', 'INTEL_ISH_HOST', 'HID_RMI', 'RMI4_CORE', 'RMI4_I2C', 'RMI4_SMB',
   'MOUSE_ELAN_I2C', 'MOUSE_SYNAPTICS_I2C', 'HID_SENSOR_HUB', 'I2C_I801', 'I2C_SMBUS',
   'HID_ALPS', 'HID_GOOGLE_HAMMER', 'INPUT_SPARSEKMAP')
# PS/2 touchpad protocol extensions and RMI4 functions are bools built into psmouse / rmi4_core: =m is invalid for them (olddefconfig
# warned "symbol value 'm' invalid"; Synaptics and F11/F12/F30 only came out as y through their Kconfig defaults). Elantech is off by
# default: an Elan PS/2 pad then falls back to "PS/2 Logitech Wheel Mouse" (relative motion only, no two-finger scrolling, no
# gestures), likely the ThinkPad X380 Yoga's (LEN2034; no synaptics: line in kmsg although MOUSE_PS2_SYNAPTICS=y). Pads that
# offer SMBus host notify are then driven by elan_i2c over SMBus, which needs both *_SMBUS options (elantech.c warns otherwise).
_y('MOUSE_PS2_SYNAPTICS', 'MOUSE_PS2_ELANTECH', 'MOUSE_PS2_ELANTECH_SMBUS', 'MOUSE_ELAN_I2C_SMBUS',
   'RMI4_F11', 'RMI4_F12', 'RMI4_F30')
# Accelerometer/gyro/ALS/hinge angle behind the Intel ISH sensor hub (2-in-1 auto-rotate): hid_sensor_hub loaded but no IIO sensor driver
# was built (Latitude 5300 2-in-1 report: auto-rotate does not work).
_y('IIO', 'IIO_BUFFER', 'IIO_TRIGGER', 'IIO_TRIGGERED_BUFFER', 'IIO_KFIFO_BUF')
_m('HID_SENSOR_IIO_COMMON', 'HID_SENSOR_IIO_TRIGGER', 'HID_SENSOR_ACCEL_3D', 'HID_SENSOR_GYRO_3D', 'HID_SENSOR_MAGNETOMETER_3D',
   'HID_SENSOR_ALS', 'HID_SENSOR_PROX', 'HID_SENSOR_INCLINOMETER_3D', 'HID_SENSOR_DEVICE_ROTATION', 'HID_SENSOR_CUSTOM_SENSOR')
# Intel Touch Host Controller (Lunar Lake and newer laptops put keyboard/touchpad/touch behind it:
# QuickI2C = HID-over-I2C, QuickSPI = HID-over-SPI; PCI 8086:a848/a84a and a849/a84b on Lunar Lake).
_m('INTEL_THC_HID', 'INTEL_QUICKSPI', 'INTEL_QUICKI2C')
# Microsoft Surface Laptop 7 (Intel, Lunar Lake). Keyboard, battery, fan and sensors sit behind the Surface Aggregator Module (SAM):
# a UART serdev device (ACPI MSHW0084) whose wakeup IRQ is a GPIO on the Lunar Lake pin controller. Lunar Lake is handled by the generic
# intel-pinctrl platform driver (ACPI INTC105F); PINCTRL_METEORLAKE does not cover it. Google's config has SERIAL_8250_RUNTIME_UARTS=0,
# which makes serial8250_init() return early, so no 8250 UART (and no SAM) can ever register: 4 is the upstream default.
# IWLMLD: the Wi-Fi 7 BE201 of Lunar Lake only has an entry in the MLD device table (else "No config found for PCI dev a840/00e4", -22).
# The RT1320 amp / RT721 jack codec are modules in Google's config already; listed so --check notices if they ever disappear.
# Same values as the kernel that ran on the hardware (PINCTRL_INTEL_PLATFORM was a module there).
_y('SERIAL_DEV_BUS', 'SURFACE_PLATFORMS', 'SURFACE_AGGREGATOR_BUS')
_m('PINCTRL_INTEL_PLATFORM', 'SURFACE_AGGREGATOR', 'SURFACE_AGGREGATOR_REGISTRY', 'SURFACE_AGGREGATOR_HUB', 'SURFACE_AGGREGATOR_TABLET_SWITCH', 'SURFACE_HID_CORE', 'SURFACE_HID',
   'BATTERY_SURFACE', 'CHARGER_SURFACE', 'SURFACE_PLATFORM_PROFILE', 'SENSORS_SURFACE_FAN', 'IWLMLD',
   'SND_SOC_RT1320_SDW', 'SND_SOC_RT721_SDCA_SDW')
GENERIC['SERIAL_8250_RUNTIME_UARTS'] = '4'
# Microsoft Surface Pro 5 (2017, Kaby Lake) and the other gen5/6 Surfaces, as in linux-surface's configs/surface-6.18.config:
# SURFACE_ACPI_NOTIFY: battery/AC events come from the Surface Aggregator through ACPI (SAN), else no battery status;
# SURFACE_GPE: lid wake (Pro 5 is in surface_gpe.c's DMI table); SOC_BUTTON_ARRAY + SURFACE_PRO3_BUTTON: power/volume buttons;
# HID_IPTS: touchscreen + pen (drivers/hid/ipts, added by kernel/surface/apply.sh; iptsd in usb/surface reads it).
_m('SURFACE_ACPI_NOTIFY', 'SURFACE_GPE', 'INPUT_SOC_BUTTON_ARRAY', 'SURFACE_PRO3_BUTTON', 'HID_IPTS')
# Surface Pro 8 / 9: touchscreen + pen on the Intel Touch Host Controller (drivers/hid/ithc, added by kernel/surface/apply.sh; iptsd
# reads its hidraw node like IPTS's). Confirmed on a Surface Pro 9 (issue 103).
_m('HID_ITHC')
# Surface Laptop 1/2: integrated keyboard (ACPI MSHW0096) uses surface_kbd.
# This is distinct from SURFACE_HID, which serves newer Surface generations.
_m('SURFACE_KBD')
# Intel Volume Management Device: with VMD on (many 11th gen+ laptops, no BIOS switch) the NVMe sits behind a VMD domain and is invisible
# to the installer until this root-port driver is in the kernel (HP 14s-dq2509TU, Core i3-1115G4, 8086:9a0b).
_y('VMD')
# Laptop platform drivers (hotkeys, rfkill, fan/thermal, battery thresholds). The vendor menus gate the drivers.
_y('X86_PLATFORM_DEVICES', 'X86_PLATFORM_DRIVERS_DELL', 'X86_PLATFORM_DRIVERS_HP', 'ACPI_VIDEO', 'RFKILL_INPUT')
# INTEL_PMC_CORE (s2idle/S0ix residency and the substate blockers in debugfs) depends on INTEL_PMT_TELEMETRY, which depends on
# INTEL_VSEC: with VSEC off all three were silently dropped (kernel #64 had no pmc_core; Latitude 7320 sleep work, 2026-11-29).
_m('INTEL_VSEC', 'INTEL_PMT_TELEMETRY', 'INTEL_PMT_CLASS')
# USB-C ports through the firmware's UCSI interface (ACPI USBC000/PNP0CA0; TYPEC_UCSI is built in): /sys/class/typec port roles,
# partner and power data for Android's USB HAL. HDCP 2.x over the ME firmware (MEI client b638ab7e...) for i915 on external displays.
# Both were absent through kernel #66 (Latitude 7320 boot 49: USBC000 and the HDCP MEI client had no driver).
_m('UCSI_ACPI', 'INTEL_MEI_HDCP', 'INTEL_MEI_PXP', 'INTEL_MEI_GSC_PROXY')
_y('ENERGY_MODEL')
_n('THERMAL_GOV_POWER_ALLOCATOR', 'DRM_I915_PXP')
# Side buttons of tablets and detachables that the firmware describes as a Windows button array (ACPI INT33D2/PNP0C40, GPIO
# keys: volume up/down, rotation lock). Latitude 7320 Detachable: ueventd logged "Unable to find a module for acpi:INT33D2" through
# kernel #68, so its volume buttons had no driver. gpio-keys (KEYBOARD_GPIO, built in) reports press and release, so a held key repeats.
_m('INPUT_SOC_BUTTON_ARRAY')
_m('DELL_LAPTOP', 'DELL_WMI', 'DELL_SMBIOS', 'DELL_WMI_DESCRIPTOR', 'THINKPAD_ACPI', 'HP_WMI', 'IDEAPAD_LAPTOP', 'LENOVO_YMC',
   'ASUS_WMI', 'ASUS_NB_WMI', 'ACER_WMI', 'SAMSUNG_LAPTOP', 'MSI_WMI', 'TOSHIBA_ACPI', 'SONY_LAPTOP',
   'FUJITSU_LAPTOP', 'PANASONIC_LAPTOP', 'LG_LAPTOP', 'INTEL_HID_EVENT', 'INTEL_VBTN', 'INTEL_WMI_SBL_FW_UPDATE',
   'INTEL_PMC_CORE', 'INT3400_THERMAL', 'INT340X_THERMAL', 'INTEL_RAPL', 'X86_PKG_TEMP_THERMAL', 'WMI',
   'ACPI_WMI', 'RFKILL_INPUT')
# /dev/cpu/N/msr for root tools (issue 120: firmware asserts BD PROCHOT and holds the CPU at 800 MHz; clearing bit 0 of MSR 0x1FC
# needs MSR access from userspace). Built in: msr.ko has no device table, so modalias coldplug would never load it.
_y('X86_MSR')
# Goodix I2C touchscreens (ACPI GDIX1001/1002: Chuwi MiniBook X, issue 220) and UFS storage on PCI (Intel N-series laptops with
# UFS instead of NVMe or eMMC, issue 191). UFS is built in: the installed system boots from it.
_m('TOUCHSCREEN_GOODIX')
_y('SCSI_UFSHCD', 'SCSI_UFSHCD_PCI')
# ChromeOS platforms & EC keyboard backlight (Chromebooks with UEFI, e.g. ASUS C436 / hatch).
# CHROME_PLATFORMS is a boolean menuconfig symbol, so it must be =y (setting =m caused olddefconfig to drop it).
_y('CHROME_PLATFORMS')
_m('CROS_EC', 'CROS_EC_LPC', 'CROS_EC_SPI', 'MFD_CROS_EC_DEV', 'CROS_KBD_LED_BACKLIGHT', 'CROS_EC_CHARDEV',
   'LEDS_CROS_EC', 'CHROMEOS_TBMC', 'CHROMEOS_ACPI',
   'IIO_CROS_EC_SENSORS_CORE', 'IIO_CROS_EC_SENSORS', 'IIO_CROS_EC_SENSORS_LID_ANGLE',
   'IIO_CROS_EC_LIGHT_PROX', 'IIO_CROS_EC_ACTIVITY', 'IIO_CROS_EC_ACCEL_LEGACY', 'IIO_CROS_EC_BARO')
# AMD s2idle: without amd_pmc the SoC never reaches S0i3 during suspend (amdgpu logs "Power consumption will be higher as the kernel
# has not been compiled with CONFIG_AMD_PMC", ~40% battery overnight; issue 51). Binds by ACPI id (AMDI0005..) through coldplug.
# AMD_PMF is left out: it needs AMDTEE + AMD_SFH_HID and is not required for S0i3.
_m('AMD_PMC')
# Storage / card reader / webcam / ethernet
_y('MMC', 'USB_VIDEO_CLASS')
_m('MMC_SDHCI', 'MMC_SDHCI_PCI', 'MMC_REALTEK_PCI', 'MISC_RTSX_PCI', 'MISC_RTSX_USB', 'R8169', 'E1000E', 'IGC',
   'IGB', 'R8152', 'USB_USBNET', 'USB_NET_CDCETHER', 'USB_RTL8152', 'USB_NET_AX88179_178A', 'USB_NET_CDC_NCM',
   'USB_NET_RNDIS_HOST')
# Intel IPU6 cameras (Latitude 7320: PCI 8086:9a19; front OVTI5678 and rear OVTI8856).
# Board data and sensor/VCM wiring are applied by isa_emu_patch/camera_7320.py.
# Android Camera3 integration and hardware frame capture remain separate requirements.
_y('MEDIA_PCI_SUPPORT', 'STAGING', 'STAGING_MEDIA')
_m('IPU_BRIDGE', 'VIDEO_INTEL_IPU6', 'VIDEO_INTEL_IPU7', 'USB_USBIO', 'GPIO_USBIO', 'I2C_USBIO',
   'VIDEO_OV5675', 'VIDEO_OV8856', 'VIDEO_OV02C10', 'VIDEO_DW9714', 'VIDEO_VD55G', 'INTEL_SKL_INT3472',
   'GPIO_TPS68470', 'REGULATOR_TPS68470', 'COMMON_CLK_TPS68470')
# Intel IPU3 cameras (Surface Pro 4/5/6/7, Latitude 5290 2-in-1: PCI 8086:9d32/1919; front OV5693, rear OV8865 + DW9719 AF, IR OV7251).
_m('VIDEO_IPU3_CIO2', 'VIDEO_IPU3_IMGU', 'VIDEO_OV5693', 'VIDEO_OV8865', 'VIDEO_OV7251', 'VIDEO_DW9719')
# Audio: every common HDA codec, plus SOF for machines with DMIC/SoundWire (HDA is still preferred when it works).
_m('SND_HDA_CODEC_CIRRUS', 'SND_HDA_CODEC_CS420X', 'SND_HDA_CODEC_CS421X', 'SND_HDA_CODEC_CS8409', 'SND_HDA_CODEC_CONEXANT',
   'SND_HDA_CODEC_SIGMATEL', 'SND_HDA_CODEC_VIA', 'SND_HDA_CODEC_ANALOG', 'SND_HDA_CODEC_CMEDIA', 'SND_HDA_CODEC_SI3054',
   'SND_HDA_CODEC_SENARYTECH', 'SND_HDA_CODEC_CA0132', 'SND_HDA_SCODEC_CS35L41_I2C', 'SND_HDA_SCODEC_CS35L41_SPI', 'SND_HDA_SCODEC_CS35L56_I2C',
   'SND_HDA_SCODEC_TAS2781_I2C', 'SND_HDA_SCODEC_COMPONENT')
# The Cirrus amps (CS35L41: ACPI CSC3551, CS35L56: CSC3556) sit two or four to one ACPI node; serial-multi-instantiate creates their
# I2C clients, and only then can the cs35l41/cs35l56-hda drivers above bind. Without it the speakers stay silent (issue 39: Lenovo 83KG,
# "Found 2 CSC3556 on i2c", then ueventd "Unable to find a module for acpi:CSC3556").
_m('SERIAL_MULTI_INSTANTIATE')
# Samsung Galaxy Book4 Pro/Ultra, Book5 Pro 360: four MAX98390 amps on one ACPI node; the HDA side-codec driver comes from
# kernel/max98390/apply.sh (issue 80). It selects SND_SOC_MAX98390 (regmap) and SND_HDA_SCODEC_MAX98390.
_m('SND_HDA_SCODEC_MAX98390_I2C')
_y('SND_SOC_SOF_TOPLEVEL', 'SND_SOC_SOF_INTEL_TOPLEVEL', 'SND_SOC_INTEL_MACH', 'SND_SOC_INTEL_USER_FRIENDLY_LONG_NAMES',
   'SND_SOC_SOF_HDA_LINK', 'SND_SOC_SOF_HDA_AUDIO_CODEC', 'SND_SOC_SOF_HDA_LINK_BASELINE')
_m('SND_SOC_SOF_PCI', 'SND_SOC_SOF_ACPI', 'SND_SOC_SOF_INTEL_COMMON', 'SND_SOC_SOF_ICELAKE', 'SND_SOC_SOF_TIGERLAKE',
   'SND_SOC_SOF_ELKHARTLAKE', 'SND_SOC_SOF_JASPERLAKE', 'SND_SOC_SOF_ALDERLAKE', 'SND_SOC_SOF_METEORLAKE',
   'SND_SOC_SOF_LUNARLAKE', 'SND_SOC_SOF_COMETLAKE', 'SND_SOC_SOF_CANNONLAKE', 'SND_SOC_SOF_APOLLOLAKE',
   'SND_SOC_SOF_GEMINILAKE', 'SND_SOC_SOF_HDA_PROBES', 'SOUNDWIRE', 'SOUNDWIRE_INTEL',
   'SND_SOC_INTEL_SOUNDWIRE_SOF_MACH', 'SND_SOC_INTEL_SOF_RT5682_MACH', 'SND_SOC_INTEL_SOF_SSP_AMP_MACH',
   'SND_SOC_INTEL_SOF_CS42L42_MACH', 'SND_SOC_INTEL_SOF_ES8336_MACH', 'SND_SOC_INTEL_SOF_NAU8825_MACH',
   'SND_SOC_INTEL_SOF_DA7219_MACH', 'SND_SOC_INTEL_SOF_PCM512x_MACH', 'SND_SOC_INTEL_SOF_CIRRUS_COMMON',
   'SND_SOC_INTEL_HDA_DSP_COMMON', 'SND_SOC_INTEL_SKL_HDA_DSP_GENERIC_MACH',
   'SND_SOC_INTEL_AVS', 'SND_SOC_INTEL_AVS_MACH_DA7219', 'SND_SOC_INTEL_AVS_MACH_MAX98373',
   'SND_SOC_INTEL_AVS_MACH_DMIC', 'SND_SOC_INTEL_AVS_MACH_HDAUDIO', 'SND_SOC_INTEL_AVS_MACH_PROBE',
   'SND_SOC_DMIC', 'SND_SOC_HDAC_HDMI', 'SND_SOC_RT5682_I2C', 'SND_SOC_RT5682_SDW',
   'SND_SOC_RT711_SDW', 'SND_SOC_RT711_SDCA_SDW', 'SND_SOC_RT715_SDW', 'SND_SOC_RT1308_SDW', 'SND_SOC_RT1316_SDW',
   'SND_SOC_RT1318_SDW', 'SND_SOC_RT712_SDCA_SDW', 'SND_SOC_RT722_SDCA_SDW', 'SND_SOC_MAX98357A', 'SND_SOC_MAX98373_I2C',
   'SND_SOC_MAX98390', 'SND_SOC_CS42L42', 'SND_SOC_ES8336', 'SND_SOC_NAU8825', 'SND_SOC_DA7219', 'SND_SOC_RT1011',
   'SND_SOC_RT1015', 'SND_SOC_RT1015P', 'SND_SOC_TAS2562')
# AMD built-in microphones: the DMICs hang off the audio coprocessor (ACP, PCI 1022:15e2), not the HDA codec, and register as their
# own ASoC card next to the HDA one (issue 39, Ryzen AI 7 350 / ACP 7.x: "pci devices without a driver" listed 1022:15e2).
# snd_acp_config (SND_AMD_ACP_CONFIG) decides per platform which driver takes the ACP:
#   Renoir/Cezanne/Lucienne (rev 0x01):   snd_rn_pci_acp3x + snd_acp3x_rn (card "acp")
#   Rembrandt/Phoenix (rev 0x6x):         snd_pci_acp6x + snd_acp6x_mach (card "acp6x", DMI quirk table)
#   ACP 6.3 (rev 0x63), and ACP 7.x whose BIOS sets acp-audio-config-flag to 0: snd_pci_ps + snd_ps_mach (card "acp63")
#   ACP 7.x (rev 0x70-0x72) without that ACPI property (FLAG_AMD_LEGACY_ONLY_DMIC): snd_acp_pci + snd_acp_legacy_mach ("acp-pdm-mach")
# usb/audio/gen_config.sh points InternalMic at that card's DMIC PCM. SoundWire AMD (SOUNDWIRE_AMD) stays off: DMIC only.
_m('SND_AMD_ACP_CONFIG', 'SND_SOC_AMD_RENOIR', 'SND_SOC_AMD_RENOIR_MACH', 'SND_SOC_AMD_ACP6x', 'SND_SOC_AMD_YC_MACH',
   'SND_SOC_AMD_ACP63_TOPLEVEL', 'SND_SOC_AMD_PS', 'SND_SOC_AMD_PS_MACH',
   'SND_SOC_AMD_ACP_COMMON', 'SND_SOC_AMD_ACP_PCI', 'SND_AMD_ASOC_RENOIR', 'SND_AMD_ASOC_REMBRANDT', 'SND_AMD_ASOC_ACP63',
   'SND_AMD_ASOC_ACP70', 'SND_SOC_AMD_LEGACY_MACH')

# These must come out exactly as requested after olddefconfig.
REQUIRED = ['DRM_I915', 'TRIM_UNUSED_KSYMS', 'MODULE_SIG_PROTECT', 'ANDROID_BINDER_IPC', 'BLK_DEV_NVME',
            'KSU', 'VMD', 'IPU_BRIDGE', 'VIDEO_INTEL_IPU6', 'VIDEO_IPU3_CIO2',
            'VIDEO_OV5675', 'VIDEO_OV8856', 'VIDEO_DW9714', 'VIDEO_OV5693', 'VIDEO_OV8865', 'VIDEO_DW9719',
            'INTEL_SKL_INT3472', 'GPIO_TPS68470', 'REGULATOR_TPS68470', 'COMMON_CLK_TPS68470',
            'SND_SOC_AMD_RENOIR_MACH', 'SND_SOC_AMD_YC_MACH', 'SND_SOC_AMD_PS', 'SND_SOC_AMD_PS_MACH',
            'SND_SOC_AMD_ACP_PCI', 'SND_AMD_ASOC_ACP70', 'SND_SOC_AMD_LEGACY_MACH', 'SERIAL_MULTI_INSTANTIATE',
            'MOUSE_PS2_ELANTECH', 'MOUSE_PS2_ELANTECH_SMBUS', 'MOUSE_ELAN_I2C_SMBUS',
            'SND_HDA_SCODEC_MAX98390_I2C', 'SURFACE_KBD',
            'INTEL_VSEC', 'INTEL_PMT_TELEMETRY', 'INTEL_PMC_CORE',
            'UCSI_ACPI', 'INTEL_MEI_HDCP', 'X86_MSR', 'HID_ITHC',
            'VIDEO_IPU3_CIO2', 'VIDEO_OV5693', 'VIDEO_OV8865', 'VIDEO_DW9719',
            'T2BCE_CORE', 'T2BCE_VHCI', 'T2BCE_AUDIO', 'BRCMFMAC_PCIE', 'SENSORS_APPLESMC', 'ACPI_SBS']


def parse(text):
    values = {}
    for line in text.splitlines():
        m = re.match(r'CONFIG_(\w+)=(.*)', line)
        if m:
            values[m.group(1)] = m.group(2)
            continue
        m = re.match(r'# CONFIG_(\w+) is not set', line)
        if m:
            values[m.group(1)] = 'n'
    return values


def render(values):
    return ''.join('# CONFIG_%s is not set\n' % k if v == 'n' else 'CONFIG_%s=%s\n' % (k, v)
                   for k, v in values.items())


def main():
    if sys.argv[1] == '--check':
        resolved = parse(open(sys.argv[2]).read())
        want = {**GENERIC, **OVERRIDES}  # REQUIRED names come from either table (VMD is a GENERIC one)
        bad = {k: resolved.get(k, 'n') for k in REQUIRED if resolved.get(k, 'n') != want[k]}
        missed = {k: resolved.get(k, 'n') for k, v in OVERRIDES.items() if resolved.get(k, 'n') != v}
        print('not resolved as requested:', missed or 'none')
        gmiss = sorted(k for k, v in GENERIC.items() if resolved.get(k, 'n') != v)
        print('generic symbols not resolved (dependency unmet or absent in this tree):', gmiss or 'none')
        sys.exit(1 if bad else 0)
    args = [a for a in sys.argv if a != '--generic']
    values = parse(open(args[1]).read())
    values.update(OVERRIDES)
    if '--generic' in sys.argv:
        values.update(GENERIC)
    open(args[2], 'w').write(render(values))


if __name__ == '__main__':
    main()
