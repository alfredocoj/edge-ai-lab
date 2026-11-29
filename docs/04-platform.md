# SaaS platform — emulated "cloud provider"

Goal: your apps talk to **market endpoints and SDKs** (`boto3`, `psycopg`, `redis-py`,
`confluent-kafka`, `nodemailer`, `twilio`), but everything runs in the lab. Moving to AWS/GCP/Twilio
in production = change an environment variable, not code.

## 1. Catalog

| Capability | Lab service | API/compatibility | Namespace | Internal endpoint |
|---|---|---|---|---|
| Object storage | **MinIO** | S3 v4 (boto3, aws-sdk, rclone) | `data` | `minio.data.svc:9000` |
| Relational DB | **CloudNativePG** (PostgreSQL 17) | Postgres wire protocol | `data` | `pg-rw.data.svc:5432` |
| Cache / KV | **Valkey** | RESP (redis-py, ioredis) | `data` | `valkey.data.svc:6379` |
| Streaming | **Strimzi / Apache Kafka** (KRaft) | Kafka protocol | `data` | `kafka-bootstrap.data.svc:9092` |
| Simple queue | **ElasticMQ** | **SQS** (boto3) | `data` | `elasticmq.data.svc:9324` |
| Transactional email | **Mailpit** (dev) / docker-mailserver (real) | SMTP + UI | `messaging` | `mailpit.messaging.svc:1025` |
| SMS | **Jasmin + SMPPSim** (SMPP) + adapter | own HTTP + Twilio fallback | `messaging` | `sms.messaging.svc:8080` |
| Push notification | **ntfy** | HTTP pub/sub, Web Push, SSE | `messaging` | `ntfy.messaging.svc:80` |
| Identity / SSO | **Keycloak** | OIDC / OAuth2 / SAML | `identity` | `keycloak.identity.svc:8080` |
| Search | Meilisearch (optional) | HTTP + SDKs | `data` | `meili.data.svc:7700` |
| Feature flags | Unleash (optional) | HTTP + SDKs | `platform` | `unleash.platform.svc:4242` |
| Image registry | **Forgejo registry** | OCI / Docker v2 | `platform` | `registry.lab.internal` |
| CI | **Forgejo Actions** | GitHub Actions-like | `platform` | `git.lab.internal` |
| App secrets | External Secrets → K8s Secret | — | `platform` | — |
| App observability | OTLP → VictoriaMetrics/VictoriaLogs | OpenTelemetry | `observability` | `otlp.observability.svc:4317` |

> **Why not LocalStack?** Its current core license is not OSI-approved, and it bundles everything
> into one process, which hides integration failures. Separate services = you test for real.
> **Why not Redpanda?** BSL license. Kafka via Strimzi is Apache-2.0.

## 2. Contract for app developers

Every new app follows the same path:

1. `gitops/apps/<app>/` with `namespace.yaml`, `deployment.yaml`, `service.yaml`, `ingress.yaml`,
   `externalsecret.yaml`, `kustomization.yaml`.
2. Namespace `apps-<app>` automatically receives (Kyverno `generate`):
   `ResourceQuota` (2 vCPU / 2 GB / 20 GB), `LimitRange`, default-deny `NetworkPolicy`,
   `app.kubernetes.io/*` labels.
3. Credentials **never** in the manifest: `ExternalSecret` pulls from the `ClusterSecretStore`.
4. Ingress: `https://<app>.lab.internal` with automatic TLS (`lab-ca`).

### `ExternalSecret` example

```yaml
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: crm-secrets
  namespace: apps-crm
spec:
  refreshInterval: 1h
  secretStoreRef: { name: lab-store, kind: ClusterSecretStore }
  target: { name: crm-secrets }
  data:
    - secretKey: DATABASE_URL
      remoteRef: { key: apps/crm, property: database_url }
    - secretKey: S3_ACCESS_KEY
      remoteRef: { key: apps/crm, property: s3_access_key }
```

## 3. How to consume each service

### S3 (MinIO)

