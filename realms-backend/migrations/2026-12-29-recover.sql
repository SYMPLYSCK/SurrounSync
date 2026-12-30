-- VERIFY WITH STEAM (a lost member key; schema.sql has it for new databases). Run once on a database made before,
-- BEFORE deploying the worker (every sign-in reads the new columns, its daily cleanup uses the table; the worker from
-- before runs on with them, and the rows it still makes count as legacy too, as they should):
--   npx wrangler d1 execute surrounsync-realms --remote --file migrations/2026-12-29-recover.sql
CREATE TABLE IF NOT EXISTS recoveries (
    state_hash TEXT PRIMARY KEY,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS members_steam ON members (steam_id);
CREATE TABLE IF NOT EXISTS recovered_keys (
    realm_id   TEXT NOT NULL,
    member_id  TEXT NOT NULL,
    steam_id   TEXT NOT NULL,
    key_hash   TEXT NOT NULL,
    PRIMARY KEY (realm_id, member_id, steam_id)
);
CREATE INDEX IF NOT EXISTS recovered_keys_steam ON recovered_keys (steam_id);
-- (last: run a second time, this one fails with "duplicate column name" and nothing has changed)
ALTER TABLE members ADD COLUMN legacy INTEGER NOT NULL DEFAULT 1;
