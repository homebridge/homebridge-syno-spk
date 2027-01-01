#!/bin/sh

# Checks which Node.js the package uses, and when it rebuilds the plugins
# Runs the scripts from app/ (or from the folder given as $1) in a temporary folder with fake Node.js packages

APP="$(cd "${1:-$(dirname "$0")/../app}" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILED=0

# fake_node <folder> <module version>
# shellcheck disable=SC2016
fake_node() {
  mkdir -p "$1"
  printf '#!/bin/sh\n[ "$1" = "-p" ] && echo %s || echo "$0" > "%s/started"\n' "$2" "$TMP" > "$1/node"
  # npm fails for the module homebridge-bad, and hangs for the module that is named in the file "hang"
  cat > "$1/npm" << EOF
#!/bin/sh
echo "\$*" >> "$TMP/npm.log"
case "\$*" in
  *homebridge-bad) exit 1 ;;
  */"\$(cat "$TMP/hang" 2>/dev/null || echo none)") sh -c 'echo "\$\$" > "$TMP/hanging"; exec sleep 30'; exit 1 ;;
esac
EOF
  chmod +x "$1/node" "$1/npm"
}

node_pkg() {
  fake_node "$TMP/packages/Node.js_v$1/target/usr/local/bin" "$2"
}

# a system with the homebridge package, its bundled Node.js and the given Synology Node.js versions
setup() {
  rm -rf "${TMP:?}"/*
  mkdir -p "$TMP/packages/homebridge/target/app" "$TMP/packages/homebridge/shares/homebridge" "$TMP/packages/homebridge/home"
  for file in "$APP"/*; do
    [ -f "$file" ] && sed "s#/var/packages#$TMP/packages#g" "$file" > "$TMP/packages/homebridge/target/app/${file##*/}"
  done
  chmod +x "$TMP"/packages/homebridge/target/app/*.sh
  fake_node "$TMP/packages/homebridge/target/app/bin" 999
  for version in "$@"; do
    case "$version" in
      22) node_pkg 22 127 ;;
      26) node_pkg 26 147 ;;
    esac
  done
}

# plugins that an older version of the package has installed, two of them with native parts
old_plugins() {
  for plugin in homebridge homebridge-bad homebridge-good/node_modules/native; do
    mkdir -p "$TMP/packages/homebridge/shares/homebridge/node_modules/$plugin"
  done
  touch "$TMP/packages/homebridge/shares/homebridge/node_modules/homebridge-bad/binding.gyp"
  touch "$TMP/packages/homebridge/shares/homebridge/node_modules/homebridge-good/node_modules/native/binding.gyp"
  echo '{}' > "$TMP/packages/homebridge/shares/homebridge/package.json"
  echo '{}' > "$TMP/packages/homebridge/shares/homebridge/node_modules/homebridge/package.json"
}

start() {
  rm -f "$TMP/started" "$TMP/npm.log"
  "$TMP/packages/homebridge/target/app/start.sh" > /dev/null 2>&1
}

# start the package in its own process group, as systemd does, and wait until the rebuild of module $1 hangs
start_hanging() {
  echo "$1" > "$TMP/hang"
  rm -f "$TMP/started" "$TMP/npm.log" "$TMP/hanging"
  perl -e 'setpgrp; exec @ARGV' "$TMP/packages/homebridge/target/app/start.sh" > /dev/null 2>&1 &
  PID=$!
  tries=0
  while [ ! -s "$TMP/hanging" ] && [ ! -e "$TMP/started" ] && [ "$tries" -lt 50 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
}

# end everything at once, as when the NAS loses its power
power_cut() {
  kill -9 "-$PID" 2>/dev/null
  wait "$PID" 2>/dev/null
  rm -f "$TMP/hang"
}

# a stop by systemd with KillMode=process: only the script gets the signal
stop() {
  kill "$PID" 2>/dev/null
  wait "$PID" 2>/dev/null
  rm -f "$TMP/hang"
}

# add_native <folder in node_modules> <file>
add_native() {
  mkdir -p "$(dirname "$TMP/packages/homebridge/shares/homebridge/node_modules/$1/$2")"
  touch "$TMP/packages/homebridge/shares/homebridge/node_modules/$1/$2"
}

started() {
  sed -e "s#$TMP/packages/##" -e 's#/target/.*##' "$TMP/started" 2>/dev/null
}

# the modules that were rebuilt
rebuilds() {
  [ -e "$TMP/npm.log" ] && sed -n 's#.* rebuild .*/##p' "$TMP/npm.log" | sort | xargs
}

# check <text> <expected> <actual>
check() {
  if [ "$2" = "$3" ]; then
    echo "ok    $1"
  else
    echo "FAIL  $1: expected '$2', got '$3'"
    FAILED=1
  fi
}

