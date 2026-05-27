#!/usr/bin/env bash
set -euo pipefail

PROFILE_NAME="${1:-}"
CONF_FILE="${2:-}"
BAT_FILE="${3:-}"

ROUTER="192.168.1.1"
USER="admin"

if [ -z "$PROFILE_NAME" ] || [ -z "$CONF_FILE" ] || [ -z "$BAT_FILE" ]; then
  echo "Usage:"
  echo "  $0 <profile_name> <config.conf> <routes.bat>"
  echo
  echo "Example:"
  echo "  $0 PL ./PL.conf ./routes.bat"
  exit 1
fi

if [ ! -f "$CONF_FILE" ]; then
  echo "ERROR: Config file not found: $CONF_FILE"
  exit 1
fi

if [ ! -f "$BAT_FILE" ]; then
  echo "ERROR: Routes file not found: $BAT_FILE"
  exit 1
fi

read -rsp "Keenetic password: " PASSWORD
echo

WORKDIR="$(mktemp -d)"
SHOW_INTERFACE_FILE="$WORKDIR/show-interface.txt"
COMMANDS_FILE="$WORKDIR/commands-to-apply.txt"

export KEENETIC_ROUTER="$ROUTER"
export KEENETIC_USER="$USER"
export KEENETIC_PASSWORD="$PASSWORD"

echo "[1/6] Reading Keenetic interfaces..."

expect > "$SHOW_INTERFACE_FILE" <<'EXPECT_EOF'
set timeout 60
spawn ssh $env(KEENETIC_USER)@$env(KEENETIC_ROUTER)

expect {
    "password:" {
        send "$env(KEENETIC_PASSWORD)\r"
    }
    "(config)>" {
    }
}

expect "(config)>"
send "show interface\r"

expect "(config)>"
send "exit\r"

expect eof
EXPECT_EOF

echo "[2/6] Searching WireGuard interface by profile name: $PROFILE_NAME"

IFACE="$(awk -v profile="$PROFILE_NAME" '
  function clean(s) {
    gsub(/\r/, "", s)
    gsub(/^[[:space:]]+/, "", s)
    gsub(/[[:space:]]+$/, "", s)
    gsub(/^"/, "", s)
    gsub(/",?$/, "", s)
    return s
  }

  /^Interface, name =/ {
    line=$0
    sub(/^Interface, name = "/, "", line)
    sub(/"$/, "", line)
    iface=clean(line)
  }

  /^[[:space:]]*interface-name:/ {
    iface=clean($2)
  }

  /^[[:space:]]*"interface-name":/ {
    line=$0
    sub(/^[[:space:]]*"interface-name":[[:space:]]*/, "", line)
    iface=clean(line)
  }

  /^[[:space:]]*description:/ {
    line=$0
    sub(/^[[:space:]]*description:[[:space:]]*/, "", line)
    desc=clean(line)

    if (desc == profile && iface ~ /^Wireguard[0-9]+$/) {
      print iface
      exit
    }
  }

  /^[[:space:]]*"description":/ {
    line=$0
    sub(/^[[:space:]]*"description":[[:space:]]*/, "", line)
    desc=clean(line)

    if (desc == profile && iface ~ /^Wireguard[0-9]+$/) {
      print iface
      exit
    }
  }
' "$SHOW_INTERFACE_FILE")"

if [ -z "$IFACE" ]; then
  echo "ERROR: Could not find WireGuard interface with description: $PROFILE_NAME"
  echo
  echo "Debug: descriptions found:"
  grep -i "description" "$SHOW_INTERFACE_FILE" || true
  echo
  echo "Temporary file with show interface output:"
  echo "$SHOW_INTERFACE_FILE"
  exit 1
fi

echo "Found interface: $IFACE"

echo "[3/6] Extracting Keenetic ASC command from .conf..."

ASC_COMMAND="$(grep -i '^# Keenetic:' "$CONF_FILE" | head -n 1 | sed 's/^# Keenetic:[[:space:]]*//')"

if [ -z "$ASC_COMMAND" ]; then
  echo "ERROR: Could not find '# Keenetic:' line in config file"
  exit 1
fi

ASC_COMMAND_FIXED="$(echo "$ASC_COMMAND" | sed -E "s/^interface[[:space:]]+Wireguard[0-9]+/interface $IFACE/")"

echo "ASC command:"
echo "$ASC_COMMAND_FIXED"

echo "[4/6] Generating route commands from .bat..."

ROUTE_COUNT="$(
  awk '
    BEGIN { IGNORECASE=1; count=0 }
    $1 == "route" && toupper($2) == "ADD" && toupper($4) == "MASK" {
      count++
    }
    END { print count }
  ' "$BAT_FILE"
)"

{
  echo "$ASC_COMMAND_FIXED"

  awk -v iface="$IFACE" '
    BEGIN { IGNORECASE=1 }
    $1 == "route" && toupper($2) == "ADD" && toupper($4) == "MASK" {
      print "ip route " $3 " " $5 " " iface " auto"
    }
  ' "$BAT_FILE" | sort -u

  echo "system configuration save"
  echo "exit"
} > "$COMMANDS_FILE"

echo
echo "Generated commands:"
echo "-------------------"
cat "$COMMANDS_FILE"
echo "-------------------"
echo
echo "Routes found: $ROUTE_COUNT"
echo

read -rp "Apply these commands to Keenetic? Type YES: " CONFIRM

if [ "$CONFIRM" != "YES" ]; then
  echo "Cancelled."
  echo "Generated commands are here:"
  echo "$COMMANDS_FILE"
  exit 0
fi

echo "[5/6] Applying commands to Keenetic..."

export KEENETIC_COMMANDS_FILE="$COMMANDS_FILE"
expect <<'EXPECT_EOF'
set timeout 180
spawn ssh $env(KEENETIC_USER)@$env(KEENETIC_ROUTER)

expect {
    "password:" {
        send "$env(KEENETIC_PASSWORD)\r"
    }
    "(config)>" {
    }
}

set fp [open "$env(KEENETIC_COMMANDS_FILE)" r]

while {[gets $fp line] >= 0} {
    if {$line eq ""} {
        continue
    }

    expect "(config)>"
    send "$line\r"
}

close $fp
expect eof
EXPECT_EOF

echo "[6/6] Done."
echo "Generated commands were saved here:"
echo "$COMMANDS_FILE"
