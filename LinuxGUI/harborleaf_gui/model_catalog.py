"""Query the same installed provider CLI that handles conflict advice."""
from __future__ import annotations

import json
import subprocess
from dataclasses import dataclass

from .backend import model_id
from .conflicts import OUTPUT_LIMIT, tool_environment, tool_path


@dataclass(frozen=True)
class Model:
    id: str
    name: str
    description: str
    is_default: bool


@dataclass(frozen=True)
class Catalog:
    executable: str | None
    models: tuple[Model, ...] | None = None


def fetch(binary, provider):
    executable = tool_path(provider)
    if not executable:
        return Catalog(None)
    try:
        result = subprocess.run(
            [binary, "model-catalog", "--provider", provider, "--tool", executable],
            env=tool_environment(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, timeout=20,
        )
        if result.returncode or len(result.stdout) > OUTPUT_LIMIT:
            return Catalog(executable)
        reply = json.loads(result.stdout)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return Catalog(executable)
    if not isinstance(reply, dict) or reply.get("source") != "cli" or not isinstance(reply.get("models"), list):
        return Catalog(executable)
    models = {}
    for entry in reply["models"]:
        if not isinstance(entry, dict) or not model_id(entry.get("id")):
            continue
        identity = model_id(entry["id"])
        name, description = entry.get("name"), entry.get("description")
        models.setdefault(identity, Model(
            identity, " ".join(name.split()) if isinstance(name, str) and name.strip() else identity,
            " ".join(description.split()) if isinstance(description, str) else "",
            entry.get("isDefault") is True,
        ))
    return Catalog(executable, tuple(models.values()))
