# Azad on Google Cloud

The `gcp-celld` root runs Azad in your Google Cloud project on GKE Autopilot,
with no Cloudflare runtime; Cloudflare only serves DNS for your domain.
`scripts/gcp.ts` drives it. `apply` creates the infrastructure; `deploy` then
runs the unpacked Azad release's `payload/installer/celld-install.js`, from
its `payload/`, with Terraform's handoff (see [how-it-works.md](how-it-works.md)). Terraform's
state and the app's install state live in the installation's GCS bucket, the
keys in the project's Secret Manager.

## What gets created

| Part | Where |
| --- | --- |
| API and web app | [celld](https://github.com/denoland/celld) fleets (`azad-api`, `azad-web`) on a GKE Autopilot cluster, `<name>-celld` |
| Durable Object, queue and file state | One GCS bucket, `<name>-fleet-<suffix>`, written by celld |
| Database | Cloud SQL for PostgreSQL, reached only through the Cloud SQL Auth Proxy with the API pods' IAM identity (Google's Cloud SQL Proxy Operator injects it; cert-manager serves its webhooks). Each API pod runs PgBouncer, which keeps warm connections through the proxy |
| Project repositories | Forgejo inside the cluster (official Helm chart), reached only by the API |
| HTTPS | A GKE Gateway: a regional external Application Load Balancer on a regional static IP, with Google-managed regional certificates (Certificate Manager, DNS authorization) and a proxy-only subnet in the default VPC (`10.127.0.0/23` unless `proxy_only_subnet_range` says otherwise) |
| DNS | `A` records for `<host>`, `api.<host>` and `*.apps.<host>`, the certificate validation CNAMEs and Clerk's CNAMEs, in your Cloudflare zone. The `A` records are written only once the load balancer serves all three hosts over HTTPS (on a first install, before anything is deployed, right away). Existing records are never changed |
| Mini Apps | Run inside the API fleet, served at `<app>.apps.<host>` |
| Agent machine (optional) | One Compute Engine VM for agents, `<name>-agents`, without a public address; only the cluster's pods reach its SSH |
| Disk backups | Backup for GKE snapshots of the `azad` namespace's disks on the schedule chosen at setup |
| Install state | The GCS bucket `<name>-<project hash>-install` (versioned, created by `init`): Terraform's state and the app's receipts. The instance keys are Secret Manager secrets named after it |
| Release updates from the console (optional, `updater_image`) | An update starter in each API pod, and a Kubernetes Job per update that runs the updater image as `azad-updater` |

The installation name (`<name>`) is derived from the hostname, so several
installations can share one project. A VPC has one proxy-only subnet per
region: a second installation in the same project and region sets
`proxy_only_subnet_range = null` to use the first one's, and the installation
that created the subnet is destroyed last. Terraform enables the Compute, GKE,
Cloud SQL, Certificate Manager and Secret Manager APIs it needs.

## Before you start

