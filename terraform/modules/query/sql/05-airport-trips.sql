-- Airport pickups by day, from the pre-aggregated gold table (scans very little data)
SELECT trip_date,
       pickup_zone,
       trips,
       round(total_revenue / trips, 2)  AS revenue_per_trip_usd,
       round(avg_trip_minutes, 1)       AS avg_minutes
FROM "${catalog}"."${analytics}"."daily_trip_summary"
WHERE pickup_zone IN ('JFK Airport', 'LaGuardia Airport', 'Newark Airport')
ORDER BY trip_date, pickup_zone;
