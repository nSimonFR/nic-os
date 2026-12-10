#!/usr/bin/env python3
"""
ryot-mcp: MCP server for the self-hosted Ryot V2 (fitness + media), via nicos_scripts.mcpstdio.

`ryot-mcp-http` serves Streamable HTTP on RYOT_MCP_HOST:RYOT_MCP_PORT behind a bearer
token, for Aperture (agents/ryot-mcp.nix). Env: RYOT_URL, RYOT_API_KEY.
"""

import secrets
import sys
from datetime import datetime, timezone

from . import mcpstdio
from . import ryot as r
from .logs import logger
from .secrets import env_str

log = logger("ryot-mcp", lambda: sys.stderr)

SERVER = {"name": "ryot", "version": "0.1.0"}

FITNESS, MEDIA = "ryot/fitness", "ryot/media"
WATCHLIST = "Watchlist"

# What each exercise kind needs in a set's measurements (all required, nothing else).
KIND_FIELDS = {
    "reps_and_weight": ("reps", "weight"),
    "reps": ("reps",),
    "duration": ("duration",),
    "distance_and_duration": ("distance", "duration"),
    "reps_and_duration": ("reps", "duration"),
    "reps_and_duration_and_distance": ("reps", "duration", "distance"),
}
SET_TYPES = ("normal", "warm_up", "drop", "failure")

_STR = {"type": "string"}
_NUM = {"type": "number"}


def _schema(props, required=()):
    return {"type": "object", "properties": props, "required": list(required)}


TOOLS = {
    "ryot_query": {
        "description": (
            "Run RyotQL queries (read-only, scoped to the user). `queries` maps a name to "
            "a query: {from:{table,alias}, where, joins?, output:{type:'rows', fields:"
            "[{key,expr}], orderBy, pagination:{limit<=100}}}. Tables: entity (media, "
            "exercises, workouts, collections; by entitySchemaSlug), event (sets, "
            "progress, readings; by eventSchemaSlug), relationship (collection "
            "membership: member-of), sandboxProvider. Exprs: {type:'column',tableAlias,"
            "field}, {type:'literal',value}, {type:'comparison',operator:'eq',left,right}, "
            "{type:'contains',left,right}, {type:'and',predicates}, {type:'jsonPath',"
            "expr,path}. At most 10 queries and 100 rows each; response "
            "{data:{name:{items,pageInfo:{hasMore,nextCursor}}}}. Prefer the dedicated tools."
        ),
        "inputSchema": _schema({"queries": {"type": "object"}}, ["queries"]),
    },
    "ryot_find_exercise": {
        "description": (
            "Find an exercise id by name. Library ids are exact human names (e.g. "
            "'Barbell Bench Press - Medium Grip'), never a guessed short name. "
            "`logged` lists exercises already performed, most recent first (prefer "
            "these); `library` searches all 873. Returns id, name, kind."
        ),
        "inputSchema": _schema({"query": _STR}, ["query"]),
    },
    "ryot_recent_workouts": {
        "description": "Newest workouts (id, name, startedAt). Read a similar one with ryot_workout_sets BEFORE logging.",
        "inputSchema": _schema({"limit": {"type": "integer"}}),
    },
    "ryot_workout_sets": {
        "description": "A workout's sets in order: exerciseId, set (reps/weight/...), personal bests flagged by Ryot.",
        "inputSchema": _schema({"workout_id": _STR}, ["workout_id"]),
    },
    "ryot_log_workout": {
        "description": (
            "Save a workout. Before calling, read a similar prior workout (ryot_recent_workouts + "
            "ryot_workout_sets) and reuse its exact exercise_id, exercise order and set_type "
            "convention; this session's reps/weights/set counts always win. exercise_id must come "
            "from ryot_find_exercise. Per set give exactly the measurements of the exercise kind "
            "(reps_and_weight: reps+weight kg; reps; duration s; distance_and_duration: km+s; ...). "
            "set_type: normal, warm_up, drop, failure. Times ISO-8601 UTC. Returns Ryot's result: "
            "anything but kind 'saved' means nothing was written. Afterwards read the sets back "
            "and congratulate (in French) only on verified personal bests."
        ),
        "inputSchema": _schema(
            {
                "name": _STR,
                "started_at": _STR,
                "ended_at": _STR,
                "comment": _STR,
                "calories_burnt": _NUM,
                "exercises": {
                    "type": "array",
                    "items": _schema(
                        {
                            "exercise_id": _STR,
                            "notes": {"type": "array", "items": _STR},
                            "sets": {
                                "type": "array",
                                "items": _schema(
                                    {
                                        "set_type": {
                                            "type": "string",
                                            "enum": list(SET_TYPES),
                                        },
                                        "reps": {"type": "integer"},
                                        "weight": _NUM,
                                        "duration": _NUM,
                                        "distance": _NUM,
                                        "rpe": {"type": "integer"},
                                        "rest_seconds": {"type": "integer"},
                                    }
                                ),
                            },
                        },
                        ["exercise_id", "sets"],
                    ),
                },
            },
            ["name", "started_at", "ended_at", "exercises"],
        ),
    },
    "ryot_delete_workout": {
        "description": "Delete a workout (a test entry, or before re-saving a correction: in-place edit is not possible). Ask first.",
        "inputSchema": _schema({"workout_id": _STR}, ["workout_id"]),
    },
    "ryot_media_search": {
        "description": (
            "Search a media provider for something to wishlist. provider: book.openlibrary, "
            "book.hardcover, movie.tmdb, show.tmdb, video-game.igdb, anime.anilist, "
            "manga.anilist, music.spotify, podcast.itunes, audiobook.audible, "
            "visual-novel.vndb, comic-book.metron. Items carry title and externalId."
        ),
        "inputSchema": _schema(
            {"provider": _STR, "query": _STR}, ["provider", "query"]
        ),
    },
    "ryot_wishlist_add": {
        "description": (
            "Add media to the Watchlist and mark it backlog. Give entity_id (already in Ryot: "
            "find it with ryot_query on entity by name) or provider + external_id (from "
            "ryot_media_search; imported first). Returns the entity id."
        ),
        "inputSchema": _schema(
            {"entity_id": _STR, "provider": _STR, "external_id": _STR}
        ),
    },
    "ryot_log_measurement": {
        "description": "Log a body measurement (metric name such as Weight, Body Fat, Bmi, Muscle Mass; value in the metric's unit).",
        "inputSchema": _schema(
            {"metric": _STR, "value": _NUM, "occurred_at": _STR}, ["metric", "value"]
        ),
    },
}


