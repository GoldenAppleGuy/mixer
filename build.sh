#!/bin/bash
# Builds Mixer for all three package schemes into packages/:
#   rootless (iphoneos-arm64, /var/jb), roothide (iphoneos-arm64e, .jbroot) and rootful (iphoneos-arm, /).
# Uses $THEOS (default /opt/theos) and, for roothide, roothide's Theos fork in $THEOS_ROOTHIDE
# (default ~/theos-roothide, from https://github.com/roothide/theos). Compiler overrides (TARGET_CC etc.) are passed through.
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-/opt/theos}"
ROOTHIDE="${THEOS_ROOTHIDE:-$HOME/theos-roothide}"
rm -rf packages
make clean >/dev/null
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
make clean >/dev/null
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=
make clean THEOS="$ROOTHIDE" >/dev/null
make package FINALPACKAGE=1 THEOS="$ROOTHIDE" THEOS_PACKAGE_SCHEME=roothide
make clean >/dev/null
ls -1 packages
