#!/bin/sh
# Runs only inside the private, dedicated Immich stack. The Photos worker
# gets a separate login which can read three things: the average face of every
# profile, the faces which make up a profile, and what each photo shows. It
# never needs the Immich database password, other tables or access to the Ente
# database.
set -eu
umask 077
export PGCONNECT_TIMEOUT=5
for attempt in $(seq 1 90); do
    if psql -X -w -qAt -c "select to_regclass('public.face_search') is not null" 2>/dev/null | grep -qx t; then
        break
    fi
    sleep 2
done
if [ ! -s /reader/service.conf ]; then
    password=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    test "${#password}" = 64
    cat >/reader/service.tmp <<SERVICE
[ente_face_reader]
host=database
dbname=immich
user=ente_face_reader
password=$password
connect_timeout=8
options=-c default_transaction_read_only=on -c statement_timeout=60000
SERVICE
    mv /reader/service.tmp /reader/service.conf
fi
READER_PASSWORD=$(sed -n 's/^password=//p' /reader/service.conf)
test "${#READER_PASSWORD}" = 64
export READER_PASSWORD
psql -X -w -q -v ON_ERROR_STOP=1 <<'SQL'
\getenv pass READER_PASSWORD
BEGIN;
SELECT 'CREATE ROLE ente_face_reader LOGIN' WHERE NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname = 'ente_face_reader'
) \gexec
ALTER ROLE ente_face_reader LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD :'pass';
CREATE SCHEMA IF NOT EXISTS ente_plus;
REVOKE ALL ON SCHEMA ente_plus FROM PUBLIC;
CREATE OR REPLACE VIEW ente_plus.centroids WITH (security_barrier = true) AS
 SELECT a."libraryId" AS library, f."personGroupId" AS person,
        count(distinct a.id) AS photos,
        l2_normalize(avg(l2_normalize(s.embedding::vector))) AS center
 FROM public.face_search s
 JOIN public.asset_face f ON f.id = s."faceId"
 JOIN public.asset a ON a.id = f."assetId"
 WHERE f."personGroupId" IS NOT NULL AND f."deletedAt" IS NULL
   AND f."isVisible" AND f."sourceType" = 'machine-learning'
   AND a."libraryId" IS NOT NULL AND a."deletedAt" IS NULL
   AND NOT a."isOffline" AND a.visibility = 'timeline'
 GROUP BY a."libraryId", f."personGroupId";
CREATE OR REPLACE VIEW ente_plus.faces WITH (security_barrier = true) AS
 SELECT a."libraryId" AS library, f."personGroupId" AS person, a.id AS asset,
        f."boundingBoxX1" AS x1, f."boundingBoxY1" AS y1,
        f."boundingBoxX2" AS x2, f."boundingBoxY2" AS y2,
        f."imageWidth" AS width, f."imageHeight" AS height, s.embedding
 FROM public.face_search s
 JOIN public.asset_face f ON f.id = s."faceId"
 JOIN public.asset a ON a.id = f."assetId"
 WHERE f."personGroupId" IS NOT NULL AND f."deletedAt" IS NULL
   AND f."isVisible" AND f."sourceType" = 'machine-learning'
   AND a."libraryId" IS NOT NULL AND a."deletedAt" IS NULL
   AND NOT a."isOffline" AND a.visibility = 'timeline';
-- Not a view: that would prevent Immich from changing the size of its
-- embeddings, which it does whenever it is told to use another model.
CREATE OR REPLACE FUNCTION ente_plus.scenes(library uuid, assets uuid[])
RETURNS TABLE (asset uuid, embedding text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS '
 SELECT a.id, s.embedding::text
 FROM public.smart_search s
 JOIN public.asset a ON a.id = s."assetId"
 WHERE a."libraryId" = $1 AND a.id = ANY ($2) AND a."deletedAt" IS NULL
   AND NOT a."isOffline" AND a.visibility = ''timeline''
';
REVOKE ALL ON FUNCTION ente_plus.scenes(uuid, uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ente_plus.scenes(uuid, uuid[]) TO ente_face_reader;
GRANT USAGE ON SCHEMA ente_plus TO ente_face_reader;
GRANT SELECT ON ente_plus.centroids, ente_plus.faces TO ente_face_reader;
COMMIT;
SQL
