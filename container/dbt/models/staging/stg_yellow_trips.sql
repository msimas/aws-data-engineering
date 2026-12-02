-- Trip-level columns the marts need, plus calendar attributes.
-- TLC timestamps are NYC local time, so hour/weekday are local too.
select
    cast(date_trunc('month', pickup_datetime) as date)   as trip_month,
    cast(pickup_datetime as date)                        as trip_date,
    hour(pickup_datetime)                                as pickup_hour,
    case when day_of_week(pickup_datetime) in (6, 7)
         then 'weekend' else 'weekday' end               as day_type,
    pu_location_id,
    do_location_id,
    payment_type,
    passenger_count,
    trip_distance,
    trip_duration_min,
    fare_amount,
    tip_amount,
    total_amount,
    airport_fee,
    cbd_congestion_fee
from {{ source('curated', 'yellow_trips') }}
