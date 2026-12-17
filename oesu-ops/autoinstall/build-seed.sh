#!/usr/bin/env bash
# Build the autoinstall seed for the OESU ops host.
#
#   cp settings.example.env settings.env   # fill it in
#   ./build-seed.sh
#
# Output in ./out:
#   cidata/user-data, cidata/meta-data   copy both onto a small USB stick
#                                        formatted FAT32 with the label CIDATA
#   seed.iso                             the same, as an image (only if
#                                        cloud-localds, genisoimage or xorriso exists)
# Works in Linux or WSL on JeffStation. Uses only bash, base64 and sed.
set -euo pipefail
cd "$(dirname "$0")"

[[ -f settings.env ]] || { echo "copy settings.example.env to settings.env and fill it in"; exit 1; }
if grep -v '^[[:space:]]*#' settings.env | grep -q REPLACE_ME; then
  echo "settings.env still has REPLACE_ME values:"; grep -n '^[^#].*REPLACE_ME' settings.env; exit 1
fi
# shellcheck disable=SC1091
source settings.env
[[ $ADMIN_PASSWORD_HASH == \$6\$* ]] || { echo "ADMIN_PASSWORD_HASH must come from: openssl passwd -6"; exit 1; }

keys_yaml=""
IFS='|' read -ra KEYS <<<"$ADMIN_SSH_KEYS"
for k in "${KEYS[@]}"; do
  k="$(echo "$k" | sed 's/^ *//;s/ *$//')"
  [[ $k == ssh-* || $k == ecdsa-* ]] || { echo "not an SSH public key: ${k:0:30}..."; exit 1; }
  keys_yaml+="      - \"${k}\""$'\n'
done

# The server copy of the settings leaves out the password hash; the bootstrap does not need it.
settings_b64="$(grep -v '^ADMIN_PASSWORD_HASH=' settings.env | base64 -w0)"
bootstrap_b64="$(base64 -w0 ../bootstrap/oesu-ops-bootstrap.sh)"

mkdir -p out/cidata
esc() { printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'; }
sed -e "s|@@HOSTNAME@@|$(esc "$HOSTNAME")|" \
    -e "s|@@ADMIN_USER@@|$(esc "$ADMIN_USER")|" \
    -e "s|@@ADMIN_PASSWORD_HASH@@|$(esc "$ADMIN_PASSWORD_HASH")|" \
    -e "s|@@TIMEZONE@@|$(esc "${TIMEZONE:-America/New_York}")|" \
    -e "s|@@SETTINGS_B64@@|${settings_b64}|" \
    -e "s|@@BOOTSTRAP_B64@@|${bootstrap_b64}|" \
    user-data.template.yaml > out/cidata/user-data.tmp
# Insert the SSH key lines where the placeholder line is.
awk -v keys="$keys_yaml" '/@@SSH_KEYS_YAML@@/ { printf "%s", keys; next } { print }' \
    out/cidata/user-data.tmp > out/cidata/user-data
rm out/cidata/user-data.tmp
printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$HOSTNAME" "$(date +%Y%m%d%H%M)" "$HOSTNAME" > out/cidata/meta-data
chmod 600 out/cidata/user-data

if grep -q '@@' out/cidata/user-data; then echo "unfilled token left in user-data"; exit 1; fi

if command -v cloud-localds >/dev/null; then
  cloud-localds out/seed.iso out/cidata/user-data out/cidata/meta-data
elif command -v genisoimage >/dev/null; then
  genisoimage -quiet -output out/seed.iso -volid CIDATA -joliet -rock out/cidata/user-data out/cidata/meta-data
elif command -v xorriso >/dev/null; then
  xorriso -as mkisofs -quiet -o out/seed.iso -V CIDATA -J -R out/cidata/user-data out/cidata/meta-data
else
  echo "no ISO tool found: use the out/cidata files on a USB stick labeled CIDATA"
fi
echo "built: $(ls -1 out out/cidata | tr '\n' ' ')"
echo "user-data holds the password hash: delete ./out after the install."
