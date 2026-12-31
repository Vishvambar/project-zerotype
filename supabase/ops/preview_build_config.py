"""Validate explicitly requested preview APK configuration; never starts a build."""
from __future__ import annotations

import os
import re
from pathlib import Path
from urllib.parse import urlsplit


def settings(mode: str, project_url: str = "", publishable_key: str = "") -> dict[str, str]:
    if mode == "pilot":
        return {
            "package": "com.projectzerotype.app.preview",
            "label": "BazaarSetu Preview",
            "artifact": "BazaarSetu-Frontend-V2-Preview",
        }
    if mode != "supabase-staging":
        raise ValueError("Unsupported APK mode")
    # Only dedicated standard Supabase host origins in this explicit test build.
    # A public project key is safe in an APK; a service-role or secret key is not.
    try:
        project = urlsplit(project_url)
        port = project.port
    except ValueError:
        raise ValueError("Invalid staging project origin") from None
    if (
        project.scheme != "https"
        or not re.fullmatch(r"[a-z0-9]+\.supabase\.co", project.netloc)
        or port is not None
        or project.path not in ("", "/")
        or project.query
        or project.fragment
    ):
        raise ValueError("A dedicated HTTPS Supabase project origin is required")
    if not re.fullmatch(r"sb_publishable_[A-Za-z0-9_-]{12,}", publishable_key):
        raise ValueError("A public publishable key is required, never a server credential")
    return {
        "package": "com.projectzerotype.app.staging",
        "label": "BazaarSetu Staging",
        "artifact": "BazaarSetu-Supabase-Staging",
    }


def prepare(root: Path, config: dict[str, str]) -> None:
    gradle = root / "android/app/build.gradle.kts"
    manifest = root / "android/app/src/main/AndroidManifest.xml"
    replacements = [
        (gradle, 'applicationId = "com.projectzerotype.app"', f'applicationId = "{config["package"]}"'),
        (manifest, 'android:label="BazaarSetu"', f'android:label="{config["label"]}"'),
    ]
    # Validate both inputs before changing either file.
    prepared: list[tuple[Path, str]] = []
    for path, old, new in replacements:
        original = path.read_text(encoding="utf-8")
        if original.count(old) != 1:
            raise ValueError(f"Unexpected base app identifier in {path.name}")
        prepared.append((path, original.replace(old, new)))
    for path, content in prepared:
        path.write_text(content, encoding="utf-8")


if __name__ == "__main__":
    config = settings(
        os.environ.get("BZS_BUILD_MODE", ""),
        os.environ.get("BZS_STAGING_URL", ""),
        os.environ.get("BZS_STAGING_PUBLISHABLE_KEY", ""),
    )
    prepare(Path.cwd(), config)
    # Only fixed mode-derived, non-secret strings go into the next CI steps.
    with open(os.environ["GITHUB_ENV"], "a", encoding="utf-8") as output:
        output.write(f'BZS_APK_PACKAGE={config["package"]}\n')
        output.write(f'BZS_APK_ARTIFACT={config["artifact"]}\n')
