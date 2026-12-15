"""Resolve tool inputs against the SDK's own source repository."""

from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]


def repository_path(value):
    """Keep relative CLI paths stable when invoked from another directory."""
    return (REPOSITORY_ROOT / Path(value).expanduser()).resolve()
