# Testing Instructions

> Load when: testing the Telegraf client (`client/Telegraf/`): running `install.sh`, `telegraf --once` or Telegraf as a service with the client configuration, on a test machine or in a container.

[Back to Local Instructions Index](index.md)

## Telegraf client test runs never write to production (MANDATORY)

* A test run of the client must never write to the production output. Its metrics carry the test machine's or container's host name, so `HostNotReporting` fires for a host that never existed until the series ages out.
* `telegraf.conf` writes to `TELEGRAF_OUTPUT_URL` when it is set, and to production only when it is unset. Every test run sets it to a test endpoint.
* For a one-off run of the configuration, use `test/telegraf-test-output.sh` (`CONTAINER_ENGINE=podman` locally). It fails if anything connects to the production host name.
* To test `install.sh` in a container: start it with `--hostname telegraf-test`, `--add-host monitoring.markridgwell.com:127.0.0.1` and `--add-host monitoring.markridgwell.com:::1`, run `test/write_recorder.py` in it, and write `TELEGRAF_OUTPUT_URL=http://127.0.0.1:8086` to `/etc/default/telegraf` before the first run. `install.sh` refuses to run in a podman or docker container without that setting. Add both `--add-host` entries: with only the IPv4 one the name still resolves to the public IPv6 address.
* `telegraf --test` and `telegraf config check` do not write to any output and need no override.