```python
import boto3
s3 = boto3.client("s3",
    endpoint_url="http://minio.data.svc:9000",
    aws_access_key_id=os.environ["S3_ACCESS_KEY"],
    aws_secret_access_key=os.environ["S3_SECRET_KEY"],
    region_name="us-east-1")
s3.put_object(Bucket="crm-uploads", Key="a.pdf", Body=data)
```

Each app gets: 1 bucket (`<app>-uploads`), 1 MinIO user with a bucket-scoped policy, versioning on,
and lifecycle rules (abort multipart > 7 d).

### PostgreSQL (CloudNativePG)

```python
conn = psycopg.connect(os.environ["DATABASE_URL"])  # postgres://app:pwd@pg-rw.data.svc:5432/app
```

One CNPG `Cluster` per app (`instances: 1` in the lab), `postInitApplicationSQL` creating extensions
(`pgcrypto`, `uuid-ossp`, `pg_stat_statements`), backup via `barmanObjectStore` → MinIO.

### Valkey (Redis)

```python
r = redis.Redis(host="valkey.data.svc", port=6379, password=os.environ["REDIS_PASSWORD"])
```

One logical DB per app (`/0`–`/15`) or a dedicated instance (dedicated when you need a custom
`maxmemory-policy`).

### Kafka (Strimzi)

```properties
bootstrap.servers=kafka-bootstrap.data.svc:9092
```

Topics created via `KafkaTopic` (declarative, versioned). Convention: `<app>.<entity>.v1`,
`cleanup.policy=compact` for state, `delete` + 6 h retention for events. Consumer groups per app.

### SQS queue (ElasticMQ)

```python
sqs = boto3.client("sqs", endpoint_url="http://elasticmq.data.svc:9324",
                   aws_access_key_id="x", aws_secret_access_key="x", region_name="us-east-1")
sqs.send_message(QueueUrl="http://elasticmq.data.svc:9324/000000000000/crm-jobs", MessageBody=json.dumps(job))
```

For simple queues (no need for Kafka), this is 50× lighter. Rule: **Kafka for domain events with
replay; SQS for one-off jobs.**

### Email

```js
const transport = nodemailer.createTransport({
  host: "mailpit.messaging.svc", port: 1025, secure: false,
});
```

Mailpit captures everything and shows it at `https://mail.lab.internal` — it is impossible to
accidentally email a customer. When real delivery is needed: `docker-mailserver` with DKIM/SPF, same
hostname/port, zero app changes.

### SMS

Mandatory abstraction layer (`packages/notify`), two drivers:

| Driver | Use |
|---|---|
| `smpp` → Jasmin + SMPPSim | 100% local, tests the full flow, no cost |
| `twilio` (or Zenvia/SNS) | occasional real test, `TWILIO_TEST_MODE=true` |

```ts
await notify.sms({ to: "+5511...", body: "Code 123456" }); // driver comes from env
```

### Push

```bash
curl -d "Deploy finished" https://ntfy.lab.internal/crm-alerts
```

ntfy delivers via Android/iOS app, Web Push (service worker), and SSE. Topics per app and severity
(`<app>-alerts`, `<app>-deploys`). Replaces FCM/APNs in development; the `fcm` driver comes in when
there is a real mobile app.

### Identity (Keycloak)

One realm per app (`crm`, `billing`), OIDC clients (`crm-web`, `crm-api`), groups = roles.
Frontend uses `oidc-client-ts`/`next-auth`; the API validates JWTs via JWKS
(`https://auth.lab.internal/realms/crm/protocol/openid-connect/certs`).

## 4. Golden rules (what keeps this healthy)

1. **No `latest`** — Kyverno blocks it; every image has an immutable tag or digest.
2. **Every pod has requests/limits** — Kyverno blocks otherwise; this is what prevents OOM on the
   4 GB node.
3. **Every namespace has a quota** — generated automatically; without it one app can take down the lab.
4. **Default-deny network** — grant explicitly; Cilium/Hubble shows what your app actually calls.
5. **Credentials only via ExternalSecret** — never `kubectl create secret` by hand.
6. **Tested backup** — a backup that was never restored is not a backup.
7. **Visible cost** — OpenCost per namespace; if an app "costs" 40% of the cluster, you know it.
