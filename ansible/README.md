# Voting App – Hybrid infrastructure with Ansible

The voting app stays on **Kubernetes (GKE)**. The **PostgreSQL database** runs on a **dedicated VM**, installed and configured by **Ansible**.

```
 GKE cluster                                   Dedicated VM "db-1" (Debian 12)
 ┌─────────────────────────────┐               ┌──────────────────────────────┐
 │ worker ──┐                  │   SQL / TCP   │ PostgreSQL                   │
 │ result ──┴─► Service "db" ──┼──── 5432 ────►│  database voting_db          │
 │   (no selector + EndpointSlice)             │  user db_user                │
 └─────────────────────────────┘               └──────────────────────────────┘
                                                        ▲ SSH
                                                  Ansible (your machine)
```

## 1. Files

```
ansible/
├── ansible.cfg                          # inventory path, SSH pipelining
├── requirements.yml                     # collections: community.postgresql, ansible.posix
├── inventories/
│   ├── hosts.ini                        # the VM (group dbservers)
│   └── group_vars/all/vars.yml          # db_name, db_user, db_password
├── roles/postgresql/
│   ├── tasks/main.yml                   # install, database, user, privileges, pg_hba, tuning
│   └── handlers/main.yml                # restart PostgreSQL
├── postgresql.yml                       # playbook: applies the role
└── backup.yml                           # playbook: dump the database to ansible/backups/

k8s-hybrid/                              # at the root of the repo: ONLY what changes vs k8s-only/
├── db.yaml                              # Service without selector + EndpointSlice (VM IP)
├── db-secret.yaml                       # database password (Secret)
└── result.yaml, worker.yaml             # images :hybrid + DB_USER / DB_NAME / DB_PASSWORD env variables
```

The hybrid setup = `k8s-only/` (vote, redis, healthchecks ConfigMap, seed) **+** `k8s-hybrid/` (replaces db, result and worker).
`k8s-only/` is unchanged and keeps using the `latest` images; the hybrid setup uses the `result:hybrid` and `worker:hybrid` images.

### What the `postgresql` role does

| Step | Module |
|---|---|
| Install `postgresql` and `python3-psycopg2` | `apt` |
| Start `postgresql.service` | `service` |
| Create the database `voting_db` | `postgresql_db` |
| Create the user `db_user` (password `postgres`) | `postgresql_user` |
| Grant all privileges on the database, then on the `public` schema | `postgresql_privs` |
| Find the path of `pg_hba.conf` (`SHOW hba_file`), so it isn't hardcoded | `postgresql_query` |
| Allow `db_user` to connect: `host`, address `all`, method `md5` | `postgresql_pg_hba` |
| `listen_addresses = 0.0.0.0` | `postgresql_alter_system` |
| `shared_buffers` = 25% of the RAM (**15% under 1 GB**), from the fact `ansible_memtotal_mb` | `postgresql_alter_system` |
| `vm.vfs_cache_pressure = 90`, applied now and kept after reboot | `sysctl` |
| Restart PostgreSQL when its configuration changed | handler |

### Code changes

`result/server.js` and `worker/Program.cs` now read the database credentials from the environment variables `DB_USER`, `DB_PASSWORD` and `DB_NAME`. Without them they fall back to the old values (`postgres`/`postgres`/`postgres`), so Docker Compose and the Kubernetes part still work.

## 2. Prerequisites

Install Ansible and the collections on your machine:

```bash
sudo apt update && sudo apt install -y ansible     # or: pipx install --include-deps ansible
cd ansible
ansible-galaxy collection install -r requirements.yml
```

You also need an SSH key, `~/.ssh/id_ed25519` (create it with `ssh-keygen -t ed25519` if needed).

**All the commands below are run from the `ansible/` folder**, unless stated otherwise.

## 3. Create the VM and the firewall rule

```bash
gcloud compute instances create db-1 \
  --zone europe-west9-a \
  --machine-type e2-small \
  --image-family debian-12 --image-project debian-cloud \
  --tags postgres \
  --metadata ssh-keys="ansible:$(cat ~/.ssh/id_ed25519.pub)"
```

`ssh-keys` creates a user `ansible` on the VM with your public key.

Open port 5432 **only** to the GKE pods and to your own IP (for the tests from your laptop):

```bash
gcloud compute firewall-rules create allow-postgres \
  --network default \
  --allow tcp:5432 \
  --source-ranges "10.56.0.0/14,$(curl -s ifconfig.me)/32" \
  --target-tags postgres
```

