"""Apply the small Android customizations to Flutter's generated project."""

from pathlib import Path
import os
import re


ROOT = Path(__file__).resolve().parents[1]
ANDROID = ROOT / "android"
MANIFEST = ANDROID / "app" / "src" / "main" / "AndroidManifest.xml"


def add_manifest_permission(manifest: str, permission: str) -> str:
    declaration = f'<uses-permission android:name="{permission}" />'
    if permission not in manifest:
        manifest = manifest.replace("<application", f"    {declaration}\n    <application", 1)
    return manifest


def find_matching_brace(source: str, open_index: int) -> int:
    """Return the closing brace for a simple Gradle DSL block."""
    depth = 0
    for index in range(open_index, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return index
    raise RuntimeError("Could not find the end of a generated Gradle block")


def configure_release_build_type(source: str, *, kotlin_dsl: bool) -> str:
    """Explicitly attach the persistent signing config to release builds."""
    signing_line = (
        'signingConfig = signingConfigs.getByName("release")'
        if kotlin_dsl
        else "signingConfig signingConfigs.release"
    )
    build_types_match = re.search(r"\bbuildTypes\s*\{", source)
    if build_types_match:
        build_types_open = build_types_match.end() - 1
        build_types_close = find_matching_brace(source, build_types_open)
        build_types_body = source[build_types_open + 1 : build_types_close]
        release_match = re.search(
            r"\b(?:release|getByName\([\"']release[\"']\))\s*\{",
            build_types_body,
        )
        if release_match:
            release_open = build_types_open + 1 + release_match.end() - 1
            release_close = find_matching_brace(source, release_open)
            release_body = source[release_open + 1 : release_close]
            release_body = re.sub(
                r"(?m)^\s*signingConfig\s*(?:=)?\s*[^\n]*(?:\n|$)",
                "",
                release_body,
            )
            replacement = (
                "{"
                + release_body.rstrip()
                + ("\n" if release_body.strip() else "")
                + "            "
                + signing_line
                + "\n        "
                + "}"
            )
            return source[:release_open] + replacement + source[release_close + 1 :]

        release_block = "\n        release {\n            " + signing_line + "\n        }\n    "
        return source[:build_types_close] + release_block + source[build_types_close:]

    android_match = re.search(r"\bandroid\s*\{", source)
    if not android_match:
        raise RuntimeError("Could not find the generated Android Gradle block")
    android_open = android_match.end() - 1
    release_block = (
        "\n    buildTypes {\n        release {\n            "
        + signing_line
        + "\n        }\n    }\n"
    )
    return source[: android_open + 1] + release_block + source[android_open + 1 :]


def configure_signing() -> None:
    keystore = os.environ.get("ANDROID_KEYSTORE_PATH")
    if not keystore:
        return
    key_file = ANDROID / "key.properties"
    key_file.write_text(
        "\n".join(
            [
                f"storePassword={os.environ['ANDROID_STORE_PASSWORD']}",
                f"keyPassword={os.environ['ANDROID_KEY_PASSWORD']}",
                f"keyAlias={os.environ['ANDROID_KEY_ALIAS']}",
                f"storeFile={keystore}",
                "",
            ]
        ),
        encoding="utf-8",
    )

    gradle_kts = ANDROID / "app" / "build.gradle.kts"
    gradle = ANDROID / "app" / "build.gradle"
    path = gradle_kts if gradle_kts.exists() else gradle
    source = path.read_text(encoding="utf-8")
    if path.suffix == ".kts":
        signing = '''    val releaseProps = java.util.Properties().apply {
        load(rootProject.file("key.properties").inputStream())
    }
    signingConfigs {
        create("release") {
            keyAlias = releaseProps["keyAlias"] as String
            keyPassword = releaseProps["keyPassword"] as String
            storeFile = file(releaseProps["storeFile"] as String)
            storePassword = releaseProps["storePassword"] as String
        }
    }
'''
        if 'create("release")' not in source:
            source = source.replace("android {", "android {\n" + signing, 1)
        source = configure_release_build_type(source, kotlin_dsl=True)
    else:
        signing = '''    def releaseProps = new Properties()
    releaseProps.load(rootProject.file("key.properties").newInputStream())
    signingConfigs {
        release {
            keyAlias releaseProps['keyAlias']
            keyPassword releaseProps['keyPassword']
            storeFile file(releaseProps['storeFile'])
            storePassword releaseProps['storePassword']
        }
    }
'''
        if "signingConfigs {" not in source:
            source = source.replace("android {", "android {\n" + signing, 1)
        source = configure_release_build_type(source, kotlin_dsl=False)
    path.write_text(source, encoding="utf-8")


def configure_activity() -> None:
    candidates = list((ANDROID / "app" / "src" / "main" / "kotlin").rglob("MainActivity.kt"))
    candidates += list((ANDROID / "app" / "src" / "main" / "java").rglob("MainActivity.kt"))
    if len(candidates) != 1:
        raise RuntimeError(f"Expected one generated MainActivity.kt, found {len(candidates)}")
    path = candidates[0]
    source = path.read_text(encoding="utf-8")
    package_match = re.search(r"^package\s+([\w.]+)", source, re.MULTILINE)
    if not package_match:
        raise RuntimeError("Could not determine generated Android package name")
    package_name = package_match.group(1)
    template = Path(__file__).with_name("PhoneBackup.kt").read_text(encoding="utf-8")
    path.with_name("PhoneBackup.kt").write_text(
        template.replace("PACKAGE_NAME", package_name), encoding="utf-8"
    )
    path.write_text(
        f'''package {package_name}

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {{
    private val backup = PhoneBackup(this)

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {{
        if (!backup.handle(requestCode, resultCode, data)) {{
            super.onActivityResult(requestCode, resultCode, data)
        }}
    }}

    private val updateChannel = "salon_board/updates"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {{
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updateChannel)
            .setMethodCallHandler {{ call, result ->
                when (call.method) {{
                    "exportBackup" -> backup.start(call, result)
                    "canInstallPackages" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls()
                    )
                    "openInstallPermissionSettings" -> {{
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                            val intent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            )
                            startActivity(intent)
                        }}
                        result.success(null)
                    }}
                    else -> result.notImplemented()
                }}
            }}
    }}
}}
''',
        encoding="utf-8",
    )


def main() -> None:
    manifest = MANIFEST.read_text(encoding="utf-8")
    manifest = re.sub(
        r'android:label="[^"]*"',
        'android:label="Body Balance CRM"',
        manifest,
        count=1,
    )
    for permission in (
        "android.permission.INTERNET",
        "android.permission.READ_CONTACTS",
        "android.permission.REQUEST_INSTALL_PACKAGES",
    ):
        manifest = add_manifest_permission(manifest, permission)
    MANIFEST.write_text(manifest, encoding="utf-8")
    configure_activity()
    configure_signing()


if __name__ == "__main__":
    main()
