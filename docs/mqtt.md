# MQTT appliance state

Autonomy publishes this home's appliance state to the freedriver.io Mosquitto broker. Publishing runs when `autonomy.mqtt.enabled=true`.

Every MQTT line uses the logger category `io.freedriver.autonomy.mqtt`. Techops reads them with:

```
journalctl --user-unit autonomy-next.service | grep 'io.freedriver.autonomy.mqtt'
```

`autonomy-next.service` is the unit that enables MQTT. `autonomy.service` stays disabled.

Per-publish lines are DEBUG. The default level is INFO. Set `quarkus.log.category."io.freedriver.autonomy.mqtt".level=DEBUG` to see them. "Sent" in the once-a-minute INFO summary is a QoS 1 publish that returned after PUBACK. `acknowledged` counts those; `failed` counts publishes that returned without a PUBACK.

## Modules

* `mqtt-api` is the client-agnostic API: `MqttConnector`, `MqttSettings`, `ApplianceStateSource`, `ApplianceCommandSink`, and the logger category. The command-list ports `CommandListSink`, `PendingSource`, and `ScheduledListener` name the contract records `ApplianceCommandList` and `PendingCommand`. The MQTT client stays in `mqtt-impl`.
* `mqtt-impl` is the Eclipse Paho MQTT v3 1.2.5 client, TLS, reconnect, and logging. It references Paho and `io.freedriver:freedriver-mqtt-contract`.
* `quarkus` depends on `mqtt-api` at compile scope and on `mqtt-impl` at runtime scope. Service sources call the `mqtt-api` interfaces. A later client swap stays inside `mqtt-impl`.

The wire types are freedriver-web's `io.freedriver:freedriver-mqtt-contract` (`Appliance`, `ApplianceStateMessage`, `ApplianceJson`, `ApplianceSchemas`, `ApplianceCommandList`, `PendingCommand`, `ScheduledCommandsMessage`).

## Contract version

`freedriver-mqtt-contract.version` in the root `pom.xml` names a released `io.freedriver:freedriver-mqtt-contract`. freedriver-web publishes it, with its parent pom `io.freedriver:freedriver-web`, from a release tag to GitHub Packages `lonewatt/freedriver-web` (workflow `publish-mqtt-contract.yml`). The pom comment records the tag and commit. 1.12.0 is tag `v1.12.0`, commit `01f93edeb79ed375017609afacc58067b483a763`.

To move to a newer contract, publish that release in freedriver-web first, then change the property.

Maven reads it through the `github-freedriver-web` repository in the root `pom.xml`. A local build needs a `server` entry with that id in `~/.m2/settings.xml`, with a token that can read lonewatt packages (`read:packages`), the same as the `github` entry for the freedriver packages. CI fetches it in the "Fetch the freedriver release artifacts from GitHub Packages" step.

JDK 23 is required. freedriver-web sets `maven.compiler.release` to 23, and autonomy compiles with source and target 23.

## Wire

Topic: `freedriver/v1/{instanceId}/appliances` (`ApplianceSchemas.appliancesTopic`). QoS 1, retain false. `instanceId` is the topic segment.

When MQTT is on, CDI event observers also publish a `MetricsPoint` JSON body to `freedriver/v1/{instanceId}/metrics` (`MqttMetricsEmitter.topic`). QoS 1, retain false. A down broker is queued and resent on the next emit. GPIO handlers do not call the emitter.

Body. Every state publish lists every appliance. `appliedCommandId` is set only on the publish right after a command is applied, to that command id. A periodic publish leaves it null:

```json
{
  "instanceName": "example",
  "appliedCommandId": null,
  "appliances": [
    {"applianceName": "fridge", "state": true}
  ]
}
```

TLS to `host:port` (default `mqtt.freedriver.io:8883`). Hostname verification is always on. Leave `ca-file` unset: the broker certificate is Let's Encrypt, and the JVM public CA trust store is the trust anchor. `ca-file` replaces that trust store with the certificates in the file, and hostname verification stays on either way. A certificate that is trusted but names a different host is refused and logged as `hostname mismatch`.

Reconnect is autonomy's capped exponential backoff (1s initial, 60s cap, up to 20% jitter), with each attempt number and delay logged. It retries for the life of the process. Each new session is clean and publishes the current snapshot. A failed first connect leaves the process running.

