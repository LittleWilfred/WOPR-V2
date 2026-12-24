# Offline maps

Default coverage is Utah and nearby parts of Idaho, Wyoming, Colorado, and Nevada (Wasatch Front example).

Install with `scripts/install-offline-maps.sh`. Override the region with environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `MAP_BBOX` | `-117.0,36.8,-107.0,43.8` | west,south,east,north for the street map and search index |
| `MAP_TERRAIN_BBOX` | `-117.8,36.2,-106.2,44.4` | slightly larger box so hillshade and contours meet the edges |
| `MAP_OA_SOURCES` | Utah, Idaho, Wyoming, Colorado, and nearby Nevada OpenAddresses sources | space-separated OpenAddresses source ids |
| `MAP_CENTER` | `-111.89,40.76` | starting longitude,latitude |
| `MAP_ZOOM` | `7` | starting zoom |
| `MAP_TITLE` | `Utah region offline map` | page title |
| `MAP_BASEMAP` | `utah-region.pmtiles` | basemap filename kept in the install folder |

If you change the region, delete or rebuild `search-index.sqlite` (`REBUILD_SEARCH=1`) and replace the `.pmtiles` files so they match the new box.