def _now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _first(rows):
    return rows[0] if rows else None


class Handlers:
    """Tool bodies. `client` is the seam (a ryot.Client)."""

    def __init__(self, client):
        self.c = client

    # -- reads ---------------------------------------------------------------
    def _rows(self, query):
        return self.c.query({"q": query})["q"]["items"]

    def ryot_query(self, queries):
        return self.c.query(queries)

    def ryot_find_exercise(self, query):
        like = {
            "type": "contains",
            "left": r.ql_col("e", "name"),
            "right": r.ql_lit(query),
        }
        library = self._rows(
            r.ql_rows(
                "entity",
                "e",
                r.ql_and(r.ql_eq("e", "entitySchemaSlug", "exercise"), like),
                {
                    "id": r.ql_col("e", "id"),
                    "name": r.ql_col("e", "name"),
                    "kind": r.ql_prop("e", "kind"),
                },
                limit=50,
            )
        )
        logged = self._rows(
            {
                "from": {"table": "event", "alias": "s"},
                "joins": [
                    r.ql_join(
                        "entity",
                        "e",
                        r.ql_cmp("eq", r.ql_col("s", "entityId"), r.ql_col("e", "id")),
                    )
                ],
                "where": r.ql_and(r.ql_eq("s", "eventSchemaSlug", "workout-set"), like),
                "output": {
                    "type": "aggregate",
                    "limit": 20,
                    "groupBy": [
                        {"key": "exerciseId", "expr": r.ql_col("e", "id")},
                        {"key": "kind", "expr": r.ql_prop("e", "kind")},
                    ],
                    "measures": [
                        {"key": "sets", "aggregation": {"function": "count"}},
                        {
                            "key": "last",
                            "aggregation": {
                                "function": "maximum",
                                "expr": r.ql_col("s", "occurredAt"),
                            },
                        },
                    ],
                    "orderBy": [{"key": "last", "direction": "desc"}],
                },
            }
        )
        return {"logged": logged, "library": library}

    def ryot_recent_workouts(self, limit=10):
        return self._rows(
            r.ql_rows(
                "entity",
                "w",
                r.ql_eq("w", "entitySchemaSlug", "workout"),
                {
                    "id": r.ql_col("w", "id"),
                    "name": r.ql_col("w", "name"),
                    "startedAt": r.ql_prop("w", "startedAt"),
                },
                limit=min(int(limit), r.RYOTQL_PAGE),
                order_by=[
                    {
                        "direction": "desc",
                        "expr": {
                            "type": "cast",
                            "target": "date",
                            "expr": r.ql_prop("w", "startedAt"),
                        },
                    }
                ],
            )
        )

    def ryot_workout_sets(self, workout_id):
        num = lambda key: {  # noqa: E731
            "direction": "asc",
            "expr": r.ql_prop("s", key, cast="number"),
        }
        return self._rows(
            r.ql_rows(
                "event",
                "s",
                r.ql_and(
                    r.ql_eq("s", "sessionEntityId", workout_id),
                    r.ql_eq("s", "eventSchemaSlug", "workout-set"),
                ),
                {
                    "exerciseId": r.ql_col("s", "entityId"),
                    "set": r.ql_col("s", "properties"),
                    "pbs": {
                        "type": "jsonPath",
                        "expr": r.ql_col("s", "projection"),
                        "path": ["personalBests"],
                    },
                },
                order_by=[num("exerciseOrder"), num("setOrder")],
            )
        )

    # -- writes --------------------------------------------------------------
    def _op(self, package, slug, payload):
        body = {"submissionId": secrets.token_hex(16), "submittedAt": _now(), **payload}
        return self.c.operation(package, slug, body)

    def _exercise_kinds(self, ids):
        rows = self._rows(
            r.ql_rows(
                "entity",
                "e",
                r.ql_and(
                    r.ql_eq("e", "entitySchemaSlug", "exercise"),
                    r.ql_in(r.ql_col("e", "id"), sorted(ids)),
                ),
                {"id": r.ql_col("e", "id"), "kind": r.ql_prop("e", "kind")},
            )
        )
        kinds = {row["id"]: row["kind"] for row in rows}
        missing = sorted(set(ids) - set(kinds))
        if missing:
            raise ValueError(
                f"unknown exercise_id {missing}: take ids from ryot_find_exercise, never guess"
            )
        return kinds

    def ryot_log_workout(
        self, name, started_at, ended_at, exercises, comment=None, calories_burnt=None
    ):
        kinds = self._exercise_kinds({e["exercise_id"] for e in exercises})
        seconds = int(
            (
                datetime.fromisoformat(ended_at.replace("Z", "+00:00"))
                - datetime.fromisoformat(started_at.replace("Z", "+00:00"))
            ).total_seconds()
        )
        occurrences = []
        for oi, ex in enumerate(exercises):
            kind = kinds[ex["exercise_id"]]
            sets = []
            for si, st in enumerate(ex["sets"]):
                need = KIND_FIELDS[kind]
                lacking = [k for k in need if st.get(k) is None]
                if lacking:
                    raise ValueError(
                        f"{ex['exercise_id']} is kind {kind}: set {si + 1} lacks {lacking}"
                    )
                one = {
                    "clientId": f"o{oi}s{si}",
                    "occurredAt": started_at,
                    "confirmedAt": started_at,
                    "setLot": st.get("set_type") or "normal",
                    "exerciseKind": kind,
                    "measurements": {k: st[k] for k in need},
                }
                if st.get("rpe") is not None:
                    one["rpe"] = st["rpe"]
                if st.get("rest_seconds") is not None:
                    one["restTime"] = st["rest_seconds"]
                sets.append(one)
            occurrences.append(
                {
                    "clientId": f"o{oi}",
                    "exerciseId": ex["exercise_id"],
                    "images": [],
                    "videos": [],
                    "notes": ex.get("notes") or [],
                    "sets": sets,
                }
            )
        data = {
            "kind": "workout",
            "name": name,
            "target": {"kind": "create"},
            "startedAt": started_at,
            "endedAt": ended_at,
            "activeDuration": {"kind": "set", "seconds": seconds},
            "images": [],
            "videos": [],
            "supersets": [],
            "occurrences": occurrences,
        }
        if comment:
            data["comment"] = comment
        if calories_burnt is not None:
            data["caloriesBurnt"] = calories_burnt
        return self._op(FITNESS, "workout-editor-save", {"data": data})

    def ryot_delete_workout(self, workout_id):
        return self._op(FITNESS, "workout-delete", {"entityId": workout_id})

    def _one(self, table, alias, where, field):
        rows = self._rows(
            r.ql_rows(table, alias, where, {"id": r.ql_col(alias, "id")}, limit=1)
        )
        row = _first(rows)
        if not row:
            raise ValueError(f"{field} not found")
        return row["id"]

    def _provider_id(self, slug):
        return self._one(
            "sandboxProvider", "p", r.ql_eq("p", "slug", slug), f"provider {slug}"
        )

    def ryot_media_search(self, provider, query):
        res = self.c.request(
            "POST",
            "/entity-providers/search",
            {
                "providerId": self._provider_id(provider),
                "query": query,
                "page": 1,
                "pageSize": 5,
            },
        )
        return res.get("items", res)

    def ryot_wishlist_add(self, entity_id=None, provider=None, external_id=None):
        if not entity_id:
            if not (provider and external_id):
                raise ValueError("give entity_id, or provider and external_id")
            entity_id = self.c.import_entity(self._provider_id(provider), external_id)
            if not entity_id:
                raise RuntimeError("provider import failed: check external_id")
        collection = self._one(
            "entity",
            "c",
            r.ql_and(
                r.ql_eq("c", "entitySchemaSlug", "collection"),
                r.ql_eq("c", "name", WATCHLIST),
            ),
            f"collection {WATCHLIST}",
        )
        self.c.request(
            "POST",
            "/collections/memberships",
            {"entityId": entity_id, "collectionId": collection},
        )
        result = self._op(
            MEDIA,
            "media-activity-log",
            {"entry": {"kind": "status", "status": "backlog", "entityId": entity_id}},
        )
        return {"entityId": entity_id, "backlog": result}

    def ryot_log_measurement(self, metric, value, occurred_at=None):
        metric_id = self._one(
            "entity",
            "m",
            r.ql_and(
                r.ql_eq("m", "entitySchemaSlug", "measurement-metric"),
                r.ql_eq("m", "name", metric),
            ),
            f"metric {metric}",
        )
        return self._op(
            FITNESS,
            "measurement-reading-log",
            {
                "occurredAt": occurred_at or _now(),
                "values": [{"metricId": metric_id, "value": value}],
            },
        )


def handle(msg, handlers):
    return mcpstdio.handle(msg, TOOLS, handlers, SERVER, log)


def make_handlers(env=None):
    base = env_str("RYOT_URL", "http://127.0.0.1:13350", env)
    key = env_str("RYOT_API_KEY", "", env)
    if not key:
        raise SystemExit("ryot-mcp: RYOT_API_KEY unset")
    return Handlers(r.Client(base, key, log=log))


def main(argv=None, env=None):
    del argv
    mcpstdio.serve(TOOLS, make_handlers(env), SERVER, log)
    return 0


def main_http(argv=None, env=None):
    del argv
    host = env_str("RYOT_MCP_HOST", "127.0.0.1", env)
    port = int(env_str("RYOT_MCP_PORT", "13374", env))
    token = mcpstdio.credential_token(env)
    mcpstdio.serve_http(TOOLS, make_handlers(env), SERVER, log, host, port, token)
    return 0


if __name__ == "__main__":
    sys.exit(main())
