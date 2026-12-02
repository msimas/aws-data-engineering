-- MTA congestion relief zone fee (started 2025-01-05): who pays it and how much
SELECT z.borough       AS pickup_borough,
       count(*)        AS trips,
       count_if(t.cbd_congestion_fee > 0)                          AS trips_charged,
       round(100.0 * count_if(t.cbd_congestion_fee > 0) / count(*), 1) AS pct_charged,
       round(sum(t.cbd_congestion_fee), 2)                         AS fee_collected_usd
FROM "${catalog}"."${curated}"."yellow_trips" t
JOIN "${catalog}"."${curated}"."taxi_zones"   z ON z.location_id = t.pu_location_id
WHERE t.pickup_datetime >= TIMESTAMP '2025-01-05 00:00:00'
GROUP BY 1
ORDER BY fee_collected_usd DESC;
