-- Per-zone monthly KPIs: pickups, dropoffs, revenue, fees, and rank within the borough.
with trips as (
    select * from {{ ref('stg_yellow_trips') }}
),

zones as (
    select * from {{ ref('stg_taxi_zones') }}
),

pickups as (
    select
        trip_month,
        pu_location_id                                  as location_id,
        count(*)                                        as pickups,
        cast(sum(total_amount) as decimal(18, 2))       as pickup_revenue,
        cast(sum(airport_fee) as decimal(18, 2))        as airport_fees,
        cast(sum(cbd_congestion_fee) as decimal(18, 2)) as cbd_congestion_fees,
        round(avg(case when payment_type = 1 and fare_amount > 0
                       then cast(tip_amount as double) / cast(fare_amount as double) end), 4) as avg_card_tip_pct
    from trips
    group by 1, 2
),

dropoffs as (
    select
        trip_month,
        do_location_id as location_id,
        count(*)       as dropoffs
    from trips
    group by 1, 2
),

joined as (
    select
        coalesce(p.trip_month, d.trip_month)     as trip_month,
        coalesce(p.location_id, d.location_id)   as location_id,
        coalesce(p.pickups, 0)                   as pickups,
        coalesce(d.dropoffs, 0)                  as dropoffs,
        p.pickup_revenue,
        p.airport_fees,
        p.cbd_congestion_fees,
        p.avg_card_tip_pct
    from pickups p
    full outer join dropoffs d
        on d.trip_month = p.trip_month
       and d.location_id = p.location_id
)

select
    j.trip_month,
    j.location_id,
    coalesce(z.borough, 'Unknown') as borough,
    coalesce(z.zone, 'Unknown')    as zone,
    j.pickups,
    j.dropoffs,
    j.pickups - j.dropoffs         as net_pickups,
    j.pickup_revenue,
    j.airport_fees,
    j.cbd_congestion_fees,
    j.avg_card_tip_pct,
    rank() over (
        partition by j.trip_month, coalesce(z.borough, 'Unknown')
        order by j.pickups desc
    )                              as pickup_rank_in_borough
from joined j
left join zones z on z.location_id = j.location_id
