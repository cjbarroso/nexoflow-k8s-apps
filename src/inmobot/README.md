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
| `networkpolicies.yaml` | Namespace (PSS labels), default-deny, and the bot’s egress allowances. |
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