Names that are blank or longer than `ApplianceSchemas.NAME_MAX` (64) stay out of the body, so one bad alias leaves the rest of the publish intact.

## State source

Names come from `SimpleAliasService.getMappings()` (`~/.config/autonomy/mappings_v2.json`). On/off comes from the `@ConnectorCache` `Map<PinCoordinate, Boolean>`. The publisher reads those two sources.

The connector checks about once a second. It publishes when the cached map changes, on every connect, and at least every `publish-interval` (default 10s).

Duplicate names: boards are ordered by connector UUID. Within a board, mapping list order is kept. The first appliance with a given name is the one that is published. Later copies are dropped, and one WARN is logged on `io.freedriver.autonomy.mqtt`. The wire is keyed by appliance name.

The published map includes pins that are already in the cache. When the mappings name appliances and the cache is still empty, the publisher skips that cycle. An empty appliance list goes out when the mappings list zero appliances.

`SimpleAliasHandler.setGroup` writes the board through `ConnectorService.writeDigital` and stores that digital response in the connector cache, the same way `setState` does. The next publish, including the one that follows the local change, includes every appliance the group switched. Appliances the board response does not mention keep their cached state.

## Commands

Subscribe stays off unless `autonomy.mqtt.commands-enabled` is the value `true`. That flag is separate from `autonomy.mqtt.enabled`. Any other value, including the default `false`, logs once on `io.freedriver.autonomy.mqtt` and leaves the process running. This build leaves the flag `false` and leaves `freedriver.appliances.live-commands` unset. Deploy order keeps the command-lists and scheduled topics off the live broker until the freedriver-web#636 grants are on that broker. The hakobune check is a later pass.

When the flag is `true` and MQTT is on, the connector subscribes to the exact topics `freedriver/v1/{instanceId}/commands` (`ApplianceSchemas.commandsTopic`) and `freedriver/v1/{instanceId}/command-lists` (`ApplianceSchemas.commandListsTopic`). Both are QoS 1, retain false, with no wildcard. A command body is the contract's `ApplianceCommandMessage` (`commandId`, `applianceName`, `state`), read with `ApplianceJson.readCommand`. A command list is `ApplianceCommandList`, read with `ApplianceJson.readCommandList`. Retained messages are ignored. A payload larger than `command-max-bytes` (default 4096) is rejected before parse. An unknown appliance, a malformed message, or a list the sink returns as refused or dropped is logged with the topic and a short reason. The sink's `Applied` list id is the next state publish's `appliedCommandId`.

The connector publishes `freedriver/v1/{instanceId}/scheduled` (`ApplianceSchemas.scheduledTopic`) at QoS 1 with retain false at the start of every connected session, after every applied list, and after every fired entry. The body is `ScheduledCommandsMessage`. An empty `pending` array is a real publish. The publish is independent of the state-publish interval and of an empty appliance cache. A refused command-lists SUBACK, or a refused scheduled publish while the client is still connected, is logged and retried on its own. The commands subscription and the command apply path stay up.

Received, applied, and rejected commands are logged on `io.freedriver.autonomy.mqtt` with the topic and a short reason. The line leaves out the payload and the broker password.

A queued backlog keeps the latest command per appliance name and leaves an older one unapplied. Command lists keep arrival order and run on the same apply thread. After a command or an applied list, the next state publish on `freedriver/v1/{instanceId}/appliances` lists every appliance and sets `appliedCommandId` to that command id or list id. The next periodic publish leaves `appliedCommandId` null.

## Configuration

Prefix `autonomy.mqtt`. Every value is text, including `enabled`, `port`, and the durations, so a malformed value leaves the process running. `MqttStatePublisher` parses `MqttStartupConfig` once the application is up. With MQTT disabled, the required identity keys are optional. A missing or invalid key, a port outside 1–65535, a duration that is zero or negative, or an `enabled` value other than `true` or `false`, is named in one ERROR on `io.freedriver.autonomy.mqtt`. The password is never logged. MQTT stays off and the service keeps running:

```
MQTT off; invalid configuration keys=autonomy.mqtt.instanceId,autonomy.mqtt.passwordFile
```

A bad password, a missing password file, or a broker that is down leaves the process running; the connector keeps retrying.

