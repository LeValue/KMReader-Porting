#!/bin/sh
# One-time bootstrap for the stock Debian service. No sudo inside the daemon.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022
cd "$(dirname "$0")"
unit=kmreader-admin.service
base=/opt/kmreader-admin
target=$base/managed
config=/etc/kmreader-admin/config.json
dropin=/etc/systemd/system/$unit.d/90-managed-updates.conf

fail() { echo "$1" >&2; exit 1; }
property() { systemctl show "$unit" -p "$1" --value; }
restart() { systemctl daemon-reload && systemctl restart "$unit"; }
healthy() {
    systemctl is-active --quiet "$unit" &&
    python3 -I - <<'PY'
import http.client
connection = http.client.HTTPConnection('127.0.0.1', 8788, timeout=2)
try:
    connection.request('GET', '/v1/update')
    if connection.getresponse().status != 401:
        raise SystemExit(1)
except OSError:
    raise SystemExit(1)
finally:
    connection.close()
PY
}

[ "$(id -u)" = 0 ] || fail "Esegui con sudo sh install-updates.sh"
[ -x /usr/bin/openssl ] || fail "Installa openssl prima di procedere."
[ -f "$config" ] || fail "Configurazione esistente non trovata."
systemctl is-active --quiet "$unit" || fail "Prima avvia kmreader-admin."
[ "$(id -u "$(property User)")" -gt 0 ] || fail "Il servizio deve usare un account dedicato senza privilegi."
case "$(property ExecStart)" in
    *"argv[]=/usr/bin/python3 $base/server.py --config $config ;"*|\
    *"argv[]=/usr/bin/python3 -I $base/server.py --config $config ;"*) ;;
    *"argv[]=/usr/bin/python3 -I $target/launcher.py --config $config ;"*)
        echo "Aggiornamenti già attivi. Apri Amministrazione server → kmreader-admin."; exit 0 ;;
    *) fail "Avvio personalizzato. Verifica ExecStart prima di installare." ;;
esac
[ ! -e "$dropin" ] && [ ! -L "$dropin" ] || fail "Configurazione systemd già presente."
[ ! -e "$target" ] && [ ! -L "$target" ] || fail "Directory managed già presente."
python3 -I - <<'PY'
from pathlib import Path
import sys
if sys.version_info < (3, 11):
    raise SystemExit('Serve Python 3.11 o successivo.')
for directory in (Path('/opt'), Path('/opt/kmreader-admin')):
    if directory.is_symlink() or directory.stat().st_uid or directory.stat().st_mode & 0o022:
        raise SystemExit('La directory di installazione deve essere protetta e di proprietà di root.')
PY

mkdir -p "$(dirname "$dropin")"
mkdir "$target"
changed=0
rollback() {
    trap - EXIT INT TERM
    if [ "$changed" = 1 ]; then
        rm -f "$dropin"
        echo "Ripristino del servizio precedente." >&2
        restart || fail "Controlla lo stato di kmreader-admin."
    fi
    rm -f "$target/launcher.py" "$target/server.py" "$target/release.json" "$target/update-public.pem"
    rmdir "$target"
}
trap rollback EXIT
trap 'exit 1' INT TERM
install -m 0644 launcher.py server.py release.json update-public.pem "$target/"
changed=1
cat > "$dropin" <<EOF
[Service]
ExecStart=
ExecStart=/usr/bin/python3 -I $target/launcher.py --config $config
NoNewPrivileges=true
EOF
restart
for n in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    if healthy && property ExecStart | grep -Fq "$target/launcher.py"; then
        trap - EXIT INT TERM
        echo "Aggiornamenti attivi. Apri Gestione server → Amministrazione server → kmreader-admin."
        exit 0
    fi
done
fail "Verifica del servizio fallita."
