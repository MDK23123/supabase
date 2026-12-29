# All-in-one Supabase yolk for Pterodactyl (linux/amd64).
# Versions match supabase/supabase docker/docker-compose.yml (Dec 2026).
FROM supabase/postgres:17.6.1.136        AS pg
FROM supabase/gotrue:v2.200.0            AS auth
FROM postgrest/postgrest:v14.18          AS rest
FROM supabase/realtime:v2.190.20         AS realtime
FROM supabase/storage-api:v1.112.8       AS storage-src
FROM supabase/postgres-meta:v1.1.1       AS meta
FROM supabase/studio:2026.12.21-sha-0ceff90 AS studio
FROM supabase/edge-runtime:v1.82.0       AS functions
FROM envoyproxy/envoy:v1.39.6            AS envoy

# Storage is built for Alpine (musl): collect its node binary and loader.
FROM storage-src AS storage-libs
RUN mkdir -p /musl/lib \
 && cp /usr/local/bin/node /musl/node \
 && cp -L /lib/ld-musl-x86_64.so.1 /musl/ \
 && ldd /usr/local/bin/node | awk '$3 ~ /^\// {print $3}' | xargs -I{} cp -L {} /musl/lib/

FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl openssl tini locales libstdc++6 libatomic1 \
      libncurses6 libssl3t64 libopenblas0 libblas3 liblapack3 \
 && sed -i '/en_US.UTF-8/s/^# //' /etc/locale.gen && locale-gen \
 && rm -rf /var/lib/apt/lists/*

# Postgres + extensions (self-contained Nix store)
COPY --from=pg /nix /nix
COPY --from=pg /usr/lib/groonga/plugins /usr/lib/groonga/plugins
COPY --from=pg /etc/postgresql /etc/postgresql
COPY --from=pg /etc/postgresql-custom /etc/postgresql-custom
COPY --from=pg /docker-entrypoint-initdb.d /opt/supabase/initdb
COPY upstream/db/webhooks.sql   /opt/supabase/initdb/init-scripts/98-webhooks.sql
COPY upstream/db/roles.sql      /opt/supabase/initdb/init-scripts/99-roles.sql
COPY upstream/db/jwt.sql        /opt/supabase/initdb/init-scripts/99-jwt.sql
COPY upstream/db/_supabase.sql  /opt/supabase/initdb/migrations/97-_supabase.sql
COPY upstream/db/realtime.sql   /opt/supabase/initdb/migrations/99-realtime.sql
COPY upstream/db/privileges.sql /opt/supabase/initdb/migrations/99-privileges.sql

# Services
COPY --from=auth /usr/local/bin/auth /usr/local/bin/auth
COPY --from=auth /usr/local/etc/auth/migrations /usr/local/etc/auth/migrations
COPY --from=rest /bin/postgrest /usr/local/bin/postgrest
COPY --from=realtime /app /opt/realtime
COPY --from=storage-libs /musl /opt/musl
COPY --from=storage-src /app /opt/storage
COPY --from=meta /usr/local/bin/node /opt/meta/node
COPY --from=meta /usr/src/app /opt/meta/app
COPY --from=studio /usr/local/bin/node /opt/studio/node
COPY --from=studio /app /opt/studio/app
COPY --from=functions /usr/local/bin/edge-runtime /usr/local/bin/edge-runtime
COPY --from=functions /usr/lib/libonnxruntime.so* /usr/lib/
COPY --from=envoy /usr/local/bin/envoy /usr/local/bin/envoy

COPY upstream/envoy /opt/supabase/envoy
COPY upstream/functions /opt/supabase/functions
COPY rootfs/entrypoint.sh /entrypoint.sh
COPY rootfs/supabase-start.sh /usr/local/bin/supabase-start
COPY rootfs/pg_hba.conf /opt/supabase/pg_hba.conf
COPY rootfs/pgsodium_getkey.sh /opt/supabase/pgsodium_getkey.sh

# Wings runs an arbitrary UID with a read-only rootfs, but initdb needs a
# passwd entry. Point /etc/passwd at /tmp; the entrypoint writes it on boot.
RUN useradd -M -d /home/container container \
 && mkdir -p /home/container /home/deno \
 && ln -s /home/container/functions /home/deno/functions \
 && chmod +x /entrypoint.sh /usr/local/bin/supabase-start /opt/supabase/pgsodium_getkey.sh \
 && chmod -R a+rX /opt /etc/postgresql /etc/postgresql-custom \
 && cp /etc/passwd /etc/passwd.base \
 && ln -sf /tmp/passwd /etc/passwd

ENV PATH=/nix/var/nix/profiles/default/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LOCALE_ARCHIVE=/nix/var/nix/profiles/default/lib/locale/locale-archive \
    GRN_PLUGINS_DIR=/usr/lib/groonga/plugins \
    LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 \
    USER=container HOME=/home/container

USER 988:988
WORKDIR /home/container
STOPSIGNAL SIGINT
ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
