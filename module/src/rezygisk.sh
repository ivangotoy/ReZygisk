#!/system/bin/sh

set -e

# INFO: This script gets moved to /data/adb/service.d/rezygisk.sh

# INFO: This script is utilized so that when ReZygisk is disabled, it still can clean up its
#         module.prop, making it not have traces of its old status.

MODDIR=/data/adb/modules/rezygisk

# INFO: If no disable file is present, ignore
if [ ! -f "$MODDIR/disable" ]; then
  exit 0
fi

# INFO: Resets ReZygisk's module.prop to its default state which is saved upon installation.
#         The state.json of its last boot goes too: no monitor runs while it is disabled.
cp "$MODDIR/module.prop.bak" "$MODDIR/module.prop"
rm -f /data/adb/rezygisk/state.json 2>/dev/null || true

exit 0
