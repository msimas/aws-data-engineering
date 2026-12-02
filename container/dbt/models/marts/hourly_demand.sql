-- Demand profile by hour of day, weekday vs weekend, per month.
with trips as (
    select * from {{ ref('stg_yellow_trips') }}
)

select
    trip_month,
    day_type,
    pickup_hour,
    count(*)                                                        as trips,
    round(cast(count(*) as double) / count(distinct trip_date), 1)  as avg_trips_per_day,
    round(sum(trip_distance) / nullif(sum(trip_duration_min) / 60.0, 0), 1) as avg_speed_mph,
    cast(avg(fare_amount) as decimal(10, 2))                        as avg_fare,
    -- tips are only recorded for card payments (payment_type = 1)
    round(avg(case when payment_type = 1 and fare_amount > 0
                   then cast(tip_amount as double) / cast(fare_amount as double) end), 4) as avg_card_tip_pct
from trips
group by 1, 2, 3
