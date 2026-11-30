# File-level substitution

A substitute is normally a NAR: the whole store item, downloaded and
unpacked. A goonix publisher also lists the files of an item with the hash of
each, and serves each file by itself. A goonix client that already has some
of those files, because another item in its store contains them, links them
and downloads only the others. A new version of a package that changes a few
files of many then costs those few files and the small ones (see below), not
the whole item.

The NAR stays the reference: the tree assembled from the files must have the
NAR hash that the signed narinfo gives, and whenever file-level substitution
fails for any reason, the client downloads the NAR as it would have without
it. A wrong list or wrong file can cost the saving, never give wrong content.

The code is in `guix/ca/files.scm`; `guix/scripts/publish.scm` and
`guix/scripts/substitute.scm` call it.

## What the client does

`guix substitute`, run by the daemon, looks up and checks the narinfo of an
item as usual. When the daemon gives it the `deduplicate` option, as goonix's
daemons do, it then tries the item file by file from the server that gave the
narinfo:

1. It fetches the list of the item's files, `/goonix/files/ITEM`, and
   validates every entry before it writes anything; a list with any bad entry
   is refused whole.
2. It assembles the tree: a regular file whose hash is already a file in the
   store's `.links` directory is hard-linked from there (copied across file
   systems); any other regular file is fetched from
   `/goonix/file/ITEM/PATH`; a symbolic link is made from the target the list
   carries; an empty directory is made from its entry. The tree is built
   without following symbolic links and nothing is written outside it.
3. It computes the NAR hash of the assembled tree and compares it with the
   narinfo's. When they are equal, the substitution is done, and the files are
   deduplicated into `.links` as a NAR's would be.

Builds and NARs put a file in `.links` only from the deduplication minimum
size up (`%deduplication-minimum-size` in `guix/store/deduplication.scm`), so
a smaller file is fetched unless an item substituted file by file brought it:
the files of such an item are added to `.links` whatever their size.

Any failure on this path (no list, an invalid list, an HTTP error for a file,
a hash that differs) deletes what was assembled, prints

    goonix: file-level substitution of 'ITEM' fell back to the NAR: REASON

on the substituter's error output, which the daemon passes on to the client
that asked for the item, and downloads the NAR, checked as usual.

## What the publisher serves

`guix publish` answers two routes for this. `ITEM` is the base name of a
store item, and the client percent-encodes every component of the request
path, `ITEM` included; the publisher decodes each component.

- `GET /goonix/files/ITEM`: the file list of the item, as text, or 404 when
  the item is not in its store (see below for kept lists).
- `GET /goonix/file/ITEM/PATH`: the bytes of the regular file at the relative
  path `PATH` in the item; `GET /goonix/file/ITEM` serves the item itself when
  it is a single regular file. It answers 404 for anything else: an item that
  is not in the store, a path with an empty, `.` or `..` component, a
  symbolic link anywhere along the path or as the item itself, or a file that
  resolves outside the item.

## The file list

The first line is the version, `goonix-files-2`. Each following line is one
entry:

    PATH TYPE HASH SIZE
    PATH symlink HASH SIZE TARGET

- `PATH` is relative to the item, percent-encoded, and `.` for the item
  itself (an item that is a single file, a symbolic link or an empty
  directory).
- `TYPE` is `regular`, `executable`, `symlink` or `directory`.
- `HASH` is the nix-base32 SHA-256 of the NAR of that file alone, the name of
  its file in `.links` (the execute bit is part of it). For a symbolic link
  it is the hash of the link's NAR, made from its target; for an empty
  directory, that of an empty directory's NAR.
- `SIZE` is the size of a file in bytes, the length of a link's target, and
  zero for a directory.
- `TARGET` is a link's target, percent-encoded.

A directory that holds anything is implied by the paths beneath it and has no
entry; an empty directory has one.

## Lists kept by the publisher

Making a list walks the item and hashes every file. A publisher can keep
lists, since an item does not change while it is registered:

- with `--cache=DIRECTORY`, in `DIRECTORY/goonix-files/ITEM`, next to the
  narinfos and NARs it keeps;
- without `--cache`, when `GOONIX_FILE_LIST_CACHE` is set to a directory in
  the publisher's environment, in that directory; only lists are kept there,
  and narinfos and NARs are made for each request as usual;
- with neither, no list is kept and each request makes the list, in the
  publisher's request thread, which answers nothing else meanwhile.

When lists are kept, a request never makes one itself. A request for a list
that is not kept yet is answered at once with 404, the header `X-Baking: 1`
and a short `Cache-Control` max-age, and a worker makes the list: one of the
publisher's `--workers` with `--cache`, a single worker of its own without.
The list is written to a temporary file in the directory, `.tmp-ITEM-…`, and
renamed into place, so it is served whole or not at all; the temporary file
is removed if making the list fails. The client does not remember the 404: it
fetches lists without a cache, so the substitution that got the 404 takes the
NAR and the next one finds the list.

A kept list is served, with the `--ttl` of the publisher as `Cache-Control`
max-age when it has one, only if it was written no earlier than the second in
which the item was registered in the store. An item can be collected and
built again with other content when its build is not reproducible; a list
older than the registration describes the earlier item, so it is removed and
made again, and the request gets the 404 above. A kept list whose item is not
in the store gets a plain 404.

A kept list whose item is no longer in the store is removed by the publisher
`--ttl` after its last use, or `%default-file-list-ttl`
(`guix/ca/files.scm`) after it without `--ttl`. The publisher looks for such
lists when it keeps a list, at most once per that time; the file
`last-expiry-cleanup` in the directory records when it last did.

The publisher writes lists after it has dropped its privileges (`--user`), so
the directory must be writable by that user; it is created when missing if
its parent is.

With `--cache`, an item built again with other content keeps its old kept
narinfo and NAR in the publisher's cache, which agree with each other but not
with the store: its list is made again for the new content, the assembled
tree then differs from the old narinfo's hash, and the client takes the old
NAR, as it would without file-level substitution.
