---
name: goplaces
description: Google Places and Routes through Code Mode: place search, details and reviews, resolve a name to an id, nearby, geocoding, directions. Use for a human-friendly place lookup.
---

# Places

Code Mode (`search` for `places`), then `codemode.places_<tool>` (e.g. `places_maps_search_places`): `maps_search_places`,
`maps_search_nearby`, `maps_place_details` (hours, rating, reviews), `maps_geocode`,
`maps_reverse_geocode`, `maps_directions`, `maps_distance_matrix`, `maps_timezone`,
`maps_explore_area`. Billed per call: one lookup per question.

Closest place to me
- Get coordinates (prefer device location; otherwise ask).
- `maps_search_nearby` with a tight radius and a small limit; the top result is the closest.

Directions (A → B)
- Fetch step-by-step walking directions even when the user just says "directions", and
  compare driving ETA alongside. Resolve names to places first with `maps_search_places`.
- Metric units unless imperial is asked. Emit step instructions verbatim; never reword
  compass directions.
- Add an Apple Maps link that starts from the current location:
  `https://maps.apple.com/?daddr=<lat>,<lng>&dirflg=w` (`d` driving, `r` transit). Cycling has
  no `dirflg`: give the link without it and say cycling is not supported in Apple Maps links.
  A fixed origin uses `saddr=<lat>,<lng>`; Apple Maps then opens in preview until set to Current Location.
- Price levels: 0..4 (free → very expensive).
