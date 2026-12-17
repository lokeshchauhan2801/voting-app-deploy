# Voting App on Kubernetes

## Overview

A poll with two options. People vote on one page and watch live results on another. Everything runs in the `vote-app` namespace.

```
 browser :30080                                        browser :30081
      |                                                      |
      v                                                      v
+-----------+     +-------+     +--------+     +------+     +--------+
| vote (x3) | --> | redis | --> | worker | --> |  db  | <-- | result |
| NodePort  |     |  :6379|     |        |     | :5432|     |NodePort|
+-----------+     +-------+     +--------+     +------+     +--------+
      ^                              ^             ^
 vote-config                   waits for db   db-credentials
 (ConfigMap)                (init container)     (Secret)
```

| Path | Contents |
|---|---|
| `00-namespace.yaml` | Namespace, named so that it is applied first |
| `config/` | Poll options, and an example of the Secret's shape |
| `data/` | redis and Postgres, each a Deployment with a ClusterIP Service |
| `apps/` | vote and result (Deployment with NodePort), and worker (Deployment only) |
| `jobs/` | Heartbeat every minute, database dump every 10 minutes |
| `charts/voting-app/` | Helm chart for the whole app, see [Install with Helm](#install-with-helm) |
| `envs/` | Helm values for dev and prod, and for local access on kind |
| `platform/` | Installs what the chart needs; kind cluster definition |
| `tests/` | Voter loop and load job for failure tests |

There are two ways to install it. The plain manifests are the simplest; the Helm chart adds a replicated database, Gateway API routes with TLS, a canary and per-environment settings. Use one or the other in a namespace, not both.

## Prerequisites

- Docker, `kubectl` and [kind](https://kind.sigs.k8s.io/). Tested with kind v0.33.0 and Kubernetes v1.37.0.
- `curl` and `make` for the optional smoke test.
- Free local ports 30080 and 30081.
- A kind cluster that maps those two ports to localhost. If you do not have one:

```bash
cat <<'EOF' | kind create cluster --name voting-app --wait 2m --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080
        hostPort: 30080
      - containerPort: 30081
        hostPort: 30081
EOF
```

## Run

From this folder:

```bash
# 1. The namespace must exist before the Secret
kubectl apply -f 00-namespace.yaml

# 2. Database credentials. The sample images have postgres/postgres built in, so use these values.
kubectl create secret generic db-credentials -n vote-app \
  --from-literal=POSTGRES_USER=postgres \
  --from-literal=POSTGRES_PASSWORD=postgres

# 3. Everything else
kubectl apply -f config -f data -f apps -f jobs
kubectl wait -n vote-app --for=condition=Available deploy --all --timeout=300s
```

Or run `make up`, which does the same.

- Vote: http://localhost:30080
- Results: http://localhost:30081

On minikube, use the address from `minikube ip` instead of `localhost`.

## Verify

1. Vote at http://localhost:30080 and check that http://localhost:30081 updates.
2. Check that the votes are in Postgres:

```bash
kubectl exec -n vote-app deploy/db -- psql -U postgres -c 'select vote, count(*) from votes group by vote;'
```

Or run `make test`. It casts one vote for the first option and confirms that it is stored.
Each browser counts once: voting again changes your vote.

## Change the poll

1. Edit `OPTION_A` and `OPTION_B` in `config/vote-config.yaml`.
2. Apply the file and restart vote, because environment variables are only read at start-up:

```bash
kubectl apply -f config/vote-config.yaml
kubectl rollout restart -n vote-app deploy/vote
kubectl annotate -n vote-app deploy/vote kubernetes.io/change-cause="describe the change" --overwrite
kubectl rollout status -n vote-app deploy/vote
```

Existing votes are kept, and count towards the new options.

## Release and roll back

To release a new version, edit the image and `kubernetes.io/change-cause` in `apps/vote.yaml`, then:

```bash
kubectl apply -f apps/vote.yaml
kubectl rollout status -n vote-app deploy/vote
```

To roll back:

```bash
kubectl rollout history -n vote-app deploy/vote
kubectl rollout undo -n vote-app deploy/vote
```

Then set `apps/vote.yaml` back to the old image too. Otherwise the next `kubectl apply` releases the new version again.

Rolling back does not restore old poll options, because those are in the ConfigMap.

## Tear down

```bash
kubectl delete namespace vote-app     # or: make down
kubectl get all -A | grep vote        # should print nothing
```

This also deletes the Secret and all votes. To remove the cluster as well: `kind delete cluster --name voting-app`.

## Install with Helm

The chart needs metrics-server, Envoy Gateway, cert-manager, CloudNativePG and the Barman Cloud plugin. With Helm 4
installed, this script installs all of them into the current kubectl context, in the right order:

```bash
./platform/install.sh
```

It sets `--kubelet-insecure-tls` on metrics-server, which is for local clusters only. `platform/kind-cluster.yaml` is a
three-node kind cluster for it; add `-f envs/kind-values.yaml` to the install command there.

```bash
# The database password stays out of the chart. The sample images have postgres/postgres built in.
kubectl create namespace vote-app
kubectl create secret generic db-superuser -n vote-app --type=kubernetes.io/basic-auth \
  --from-literal=username=postgres --from-literal=password=postgres

helm upgrade --install vote charts/voting-app -n vote-app -f envs/dev-values.yaml --wait
```

The command prints how to open the pages. For prod, create one more Secret and use `envs/prod-values.yaml`:

```bash
kubectl create secret generic backup-credentials -n vote-app \
  --from-literal=ACCESS_KEY_ID=voting-backup --from-literal=ACCESS_SECRET_KEY="$(openssl rand -hex 20)"
```

| | dev | prod |
|---|---|---|
| vote | 1 Pod, plus a canary that gets 10% of requests | 3 to 10 Pods, scaled on CPU |
| result, worker, Gateway proxy | 1 Pod each | 2 Pods each |
| Disruption budgets | none | vote, result, database, Gateway proxy |
| Database | 1 instance | 3 instances, synchronous replication, kept on uninstall |
| redis queue | in memory | on a volume |
| Backups | none | continuous, with a daily base backup to MinIO |
| HTTP | served | redirected to HTTPS |
| vote and result image tag | `before` | `after` |

The prod values pass lint and schema validation, but this version of them has not been run on a cluster yet.

All settings are in `charts/voting-app/values.yaml`, and `values.schema.json` rejects wrong or misspelt ones.

Change the poll, then undo it:

```bash
helm upgrade vote charts/voting-app -n vote-app -f envs/dev-values.yaml \
  --set poll.optionA=Samosa --set poll.optionB="Vada Pav" --wait
helm history vote -n vote-app
helm rollback vote -n vote-app --wait
```

A rollback restores the settings and images, not the votes. To keep a poll change, put it in the values file: the next
upgrade without `--set` goes back to what the files say.

`helm uninstall vote -n vote-app` also deletes the database and its volumes, unless `db.keep` is true as in prod.

Object names are fixed because the images look for hosts called `db` and `redis`, so install one release per namespace.

## Known limitations

The first two and the single db Pod apply to the plain manifests only; the chart stores votes on a PersistentVolume and has no heartbeat job.

- **Votes are lost when the db Pod is replaced**, because it uses an `emptyDir` volume. It needs a PersistentVolumeClaim.
- **Backups are not kept.** The dump is deleted with its Pod; the job only proves that dumping works.
- **The database password cannot be changed**, because the sample images have `postgres`/`postgres` built in.
- **redis and db run as single Pods**, so voting or results stop briefly if one of them restarts.
- **The result page always says Cats and Dogs.** Those labels are fixed in the image: Cats is option A, Dogs is option B.
- **`vote:before` and `vote:after` are currently the same image on Docker Hub**, so a release shows no visible change.
- **The worker image is only used as `latest`**, so a later pull could bring in a different version.
