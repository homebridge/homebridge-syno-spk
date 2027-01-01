#!/bin/sh

. "/var/packages/homebridge/target/app/source.sh"

cd "$HB_SERVICE_STORAGE_PATH"

# check for invalid package.json file
if [ -e "$HB_SERVICE_STORAGE_PATH/package.json" ]; then
  jq empty "$HB_SERVICE_STORAGE_PATH/package.json" 2>/dev/null
  if [ "$?" != 0 ]; then
    echo "ERROR: $HB_SERVICE_STORAGE_PATH/package.json is not a valid JSON file; deleting..."
    rm -rf "$HB_SERVICE_STORAGE_PATH/package.json"
    rm -rf "$HB_SERVICE_STORAGE_PATH/pnpm-lock.yaml"
    rm -rf "$HB_SERVICE_STORAGE_PATH/package-lock.json"
    rm -rf "$HB_SERVICE_STORAGE_PATH/node_modules"
  fi
fi

# remove the package-lock.json
if [ -e "$HB_SERVICE_STORAGE_PATH/package-lock.json" ]; then
  rm -rf "$HB_SERVICE_STORAGE_PATH/package-lock.json"
fi

# check for missing homebridge
if [ ! -f "$HB_SERVICE_STORAGE_PATH/node_modules/homebridge/package.json" ]; then
  echo "Re-installing homebridge..."
  npm --prefix "$HB_SERVICE_STORAGE_PATH" install --save homebridge@latest
fi

# remove homebridge-config-ui-x package from the plugins store
if [ -e "$HB_SERVICE_STORAGE_PATH/node_modules/homebridge-config-ui-x" ]; then
  rm -rf "$HB_SERVICE_STORAGE_PATH/node_modules/homebridge-config-ui-x"
fi

# plugins with native parts only load in the Node.js version they were built for, so rebuild them when it changes
# up to 4.1.2 the version was not saved - those packages used Node.js v22, which has module version 127
NODE_MODULE_VERSION="$("$HB_SERVICE_NODE_EXEC_PATH" -p process.versions.modules)"
NODE_MODULE_VERSION_FILE="$HB_SERVICE_STORAGE_PATH/node_modules/.node-module-version"
OLD_NODE_MODULE_VERSION="$(cat "$NODE_MODULE_VERSION_FILE" 2>/dev/null || echo 127)"
if [ -n "$NODE_MODULE_VERSION" ] && [ "$NODE_MODULE_VERSION" != "$OLD_NODE_MODULE_VERSION" ]; then
  # until all is done, this file has the progress, so that the next start can go on when this one is interrupted
  if [ "$(head -n 1 "$NODE_MODULE_VERSION_FILE" 2>/dev/null)" != "rebuild for $NODE_MODULE_VERSION" ]; then
    # keep the modules of an interrupted rebuild for another version, but try each of them again for this one
    OLD_MODULES="$(sed -n -e 's/^try /old /' -e '/^old /p' "$NODE_MODULE_VERSION_FILE" 2>/dev/null | sort -u)"
    printf 'rebuild for %s\n%s\n' "$NODE_MODULE_VERSION" "$OLD_MODULES" > "$NODE_MODULE_VERSION_FILE"
  fi
  # a stop only ends this script (KillMode=process), so end the running rebuild too, and give it a moment for that
  trap 'trap "" TERM; kill 0; sleep 1; exit 0' TERM
  {
    echo "The Node.js version changed, rebuilding plugins. Homebridge starts when this is done, please wait..."
    # one by one, as npm stops at the first module that fails and leaves the others broken
    # also those that were tried before, as a download that was interrupted can leave a module without its *.node file
    {
      sed -n -e 's/^try //p' -e 's/^old //p' "$NODE_MODULE_VERSION_FILE"
      find "$HB_SERVICE_STORAGE_PATH/node_modules" -name @eaDir -prune -o -type f \( -name binding.gyp -o -name '*.node' \) -print |
        sed -n 's#^\(.*/node_modules/\(@[^/]*/\)\{0,1\}[^/]*\)/.*#\1#p'
    } | sort -u | while read -r module; do
      grep -qFx "done $module" "$NODE_MODULE_VERSION_FILE" && continue
      # 2 tries at most, so that a rebuild that hangs is not repeated at every start
      tries="$(grep -cFx "try $module" "$NODE_MODULE_VERSION_FILE")"
      echo "try $module" >> "$NODE_MODULE_VERSION_FILE"
      echo "Rebuilding $module"
      { [ "$tries" -lt 2 ] && npm --prefix "$HB_SERVICE_STORAGE_PATH" rebuild "$module" < /dev/null; } ||
        echo "ERROR: Could not rebuild $module. If the plugin that uses it does not load, re-install that plugin."
      echo "done $module" >> "$NODE_MODULE_VERSION_FILE"
    done
    echo "$NODE_MODULE_VERSION" > "$NODE_MODULE_VERSION_FILE"
    echo "Finished rebuilding plugins."
  } >> "$HB_SERVICE_STORAGE_PATH/homebridge.log" 2>&1 &
  wait "$!"
  trap - TERM
fi

exec "$HB_SERVICE_NODE_EXEC_PATH" "$HB_SERVICE_EXEC_PATH" run -I -U "$HB_SERVICE_STORAGE_PATH" -P "$HB_SERVICE_STORAGE_PATH/node_modules" --strict-plugin-resolution
