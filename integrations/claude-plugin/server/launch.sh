#!/bin/sh
# Starts Parrot Screen's read-only meeting server for Claude. No network, no writes.
for app in '/Applications/ParrotScreen.app' "$HOME/Applications/ParrotScreen.app" \
    "$(mdfind "kMDItemCFBundleIdentifier == 'com.lt3.parrotscreen'" 2>/dev/null | head -n 1)"; do
  if [ -x "$app/Contents/MacOS/Parrot" ]; then exec "$app/Contents/MacOS/Parrot" --mcp; fi
done
echo "Parrot Screen isn't installed. Build it with make install in the parrot-screen repo." >&2
exit 1
