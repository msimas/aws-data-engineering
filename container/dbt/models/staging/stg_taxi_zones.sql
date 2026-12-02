select
    location_id,
    coalesce(borough, 'Unknown')      as borough,
    coalesce(zone, 'Unknown')         as zone,
    service_zone
from {{ source('curated', 'taxi_zones') }}
