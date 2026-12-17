This is a collection of postgresql triggers
that I use to make immich more usable to me.
Currently, they are created manually on the immich postgresql database.

## Exclusive albums

Adding a photo to an exclusive album archives it and removes it from every other album
(only when the photo and the album have the same owner). To make an album exclusive, put
`#exclusive-archive` in its description, in the Immich UI or with `./exclusive-albums.py
list | add <album> | remove <album>`. Anyone with Editor access to an album can change its
description, so they can change this too.

Adding the marker also applies the rule to the photos already in the album: the owner's
photos are archived and removed from other albums, except other exclusive albums (a photo
in two exclusive albums stays in both). Removing the marker changes nothing.
