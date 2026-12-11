#!/usr/bin/env python3
"""Render the config Hermes reads back as its "managed scope": LibrePod's
default config.yaml with the user's CONFIG_YAML install setting (metadata.yaml)
merged over it.

Hermes deep-merges the managed file over its own config.yaml on the data
volume and refuses `config set` for every key pinned there, so nothing is ever
written into the user's config.yaml: dropping a key from CONFIG_YAML hands it
back to the agent. Mappings merge recursively; anything else (scalars, lists,
null) replaces the default. Keys in PINNED stay LibrePod's whatever the
fragment says. Empty or comments-only text leaves the defaults alone. An
invalid fragment stops the pod: starting without the user's settings would be a
silent miss.

Uses ruamel.yaml because that is the YAML library the image ships.

Usage: merge-config.py DEFAULT.yaml OUTPUT.yaml
       merge-config.py --self-test
"""
import io
import os
import sys

from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError

SETTING = "CONFIG_YAML"
# Wired to the Service, the ingress route, the SSO client and the probes.
PINNED = ("webapp",)


def load(text):
    return YAML(typ="safe", pure=True).load(text)


def dump(data):
    yaml = YAML(typ="safe", pure=True)
    yaml.default_flow_style = False
    yaml.width = 4096
    out = io.StringIO()
    yaml.dump(data, out)
    return out.getvalue()


def merge(base, over):
    if isinstance(base, dict) and isinstance(over, dict):
        return {**base, **{key: merge(base.get(key), value) for key, value in over.items()}}
    return over


def parse_fragment(text):
    """The fragment as a mapping ({} when empty). Raises ValueError when it is not one."""
    try:
        parsed = load(text)
    except YAMLError as error:
        raise ValueError(f"{SETTING} is not valid YAML:\n{error}") from error
    if parsed is None:  # comments only
        return {}
    if not isinstance(parsed, dict):
        raise ValueError(f"{SETTING} must be a YAML mapping of key: value pairs, not a {type(parsed).__name__}")
    return parsed


def render(default_text, fragment_text):
    default = load(default_text) or {}
    merged = merge(default, parse_fragment(fragment_text))
    for key in PINNED:
        merged[key] = default[key]
    return dump(merged)


def self_test():
    default = "webapp: {port: 9120, public_url: https://x.example}\ndashboard: {trusted_proxies: [10.0.0.0/8], n: {a: 1, b: 2}}\n"

    def rendered(fragment):
        return load(render(default, fragment))

    assert rendered("") == load(default)                                               # no setting: defaults
    assert rendered("# nothing\n") == load(default)                                    # comments only: defaults
    assert rendered("dashboard: {n: {b: 3}}")["dashboard"] == {                        # mappings merge recursively
        "trusted_proxies": ["10.0.0.0/8"],
        "n": {"a": 1, "b": 3},
    }
    assert rendered("dashboard: {n: null}")["dashboard"]["n"] is None                  # null replaces
    assert rendered("dashboard: {trusted_proxies: [192.168.0.0/16]}")["dashboard"]["trusted_proxies"] == ["192.168.0.0/16"]  # lists replace
    assert rendered("model: {default: x/y}")["model"] == {"default": "x/y"}            # a key outside the defaults is added
    assert rendered("webapp: {port: 1}")["webapp"] == {"port": 9120, "public_url": "https://x.example"}  # pinned keys stay ours
    for bad in ("a: [unclosed", "- a\n", "just text", "a: b: c"):
        try:
            render(default, bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"accepted: {bad!r}")
    print("merge-config.py: self-test passed")


def main():
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return
    if len(sys.argv) != 3:
        sys.exit("usage: merge-config.py DEFAULT.yaml OUTPUT.yaml")
    with open(sys.argv[1], encoding="utf-8") as handle:
        default_text = handle.read()
    try:
        rendered = render(default_text, os.environ.get(SETTING, ""))
    except ValueError as error:
        sys.exit(str(error))
    with open(sys.argv[2], "w", encoding="utf-8") as handle:
        handle.write(rendered)


if __name__ == "__main__":
    main()
