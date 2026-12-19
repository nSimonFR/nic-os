---
name: goplaces
description: Google Places through Code Mode: place search, details and reviews, resolve a name to an id, nearby, area overview, plus Apple Maps links for directions. Use for a human-friendly place lookup.
---

# Places

Code Mode (`search` for `places`), then `codemode.places_<tool>` (e.g. `places_maps_search_places`): `maps_search_places`,
`maps_search_nearby`, `maps_place_details` (hours, rating, reviews), `maps_explore_area`.
Billed per call: one lookup per question. Geocoding, routes and time zone tools are not
available (their Google APIs are off): `maps_search_places` also resolves an address to
coordinates.

Closest place to me
- Get coordinates (prefer device location; otherwise ask).
- `maps_search_nearby` with a tight radius and a small limit; the top result is the closest.

Directions (A → B)
- No routing tool: resolve the destination (and a named origin) with `maps_search_places`,
  then give an Apple Maps link that computes the route and ETA. Starting from the current
  location: `https://maps.apple.com/?daddr=<lat>,<lng>&dirflg=w` (`d` driving, `r` transit).
  Cycling has no `dirflg`: give the link without it and say cycling is not supported in Apple
  Maps links. A fixed origin uses `saddr=<lat>,<lng>`; Apple Maps then opens in preview until
  set to Current Location.
- Do not invent step-by-step instructions, distances or durations.
- Price levels: 0..4 (free → very expensive).
