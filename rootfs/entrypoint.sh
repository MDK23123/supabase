#!/bin/bash
cd /home/container || exit 1
{ cat /etc/passwd.base | grep -v "^[^:]*:[^:]*:$(id -u):" | grep -v '^container:'
  echo "container:x:$(id -u):$(id -g)::/home/container:/bin/bash"; } > /tmp/passwd

# Pterodactyl passes the egg's startup command in $STARTUP with {{VAR}} markers.
CMD=$(printf '%s' "${STARTUP:-supabase-start}" | sed -e 's/{{/${/g' -e 's/}}/}/g')
eval "exec ${CMD}"
