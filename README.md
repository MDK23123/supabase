# Supabase for Pterodactyl

One container running Postgres 17, Auth, REST, Realtime, Storage, Edge Functions,
Studio, postgres-meta and the Envoy gateway, built from Supabase's official images.

**Not included:** Supavisor (connection pooler), image transformations (imgproxy),
and log analytics. Only legacy JWT API keys (anon / service_role), no `sb_` keys.

**Status:** not yet built or run. The GitHub workflow is the first real test.

## Build
1. Push this folder to a new GitHub repository (branch `main`).
2. The Actions workflow builds, smoke-tests and pushes `ghcr.io/<you>/pterodactyl-supabase:latest`.
3. Make the package public (or give your Wings node a registry login).

Or locally: `docker build -t ghcr.io/<you>/pterodactyl-supabase . && docker push ghcr.io/<you>/pterodactyl-supabase`

## Install
1. In `egg-supabase.json`, replace `OWNER` with your lowercase GitHub username.
2. Panel: Admin > Nests > Import Egg.
3. Create a server: **x86_64 node, 4 GB RAM** suggested, 15 GB+ disk, one allocation.
4. Wings `docker.tmpfs_size` defaults to 100 MB; raise it if you see "no space left" in /tmp.
5. Start. Open `http://IP:port`. Login and API keys are in `/home/container/.env`.

## Edge Functions

The Edge Runtime discovers functions and its shared import map under
`/home/container/functions`, the Pterodactyl server's persistent function
directory. The internal router runs from the image so a persistent copy of an
older router cannot override a rebuilt image.

To install a function from an app repository, upload its source as
`functions/<function-name>/index.ts` in the Pterodactyl server's Files page, then
restart the server. For this TechFix app, use
`functions/ai-guide/index.ts` from the app repository's
`supabase/functions/ai-guide/index.ts`.

Set **Enable Edge Functions** to enabled. If the function must accept requests
without a signed-in user, set **Verify JWT on functions** to `false`; the app
validates user tokens itself where required. `supabase/config.toml` is not read
by this self-hosted image.

## Notes
- Put it behind an HTTPS reverse proxy and set **Public URL**. Plain HTTP sends your
  dashboard password and keys unencrypted.
- **Back up `.env` and `.pgsodium_root.key`** with the `postgres` and `storage` folders.
  Stop the server first. Losing the key makes Vault secrets unreadable.
- Anyone with access to the server's files or SFTP has full database access.
- Upgrading Postgres major versions needs a dump and restore.

Files under `upstream/` come from supabase/supabase (Apache-2.0, see `upstream/LICENSE`).
