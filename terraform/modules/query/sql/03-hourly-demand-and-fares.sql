-- Demand curve: trips, average fare and tip % by hour, weekday vs weekend
SELECT CASE WHEN day_of_week(pickup_datetime) IN (6, 7) THEN 'weekend' ELSE 'weekday' END AS day_type,
       hour(pickup_datetime)                                                             AS pickup_hour,
       count(*)                                                                          AS trips,
       round(avg(fare_amount), 2)                                                        AS avg_fare_usd,
       round(avg(CASE WHEN payment_type = 1 AND fare_amount > 0
                      THEN tip_amount / fare_amount END) * 100, 1)                       AS avg_tip_pct
FROM "${catalog}"."${curated}"."yellow_trips"
GROUP BY 1, 2
ORDER BY 1, 2;
