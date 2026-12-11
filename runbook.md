# Runbook - CLO835 Project 12: Secrets rotation with zero downtime

Student ID: **105823249** - every command below is copy-paste ready.
Run everything on the kubeadm control-plane node (EC2), from the repo root, unless a step says otherwise.

```bash
NS=rotation-105823249      # set these two once in every terminal you open
URL=http://$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'):30080/
```

| Object | Name |
|---|---|
| Cluster | kubeadm on AWS EC2: 1 control-plane + worker nodes (Terraform) |
| MySQL disk | PV `mysql-pv-105823249` (hostPath on the worker labelled `storage-105823249=mysql`) |
| Namespace | `rotation-105823249` |
| MySQL Deployment / Service | `mysql-105823249` |
| Web app Deployment / NodePort Service | `webapp-105823249` (port 30080) |
| App Secret (keys `username`, `password`) | `db-cred-105823249` |
| MySQL root Secret | `mysql-root-105823249` |
| Database | `app_105823249` |
| DB users | `appuser_v1_105823249`, `appuser_v2_105823249`, `appuser_v3_105823249` |

---

## 1. Bootstrap onto the kubeadm cluster

The cluster (1 control-plane + workers on EC2) is created first with Terraform.
Then, on the control-plane node:

```bash
kubectl get nodes          # every node Ready
git clone https://github.com/TDPATEL1224/k8s-zero-downtime-secret-rotation.git
cd k8s-zero-downtime-secret-rotation
./bootstrap.sh
```

What it does: checks the nodes, removes any previous run, labels one worker
`storage-105823249=mysql` and creates MySQL's PersistentVolume there (kubeadm
has no default StorageClass), then namespace, Secrets, MySQL, seed Job, web app
and a smoke test.

**Expected end state** (last lines of output):

```
owner=105823249 connected_as=appuser_v1_105823249
[hh:mm:ss] DONE in ... seconds
mysql-105823249-...        1/1 Running   (on the labelled worker)
mysql-seed-105823249-...   0/1 Completed
webapp-105823249-... (x2)  1/1 Running
Website URL for this cluster:  http://<worker-IP>:30080/
```

Safe to re-run: it deletes the namespace and the volume first, and gives MySQL a
fresh data folder each time.

---

## 2. Start and read the monitor

Use a dedicated terminal and leave it visible for the whole demo.

```bash
./monitor.sh
```

Each second it prints one line:

```
21:32:57 total=73 failed=0 last=owner=105823249 connected_as=appuser_v3_105823249
```

- `total=` - requests sent so far
- `failed=` - **the counter that must stay 0**. Any non-200 or connection error increments it.
- `last=` - the last good response; shows which DB user is live.
- A failure looks like `failed=1 last=FAILED (http=000)` (000 = no connection) or `http=500`.

Stop with **Ctrl+C**; it prints `FINAL: total=N failed=0`.

---

## 3. Rotate to v2

```bash
./rotate.sh v2
```

What the script runs, in order (shown here as the equivalent manual commands):

**Step 1 - create the new user with identical grants** (runs as root inside the MySQL Pod):

```sql
CREATE USER IF NOT EXISTS 'appuser_v2_105823249'@'%' IDENTIFIED BY '<new random password>';
ALTER USER 'appuser_v2_105823249'@'%' IDENTIFIED BY '<new random password>';
GRANT SELECT ON app_105823249.* TO 'appuser_v2_105823249'@'%';
```

The password comes from `openssl rand -hex 12` and is never written to disk.
The script then logs in as the new user to prove it works before going on.

**Step 2 - update the Secret:**

```bash
kubectl -n $NS create secret generic db-cred-105823249 \
  --from-literal=username=appuser_v2_105823249 \
  --from-literal=password=<new random password> \
  --dry-run=client -o yaml | kubectl apply -f -
```

**Step 3 - roll the Deployment:**

```bash
kubectl -n $NS rollout restart deployment/webapp-105823249
kubectl -n $NS rollout status deployment/webapp-105823249
```

**Step 4 - verify:**

```bash
curl $URL
# owner=105823249 connected_as=appuser_v2_105823249
```

**Step 5 - pause.** The script asks `Drop old user appuser_v1_105823249 now?`

