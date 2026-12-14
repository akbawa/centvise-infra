\getenv centvise_password CENTVISE_DB_PASSWORD

BEGIN;
CREATE ROLE centvise LOGIN PASSWORD :'centvise_password';
ALTER DATABASE centvise OWNER TO centvise;
COMMIT;
