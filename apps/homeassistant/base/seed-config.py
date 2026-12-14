"""First-start seeds for Home Assistant. Runs in an init container of the app's
own image, before the server's first boot, and only ever writes what is absent:
existing data is the user's, and a version bump re-reads the store through Home
Assistant's own migrations.

1. configuration.yaml and the files its includes name. With a configuration.yaml
   present Home Assistant writes none of its defaults, and a missing include
   makes it reject the configuration and start without it. So upstream's own
   writer produces the files and this only appends the block upstream does not
   write: external_url, so links and webhook URLs use the app's HTTPS address.

2. .storage/http, reverse-proxy trust, in the confirmed (`stable`) slot. Since
   2026.8 these settings live in this store, not YAML. A default install trusts
   no proxy and answers any request carrying X-Forwarded-For, which Traefik adds
   to every request, with HTTP 400: the app's address is dead straight after
   install. The YAML `http:` block is no way out: it is imported as an
   unconfirmed 5-minute trial that is reverted unless an administrator confirms
   it in the UI.

The store is loaded without validation and read key by key, so a hand-written
seed that lacks one key keeps the web server from starting. Every key here
therefore comes from HTTP_STORAGE_SCHEMA in the running image, and the file
layout from the module's own constants. Re-run the self-check on each version
bump (see the Deployment).
"""

import json
import os
import sys
import tempfile

# Every address a reverse proxy may plausibly connect from on a private
# cluster: pod, node and container-bridge ranges, link-local. The peer address
# is cluster-specific and nothing delivers it here, so the ranges are wide. The
# cost: a LAN client that reaches port 8123 directly can present its own
# X-Forwarded-For, which only matters for IP banning. Traefik itself replaces
# the header, so clients coming through it cannot.
TRUSTED_PROXIES = (
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
    "fc00::/7",
    "fe80::/10",
)


def seed(config_dir: str, external_url: str) -> None:
    """Write the first-start files into config_dir if they are not there yet."""
    from homeassistant import config as ha_config
    from homeassistant.components.http import config as http_config

    config_yaml = os.path.join(config_dir, "configuration.yaml")
    if not os.path.exists(config_yaml):
        ha_config._write_default_config(config_dir)
        with open(config_yaml, "a", encoding="utf8") as handle:
            handle.write(f"\nhomeassistant:\n  external_url: {external_url}\n")

    store = os.path.join(config_dir, ".storage", http_config.STORAGE_KEY)
    if not os.path.exists(store):
        stable = dict(
            http_config.HTTP_STORAGE_SCHEMA(
                {
                    http_config.CONF_USE_X_FORWARDED_FOR: True,
                    http_config.CONF_TRUSTED_PROXIES: list(TRUSTED_PROXIES),
                }
            )
        )
        stable |= {
            http_config.HTTP_CONFIG_CREATED_AT: (
                http_config.dt_util.utcnow().isoformat()
            ),
            http_config.HTTP_CONFIG_ERROR: None,
            http_config.HTTP_CONFIG_ERROR_MESSAGE: None,
        }
        os.makedirs(os.path.dirname(store), exist_ok=True)
        # 0600: Home Assistant opens this store as private.
        fd = os.open(store, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf8") as handle:
            json.dump(
                {
                    "version": http_config.STORAGE_VERSION,
                    "minor_version": http_config.STORAGE_MINOR_VERSION,
                    "key": http_config.STORAGE_KEY,
                    "data": {
                        http_config.KEY_STABLE: stable,
                        http_config.KEY_PENDING: None,
                        http_config.KEY_YAML_MIGRATION_DONE: False,
                    },
                },
                handle,
                sort_keys=True,
                separators=(",", ":"),
            )


if "--selftest" in sys.argv:
    with tempfile.TemporaryDirectory() as tmp:
        seed(tmp, "https://homeassistant.example.com")
        for name in (
            "configuration.yaml",
            "automations.yaml",
            "scripts.yaml",
            "scenes.yaml",
            os.path.join(".storage", "http"),
        ):
            assert os.path.exists(os.path.join(tmp, name)), f"not written: {name}"
        stored = json.load(open(os.path.join(tmp, ".storage", "http"), encoding="utf8"))
        stable = stored["data"]["stable"]
        assert stable["trusted_proxies"] == list(TRUSTED_PROXIES), stable
        assert stable["use_x_forwarded_for"] is True, stable
        assert stable["ssl_profile"], stable  # async_load reads this key directly
        assert stored["data"]["stable"]["use_x_forwarded_for"] is True
    sys.exit(0)

seed("/config", os.environ["LIBREPOD_EXTERNAL_URL"])