The password file is a path the operator sets. On a deployed host it lives in that user's `~/.config/autonomy/` directory. Before the file is read, group and other permission bits are off (`600` or `400`; owner execute is also owner-only). A file that group or others can read, write, or execute keeps MQTT off. The process keeps running. One ERROR line on `io.freedriver.autonomy.mqtt` names the path. The password is never logged:

```
MQTT off; password file is readable or writable by group or others path=<path>
```

The reader removes one trailing `\n` or `\r\n`. A trailing space, a leading space, or a second newline stays part of the password.

| Key | Default | Required when enabled |
| --- | --- | --- |
| `enabled` | `false` | `true` or `false` |
| `host` | `mqtt.freedriver.io` | hostname or IPv4 address |
| `port` | `8883` | 1–65535 |
| `username` | | yes |
| `password-file` | | yes, path only; owner-only mode; the password is never logged |
| `ca-file` | JVM public CAs | leave unset in deployment; the broker certificate is Let's Encrypt |
| `client-id` | `autonomy-<instanceId>` | optional override |
| `instance-id` | | yes, UUID |
| `instance-name` | | yes, non-blank |
| `publish-interval` | `10s` | positive |
| `keepalive` | `60s` | positive; Paho receives whole seconds, minimum 1 |
| `connect-timeout` | `10s` | positive; Paho receives whole seconds, minimum 1 |
| `commands-enabled` | `false` | only `true` subscribes; any other value logs once, does not subscribe, and does not stop the process |
| `command-max-bytes` | `4096` | positive byte limit; a larger command payload is rejected before parse |

Startup INFO lists host, port, client id, instance id, instance name, trust source (`jvm-cacerts` or `ca-file`), and publish interval. The broker username stays off that line. The password is never logged.

Connect failures name the cause: `certificate not trusted`, `hostname mismatch`, `bad credentials` (MQTT code 4), `not authorized` (code 5), `unreachable or timeout`, or `other` together with the cause's class name. An unreadable password or CA file is `password file unreadable` or `ca file unreadable`. INFO logs every reconnect attempt with its number and delay. WARN logs every 5th consecutive failure with the attempt number, the next delay, and the cause.

Example (placeholders). `ca-file` stays unset. A properties file stores the password path as an absolute path. The deployed file is `~/.config/autonomy/mqtt-password`, mode `600` or `400`.

```
autonomy.mqtt.enabled=true
autonomy.mqtt.host=mqtt.freedriver.io
autonomy.mqtt.port=8883
autonomy.mqtt.username=<broker-username>
autonomy.mqtt.password-file=/home/<user>/.config/autonomy/mqtt-password
autonomy.mqtt.instance-id=00000000-0000-4000-8000-000000000000
autonomy.mqtt.instance-name=example
autonomy.mqtt.publish-interval=10s
```

Leave `autonomy.mqtt.commands-enabled` unset or `false`. Do not set `freedriver.appliances.live-commands` here.

Equivalent environment variables: `AUTONOMY_MQTT_ENABLED`, `AUTONOMY_MQTT_USERNAME`, `AUTONOMY_MQTT_PASSWORD_FILE`, `AUTONOMY_MQTT_INSTANCE_ID`, `AUTONOMY_MQTT_INSTANCE_NAME`, and the same pattern for the other keys.

`autonomy-next.service` enables MQTT. `autonomy.service` stays disabled. The two units would otherwise share the client id `autonomy-<instanceId>`. Leave the unit files as they are and enable MQTT from `~/.config/systemd/user/autonomy-next.service.d/mqtt.conf`. `%h` is that user's home:

```
[Service]
Environment=AUTONOMY_MQTT_ENABLED=true
Environment=AUTONOMY_MQTT_USERNAME=<broker-username>
Environment=AUTONOMY_MQTT_PASSWORD_FILE=%h/.config/autonomy/mqtt-password
Environment=AUTONOMY_MQTT_INSTANCE_ID=00000000-0000-4000-8000-000000000000
Environment=AUTONOMY_MQTT_INSTANCE_NAME=example
```

Leave `AUTONOMY_MQTT_CA_FILE` unset.

## CI

Workflow coverage for these modules is [autonomy#61](https://github.com/kazetsukaimiko/autonomy/issues/61). That job builds `mqtt-api,mqtt-impl,quarkus`.
