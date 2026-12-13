# Voting App – Kubernetes deployment (GKE)

This guide explains how to deploy the voting application on a Kubernetes cluster in Google Cloud (GKE).

## 1. Architecture

| Component | Kubernetes resources                         | Service type   | Probe                                        |
|-----------|----------------------------------------------|----------------|----------------------------------------------|
| `vote`    | Deployment (3 replicas) + Service            | `LoadBalancer` | `httpGet /` on port 5000                     |
| `result`  | Deployment + Service                         | `LoadBalancer` | `httpGet /` on port 4000                     |
| `redis`   | Deployment + Service                         | `ClusterIP`    | `exec` → `/healthchecks/redis.sh`            |
| `db`      | Deployment + Service + PersistentVolumeClaim | `ClusterIP`    | `exec` → `/healthchecks/postgres.sh`         |
| `worker`  | Deployment only (no Service needed)          | –              | –                                            |
| `seed`    | Job (not restarted)                          | –              | –                                            |

Notes:
- **`vote` and `result` use `LoadBalancer`** so they get a public IP. `redis` and `db` use **`ClusterIP`**, so they are only reachable from inside the cluster.
- **There is no nginx in Kubernetes.** The `vote` Service already load-balances between the 3 `vote` pods. The `seed` Job sends its votes to `http://vote/` through the `VOTE_URL` environment variable.
- **The healthcheck scripts** are stored in a ConfigMap (`healthchecks`) and mounted at `/healthchecks` in the `redis` and `db` pods.
- **PostgreSQL data** is stored on a PersistentVolumeClaim (`db-data`, 1 GiB, mounted with `subPath: data`). Votes survive when the `db` pod is deleted.

## 2. Files

```
k8s-only/
├── healthchecks-configmap.yaml   # redis.sh + postgres.sh
├── redis.yaml                    # Deployment + Service
├── db.yaml                       # PVC + Deployment + Service
├── vote.yaml                     # Deployment + Service
├── result.yaml                   # Deployment + Service
├── worker.yaml                   # Deployment
└── seed/
    └── seed-job.yaml             # Job, applied separately once the app is running
```

The seed Job is in its own folder so that `kubectl apply -f k8s-only/` does not start it before the app is ready.

## 3. Prerequisites

- `gcloud` CLI, logged in (`gcloud auth login`)
- `kubectl`
- The GKE auth plugin for kubectl:
  ```bash
  gcloud components install gke-gcloud-auth-plugin
  ```
- Docker, to build and push the images

## 4. Deploy step by step

### 4.1 Set variables

```bash
export PROJECT_ID=$(gcloud config get-value project)
export REGION=europe-west9      # Paris
export ZONE=europe-west9-a
export REGISTRY=$REGION-docker.pkg.dev/$PROJECT_ID/voting-image
```

### 4.2 Enable the APIs (first time only)

```bash
gcloud services enable container.googleapis.com artifactregistry.googleapis.com
```

### 4.3 Create the Artifact Registry repository and push the images

```bash
gcloud artifacts repositories create voting-image \
  --repository-format=docker --location=$REGION

gcloud auth configure-docker $REGION-docker.pkg.dev

for s in vote result worker seed-data; do
  docker build -t $REGISTRY/$s:latest ./$s
  docker push $REGISTRY/$s:latest
done
```

Allow the cluster nodes to pull from the repository. The nodes use the project's default Compute Engine service account, which has no permissions in recent projects. Without this, pods fail with `ImagePullBackOff` (403 Forbidden):

```bash
PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID --format="value(projectNumber)")
gcloud artifacts repositories add-iam-policy-binding voting-image \
  --location=$REGION \
  --member="serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
  --role="roles/artifactregistry.reader"
```

Check that the 4 images are in the registry:

```bash
gcloud artifacts docker images list $REGISTRY
```

### 4.4 Create the GKE cluster (1 node) and connect kubectl

```bash
gcloud container clusters create voting-cluster \
  --zone $ZONE --num-nodes 1 --machine-type e2-standard-2

gcloud container clusters get-credentials voting-cluster --zone $ZONE
kubectl get nodes      # should list 1 node in Ready state
```

### 4.5 Point the manifests to your registry

The manifests use the placeholder `REGISTRY` in their `image:` fields. Replace it with your registry path:

```bash
sed -i "s|REGISTRY|$REGISTRY|g" k8s-only/*.yaml k8s-only/seed/*.yaml
grep image: k8s-only/*.yaml k8s-only/seed/*.yaml     # check the result
```

### 4.6 Deploy the application

```bash
kubectl apply -f k8s-only/
```

Wait until all pods are `Running` (press Ctrl+C to stop watching):

```bash
kubectl get pods -w
```

It is normal for `worker` to restart once or twice while `redis` and `db` are starting.

### 4.7 Get the public IPs

```bash
kubectl get services
```

Wait until `EXTERNAL-IP` is no longer `<pending>`. This takes about 1 minute.

- **Vote:** `http://<EXTERNAL-IP of vote>`
- **Results:** `http://<EXTERNAL-IP of result>`

### 4.8 Run the seed Job

```bash
kubectl apply -f k8s-only/seed/
kubectl get jobs -w            # wait for COMPLETIONS = 1/1
kubectl logs job/seed          # ab reports: "Complete requests: 1000" ×3
```

The worker processes about 10 votes per second, so the results page takes about **5 minutes** to reach **2000 Cats / 1000 Dogs (about 67% / 33%)**.

## 5. Checks

```bash
# Everything that was deployed
kubectl get all
kubectl get pvc

# Votes stored in PostgreSQL
kubectl exec deploy/db -- psql -U postgres -c "SELECT vote, COUNT(*) FROM votes GROUP BY vote;"

# Probes are working (look for "Liveness" and the Events at the bottom)
kubectl describe pod -l app=redis
kubectl describe pod -l app=db

# Data persistence: delete the db pod, the Deployment recreates it with the same data
kubectl delete pod -l app=db
kubectl get pods -w
kubectl exec deploy/db -- psql -U postgres -c "SELECT COUNT(*) FROM votes;"
```

## 6. Useful commands

```bash
kubectl logs -f deploy/worker            # follow the worker logs
kubectl delete job seed                  # delete the old Job, then re-apply to send 3000 more votes
kubectl apply -f k8s-only/seed/
kubectl rollout restart deploy/vote      # restart vote after pushing a new image
```

## 7. Clean up (important: saves your GCP credits)

```bash
# Remove the application (also deletes the PVC and its disk)
kubectl delete -f k8s-only/seed/ -f k8s-only/

# Delete the cluster
gcloud container clusters delete voting-cluster --zone $ZONE

# Optional: delete the images
gcloud artifacts repositories delete voting-image --location=$REGION
```

## 8. Troubleshooting

| Problem                                   | Cause / fix                                                                                          |
|-------------------------------------------|------------------------------------------------------------------------------------------------------|
| Pod status `ImagePullBackOff`             | The image path is wrong or the image was not pushed. Check `grep image: k8s-only/*.yaml` and step 4.3.    |
| Pod status `CrashLoopBackOff` on `worker` | `redis` or `db` is not ready yet. It recovers by itself; if not, see `kubectl logs deploy/worker`.  |
| `EXTERNAL-IP` stays `<pending>`           | Wait 1–2 minutes. Check `kubectl describe svc vote`.                                                 |
| Seed Job `Failed`                         | It ran before `vote` was ready. `kubectl delete job seed`, then `kubectl apply -f k8s-only/seed/` again. |
| `kubectl` cannot connect                  | Run `gcloud container clusters get-credentials voting-cluster --zone $ZONE` again.                  |