- A Google Cloud project with billing where you can create clusters, Cloud SQL
  instances, buckets and IAM bindings (Owner, or Editor plus Project IAM
  Admin, Kubernetes Engine Admin and Secret Manager Secret Accessor: Editor
  alone cannot create Kubernetes roles or read the installation's keys back).
- The domain's zone in your Cloudflare account, and a Cloudflare token with
  Zone Read, DNS Write, SSL and Certificates Write and Config Settings Write on
  that zone ([docs/token-bootstrap.md](token-bootstrap.md) can mint it).
- Terraform 1.13.4+, Bun 1.4.4+, and the gcloud CLI signed in twice:
  `gcloud auth application-default login` for Terraform and the deploy, and
  `gcloud auth login`, which destroy uses.
- An unpacked Azad release (`--release` or `AZAD_RELEASE`): the `azad` CLI
  downloads a signed one and verifies it. Its `payload/` holds the installer
  entrypoints, and the deploy installs the release's own API bundle and web
  build (`web/`).

## Install

Put the credentials in the instance directory's private `.env`:

```sh
CLOUDFLARE_API_TOKEN=...
CLERK_PUBLISHABLE_KEY=pk_live_...
CLERK_SECRET_KEY=sk_live_...
CLERK_WEBHOOK_SECRET=whsec_...   # optional until the webhook exists
# Either all five GitHub App values, or none:
GITHUB_APP_ID=...
GITHUB_APP_SLUG=...
GITHUB_APP_CLIENT_ID=...
GITHUB_APP_CLIENT_SECRET=...
GITHUB_APP_PRIVATE_KEY="-----BEGIN RSA PRIVATE KEY-----\n..."
```

Then:

```sh
export AZAD_RELEASE=~/azad-release   # an unpacked Azad release
instance=~/.azad/instances/default
bun --no-env-file scripts/gcp.ts setup --credentials "$instance/.env" \
  --project-id my-project --region europe-west1 \
  --web-host azad.example.com --account-id <cloudflare-account-id> \
  --instance-dir "$instance" [--evaluation] \
  [--disk-backups hourly|daily|weekly|off] [--agent-machine TYPE|none]
bun --no-env-file scripts/gcp.ts init  --instance-dir "$instance"
bun --no-env-file scripts/gcp.ts plan  --instance-dir "$instance" -out=terraform.tfplan
bun --no-env-file scripts/gcp.ts apply --instance-dir "$instance" terraform.tfplan
# A first install: plan and apply once more for everything else.
bun --no-env-file scripts/gcp.ts plan  --instance-dir "$instance" -out=terraform.tfplan
bun --no-env-file scripts/gcp.ts apply --instance-dir "$instance" terraform.tfplan
```

- `setup` asks the app to validate the credential file, reads the zone and
  Clerk's DNS targets, then writes
  `<instance>/terraform/gcp-celld/terraform.tfvars.json` once. The credentials
  stay in the `.env`; the deploy reads it directly, so none of them enters
  Terraform state. The secrets Terraform generates (the database and Forgejo
  passwords, the agent machine's keys) do.
- Before the cluster exists, `plan` covers only the cluster and Clerk's DNS
  records (`gcp.ts phase` prints `cluster`), because the Kubernetes resources
  are planned against the cluster. Once it exists (`phase` prints `full`), the
  next plan covers everything else and deploys the app. Later updates are a
  single plan.
- `--evaluation` chooses Spot nodes, the smallest database without backups,
  and a destroy that removes everything, including the Clerk application the
  installer created.

## Settings without a question

Change these in `<instance>/terraform/gcp-celld/terraform.tfvars.json`, then
plan and apply:

| Variable | Default | What it changes |
| --- | --- | --- |
| `database` | `db-custom-1-3840`, 10 GB, backups on | Cloud SQL tier, disk size, backups and flags |
| `api_replicas` | `2` | API fleet nodes |
| `disk_backups` | `daily` | Backup for GKE schedule and `retain_days` |
| `agent_machine.disk_size_gb` | `100` | The agent machine's disk |
| `agent_machine.ssh_key_algorithm`, `agent_machine.ssh_ecdsa_curve` | `ECDSA`, `P384` | Agent machine SSH host and client key type (`ECDSA` or `ED25519`; pin `ED25519` on existing installs to avoid host-key rotation) |
| `cloudflare_proxy`, `manage_ssl_rule`, `origin_ecdsa_curve` | `false`, `true`, `P384` | Proxy the hostnames through Cloudflare with an Origin CA certificate (`P384` or `P256`; pin `P256` on existing proxied installs until ready to rotate) |
| `proxy_only_subnet_range` | `10.127.0.0/23` | The load balancer's proxy-only subnet; `null` to share one |
| `ready_timeout_minutes` | `45` | How long DNS and deploys wait for the load balancer and the new revision |
| `ssh_allowed_private_cidrs` | `[]` | More private networks the API may SSH into |
| `spot`, `deletion_protection` | `false`, `true` | Spot nodes; destroy protection |

## After the install

- **Agent machine:** in project setup, choose **A server over SSH** with the
  host, port and user from `gcp.ts output --instance-dir "$instance"
  agent_machine` and the key from `gcp.ts output --instance-dir "$instance"
  -raw agent_machine_private_key`. Terraform sets `SSH_ALLOWED_PRIVATE_CIDRS`
  to the cluster's subnet (plus `ssh_allowed_private_cidrs`).
- **Keep an offline copy of the keys**: `gcp.ts backup-keys --instance-dir
  "$instance" --out DIR` writes the instance's signing and encryption keys.
  The deploy keeps them in Secret Manager and refills
  `terraform/gcp-celld/celld-install/` from there, so another machine can
  deploy too.

## Update

```sh
export AZAD_RELEASE=~/azad-release-4.498.0   # the new release, unpacked
bun --no-env-file scripts/gcp.ts refresh --instance-dir "$instance"   # records its sourceSha and version
bun --no-env-file scripts/gcp.ts deploy  --instance-dir "$instance"
```

The deploy refuses a release other than the one `refresh` recorded, waits
until the API serves the new revision, and the release's installer refuses a
release older than the one the installation runs. Terraform never deploys the
app: run `plan` and `apply` only to change infrastructure, then `deploy`. To
redeploy the same revision, deploy again.

### Release updates from the console

With `updater_image` set (the default: the image azad 0.2.0 published),
an admin can update the installation from its settings to a release azad.pro
runs, and `azad update` keeps working beside it. Each update runs as a one-off
Kubernetes Job in the `azad` namespace with the pinned updater image. It
never runs Terraform: a release that needs new infrastructure asks you to run
the CLI first.

- **The Job** runs as the Kubernetes service account `azad-updater`, without
  a Kubernetes token. Its Workload Identity reaches only the state bucket's
  `install/` objects (never Terraform's state beside them), this
  installation's Secret Manager secrets (listing and reading versions), Cloud
  SQL (the proxy, and the on-demand backup an update takes first) and the
  fleet bucket it deploys into.
- **The starter** is a sidecar in each API pod, listening on the pod's
  loopback, where only the API reaches it. It alone in the pod holds the
  pod's Kubernetes token, which may create and read update Jobs and their
  pods in the namespace, and it reads the update's progress from the
  `install/` objects. The API itself holds no deploy access.

Turning it on adds the sidecar to the API pods, so `apply` rolls them.

### Native push for the mobile apps

The iOS and Android apps are woken through Azad's push relay, which needs this
instance claimed by an azad.pro account. A deploy claims relay access when it
has your session and no relay token yet:

```sh
export AZAD_PUSH_RELAY_SESSION_TOKEN='<short-lived azad.pro session token>'
bun --no-env-file scripts/gcp.ts deploy --instance-dir "$instance"
unset AZAD_PUSH_RELAY_SESSION_TOKEN
```

The relay token is kept in Secret Manager (and `celld-install/secrets.json`)
and deployed on every later update; the session token is never written to a
file.

## Remove everything

```sh
bun --no-env-file scripts/gcp.ts destroy --instance-dir "$instance"
```

- **Evaluation installs** are removed completely, including the Clerk
  application the `azad` CLI created (destroy deletes it with
  `npx clerk@4.0.0`, so it needs Node and your Clerk CLI login).
- **Production installs** keep deletion protection on. It protects the
  cluster, the database and the agent machine only: a destroy with it on
  removes everything else first, the Forgejo repositories' disk included,
  then stops with an error. To remove everything, set
  `deletion_protection = false` in the variables and apply before destroying;
  that also deletes the fleet bucket and the disk backups.
- Destroy waits, using `gcloud`, until Kubernetes has deleted the cluster's
  disks. A destroy that stopped after the cluster was gone finishes what is
  left on the next run.
- Cloud SQL reserves a deleted instance's name for up to a week; each install
  appends a random suffix, so you can reinstall at once.

## Troubleshooting

- **The deploy log** is `terraform/gcp-celld/celld-install/install.log` in the
  instance directory; `deploy` prints the same lines as `celld-install.js`
  writes them.
- **The apply stops waiting for the load balancer:** the `A` records are left
  as they were. Check the certificate with `gcloud certificate-manager
  certificates describe <name>-tls --location=<region>` and the Gateway with
  `kubectl -n azad describe gateway azad-regional`, then apply again.
- **The VPC already has a proxy-only subnet in the region:** set
  `proxy_only_subnet_range = null` to use it.
- **Sign-in fails right after install:** Clerk verifies DNS and issues its
  certificate on its own schedule; **Verify** on Clerk's Domains page makes it
  check at once.
