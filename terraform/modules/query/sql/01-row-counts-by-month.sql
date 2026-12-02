-- Trips per month in the curated fact table
SELECT date_format(pickup_datetime, '%Y-%m') AS month,
       count(*)                              AS trips,
       round(sum(total_amount), 2)           AS revenue_usd
FROM "${catalog}"."${curated}"."yellow_trips"
GROUP BY 1
ORDER BY 1;
