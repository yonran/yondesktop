-- Which albums are exclusive is NOT listed here: an album is exclusive when its
-- description contains the word #exclusive-archive. Edit that in the Immich UI, with
-- ./exclusive-albums.py, or with PATCH /api/albums/<id> {"description": "..."}.
-- Changing the marker affects later additions only, not assets already in the album.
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
