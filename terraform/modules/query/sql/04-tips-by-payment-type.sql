-- Tip behaviour by payment type (TLC codes: 1=card, 2=cash, 3=no charge, 4=dispute, 0/5/6=other)
SELECT CASE payment_type
         WHEN 1 THEN 'credit card' WHEN 2 THEN 'cash' WHEN 3 THEN 'no charge'
         WHEN 4 THEN 'dispute'     WHEN 0 THEN 'flex fare' ELSE 'other' END AS payment,
       count(*)                                    AS trips,
       round(avg(tip_amount), 2)                   AS avg_tip_usd,
       round(100.0 * count_if(tip_amount > 0) / count(*), 1) AS pct_trips_with_tip
FROM "${catalog}"."${curated}"."yellow_trips"
GROUP BY 1
ORDER BY trips DESC;
