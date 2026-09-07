#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Toshith Yadav
# Usage: work/set-sp12-builtin.sh /path/to/linux

set -euo pipefail

tree=${1:-/home/ice/cybermyth/SP12/linux}
cd "$tree"
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

cfg=./scripts/config

# --- Parent subsystems -------------------------------------------------------
# A tristate child can never exceed its parent, so these must go built-in first
# or every driver below them silently stays =m. Ubuntu ships them as modules.
parents=(
    SOUND SND SND_PCM SND_TIMER SND_JACK SND_HRTIMER
    RPMSG
    IIO IIO_BUFFER IIO_TRIGGER
    SPMI MFD_SPMI_PMIC
    MEDIA_SUPPORT MEDIA_CONTROLLER VIDEO_DEV
    DRM_EXEC DRM_GPUVM DRM_SCHED
    SOUNDWIRE_GENERIC_ALLOCATION
    QCOM_SMEM
    PHY_QCOM_QMP
)

# --- "depends on X || X=n" gatekeepers ---------------------------------------
# Kconfig caps a driver at =m if any symbol in that idiom is itself =m, so these
# must be built in or DRM_MSM, UFS and the remoteproc stack silently stay modules.
# UFS matters most: its own Kconfig warns against building it modular when root
# lives on a UFS device, which is exactly this tablet's internal disk.
gatekeepers=(
    QCOM_AOSS_QMP QCOM_LLCC QCOM_OCMEM
    RPMB
    NVMEM_QCOM_QFPROM
    RPMSG_QCOM_SMD QCOM_SYSMON
)

# --- Boot-critical: internal UFS storage and display -------------------------
# Built in so the kernel can mount root without relying on initramfs modules.
storage=(
    SCSI_UFSHCD SCSI_UFSHCD_PLATFORM SCSI_UFS_QCOM SCSI_UFS_HWMON
    PHY_QCOM_QMP_UFS
)

display=(
    DRM_MSM DRM_PANEL_EDP DRM_DISPLAY_HELPER PHY_QCOM_EDP
    BACKLIGHT_CLASS_DEVICE
)

# --- Type Cover keyboard + trackpad: Surface Aggregator over UART/serdev ------
# DTS: embedded-controller { compatible = "microsoft,surface-sam"; } on uart14,
# IRQ via tlmm GPIO91. Needs the serdev bus built in for the UART to bind.
sam=(
    SERIAL_DEV_BUS SERIAL_DEV_CTRL_TTYPORT SERIAL_QCOM_GENI SERIAL_QCOM_GENI_CONSOLE
    SURFACE_PLATFORMS SURFACE_AGGREGATOR SURFACE_AGGREGATOR_BUS
    SURFACE_AGGREGATOR_REGISTRY SURFACE_AGGREGATOR_HUB SURFACE_AGGREGATOR_CDEV
    SURFACE_AGGREGATOR_TABLET_SWITCH SURFACE_HID SURFACE_HID_CORE SURFACE_KBD
    SURFACE_DTX RTC_DRV_SURFACE
    HID HID_GENERIC HID_MULTITOUCH INPUT_EVDEV
)

# --- Battery / charger / power: via PMIC GLINK, not the x86 Surface path ------
# DTS uses pmic_glink endpoints; battery reporting comes from qcom_battmgr.
power=(
    QCOM_PMIC_GLINK BATTERY_QCOM_BATTMGR UCSI_PMIC_GLINK TYPEC TYPEC_UCSI
    QCOM_SPMI_ADC5 QCOM_SPMI_TEMP_ALARM REGULATOR_QCOM_SPMI
    ARM_SCMI_PROTOCOL ARM_SCMI_CPUFREQ ARM_SCMI_PERF_DOMAIN ARM_SCMI_POWER_DOMAIN
    CPU_FREQ CPU_FREQ_GOV_SCHEDUTIL
)

# --- Thermal: built in so overheat protection is active from early boot ------
# Safety-critical. A thermal driver that fails to load as a module leaves the
# SoC with no passive cooling path.
thermal=(
    THERMAL THERMAL_OF THERMAL_GOV_STEP_WISE THERMAL_GOV_POWER_ALLOCATOR
    CPU_THERMAL DEVFREQ_THERMAL QCOM_TSENS QCOM_SPMI_ADC_TM5
)

# --- Wi-Fi: ath12k WCN7850 over AHB/QMI, needs remoteproc + QRTR -------------
wifi=(
    CFG80211 MAC80211 ATH12K ATH12K_AHB
    QRTR QRTR_SMD QCOM_QMI_HELPERS MHI_BUS
    QCOM_Q6V5_PAS QCOM_MDT_LOADER RPMSG_QCOM_GLINK RPMSG_QCOM_GLINK_SMEM
    QCOM_RPROC_COMMON REMOTEPROC
)

# --- Bluetooth: QCA over serdev UART ----------------------------------------
bluetooth=(
    BT BT_HCIUART BT_HCIUART_QCA BT_QCA BT_HCIUART_SERDEV BT_BREDR BT_LE
)

# --- Audio: audioreach/QDSP6 + SoundWire WSA8845 speakers, VA/WSA macros -----
# Speaker gain limits live in the upstream wsa884x driver and are NOT modified.
audio=(
    SND_SOC SND_SOC_QCOM SND_SOC_QCOM_COMMON SND_SOC_SC8280XP
    SND_SOC_QDSP6 SND_SOC_QDSP6_APM SND_SOC_QDSP6_PRM SND_SOC_QDSP6_ROUTING
    SOUNDWIRE SOUNDWIRE_QCOM
    SND_SOC_WSA884X SND_SOC_WCD939X SND_SOC_WCD939X_SDW
    SND_SOC_LPASS_WSA_MACRO SND_SOC_LPASS_VA_MACRO
    SND_SOC_LPASS_TX_MACRO SND_SOC_LPASS_RX_MACRO
    SND_SOC_DMIC QCOM_APR
)

# --- Video decode ------------------------------------------------------------
video=(VIDEO_QCOM_IRIS)

all=("${parents[@]}" "${gatekeepers[@]}" "${storage[@]}" "${display[@]}" "${sam[@]}" "${power[@]}"
     "${thermal[@]}" "${wifi[@]}" "${bluetooth[@]}" "${audio[@]}" "${video[@]}")

printf 'Forcing %d symbols to built-in...\n' "${#all[@]}"
for sym in "${all[@]}"; do
    $cfg --enable "$sym"
done

printf 'Re-resolving dependencies with olddefconfig...\n'
make olddefconfig >/dev/null 2>&1

# --- Verify: report anything that did not end up built in --------------------
printf '\n%-42s %s\n' "SYMBOL" "RESULT"
printf '%-42s %s\n' "------" "------"
fail=0
for sym in "${all[@]}"; do
    val=$(grep -E "^CONFIG_$sym=" .config | cut -d= -f2 || true)
    case "$val" in
        y) ;;
        m) printf '%-42s %s\n' "CONFIG_$sym" "MODULE (dependency forced =m)"; fail=$((fail+1)) ;;
        *) printf '%-42s %s\n' "CONFIG_$sym" "NOT SET (unmet dependency)";    fail=$((fail+1)) ;;
    esac
done

if [ "$fail" -eq 0 ]; then
    printf '\nRESULT: PASS -- all %d symbols are built-in\n' "${#all[@]}"
else
    printf '\nRESULT: %d symbol(s) not built-in (listed above)\n' "$fail"
fi
