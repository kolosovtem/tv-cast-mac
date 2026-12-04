#!/bin/bash
# Полное удаление «На телевизор» вместе с настройками.
pkill -x TVCastMac 2>/dev/null || true
rm -rf "/Applications/На телевизор.app" "$HOME/Applications/На телевизор.app"
defaults delete kg.produmano.tvcastmac 2>/dev/null || true
rm -rf "$TMPDIR/TVCast" 2>/dev/null || true
echo "Удалено."