- Type `yes` to run:

  ```sql
  DROP USER IF EXISTS 'appuser_v1_105823249'@'%';
  ```

- Type anything else to keep v1 (needed if the instructor declares v2 compromised right now - see section 5, case A).

---

## 4. Prove the old credential is dead

```bash
kubectl -n $NS run mysql-client --rm -it --image=mysql:8.0 --restart=Never -- \
  mysql -h mysql-105823249 -u appuser_v1_105823249 -p
```

Type any password at the prompt. Expected:

```
ERROR 1045 (28000): Access denied for user 'appuser_v1_105823249'@'...' (using password: YES)
```

Backup (no client Pod to start, so no output can be missed): test the login
from inside the running MySQL Pod:

```bash
kubectl -n $NS exec deploy/mysql-105823249 -- \
  mysql -h 127.0.0.1 -u appuser_v1_105823249 -pwrongpass -e 'SELECT 1'
# ERROR 1045 (28000): Access denied for user 'appuser_v1_105823249'@'localhost' (using password: YES)
```

Show the surviving user works:

```bash
curl $URL
# owner=105823249 connected_as=<surviving user>
```

---

## 5. Roll back a rotation (v2 declared compromised)

Keep `./monitor.sh` running throughout.

### Case A - v1 still exists (answered "no" at the v2 pause)

```bash
./rotate.sh v1
```

The script resets v1 to a fresh password (v1's old password was lost when the
Secret was overwritten; resetting is safe because no Pod uses v1 at this point),
updates the Secret, rolls the Deployment, verifies `connected_as=appuser_v1_105823249`,
then at its pause answer **`yes`** to drop **v2**.

### Case B - v1 was already dropped

```bash
./rotate.sh v3
```

Creates a brand-new v3 user, switches the Secret, rolls, verifies
`connected_as=appuser_v3_105823249`, then at its pause answer **`yes`** to drop **v2**.

Then prove v2 is dead (section 4 with `-u appuser_v2_105823249`).

### If the instructor deletes a web Pod mid-rollback

Nothing to type. The Deployment replaces it automatically. To watch:

```bash
kubectl -n $NS get pods -l app=webapp-105823249 -w
```

The monitor stays at `failed=0` because the readiness probe only sends traffic
to Pods that pass `/healthz`, the `preStop` sleep keeps a dying Pod serving for
10 s while it is removed from the Service, and both the old and new users are
valid until the script's final pause.

---

## 6. Inspect what a running Pod actually sees

```bash
# What the Pod reads from its mounted Secret file
kubectl -n $NS exec deploy/webapp-105823249 -- cat /etc/dbcred/username; echo

# What the Secret object currently holds
kubectl -n $NS get secret db-cred-105823249 -o jsonpath='{.data.username}' | base64 -d; echo
```

The two values match after a rotation. They can differ briefly after the
Secret is changed and before the kubelet syncs the mounted file (up to about a
minute) - one reason `rotate.sh` rolls the Deployment instead of waiting.

---

## 7. Env var vs file mount - demonstration

`manifests/webapp-envvar-variant.yaml` is **not** deployed by `bootstrap.sh`.
Run this only as a rehearsal, never during the timed demo.

```bash
# 1. Start the env-var variant (its label differs, so it gets no traffic)
kubectl apply -f manifests/webapp-envvar-variant.yaml
kubectl -n $NS rollout status deployment/webapp-envvar-105823249

# 2. Both see the current user
kubectl -n $NS exec deploy/webapp-envvar-105823249 -- env | grep DB_USERNAME
kubectl -n $NS exec deploy/webapp-105823249 -- cat /etc/dbcred/username; echo

# 3. Change the Secret to a NEW VALID credential WITHOUT restarting anything
NEWPW=$(openssl rand -hex 12)
kubectl -n $NS exec -i deploy/mysql-105823249 -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot' <<SQL
CREATE USER IF NOT EXISTS 'appuser_v9_105823249'@'%' IDENTIFIED BY '$NEWPW';
GRANT SELECT ON app_105823249.* TO 'appuser_v9_105823249'@'%';
SQL
kubectl -n $NS create secret generic db-cred-105823249 \
  --from-literal=username=appuser_v9_105823249 --from-literal=password=$NEWPW \
  --dry-run=client -o yaml | kubectl apply -f -

# 4. Watch the mounted file change in place (kubelet sync, up to ~1 minute)
for i in $(seq 1 20); do
  kubectl -n $NS exec deploy/webapp-105823249 -- cat /etc/dbcred/username; echo; sleep 5
done

# 5. The env var is still the OLD value - env vars are copied once at container start
kubectl -n $NS exec deploy/webapp-envvar-105823249 -- env | grep DB_USERNAME

# 6. Clean up: remove the variant, then rotate normally to leave a known state
kubectl delete -f manifests/webapp-envvar-variant.yaml
./rotate.sh v2    # answer yes at the pause to drop appuser_v9_105823249
```

