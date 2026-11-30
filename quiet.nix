# Quiet, dark operation: the box sits in a bedroom and runs work overnight.
# Trades speed for noise: CPU boost off, a capped CPU fan curve, case fans
# fixed low, and every RGB light off, keyboard included.
#
# Hardware (Gigabyte B450 I AORUS PRO WIFI):
# - CPU fan: CPU_FAN header on the ITE IT8686E (pwm1/fan1). Mainline it87
#   only finds the secondary IT8792E, so this uses the out-of-tree driver.
# - Case fans + case LEDs: NZXT Smart Device V1 (USB 1e71:1714).
# - RAM (G.Skill Trident Z Neo) and board RGB: SMBus behind i2c-piix4.
{ config, pkgs, lib, ... }:

let
  # CPU fan curve as (Tctl °C, PWM 0-255) points, linear in between and flat
  # outside. Measured on this cooler: PWM 70 ≈ 850 rpm, 120 ≈ 1600 rpm,
  # 255 ≈ 3000 rpm. The cap means the CPU throttles at 95 °C instead of the
  # fan getting loud; Ryzen does that safely on its own.
  cpuFanCurve = [
    { temp = 60; pwm = 70; }
    { temp = 80; pwm = 100; }
    { temp = 90; pwm = 130; }
  ];

  curveArgs = lib.concatMapStringsSep " " (p: "${toString p.temp}:${toString p.pwm}") cpuFanCurve;

  cpuFanControl = pkgs.writeShellApplication {
    name = "cpu-fan-control";
    text = ''
      find_hwmon() {
        for h in /sys/class/hwmon/hwmon*; do
          if [ "$(cat "$h/name")" = "$1" ]; then echo "$h"; return 0; fi
        done
        echo "hwmon $1 not found" >&2
        return 1
      }

      fan="$(find_hwmon it8686)/pwm1"

      # Hand the fan back to the BIOS curve (loud but safe).
      if [ "''${1:-}" = restore ]; then
        echo 2 > "''${fan}_enable"
        exit 0
      fi

      temp="$(find_hwmon k10temp)/temp1_input"
      read -r -a points <<< "${curveArgs}"

      target_pwm() {
        local t=$1 prev_t prev_p cur_t cur_p p
        IFS=: read -r prev_t prev_p <<< "''${points[0]}"
        if (( t <= prev_t )); then echo "$prev_p"; return; fi
        for p in "''${points[@]:1}"; do
          IFS=: read -r cur_t cur_p <<< "$p"
          if (( t <= cur_t )); then
            echo $(( prev_p + (cur_p - prev_p) * (t - prev_t) / (cur_t - prev_t) ))
            return
          fi
          prev_t=$cur_t prev_p=$cur_p
        done
        echo "$prev_p"
      }

      last=0
      while true; do
        want=$(target_pwm $(( $(cat "$temp") / 1000 )))
        # Ramp up at once, down slowly, so Ryzen's temperature spikes don't
        # make the fan surge and drop.
        if (( want < last - 3 )); then want=$(( last - 3 )); fi
        last=$want
        # Resume from suspend hands the fan back to the BIOS; take it again.
        if [ "$(cat "''${fan}_enable")" != 1 ]; then echo 1 > "''${fan}_enable"; fi
        echo "$want" > "$fan"
        sleep 3
      done
    '';
  };

  # Case fans and case LEDs on the NZXT Smart Device V1. It forgets its
  # settings on power loss and sometimes on suspend, so this reruns on resume.
  nzxtQuiet = pkgs.writeShellApplication {
    name = "nzxt-quiet";
    runtimeInputs = [ pkgs.liquidctl ];
    text = ''
      liquidctl --match "Smart Device" initialize
      liquidctl --match "Smart Device" set sync speed 35
      liquidctl --match "Smart Device" set led color off
    '';
  };

  # Every OpenRGB device except the NZXT box, which nzxtQuiet handles.
  # Devices without an "off" mode (the board, the Apex 7 keyboard) get set
  # to black instead. The SDK server detects devices in the background
  # after it starts, so wait until the device list stops growing.
  rgbOff = pkgs.writeShellApplication {
    name = "rgb-off";
    runtimeInputs = [ config.services.hardware.openrgb.package pkgs.gnugrep pkgs.coreutils ];
    text = ''
      orgb() { openrgb --noautoconnect --client 127.0.0.1:${toString config.services.hardware.openrgb.server.port} "$@"; }

      prev="" stable=0
      for _ in $(seq 60); do
        cur=$(orgb -l 2>/dev/null | grep -E '^[0-9]+: ' || true)
        if [ -n "$cur" ] && [ "$cur" = "$prev" ]; then
          stable=$((stable + 1))
          if (( stable >= 3 )); then break; fi
        else
          stable=0
        fi
        prev=$cur
        sleep 2
      done
      echo "$prev"

      { echo "$prev" | grep -viE 'smart device' || true; } | sort -u | while IFS=: read -r idx name; do
        [ -n "$idx" ] || continue
        echo "turning off:$name"
        orgb -d "$idx" -m off || orgb -d "$idx" -m static -c 000000 || orgb -d "$idx" -m direct -c 000000
      done
    '';
  };

  resumeTargets = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
in
{
  # Gigabyte's ACPI tables claim the SMBus and Super I/O ports, which stops
  # i2c-piix4 (RAM/board RGB) and it87 (CPU fan) from binding. This is the
  # standard workaround from OpenRGB and the it87 driver.
  boot.kernelParams = [ "acpi_enforce_resources=lax" ];
  boot.extraModulePackages = [ config.boot.kernelPackages.it87 ];
  boot.kernelModules = [ "it87" ];

  # Boost off: all cores stay at the 3.6 GHz base clock, which cuts heat and
  # fan noise a lot. Delete this line to get boost back.
  systemd.tmpfiles.rules = [ "w /sys/devices/system/cpu/cpufreq/boost - - - - 0" ];

  systemd.services.cpu-fan-control = {
    description = "Quiet CPU fan curve";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig = {
      ExecStart = lib.getExe cpuFanControl;
      ExecStopPost = "${lib.getExe cpuFanControl} restore";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.nzxt-quiet = {
    description = "NZXT Smart Device: case fans low, LEDs off";
    wantedBy = [ "multi-user.target" ] ++ resumeTargets;
    after = resumeTargets;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe nzxtQuiet;
    };
  };

  services.hardware.openrgb.enable = true;

  systemd.services.rgb-off = {
    description = "Turn off RAM and motherboard RGB";
    wantedBy = [ "multi-user.target" ] ++ resumeTargets;
    after = [ "openrgb.service" ] ++ resumeTargets;
    requires = [ "openrgb.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe rgbOff;
    };
  };
}
