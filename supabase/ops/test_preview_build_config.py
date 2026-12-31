"""No APK build, no external connection, no actual user configuration."""
import tempfile
import unittest
from pathlib import Path

from preview_build_config import prepare, settings


class PreviewConfigTests(unittest.TestCase):
    def test_pilot_and_staging_are_separate_packages(self):
        pilot = settings("pilot")
        staging = settings("supabase-staging", "https://testfixture.supabase.co", "sb_publishable_synthetic123")
        self.assertEqual(pilot["package"], "com.projectzerotype.app.preview")
        self.assertEqual(staging["package"], "com.projectzerotype.app.staging")
        self.assertNotEqual(pilot["artifact"], staging["artifact"])

    def test_reject_non_project_and_secret_key(self):
        for origin in ("http://testfixture.supabase.co", "https://a.supabase.co.evil.test",
                       "https://x@y.supabase.co", "https://a.supabase.co:443",
                       "https://a.supabase.co/rest/", "https://a.supabase.co?x=1"):
            with self.assertRaises(ValueError):
                settings("supabase-staging", origin, "sb_publishable_synthetic123")
        for key in ("sb_secret_not_for_an_apk", "legacy-jwt", "", "sb_publishable_"):
            with self.assertRaises(ValueError):
                settings("supabase-staging", "https://testfixture.supabase.co", key)

    def test_preparation_only_changes_preview_identifiers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gradle = root / "android/app/build.gradle.kts"
            manifest = root / "android/app/src/main/AndroidManifest.xml"
            manifest.parent.mkdir(parents=True)
            gradle.write_text('namespace = "com.projectzerotype.app"\napplicationId = "com.projectzerotype.app"')
            manifest.write_text('<application android:label="BazaarSetu"/>')
            config = settings("supabase-staging", "https://testfixture.supabase.co", "sb_publishable_synthetic123")
            prepare(root, config)
            self.assertIn('namespace = "com.projectzerotype.app"', gradle.read_text())
            self.assertIn('applicationId = "com.projectzerotype.app.staging"', gradle.read_text())
            self.assertIn('android:label="BazaarSetu Staging"', manifest.read_text())

    def test_unexpected_manifest_does_not_partially_modify_gradle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gradle = root / "android/app/build.gradle.kts"
            manifest = root / "android/app/src/main/AndroidManifest.xml"
            manifest.parent.mkdir(parents=True)
            original = 'applicationId = "com.projectzerotype.app"'
            gradle.write_text(original)
            manifest.write_text('<application android:label="Unexpected"/>')
            with self.assertRaises(ValueError):
                prepare(root, settings("pilot"))
            self.assertEqual(gradle.read_text(), original)


if __name__ == "__main__":
    unittest.main()
