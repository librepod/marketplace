"""First-start seeds for Home Assistant, run by an init container of the app's
own image. Writes only what is absent; existing data is the user's.

1. configuration.yaml and the files its includes name, with external_url
   appended (upstream's own writer produces the rest).
2. .storage/http: reverse-proxy trust in the confirmed (`stable`) slot. Without
   it a default install answers every Traefik-proxied request with HTTP 400.
   Why not the YAML `http:` block: DECISIONS_LOG row 17.

The store is loaded without validation and read key by key, so every key here
comes from HTTP_STORAGE_SCHEMA in the running image. Re-run --selftest on each
version bump (command in deployment.yaml).
"""

import json
import os
import sys
import tempfile

# Private ranges only: the proxy's peer address is cluster-specific and nothing
# delivers it here. Accepted cost: DECISIONS_LOG row 17.
TRUSTED_PROXIES = (
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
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
        with open(store, "w", encoding="utf8") as handle:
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
            )


if "--selftest" in sys.argv:
    with tempfile.TemporaryDirectory() as tmp:
        seed(tmp, "https://home-assistant.example.com")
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
    sys.exit(0)

seed("/config", os.environ["LIBREPOD_EXTERNAL_URL"])
