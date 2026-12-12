# Delete from server

Volta has three ways to get rid of music. Only the third one needs anything on citrus.

| Button | What it does | Needs |
| --- | --- | --- |
| Remove download | Deletes the copy on the phone. The song stays in the library. | nothing |
| Hide from library | Hides a song, album or artist on this phone (search, queues, shuffle, mixes). Undo in Settings > Library > Hidden. | nothing |
| Delete from server | Deletes the file on citrus, for every device. | the helper below |

## What was checked

- **Navidrome**: cannot delete files, through Subsonic or its own API. Its FAQ says it "does not write to your music folder or the files by design". The most it does is drop database rows for files that are already gone.
- **Antra** (upstream, anandprtp/Antra): a desktop library builder. No delete anywhere in the source. The HTTP API in front of it on citrus cancels queue items (`DELETE /api/queue/<id>`) and reads the library; nothing removes a file. That wrapper's own docs were not readable from the build machine, so this part rests on what the manager session reported.

So nothing in the stack can delete a file today. Until the helper is installed, "Delete from server" is shown disabled with the reason under it.

## The helper: `volta_delete.py`

One Python file, standard library only, in this folder. It listens on `127.0.0.1:5051` and has three endpoints under `/volta-delete`:

- `GET /health` returns `{"ok": true, "root": "/srv/music", "files": 1234}`
- `GET /library?size=N` returns `{"files": [{"path": "Artist/Album/101 Song.flac", "size": N}]}`: every audio file with exactly that many bytes
- `POST /delete` with `{"path": "...", "size": N}` deletes that one file

Rules it enforces on `/delete`:

- the path is relative to the music folder: no absolute paths, no `..`, no empty parts
- after resolving symlinks the file must still be inside the music folder; symlinks themselves are refused
- it must be a regular audio file (flac, mp3, m4a, ...)
- `size` must equal the file's size on disk right now, or it answers 409
- a matching `.lrc` next to the file goes with it, and folders left empty are removed (never the music folder itself)
- with `VOLTA_TRASH` set, files are moved there instead of being unlinked, so a wrong delete can be put back by hand

Every delete is printed to the log. There is no login in the helper: it binds to localhost and is reached only through the Cloudflare tunnel, behind the same Access application as Antra.

Tested on the build machine with a scratch folder: listing, both deletes, and refusals for `../`, an absolute path, a symlinked folder, a symlinked file, a non-audio file, a wrong size, a missing file and a non-JSON body. Not tested on citrus.

## How Volta uses it

1. First confirm, with the song title and artist.
2. Volta asks `GET /library?size=<bytes>` using the exact file size Navidrome reports for the song, and keeps the one result whose extension matches. Two or more matches (the same file saved twice) means nothing is picked and it says so.
3. Second confirm, showing the file path that will be deleted.
4. `POST /delete`, then the download on the phone is removed, the song leaves the queue, and Volta asks Navidrome to rescan (`startScan`, the same call it makes after an Antra download). The helper does not need Navidrome's password.

For an album the same runs per song, with one pair of confirms for the whole album.

## Install on citrus

Three things, in this order:

1. **Run the helper** as the user that owns the music folder. Copy `volta_delete.py` to citrus and create `~/.config/systemd/user/volta-delete.service`:

   ```ini
   [Unit]
   Description=Volta delete helper

   [Service]
   Environment=VOLTA_MUSIC_ROOT=/path/to/music
   Environment=VOLTA_TRASH=/path/to/music-trash
   ExecStart=/usr/bin/python3 %h/volta_delete.py
   Restart=on-failure

   [Install]
   WantedBy=default.target
   ```

   `VOLTA_MUSIC_ROOT` is the folder Navidrome and Antra use. `VOLTA_TRASH` is optional and must be outside it. Then `systemctl --user daemon-reload && systemctl --user enable --now volta-delete`.

2. **Route it through the tunnel**: add a public hostname rule for `antra.arabit.dev` with path `volta-delete/*` pointing at `http://localhost:5051`, above the existing Antra rule. The Access application on `antra.arabit.dev` already covers every path, so the same service token works.

3. **In Volta**: Settings > Library > Delete from server, type `https://antra.arabit.dev/volta-delete`, tap Check connection. It should print the music folder and the file count.

To turn it off again: clear the address in Volta, or stop the service.
