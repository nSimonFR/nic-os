# "beast headset" (output only) and "beast mic" (input only) for meet-headset: BlackHole
# loopback drivers built from source so each shows once, in the right list. Each driver's
# other half is a hidden mirror device that meet-headset's bh-pipe reads or feeds by UID
# ("beast headset_2_UID", "beast mic_2_UID").
{ pkgs, lib, ... }:
let
  # renovate: datasource=github-releases depName=ExistentialAudio/BlackHole extractVersion=^v(?<version>.+)$
  version = "0.7.1";
  src = pkgs.fetchFromGitHub {
    owner = "ExistentialAudio";
    repo = "BlackHole";
    rev = "v${version}";
    hash = "sha256-kuIaoXA0K7SFPXKFHqcilTbf1zn9Ol3JYVpnkFuQEZg=";
  };
  # name, bundle, factory UUID (any fixed one), whether the visible device is the input
  driver =
    name: bundle: uuid: input:
    let
      # CoreAudio refuses a plug-in without the platform keys ("Unsupported plug-in architectures").
      plist = pkgs.writeText "Info.plist" (
        lib.generators.toPlist { escape = true; } {
          CFBundleDevelopmentRegion = "English";
          CFBundleExecutable = "BlackHole";
          CFBundleIdentifier = "fr.nsimon.${bundle}";
          CFBundleInfoDictionaryVersion = "6.0";
          CFBundleName = name;
          CFBundlePackageType = "BNDL";
          CFBundleShortVersionString = "0.7.1";
          CFBundleSignature = "????";
          CFBundleSupportedPlatforms = [ "MacOSX" ];
          CFBundleVersion = "1";
          CFPlugInFactories.${uuid} = "BlackHole_Create";
          CFPlugInTypes."443ABAB8-E7B3-491A-B985-BEB9187030DB" = [ uuid ];
          DTPlatformName = "macosx";
          LSMinimumSystemVersion = "10.13";
        }
      );
      b = lib.boolToString;
    in
    pkgs.runCommandCC "${bundle}-driver" { } ''
      c=$out/${bundle}.driver/Contents
      mkdir -p $c/MacOS
      cp ${plist} $c/Info.plist
      # Keep BlackHole's kCanBeDefault*Device=true: with false, every audio app on the Mac
      # spins on property notifications and coreaudiod stops answering (macOS 27).
      $CC -bundle -O2 -o $c/MacOS/BlackHole ${src}/BlackHole/BlackHole.c \
        -framework CoreAudio -framework CoreFoundation -framework Accelerate \
        '-DkDriver_Name="${name}"' '-DkPlugIn_BundleID="fr.nsimon.${bundle}"' \
        -DkHas_Driver_Name_Format=false '-DkDevice_Name="${name}"' '-DkDevice2_Name="${name} tap"' \
        -DkDevice_HasInput=${b input} -DkDevice_HasOutput=${b (!input)} \
        -DkDevice2_IsHidden=true -DkDevice2_HasInput=${b (!input)} -DkDevice2_HasOutput=${b input} \
        '-DkManufacturer_Name="nic-os"' -DkNumber_Of_Channels=2
    '';
  drivers = pkgs.symlinkJoin {
    name = "beast-audio-drivers";
    paths = [
      (driver "beast headset" "BeastHeadset" "7F463F79-AD74-485F-AA85-474CE685821E" false)
      (driver "beast mic" "BeastMic" "579C9EB6-DC72-4F88-9E23-3DA3AC47C0C7" true)
    ];
  };
  hal = "/Library/Audio/Plug-Ins/HAL";
in
{
  # Copied out of the store; coreaudiod restarts only when the build changed,
  # since a restart cuts running calls and resets apps' device choices.
  system.activationScripts.postActivation.text = ''
    if [ "$(cat ${hal}/.beast-audio 2>/dev/null)" != ${drivers} ]; then
      echo "installing beast audio devices..." >&2
      for d in BeastHeadset BeastMic; do
        rm -rf "${hal}/$d.driver"
        cp -RL ${drivers}/$d.driver ${hal}/
      done
      echo ${drivers} > ${hal}/.beast-audio
      killall coreaudiod 2>/dev/null || true
    fi
  '';
}
