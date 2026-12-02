-- The O/D matrix must account for every curated trip, month by month.
with expected as (
    select trip_month, count(*) as trips
    from {{ ref('stg_yellow_trips') }}
    group by 1
),

actual as (
    select trip_month, sum(trips) as trips
    from {{ ref('borough_flows_monthly') }}
    group by 1
)

select e.trip_month, e.trips as expected_trips, a.trips as actual_trips
from expected e
left join actual a on a.trip_month = e.trip_month
where a.trips is null or a.trips <> e.trips
