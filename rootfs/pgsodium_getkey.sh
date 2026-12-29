#!/bin/bash
set -euo pipefail
KEY=/home/container/.pgsodium_root.key
[[ -f $KEY ]] || (umask 077; head -c 32 /dev/urandom | od -A n -t x1 | tr -d ' \n' > "$KEY")
cat "$KEY"
