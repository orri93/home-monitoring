# home-monitoring

Receives indoor temperature, barometric pressure, and relative humidity from
ESP32-based devices over MQTT. The edge stack stores readings in PostgreSQL
for local use. The repository also contains the configuration from a cloud
trial that was discontinued because of cost.

The device lives in the `orri93/electronics` repository:

- [esp32htv1 KiCad project](https://github.com/orri93/electronics/tree/main/circuits/esp32htv1):
  ESP32-WROOM-32UE, BME280 sensor, and an optional EA DOGS102N-6 display.
- [Indoor Ambient Monitoring firmware](https://github.com/orri93/electronics/tree/main/src/indoor-ambient-monitoring):
  ESP-IDF project with device configuration, flashing, and serial diagnostics.

## What the receiver accepts

The edge routes support both firmware modes. In the topics below, `iam/`
is the firmware's default topic prefix.

| Firmware mode | MQTT topic and payload | Receiver behavior |
| --- | --- | --- |
| Continuous | `iam/<device-id>/temperature`, `/pressure`, and `/humidity`. Each message is a bare decimal string, for example `23.4500`. Units are °C, Pa, and % RH respectively. | Ingested for `indambmon1` through `indambmon5`. The default report interval is 60 seconds; messages use QoS 0 and are not retained. |
| Deep sleep | `iam/<device-id>/measurements`. A single JSON object per wake, for example `{"temperature_c":23.4500,"pressure_pa":101325.0000,"humidity_pct":45.6000}`. | Ingested for `indambmon1` through `indambmon5`. The three fields must be JSON numbers. The device uses QoS 1 without retention, so a report can be delivered more than once. |

Set the firmware's MQTT host to the edge host and its port to `1883` unless
the deployment uses a different port. Set the MQTT credentials to match the
edge broker. An arbitrary device ID or topic prefix may be accepted by the
broker but will not match the fixed ingestion routes. To add a device
outside the listed IDs, add matching edge routes and, if cloud
forwarding is in use, corresponding cloud routes. Continuous-mode firmware
also subscribes to `iam/<device-id>/control` and logs the topic of incoming
messages; this repository does not send control commands.

## How readings move through the system

```text
ESP32 / BME280
    | MQTT :1883
    v
Edge ActiveMQ Classic topic
    |-- Camel -> local queue -> Camel/JDBC -> edge PostgreSQL (iam)
    |
    `-- Camel -> cloud-forwarding queue -> OpenWire :61616
                                             |
                                             v
                                  Cloud ActiveMQ queue
                                             |
                                             v
                                  Camel/JDBC -> cloud PostgreSQL (iam)
                                  (historical cloud trial)
```

For example, `iam/indambmon1/temperature` arrives as the ActiveMQ topic
`iam.indambmon1.temperature`. In [the edge routes](edge/activemq-conf/camel.xml),
separate topic consumers wrap the numeric body in JSON with `ts` and `value`.
One puts it on the local queue `iam.indambmon1.temperature`. When cloud
forwarding is enabled, the other puts it on `iam.cloud.indambmon1.temperature`.
A forwarding route reads that queue and sends it to
`iam.indambmon1.temperature` on the configured cloud broker.
[The cloud routes](cloud/activemq-conf/camel.xml) consume the incoming queue
and write to the cloud database; they do not query or replicate the edge
database.

For deep sleep, Camel validates the bundle before sending readings to the
same three per-measurement queues. All three share one edge timestamp,
including the cloud copies when forwarding is enabled. Malformed or incomplete
bundles are logged as route failures and do not produce readings.

Both databases store one row per measurement in
`iam(ts, device, measurement, value)`. Camel gets the device and measurement
from the route, not from the payload. The `ts` column is a PostgreSQL
`TIMESTAMP` without a time zone. The edge routes stamp messages using their
own clock, not the device's sample time. For continuous reports, the local
and forwarding routes stamp independently, so copies of the same reading
need not have identical timestamps. The raw table does not enforce uniqueness,
and a broker acknowledgment does not confirm a database write.

## Compose stacks and local configuration

| Service | Edge host port | Cloud host port | Purpose |
| --- | --- | --- | --- |
| ActiveMQ Classic 5.18.6 | `1883`, `61616`, `8161` | `61616`, `8161` | MQTT ingress at the edge, OpenWire forwarding, and web console. The cloud broker has an MQTT listener inside the container, but Compose does not publish it. |
| PostgreSQL 15.10 | `5432` | `5432` | Independent databases. Camel connects to `db:5432` over the Compose network. |
| Grafana 11.5.1 | `3000` | `3000` | Available for visualization; datasource and dashboards are not provisioned in this repository. |
| Node-RED 2.1.3 | `1880` | Not included | Edge-only service. No flows are checked in, and Camel does not depend on it for ingestion. |

See [edge Compose](edge/docker-compose.yml) and
[cloud Compose](cloud/docker-compose.yml). Each stack keeps state in named
volumes, including PostgreSQL data and the ActiveMQ KahaDB store. The edge and
cloud definitions publish overlapping host ports; running them side by side
on the same host requires separate Compose project names and non-conflicting
host port mappings.

Before starting a stack:

1. Copy the env examples in the stack directory (`.example` removed) and
   replace the password placeholders. For edge, use
   [`.env.example`](edge/.env.example), [`activemq.env.example`](edge/activemq.env.example),
   and [`db.env.example`](edge/db.env.example). For cloud, use
   [`activemq.env.example`](cloud/activemq.env.example) and
   [`db.env.example`](cloud/db.env.example); cloud does not need a `.env` file.
   The database name is `activemq`; the Camel datasource uses the PostgreSQL
   user and password from `db.env`. On an existing volume these must match
   the database role's existing credentials.
2. Provide `activemq-conf/jetty-realm.properties` using the
   [edge example](edge/activemq-conf/jetty-realm.example) or
   [cloud example](cloud/activemq-conf/jetty-realm.example). This configures
   web-console access separately from the MQTT/OpenWire credentials.
3. From the selected stack directory, run `docker compose config --quiet`,
   then `docker compose up -d` once the configuration is ready. For an
   existing installation, keep its Compose project name so it uses the
   existing named volumes. Compose startup order is not a readiness check.

On the edge, Compose builds `postgres-cron:15.10` locally from
[Dockerfile.postgres](edge/Dockerfile.postgres); the tag is not a published
image. Compose may still download the base `postgres:15.10` image when
building it.

For an existing deployment, move the MQTT/OpenWire username and password from
`ACTIVEMQ_CONNECTION_USER` and `ACTIVEMQ_CONNECTION_PASSWORD` to `BROKER_USER`
and `BROKER_PASSWORD` in `activemq.env`. The `BROKER_*` variables configure
the mounted XML directly. Do not keep the old `ACTIVEMQ_CONNECTION_*` settings
or `ACTIVEMQ_JMX_*` settings: the image entrypoint uses them to try to rewrite
that XML. Configure console credentials in `jetty-realm.properties`, not with
`ACTIVEMQ_WEB_*` variables.

Keep local credentials out of Git. The supplied routes use plaintext MQTT
and OpenWire and are intended for trusted networks; do not expose the
published database, broker, or web ports directly to the Internet. The
current Camel routes assume trusted, numeric telemetry from publishers.

### Enable or disable cloud forwarding

Forwarding is off by default. Local ingestion runs in either mode, and
when forwarding is off no new cloud copies are queued. For an edge-only
installation no cloud address is needed.

To turn it on, set these values in `edge/.env`, using the cloud broker's
reachable DNS name or IP address:

```dotenv
CLOUD_FORWARDING_ENABLED=true
CLOUD_BROKER_URL=tcp://cloud-broker.example.invalid:61616
```

The cloud broker must accept the edge's `BROKER_USER` and `BROKER_PASSWORD`.
An existing `GOSAZURE` IP setting still works as the host if
`CLOUD_BROKER_URL` is unset, but no longer enables forwarding on its own.

Run `docker compose up -d --no-deps activemq` from `edge` to apply the change.
To turn forwarding off again, set `CLOUD_FORWARDING_ENABLED=false` and rerun
the command. Messages already in the forwarding queues are not deleted;
they can be sent when forwarding is re-enabled.

## Database initialization and planned edge retention

Compose mounts each stack's `init.sql` into the PostgreSQL entrypoint's
initialization directory. It only runs automatically when the database data
directory is empty. Restarting an existing deployment does not apply schema
changes; use an explicit migration and back up the data first. Do not remove
the database volume to apply an update.

The [cloud schema](cloud/init.sql) has a raw `iam` table and no scheduled
retention. The rollout of the rollups and retention jobs in
[edge/init.sql](edge/init.sql) is **planned, not deployed**. A fresh edge
database initialized from this repository uses a custom PostgreSQL image
with `pg_cron`, indexes, and hourly and daily tables. Each aggregate groups
by device and measurement and stores count, average, minimum, maximum,
first, and last values. Daily averages weight hourly averages by sample count.

| Scheduled time (intended UTC) | Planned edge job |
| --- | --- |
| 02:15 | Roll up completed hours from `iam` to `iam_hourly`. |
| 02:20 | Roll up completed days from `iam_hourly` to `iam_daily`. |
| 02:30 | Purge raw rows older than 30 days when a matching hourly bucket exists. |
| 02:35 | Purge hourly rows older than 18 months when a matching daily bucket exists. |

There is no scheduled daily-table purge. Before enabling these jobs, verify
that `pg_cron` and `iam` are both in the `activemq` database. Also verify the
scheduler and database time zones and the handling of partial buckets: the rollups
overwrite aggregates from the source rows still present. A late arrival
after source rows have been purged, or a retention cutoff that splits a
bucket, can cause a later run to replace a complete aggregate with a
partial one.

## Checking the edge data path

1. Check the device's serial log for Wi-Fi and MQTT connection status. On the
   edge broker, subscribe with an authenticated MQTT client to
   `iam/<device-id>/#` to confirm the actual topics and payloads.
2. For either firmware mode, inspect the edge ActiveMQ console for the
   corresponding `iam.<device-id>.<measurement>` queue and check
   `docker compose logs activemq db` if there is no database row. Check the
   `iam.cloud.*` queues separately if investigating forwarding.
3. In PostgreSQL, query the sensor table rather than relying on a broker
   acknowledgment or a Grafana dashboard to confirm ingestion:

   ```sql
   SELECT ts, device, measurement, value
   FROM iam
   WHERE device = 'indambmon1'
   ORDER BY ts DESC
   LIMIT 20;
   ```

   For a deep-sleep report, expect temperature, pressure, and humidity rows
   with the same `ts`. Check the ActiveMQ logs for validation errors if the
   bundle arrived but produced no rows.
