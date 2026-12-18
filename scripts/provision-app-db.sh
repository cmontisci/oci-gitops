#!/usr/bin/env bash
# Crea o allinea ruolo e database Postgres di un'app, con le credenziali prese dal secret dell'app.
# Idempotente. Ruolo senza privilegi, owner del proprio database; CONNECT/TEMP revocati a PUBLIC,
# così un'altra app non può nemmeno connettersi a questo database.
#
# Il secret deve avere DATABASE_NAME, DATABASE_USERNAME, DATABASE_PASSWORD.
# Uso (sulla VM):  bash scripts/provision-app-db.sh <namespace> <secret>
#   es.            bash scripts/provision-app-db.sh apps nwt-config
# Dal PC:          scp -r scripts/provision-app-db.sh scripts/lib ubuntu@<ip>:/tmp/
#                  ssh ubuntu@<ip> bash /tmp/provision-app-db.sh apps nwt-config
set -euo pipefail

NS="${1:?Uso: provision-app-db.sh <namespace> <secret>}"
SECRET="${2:?Uso: provision-app-db.sh <namespace> <secret>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/kube.sh
source "$SCRIPT_DIR/lib/kube.sh"
kube_init

get() { $KUBECTL -n "$NS" get secret "$SECRET" -o "jsonpath={.data.$1}" | base64 -d; }
DB="$(get DATABASE_NAME)"
DB_USER="$(get DATABASE_USERNAME)"
DB_PASSWORD="$(get DATABASE_PASSWORD)"

for v in DB DB_USER; do
  if [[ ! "${!v}" =~ ^[a-z_][a-z0-9_]*$ ]] || [[ "${!v}" == postgres ]]; then
    echo "Valore non valido per $v nel secret $NS/$SECRET: '${!v}'" >&2
    exit 1
  fi
done
if [[ -z "$DB_PASSWORD" ]]; then
  echo "DATABASE_PASSWORD vuota nel secret $NS/$SECRET" >&2
  exit 1
fi

# La password passa via stdin (non negli argomenti di processo), come letterale psql: \ → \\ e ' → ''.
pw_lit="${DB_PASSWORD//\\/\\\\}"
pw_lit="${pw_lit//\'/\'\'}"

{
  printf "\\set db '%s'\n\\set usr '%s'\n\\set pw '%s'\n" "$DB" "$DB_USER" "$pw_lit"
  cat <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', :'usr') WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'usr') \gexec
ALTER ROLE :"usr" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD :'pw';
SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'usr') WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db') \gexec
ALTER DATABASE :"db" OWNER TO :"usr";
REVOKE CONNECT, TEMPORARY ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"db" TO :"usr";
SQL
} | $KUBECTL -n "$NS" exec -i postgresql-0 -- psql -U postgres -d postgres -v ON_ERROR_STOP=1 -q

echo "OK: $NS → database '$DB', ruolo '$DB_USER'."
