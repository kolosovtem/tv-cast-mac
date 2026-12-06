#!/bin/bash
# Установка одной командой:
# curl -fsSL https://raw.githubusercontent.com/kolosovtem/tv-cast-mac/main/install.sh | bash
set -e
REPO="kolosovtem/tv-cast-mac"
TMP="$(mktemp -d)"
echo "Скачиваю ${REPO}..."
curl -fsSL "https://codeload.github.com/${REPO}/zip/refs/heads/main" -o "$TMP/src.zip"
unzip -q "$TMP/src.zip" -d "$TMP"
bash "$TMP"/tv-cast-mac-main/build.sh
# Счётчик скачиваний: анонимно прибавляет 1, никаких данных не передаёт
curl -fsS -m 5 "https://abacus.jasoncameron.dev/hit/kolosovtem/tv-cast-mac" >/dev/null 2>&1 || true
rm -rf "$TMP"
