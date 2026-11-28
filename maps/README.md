# maps/ (self-hosted files for the Markets county map)

Served from this site by GitHub Pages; the CRM's Map button loads these, so the
map needs no outside map service or API key.

| File | What | Source | License |
|---|---|---|---|
| leaflet.js, leaflet.css | Map engine, v1.9.4 | https://leafletjs.com | BSD-2-Clause |
| topojson-client.min.js | Shape decoder, v3.1.0 | https://github.com/topojson/topojson-client | ISC |
| counties-10m.json | US county and state shapes (us-atlas v3.0.1) | US Census Bureau cartographic boundaries via https://github.com/topojson/us-atlas | ISC (data: public domain) |
| us-cities.json | US towns of 10,000+ people, with population | GeoNames (https://www.geonames.org) via all-the-cities 3.1.0; neighborhood duplicates removed (2026-11-28) | CC BY 4.0, credit GeoNames |

Rebuild us-cities.json only if the city list needs refreshing; the CRM reads
fields [name, state, population, lon, lat].
