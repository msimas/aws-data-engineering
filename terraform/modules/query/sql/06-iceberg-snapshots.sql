-- Iceberg metadata table: every commit to yellow_trips is a snapshot you can time-travel to
SELECT committed_at,
       snapshot_id,
       operation,
       summary['added-records']   AS added_records,
       summary['deleted-records'] AS deleted_records,
       summary['total-records']   AS total_records
FROM "${catalog}"."${curated}"."yellow_trips$snapshots"
ORDER BY committed_at DESC;
