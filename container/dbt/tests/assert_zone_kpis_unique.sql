-- One row per (trip_month, location_id).
select trip_month, location_id, count(*) as n
from {{ ref('zone_monthly_kpis') }}
group by 1, 2
having count(*) > 1