**Why we still roll the Deployment even though file mounts update in place:**

1. **Re-authentication** - every Pod opens fresh connections as the new user, provably.
2. **Kubelet sync lag** - the file update can take up to about a minute; we do not wait an unknown time.
3. **Deterministic cutover** - `rollout status` tells us exactly when every Pod is on the new credential, so we know when it is safe to drop the old user.

---

## 8. Break and repair (live challenge)

**What I break:** the web app's database address. I set `DBHOST` to a name
that does not exist, which starts a rolling update with a broken setting.

**What I expect:** Kubernetes starts 1 new Pod (`maxSurge: 1`). It can never
reach MySQL, so `/healthz` returns 503 and the Pod stays `0/1` (not Ready).
Because `maxUnavailable: 0`, the 2 old Pods are never removed and the Service
only sends traffic to Ready Pods. **The monitor stays at `failed=0`.** The
rollout is stuck, not broken for users.

```bash
# BREAK - introduce an incorrect configuration value
kubectl -n $NS set env deployment/webapp-105823249 DBHOST=mysql-wrong-105823249
```

**Verify the failure:**

```bash
kubectl -n $NS get pods -l app=webapp-105823249 -o wide
# 2 old Pods 1/1 Running, 1 new Pod 0/1 Running

kubectl -n $NS rollout status deployment/webapp-105823249 --timeout=20s
# error: timed out waiting for the rollout to finish

curl $URL
# still answers: owner=105823249 connected_as=... (served by the old Pods)
```

**Diagnose with the runbook:**

```bash
# Why is the new Pod not Ready?
kubectl -n $NS describe pod <new-pod-name> | grep -A3 -i readiness
# Readiness probe failed: HTTP probe failed with statuscode: 503
# (or: context deadline exceeded)

# What setting does the new Pod have?
kubectl -n $NS exec <new-pod-name> -- env | grep DBHOST
# DBHOST=mysql-wrong-105823249   <- the bad value

# What is the correct name?
kubectl -n $NS get svc
# mysql-105823249   ClusterIP ... 3306/TCP
```

**Repair:** roll back to the last good version of the Deployment.

```bash
kubectl -n $NS rollout undo deployment/webapp-105823249
kubectl -n $NS rollout status deployment/webapp-105823249
```

**Verify the repair:**

```bash
kubectl -n $NS get pods -l app=webapp-105823249 -o wide   # 2 Pods 1/1, the bad Pod is gone
kubectl -n $NS rollout history deployment/webapp-105823249
curl $URL                               # owner=105823249 connected_as=...
```

The monitor shows `failed=0` the whole time.

**Backup challenge (if time is short): delete a web Pod.**

```bash
kubectl -n $NS delete pod <web-pod-name>
kubectl -n $NS get pods -l app=webapp-105823249 -w
```

The ReplicaSet creates a replacement; it gets traffic only after its readiness
probe passes; the monitor stays at `failed=0`.

---

## 9. Demo order (10 minutes, cluster already bootstrapped)

1. Objective and architecture diagram: nodes, which Pod runs on which node, components.
   Show it live: `kubectl get nodes -o wide` and `kubectl -n $NS get pods -o wide`.
2. `curl $URL` - shows `connected_as=appuser_v1_105823249`.
3. Terminal 1: `./monitor.sh` - leave it running to the end.
4. Terminal 2: `./rotate.sh v2` - at the pause, answer `yes` (or follow section 5 if the professor calls a twist).
5. Section 4 - prove the dropped user gets `Access denied`.
6. Section 8 - break and repair.
7. Ctrl+C the monitor and read the `FINAL:` line.
