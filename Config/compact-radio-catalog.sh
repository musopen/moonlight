#!/bin/sh
# Keep the reviewed UUIDs in source control. Only the bundled, read-only copy
# uses dense stream keys. Favorites use channel IDs and stationuuid unchanged.
set -eu
output="$SCRIPT_OUTPUT_FILE_0"
temp="$(mktemp "$TARGET_TEMP_DIR/radio-catalog.XXXXXX")"
trap 'rm -f "$temp" "$temp-journal"' EXIT
cp "$SCRIPT_INPUT_FILE_0" "$temp"
chmod 644 "$temp"

/usr/bin/sqlite3 -batch -bail -init /dev/null "$temp" <<'SQL'
PRAGMA foreign_keys = ON;
BEGIN;
ALTER TABLE stream_exclusions RENAME TO reviewed_exclusions;
ALTER TABLE streams RENAME TO reviewed_streams;

-- Preserve UUID sort order for bitrate ties and alternate-stream selection.
CREATE TEMP TABLE keys(n INTEGER PRIMARY KEY, uuid TEXT UNIQUE NOT NULL);
INSERT INTO keys(uuid) SELECT id FROM reviewed_streams ORDER BY id;
CREATE TABLE streams(
    id INTEGER PRIMARY KEY, channel_id TEXT NOT NULL REFERENCES channels(id),
    stream_url TEXT NOT NULL, codec TEXT, bitrate_kbps INTEGER,
    is_default INTEGER NOT NULL, stationuuid TEXT
);
INSERT INTO streams
SELECT n, channel_id, stream_url, codec, bitrate_kbps, is_default, stationuuid
FROM keys JOIN reviewed_streams ON id=uuid;

CREATE TABLE stream_exclusions(
    stream_id INTEGER PRIMARY KEY REFERENCES streams(id),
    reason TEXT NOT NULL, source_url TEXT NOT NULL
);
INSERT INTO stream_exclusions
SELECT n, reason, source_url FROM reviewed_exclusions JOIN keys ON uuid=stream_id;
CREATE TEMP TABLE check_counts(valid INTEGER CHECK(valid=1));
INSERT INTO check_counts SELECT
    (SELECT count(*) FROM streams) = (SELECT count(*) FROM reviewed_streams)
    AND (SELECT count(*) FROM stream_exclusions) = (SELECT count(*) FROM reviewed_exclusions);
DROP TABLE reviewed_exclusions;
DROP TABLE reviewed_streams;
CREATE INDEX streams_by_channel ON streams(channel_id, is_default DESC, bitrate_kbps DESC);

-- Phrase and substring searches never use token counts for ranking.
ALTER TABLE channel_search RENAME TO reviewed_search;
CREATE VIRTUAL TABLE channel_search USING fts5(
    channel_id UNINDEXED, search_text, tokenize='trigram', columnsize=0
);
-- Leave space for SQLite's page header and reserved bytes on macOS.
INSERT INTO channel_search(channel_search, rank) VALUES('pgsz', 4000);
INSERT INTO channel_search(rowid, channel_id, search_text)
SELECT rowid, channel_id, search_text FROM reviewed_search;
DROP TABLE reviewed_search;
INSERT INTO channel_search(channel_search) VALUES('optimize');
INSERT INTO channel_search(channel_search) VALUES('integrity-check');

COMMIT;
ANALYZE main;
VACUUM;
SQL
result="$(/usr/bin/sqlite3 -batch -bail -init /dev/null "$temp" 'PRAGMA foreign_key_check; PRAGMA integrity_check;')"
if [ "$result" != ok ]; then
    echo "error: Invalid compact radio catalog: $result" >&2
    exit 1
fi
mv "$temp" "$output"
