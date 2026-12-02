{{ config(
    schema='analytics',
    partitioned_by=['month(trip_date)'],
) }}

-- Daily aggregates per pickup zone (formerly written by the Glue Spark job).
-- Same name, namespace and columns, so sql/05 and downstream readers are unchanged.
with trips as (
    select * from {{ ref('stg_yellow_trips') }}
),

zones as (
    select * from {{ ref('stg_taxi_zones') }}
)

select
    t.trip_date,
    t.pu_location_id,
    z.borough                                                   as pickup_borough,
    z.zone                                                      as pickup_zone,
    count(*)                                                    as trips,
    cast(sum(coalesce(t.passenger_count, 0)) as bigint)         as passengers,
    sum(t.trip_distance)                                        as total_distance_mi,
    cast(sum(t.fare_amount)  as decimal(18, 2))                 as total_fare,
    cast(sum(t.tip_amount)   as decimal(18, 2))                 as total_tips,
    cast(sum(t.total_amount) as decimal(18, 2))                 as total_revenue,
    avg(t.trip_duration_min)                                    as avg_trip_minutes,
    avg(case when t.payment_type = 1 and t.fare_amount > 0
             then cast(t.tip_amount as double) / cast(t.fare_amount as double) end) as avg_tip_pct,
    avg(case when t.payment_type = 1 then 1.0 else 0.0 end)     as card_payment_share
from trips t
left join zones z on z.location_id = t.pu_location_id
group by 1, 2, 3, 4