`10.56.0.0/14` is the pod range of the cluster. Check yours with:
`gcloud container clusters describe voting-cluster --zone europe-west9-a --format="value(clusterIpv4Cidr)"`

## 4. Deploy PostgreSQL with Ansible

Get the VM's IPs:

```bash
gcloud compute instances list      # EXTERNAL_IP and INTERNAL_IP of db-1
```

1. In `inventories/hosts.ini`, replace `DB_VM_EXTERNAL_IP` with the **external** IP.
2. Test the SSH connection, then run the playbook:

```bash
ansible dbservers -m ping            # "ping": "pong"
ansible-playbook postgresql.yml
```

Run the playbook a second time: everything should be `ok`, nothing `changed` (idempotence).

Test the database from your laptop:

```bash
docker run --rm postgres:15 pg_isready --host=<EXTERNAL_IP>
# <EXTERNAL_IP>:5432 - accepting connections

docker run --rm -it postgres:15 psql -U db_user -h <EXTERNAL_IP> -p 5432 voting_db
# password: postgres
```

## 5. Build and push the hybrid result and worker images

Their code changed (credentials read from env variables). They get their own tag, `hybrid`, so the `latest` images used by `k8s-only/` stay untouched. From the **root of the repository**:

```bash
export REGISTRY=europe-west9-docker.pkg.dev/project-53a59895-0ed0-4188-8c2/voting-image
docker build -t $REGISTRY/result:hybrid ./result && docker push $REGISTRY/result:hybrid
docker build -t $REGISTRY/worker:hybrid ./worker && docker push $REGISTRY/worker:hybrid
```

## 6. Connect Kubernetes to the VM

The commands below are run from the **root of the repository**.

1. In `k8s-hybrid/db.yaml`, replace `DB_VM_INTERNAL_IP` with the **internal** IP of the VM (10.200.x.x). The pods and the VM are in the same Google network, so the database doesn't need to be reached through the Internet.
2. Remove the in-cluster database, except its Service, which is updated in step 3:

```bash
kubectl delete deployment db
kubectl delete pvc db-data
```

3. Apply the hybrid manifests. If the app from `k8s-only/` is already running, only `k8s-hybrid/` is needed:

```bash
kubectl apply -f k8s-hybrid/
kubectl get pods -w                # result and worker restart with the :hybrid image and env
```

   On an empty cluster, apply the unchanged parts first:

```bash
kubectl apply -f k8s-only/healthchecks-configmap.yaml -f k8s-only/redis.yaml -f k8s-only/vote.yaml
kubectl apply -f k8s-hybrid/
```

   Do not run `kubectl apply -f k8s-only/` afterwards: it would bring back the in-cluster db and the old result and worker.

4. Send votes and check the results page (`kubectl get svc result` for its IP):

```bash
kubectl delete job seed --ignore-not-found
kubectl apply -f k8s-only/seed/
```

## 7. Backups

```bash
ansible-playbook backup.yml
ls backups/                        # voting_db-<date>.sql
```

The playbook dumps `voting_db` on the VM, copies the file to `ansible/backups/` on your machine, then deletes it from the VM.

To restore it into a database: `psql -U db_user -h <EXTERNAL_IP> voting_db < backups/<file>.sql`

## 8. Check the tuning

```bash
ansible dbservers -b -a "sysctl vm.vfs_cache_pressure"                          # = 90
ansible dbservers -b --become-user postgres -a "psql -c 'SHOW shared_buffers'"  # ~ 25% of RAM
ansible dbservers -m setup -a "filter=ansible_memtotal_mb"                       # the fact used

# vm.vfs_cache_pressure must survive a reboot
ansible dbservers -b -m reboot
ansible dbservers -b -a "sysctl vm.vfs_cache_pressure"                          # still 90
```

## 9. Debugging tips

```bash
# Test "db" from inside the cluster
kubectl run postgres --image=postgres:15 -- sleep infinity
kubectl exec -it postgres -- pg_isready -h db
kubectl delete pod postgres

# PostgreSQL logs on the VM
ansible dbservers -b -a "tail -n 20 /var/log/postgresql/postgresql-15-main.log"

# Worker logs ("Connected to db")
kubectl logs deploy/worker --tail=5
```

## 10. Clean up

```bash
gcloud compute instances delete db-1 --zone europe-west9-a
gcloud compute firewall-rules delete allow-postgres
```
