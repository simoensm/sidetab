#!/bin/bash
# Builds the SideTab tablet app (android/) into android/app/build/outputs/apk/release/.
# Uses the Java and Android SDK that come with Android Studio. The first build
# downloads Gradle and the Android build tools, which takes a few minutes.
set -euo pipefail
cd "$(dirname "$0")/../android"

apk=app/build/outputs/apk/release/app-release.apk

# Nothing changed since the last build: keep it.
if [ -f "$apk" ] && [ -z "$(find app/src app/build.gradle.kts build.gradle.kts settings.gradle.kts -newer "$apk" -print -quit)" ]; then
  exit 0
fi

studio_java="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
if [ -z "${JAVA_HOME:-}" ] && [ -d "$studio_java" ]; then
  export JAVA_HOME="$studio_java"
fi
if [ -z "${JAVA_HOME:-}" ]; then
  echo "Android Studio isn't installed, so the tablet app can't be built." >&2
  exit 1
fi

sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
if [ ! -d "$sdk" ]; then
  echo "The Android SDK isn't at $sdk. Open Android Studio once to install it." >&2
  exit 1
fi
echo "sdk.dir=$sdk" > local.properties

echo "Building the tablet app (the first time takes a few minutes)..."
./gradlew --quiet assembleRelease
