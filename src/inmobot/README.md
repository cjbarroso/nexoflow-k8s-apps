# inmobot — Telegram real-estate assistant

Telegram bot that works as the virtual assistant of a real-estate agent: it
answers customers through OpenAI, records them in a Google Sheet CRM and reads
reference documents from a Google Drive folder. Code + image: repo
`cjbarroso/inmobot`.

Own namespace **`inmobot`**. Argo CD syncs `src/inmobot` automatically (app
`apps/inmobot/app.yaml`, project `inmobot`).

## Design

- One replica, `Recreate` strategy: Telegram allows a single long-polling
  consumer per bot token. **Never run a second copy with the same token** (a
  laptop included) — both fail with `Conflict: terminated by other getUpdates`.
- No Service, no Ingress: the bot only makes outbound calls.
- Stateless, no PVC: the CRM and the extracted property data live in the
  Google Sheet; conversation history is in
  memory and is forgotten on restart.
- Egress: DNS + public 443/80 only, private ranges excluded (the bot opens
  links customers send, so this is also the SSRF backstop).
- Runs as UID/GID 1000, read-only root filesystem, no service account token.
- `TZ=America/Argentina/Buenos_Aires`: CRM dates and log timestamps are in
  local time, not UTC.

## Files

| File | What it is |
|---|---|
| `deployment.yaml` | The bot. Image pinned to a `sha-<commit>` tag. Non-secret settings (model, Drive folder ID, CRM sheet ID) are plain env vars here. |
| `networkpolicies.yaml` | Namespace (PSS labels), default-deny, and the egress allowances (bot and inmo-extractor). |
| `inmo-extractor-cronjob.yaml` | Daily scraper that writes property documents to Drive. See [inmo-extractor](#inmo-extractor--daily-property-scraper). |
| `vault-secrets.yaml` | VSO stack: `vault-ca`, `VaultConnection`, `VaultAuth`, and the two `VaultStaticSecret`s. |

## Secrets (Vault)

| Vault path | Keys | Becomes |
|---|---|---|
| `nexoflow/inmobot/bot` | `TELEGRAM_BOT_TOKEN`, `OPENAI_API_KEY` | Secret `inmobot-secrets` (env vars) |
| `nexoflow/inmobot/gdrive` | `sa-key.json` | Secret `inmobot-gdrive`, mounted at `/secrets/google/sa-key.json` |

Changing a value in Vault restarts the Deployment on the next refresh (≤ 1h),
via `rolloutRestartTargets`.

## Bootstrap (once, outside Git)

Vault commands run inside `vault-0` with the scoped `migrator` login (see
`docs/10-VAULT-RUNBOOK.md`, "Day-To-Day Administration"). Secret values are
piped in over stdin, so they are never typed and stay out of shell history.
Needs only `kubectl` and `jq`.

```bash
VLOGIN='export VAULT_ADDR=https://vault-active.vault.svc.cluster.local:8200 VAULT_CACERT=/vault/userconfig/vault-tls/ca.crt; export VAULT_TOKEN=$(vault write auth/kubernetes/login jwt="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" role=migrator | awk "/^token /{print \$2}")'
```

1. **Vault policy + role:**

   ```bash
   kubectl --context nexoflow-cf -n vault exec vault-0 -- sh -c "$VLOGIN"'
     echo "path \"nexoflow/data/inmobot/*\" { capabilities = [\"read\"] }" | vault policy write inmobot-ro -
     vault write auth/kubernetes/role/inmobot bound_service_account_names=default bound_service_account_namespaces=inmobot policies=inmobot-ro ttl=24h'
   ```

2. **Secret values**, run from a checkout of `cjbarroso/inmobot` that has the
   `.env` file and the Google key:

   ```bash
   jq -n --arg t "$(grep '^TELEGRAM_BOT_TOKEN=' .env | cut -d= -f2-)" \
         --arg o "$(grep '^OPENAI_API_KEY=' .env | cut -d= -f2-)" \
         '{TELEGRAM_BOT_TOKEN: $t, OPENAI_API_KEY: $o}' \
     | kubectl --context nexoflow-cf -n vault exec -i vault-0 -- sh -c "$VLOGIN; vault kv put nexoflow/inmobot/bot -"

   # the Google service account key file, as downloaded from Google Cloud
   kubectl --context nexoflow-cf -n vault exec -i vault-0 -- sh -c "$VLOGIN; vault kv put nexoflow/inmobot/gdrive sa-key.json=-" \
     < secrets/google-service-account.json
   ```

3. **GHCR pull secret** in the new namespace (after the first sync creates
   it). The image is private, and the token inside `github-auth` must be able
   to read `ghcr.io/cjbarroso/inmobot`:

   ```bash
   kubectl --context nexoflow-cf -n hhccia-v2 get secret github-auth -o json \
     | jq 'del(.metadata.namespace,.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.ownerReferences,.metadata.annotations,.metadata.labels)' \
     | kubectl --context nexoflow-cf -n inmobot apply -f -
   ```

4. **Google side** (already done for the current IDs): Drive API and Sheets API
   enabled in the service account's project; the reference folder shared with
   the service account as Viewer and the CRM folder as Editor.

## Deploy / upgrade the image

The image tag is the full git SHA of the `cjbarroso/inmobot` commit it was
built from:

1. Push to `main` in `cjbarroso/inmobot`; wait for the "Build and push Docker
   image" workflow to finish.
2. Replace the SHA in the `image:` line of `deployment.yaml` with that commit's
   (`git rev-parse HEAD`), commit, push to `master`.
3. Argo re-syncs (~3 min) and recreates the pod.

The bot's instructions (`prompts/assistant.md`) are baked into the image, so
changing how the bot talks is also a new image.

## Checking it

```bash
kubectl --context nexoflow-cf -n inmobot get pods
kubectl --context nexoflow-cf -n inmobot logs deploy/inmobot --tail=50
```

A healthy start logs, in order: `Indexed N reference documents: …`,
`CRM: Google Sheet crm`, `Application started`. If Drive or the Sheet is
unreachable, or a secret is wrong, the bot exits at start and the pod
crash-loops with the reason in the log.

## Changing the Drive folder or the CRM sheet

Both IDs are plain env vars in `deployment.yaml` (`GOOGLE_DRIVE_FOLDER_ID`,
`GOOGLE_CRM_SHEET_ID`). Edit, commit, push. The only external requirement is
sharing the new folder/sheet with the service account.

**Everything in the reference folder can be quoted to customers.** Keep the CRM
and anything private out of it.

## inmo-extractor — daily property scraper

A `CronJob` in this namespace (code + image: repo `cjbarroso/inmo-extractor`).
Every day at 06:00 it opens Chromium (Playwright), reads the properties
published on the pages listed in the image's `sources.yaml` and keeps **one
Markdown document per property** in a Drive folder. Today that is RE/MAX: the
whole Confluencia office plus every RE/MAX listing in Neuquén, Cipolletti,
General Fernández Oro and Allen, about 1,200 properties. Links in the
documents carry the agent's referral (`?associate=`). New listings get a document, changed ones are updated, unchanged ones
are not touched, and listings no longer published go to Drive's trash.

It shares the bot's Google key (`inmobot-gdrive`) and the `github-auth` pull
secret, so it has no Vault resources of its own. Non-root (UID 1000),
read-only root filesystem, no service account token; egress is DNS + public
443/80 (`inmo-extractor-egress`).

### First-time setup

Already done for the current image, folder and user; kept as the checklist
for setting it up again. `suspend: true` in the CronJob pauses the daily run:

1. Push `cjbarroso/inmo-extractor` to `main` and wait for its "Build and push
   Docker image" workflow. Put that commit's SHA in the `image:` line.
2. The token inside `github-auth` must be able to read
   `ghcr.io/cjbarroso/inmo-extractor` (the package is private).
3. In Drive, create the target folder (recommended: a subfolder of the bot's
   reference folder, so the bot reads the documents) and share it with the
   service account as **Editor**. Put its ID in `GOOGLE_DRIVE_FOLDER_ID`.
4. Run it once by hand (below) and read the log.
5. Set `suspend: false`, commit, push to `master`.

Creating files needs **domain-wide delegation**: a service account has no
storage quota of its own (`Service Accounts do not have storage quota`), so it
acts as `GOOGLE_IMPERSONATE_USER` (`irupebot@cjbarroso.com`), who owns the
documents. Already set up: the service account's client ID
`114154828700639306212` is authorised for the scope
`https://www.googleapis.com/auth/drive` in the Admin console, and the folder
is shared with that user as Editor. A new folder only needs that same share.

**Everything in the bot's reference folder can be quoted to customers.**

### Run it on demand

```bash
K="kubectl --context nexoflow-cf -n inmobot"
$K create job inmo-extractor-$(date +%Y%m%d-%H%M) --from=cronjob/inmo-extractor
$K get jobs -l app=inmo-extractor
$K logs -f -l app=inmo-extractor --tail=100
```

A good run logs `Drive folder: <name>`, `remax: N properties read, 0 errors`
and `Drive: N created, N updated, N unchanged, N trashed`, and the Job ends
`Complete`. It takes about 15 minutes; a run that has to write most documents
(the first one, or after the sources change) takes up to an hour. The Job fails (exit 1) if a site could not be read completely or
a document could not be written; in that case nothing is trashed.

### Changing what it reads

The pages to read (agents, offices, searches by place) are in `sources.yaml` in the `cjbarroso/inmo-extractor` repo,
baked into the image: edit there, push, then bump the image SHA here.
