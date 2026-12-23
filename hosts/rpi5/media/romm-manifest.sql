-- {"deck": [{"path": "gc/Game.rvz", "size": 1, "name": "Game", "cover": "roms/1/2/cover/big.png"}]}
-- Single-file ROMs only: a folder ROM has no one file to start.
select coalesce(json_object_agg(machine, roms order by machine), '{}')
from (
    select
        lower(c.name) as machine,
        coalesce(
            json_agg(distinct_rom.entry order by distinct_rom.entry ->> 'path')
                filter (where distinct_rom.entry is not null),
            '[]'
        ) as roms
    from (select distinct lower(name) as name from collections) as c
    left join lateral (
        select distinct
            jsonb_build_object(
                'path', substr(f.file_path || '/' || f.file_name, length('roms/') + 1),
                'size', f.file_size_bytes,
                'name', coalesce(r.name, ''),
                'cover', coalesce(r.path_cover_l, '')
            ) as entry
        from collections as c2
        join collections_roms as cr on cr.collection_id = c2.id
        join roms as r on r.id = cr.rom_id
        join rom_files as f on f.rom_id = r.id
        where
            lower(c2.name) = c.name
            and f.file_path = r.fs_path
            and f.file_name = r.fs_name
            and f.file_path like 'roms/%'
            and not f.missing_from_fs
    ) as distinct_rom on true
    group by c.name
) as machines;
