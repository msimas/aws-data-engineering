-- Iceberg time travel. Swap in a snapshot_id from query 06 to compare versions:
--   ... FOR VERSION AS OF <snapshot_id>
-- The timestamp must be after the table's first commit.
SELECT count(*) AS trips_one_hour_ago
FROM "${catalog}"."${curated}"."yellow_trips"
FOR TIMESTAMP AS OF (current_timestamp - INTERVAL '1' HOUR);
