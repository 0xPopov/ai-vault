"""The protection switches, read by the dashboard, the web gate and the live-mount guard."""
import json
import os

PATH = os.environ.get("AI_VAULT_SETTINGS") or os.path.expanduser("~/.config/ai-vault/settings.json")
NAMES = ("network_isolation", "live_mount_guard", "live_switching")


def load():
    """The whole settings file. Raises ValueError when it is damaged."""
    try:
        with open(PATH, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {}
    if not isinstance(data, dict) or not all(isinstance(data.get(name, False), bool) for name in NAMES):
        raise ValueError("damaged settings")
    return data


def is_on(name):
    """During a session, a file that cannot be read counts as on."""
    try:
        return load().get(name, False)
    except (OSError, ValueError):
        return True
