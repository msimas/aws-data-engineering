-- Origin -> destination borough matrix per month.
with trips as (
    select * from {{ ref('stg_yellow_trips') }}
),

zones as (
    select * from {{ ref('stg_taxi_zones') }}
),

flows as (
    select
        t.trip_month,
        coalesce(pz.borough, 'Unknown')                    as pickup_borough,
        coalesce(dz.borough, 'Unknown')                    as dropoff_borough,
        count(*)                                           as trips,
        round(avg(t.trip_distance), 2)                     as avg_distance_mi,
        round(avg(t.trip_duration_min), 1)                 as avg_duration_min,
        cast(avg(t.fare_amount) as decimal(10, 2))         as avg_fare,
        cast(sum(t.total_amount) as decimal(18, 2))        as total_revenue
    from trips t
    left join zones pz on pz.location_id = t.pu_location_id
    left join zones dz on dz.location_id = t.do_location_id
    group by 1, 2, 3
)

select
    *,
    round(cast(trips as double) / sum(trips) over (partition by trip_month), 4) as share_of_month_trips
from flows
