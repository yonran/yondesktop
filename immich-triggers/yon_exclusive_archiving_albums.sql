-- Which albums are exclusive is NOT listed here: an album is exclusive when its
-- description contains the word #exclusive-archive. Edit that in the Immich UI, with
-- ./exclusive-albums.py, or with PATCH /api/albums/<id> {"description": "..."}.
-- Adding the marker to an album (yon_exclusive_archive_on_mark below) archives the
-- album owner's assets already in it and removes them from the owner's other
-- NON-exclusive albums; an asset also in another exclusive album stays there.
-- Removing the marker changes nothing for assets already in the album.
-- First install: run yon_exclusive_archiving_albums_seed.sql BEFORE this file.
--
-- Synced to the LIVE function on 2026-07-20 (Immich v3.0.3 schema).
-- NOTE: schema is the modern singular naming: table "album_asset" with columns
-- "albumId"/"assetId", "asset"."visibility" enum ('archive'), NOT the old
-- "albums_assets_assets"/"albumsId"/"isArchived".
-- v3 CHANGE (2026-07-20): "album"."ownerId" was REMOVED in Immich v3. The album owner
-- is now the "album_user" row with "role" = 'owner'. The owner lookup below reads
-- album_user, not album.ownerId. Applied manually via psql:
--   sudo podman exec -i immich-database psql -U postgres -d immich -f <thisfile>

CREATE OR REPLACE FUNCTION yon_exclusive_archiving_albums()
RETURNS TRIGGER AS $$
DECLARE
    asset_owner_id UUID;
    album_owner_id UUID;
BEGIN
    -- Check if the inserted album is marked as exclusive in its description
    IF EXISTS (
        SELECT 1 FROM "album"
        WHERE "id" = NEW."albumId"
          AND "description" ~ '(^|\s)#exclusive-archive(\s|$)'
    ) THEN
        -- Get the asset owner ID
        SELECT "ownerId" INTO asset_owner_id
        FROM "asset"
        WHERE "id" = NEW."assetId";

        -- Get the album owner ID (v3: owner is the album_user row with role='owner')
        SELECT "userId" INTO album_owner_id
        FROM "album_user"
        WHERE "albumId" = NEW."albumId"
          AND "role" = 'owner';

        -- Only proceed if the asset owner and album owner match
        IF asset_owner_id = album_owner_id THEN
            -- Remove the asset from all other albums
            DELETE FROM "album_asset"
            WHERE "assetId" = NEW."assetId"
            AND "albumId" != NEW."albumId";

            -- Archive the asset
            UPDATE "asset"
            SET "visibility" = 'archive'
            WHERE "id" = NEW."assetId";
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS yon_exclusive_archiving_albums ON "album_asset";
CREATE TRIGGER yon_exclusive_archiving_albums
AFTER INSERT ON "album_asset"
FOR EACH ROW
EXECUTE FUNCTION yon_exclusive_archiving_albums();

-- When an album's description gains #exclusive-archive, apply the rule to what is
-- already in it: archive each asset the album owner owns, and remove it from every
-- other album that is not itself exclusive. An asset that is also in another
-- exclusive album keeps both: picking one would silently undo an earlier choice.
-- (Adding an asset to an exclusive album later still removes it from ALL other
-- albums, as above.)
CREATE OR REPLACE FUNCTION yon_exclusive_archive_on_mark()
RETURNS TRIGGER AS $$
DECLARE
    album_owner_id UUID;
BEGIN
    SELECT "userId" INTO album_owner_id
    FROM "album_user"
    WHERE "albumId" = NEW."id"
      AND "role" = 'owner';
    IF album_owner_id IS NULL THEN
        RETURN NEW;
    END IF;

    DELETE FROM "album_asset" AS other
    USING "album_asset" AS mine, "asset" AS a, "album" AS other_album
    WHERE mine."albumId" = NEW."id"
      AND a."id" = mine."assetId"
      AND a."ownerId" = album_owner_id
      AND other."assetId" = mine."assetId"
      AND other."albumId" <> NEW."id"
      AND other_album."id" = other."albumId"
      AND COALESCE(other_album."description", '') !~ '(^|\s)#exclusive-archive(\s|$)';

    UPDATE "asset" AS a
    SET "visibility" = 'archive'
    FROM "album_asset" AS mine
    WHERE mine."albumId" = NEW."id"
      AND a."id" = mine."assetId"
      AND a."ownerId" = album_owner_id
      AND a."visibility" <> 'archive';

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS yon_exclusive_archive_on_mark ON "album";
CREATE TRIGGER yon_exclusive_archive_on_mark
AFTER UPDATE OF "description" ON "album"
FOR EACH ROW
WHEN (COALESCE(NEW."description", '') ~ '(^|\s)#exclusive-archive(\s|$)'
      AND COALESCE(OLD."description", '') !~ '(^|\s)#exclusive-archive(\s|$)')
EXECUTE FUNCTION yon_exclusive_archive_on_mark();
