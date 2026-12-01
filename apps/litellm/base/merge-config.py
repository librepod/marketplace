#!/usr/bin/env python3
"""Render the config LiteLLM reads: this app's default config.yaml with the
user's CONFIG_YAML install setting (metadata.yaml) merged over it.

Mappings merge recursively; anything else (scalars, lists, null) replaces the
default. Empty or comments-only text leaves the defaults alone. An invalid
fragment stops the pod: starting without the user's settings would be a silent
miss.

Usage: merge-config.py DEFAULT.yaml OUTPUT.yaml
       merge-config.py --self-test
"""
import os
import sys

import yaml

SETTING = "CONFIG_YAML"


def merge(base, over):
    if isinstance(base, dict) and isinstance(over, dict):
        return {**base, **{key: merge(base.get(key), value) for key, value in over.items()}}
    return over


def parse_fragment(text):
    """The fragment as a mapping ({} when empty). Raises ValueError when it is not one."""
    if not text or not text.strip():
        return {}
    try:
        parsed = yaml.safe_load(text)
    except yaml.YAMLError as error:
        raise ValueError(f"{SETTING} is not valid YAML:\n{error}") from error
    if parsed is None:  # comments only
        return {}
    if not isinstance(parsed, dict):
        raise ValueError(f"{SETTING} must be a YAML mapping of key: value pairs, not a {type(parsed).__name__}")
    return parsed


def render(default_text, fragment_text):
    merged = merge(yaml.safe_load(default_text) or {}, parse_fragment(fragment_text))
    return yaml.safe_dump(merged, sort_keys=False, default_flow_style=False, allow_unicode=True)


def self_test():
    default = "general_settings: {store_model_in_db: true, nested: {a: 1, b: 2}}\nmodel_list: []\n"

    def rendered(fragment):
        return yaml.safe_load(render(default, fragment))

    assert rendered("") == yaml.safe_load(default)                                  # no setting: defaults
    assert rendered("# nothing\n") == yaml.safe_load(default)                       # comments only: defaults
    assert rendered("general_settings: {nested: {b: 3}}")["general_settings"] == {  # mappings merge recursively
        "store_model_in_db": True,
        "nested": {"a": 1, "b": 3},
    }
    assert rendered("general_settings: {nested: null}")["general_settings"]["nested"] is None  # null replaces
    assert rendered("model_list: [{model_name: x}]")["model_list"] == [{"model_name": "x"}]  # lists replace
    assert rendered("router_settings: {routing_strategy: x}")["router_settings"] == {"routing_strategy": "x"}
    for bad in ("a: [unclosed", "- a\n", "just text"):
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
