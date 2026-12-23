#!/usr/bin/env bash
# Copies an ElevenLabs API key from an existing .env file into Murmur's local secrets file.
# Usage: scripts/import-key.sh /path/to/.env
set -euo pipefail
SRC="${1:?usage: import-key.sh /path/to/.env}"
VAL="$(grep -E '^(export )?(ELEVENLABS_API_KEY|ELEVEN_LABS_API_KEY)=' "$SRC" | head -1 | cut -d= -f2- \
  | sed -e 's/^["'\'']//' -e 's/["'\'']$//')"
[ -n "$VAL" ] || { echo "No ElevenLabs key found in $SRC" >&2; exit 1; }
DIR="$HOME/Library/Application Support/Murmur"
FILE="$DIR/secrets.env"
umask 077
mkdir -p "$DIR"
touch "$FILE"
{ grep -v '^ELEVENLABS_API_KEY=' "$FILE" || true; printf 'ELEVENLABS_API_KEY=%s\n' "$VAL"; } > "$FILE.tmp"
mv "$FILE.tmp" "$FILE"
chmod 600 "$FILE"
echo "Saved ElevenLabs key to $FILE"
