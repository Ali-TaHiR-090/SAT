#!/usr/bin/env bash
# Shared environment helper for SAT scripts. Source this file.

export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"

if [ -z "${JAVA_HOME:-}" ] || ! "${JAVA_HOME}/bin/java" -version 2>/dev/null; then
  if /usr/libexec/java_home -v 21 >/dev/null 2>&1; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 21)"
  elif ls -d "$HOME"/Library/Java/jdk-21*.jdk/Contents/Home >/dev/null 2>&1; then
    export JAVA_HOME="$(ls -d "$HOME"/Library/Java/jdk-21*.jdk/Contents/Home | head -n 1)"
  elif [ -d "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home" ]; then
    export JAVA_HOME="/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home"
  fi
fi

export PATH="$HOME/Library/Gradle/gradle-8.11.1/bin:$PATH"
if ! command -v xcodegen >/dev/null 2>&1; then
  XG_DIR="$HOME/Library/Developer/XcodeGen"
  XG_BIN=$(find "$XG_DIR" -name xcodegen -type f 2>/dev/null | head -n 1)
  if [ -n "$XG_BIN" ]; then export PATH="$(dirname "$XG_BIN"):$PATH"; fi
fi
export PATH="/opt/homebrew/bin:$PATH"
