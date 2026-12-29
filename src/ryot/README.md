# Ryot

Argo CD deploys Ryot at https://ryot.irupeconsultores.com. Ryot has one web
replica, one CloudNativePG 16 instance, and two local-path PVCs. PostgreSQL
requests 1 GiB for tracked data and background jobs. The web pod requests
256 MiB for user uploads at `/home/ryot/storage`. These are requested
capacities. Local-path uses node disk and does not enforce filesystem quotas.
The data survives pod replacement on the storage node. CNPG archives WAL and
takes a daily base backup in R2 under `cnpg/ryot-db`. The daily Velero
schedule backs up the uploads volume.

## Before the first sync

Follow the day-to-day administration procedure in
[the Vault runbook](../../docs/10-VAULT-RUNBOOK.md). In the authenticated Vault
CLI session:

- Set up a read-only policy for `nexoflow/data/ryot/*` and a Kubernetes auth
  role named `ryot` bound to service account `default` in namespace `ryot`
  with audience `vault`.
- Write `SERVER_ADMIN_ACCESS_TOKEN` at `nexoflow/ryot/app`. Generate a new
  32-byte random hex value for the first deployment and keep it stable.
- Write the shared R2 backup credentials at `nexoflow/ryot/db-backup-creds`
  with keys `accessKeyId` and `secretAccessKey`, following Planka's Vault
  configuration. CNPG manages the database credentials separately.

## Account setup and verification

Public signup is disabled. Open
[Server administration](https://ryot.irupeconsultores.com/instance-admin) with
the admin token and create one invitation per person in **Users**. Each person
uses their own link to choose their email and password. Invitations expire
after seven days. See [Ryot authentication](https://docs.ryot.io/self-hosting/authentication).

After Argo CD reports healthy, check `/api/system/health` over HTTPS and confirm
each person can sign in. Create a test record and attach a small image, record
the names of the two bound PVCs, and recreate the Ryot and PostgreSQL pods.
Check that the same PVCs are bound, the record and image still open, and a
CNPG base backup completes in R2.

## TMDB movie metadata

Get an **API Read Access Token** from [TMDB API settings](https://www.themoviedb.org/settings/api).
Add it to the existing Vault secret at `nexoflow/ryot/app` under
`RYOT_PLUGIN__RYOT__MEDIA__TMDB_ACCESS_TOKEN`. Use a KV patch so that the
existing admin token is preserved. Pass the TMDB token to Vault from standard
input using `RYOT_PLUGIN__RYOT__MEDIA__TMDB_ACCESS_TOKEN=-`.

Vault Secrets Operator syncs the key into `ryot-secrets` and restarts the
Deployment when the secret changes. Once the new pod is ready, sign in to
Ryot, open **Movies → Add → TMDB**, and search for **Arrival (2016)**.
Check the release year and poster in the result.
