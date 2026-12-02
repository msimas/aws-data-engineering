-- Top 15 pickup zones by trip volume
SELECT z.borough,
       z.zone,
       count(*)                          AS trips,
       round(avg(t.trip_distance), 2)    AS avg_miles,
       round(avg(t.total_amount), 2)     AS avg_total_usd
FROM "${catalog}"."${curated}"."yellow_trips" t
JOIN "${catalog}"."${curated}"."taxi_zones"   z ON z.location_id = t.pu_location_id
GROUP BY 1, 2
ORDER BY trips DESC
LIMIT 15;
