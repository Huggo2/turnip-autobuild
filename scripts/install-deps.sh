#!/usr/bin/env bash
set -euo pipefail
sudo apt-get update
sudo apt-get install -y --no-install-recommends build-essential bison flex m4 \
    glslang-tools ninja-build pkg-config python3-venv

venv="${RUNNER_TEMP:?run this helper on the GitHub-hosted runner}/turnip-python"
/usr/bin/python3 -m venv "$venv"
"$venv/bin/python" -m pip install --disable-pip-version-check \
    'meson==1.7.0' Mako PyYAML packaging
printf '%s\n' "$venv/bin" >> "${GITHUB_PATH:?}"

ndk_rev=30.0.16248370
ndk="${ANDROID_HOME:?}/ndk/$ndk_rev"
if [[ ! -x "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ]]; then
    "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" --install "ndk;$ndk_rev"
fi
test -x "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
printf 'NDK_ROOT=%s\n' "$ndk" >> "${GITHUB_ENV:?}"