setup 22; old_plugins; start
check "only v22: uses v22" "Node.js_v22" "$(started)"
check "only v22: no rebuild after the update" "" "$(rebuilds)"

setup 26; old_plugins; start
check "only v26: uses v26" "Node.js_v26" "$(started)"

setup; old_plugins; start
check "none: uses the bundled Node.js" "homebridge" "$(started)"

setup 22 26; old_plugins; start
check "both: uses v26" "Node.js_v26" "$(started)"
check "both: rebuilds all native modules, also when one fails" "homebridge-bad native" "$(rebuilds)"
start
check "both: no rebuild at the second start" "" "$(rebuilds)"

rm -rf "$TMP/packages/Node.js_v26"; start
check "v26 removed: uses v22" "Node.js_v22" "$(started)"
check "v26 removed: rebuilds the plugins" "homebridge-bad native" "$(rebuilds)"

setup 26; echo '{}' > "$TMP/packages/homebridge/shares/homebridge/package.json"
"$TMP/packages/homebridge/target/app/install.sh" > /dev/null 2>&1
old_plugins; start
check "new install: no rebuild at the first start" "" "$(rebuilds)"

# homebridge-bad is before native in the alphabet, and zzz is after it
setup 22 26; old_plugins; add_native zzz binding.gyp; start_hanging native; power_cut
check "interrupted: homebridge is not started" "" "$(started)"
start
check "interrupted: the next start goes on with the rest" "native zzz" "$(rebuilds)"
check "interrupted: the next start uses v26" "Node.js_v26" "$(started)"
start
check "interrupted: no rebuild when all is done" "" "$(rebuilds)"

setup 22 26; old_plugins; add_native zzz binding.gyp
start_hanging native; power_cut
start_hanging native; power_cut
start_hanging native
check "always hangs: the third start leaves it out and does the rest" "zzz" "$(rebuilds)"
check "always hangs: the third start starts homebridge" "Node.js_v26" "$(started)"
check "always hangs: the log has an error" "1" \
  "$(grep -c 'ERROR: Could not rebuild .*/native\.' "$TMP/packages/homebridge/shares/homebridge/homebridge.log")"
power_cut; start
check "always hangs: no rebuild after that" "" "$(rebuilds)"

setup 22 26; old_plugins; start_hanging native; power_cut
rm -rf "$TMP/packages/Node.js_v26"; start
check "interrupted, then back to v22: rebuilds all" "homebridge-bad native" "$(rebuilds)"

setup 22 26; old_plugins; add_native zzz binding.gyp; start_hanging native; stop
check "stop: ends the running rebuild" "ended" "$(kill -0 "$(cat "$TMP/hanging")" 2>/dev/null && echo running || echo ended)"
check "stop: homebridge is not started" "" "$(started)"
power_cut; start
check "stop: the next start goes on with the rest" "native zzz" "$(rebuilds)"

# a module with only a ready-made binary, which is gone when the download of the new one is interrupted
setup 22 26; old_plugins; add_native only-binary a.node; start_hanging only-binary; power_cut
rm "$TMP/packages/homebridge/shares/homebridge/node_modules/only-binary/a.node"
start
check "interrupted download: the next start tries it again" "only-binary" "$(rebuilds)"

setup 22 26; old_plugins; add_native only-binary a.node; start_hanging only-binary; power_cut
rm "$TMP/packages/homebridge/shares/homebridge/node_modules/only-binary/a.node"
rm -rf "$TMP/packages/Node.js_v26"; start
check "interrupted download, then back to v22: rebuilds all" "homebridge-bad native only-binary" "$(rebuilds)"
start
check "interrupted download, then back to v22: no rebuild when all is done" "" "$(rebuilds)"

setup 22 26; old_plugins
add_native only-binary build/Release/a.node
add_native only-binary build/Release/b.node
add_native subfolder src/binding.gyp
add_native @scope/scoped prebuilds/linux-x64/a.node
add_native @scope/scoped/node_modules/@other/nested lib/a.node
add_native "with space" "my build/a.node"
add_native @eaDir/thumbnail a.node
add_native only-binary/@eaDir/a.node/node_modules/index binding.gyp
add_native no-native index.js
start
check "finds modules without binding.gyp or with it in a subfolder, each once" \
  "homebridge-bad native nested only-binary scoped subfolder with space" "$(rebuilds)"
check "uses the whole path of a nested module with a scope" "1" \
  "$(grep -c 'rebuild .*/homebridge/node_modules/@scope/scoped/node_modules/@other/nested$' "$TMP/npm.log")"

exit "$FAILED"
