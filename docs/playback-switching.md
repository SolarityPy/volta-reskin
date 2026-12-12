# Switching tracks: what was racing and how it is closed

Applies to `Sources/Volta/Services/AudioPlayer.swift`.

## What was racing

Picking a song (queue tap, any song row, skip) ends in `playCurrent()`. Before
this change the new song only took over once its `AVPlayerItem` was ready to
insert, and getting there has up to two awaits:

1. `client.prepareForPlayback(song:)` when the stream metadata is not cached.
2. `prepareAudioProcessing(for:)` whenever EQ, song edits or the visualizer
   need an audio tap. With edits on, this runs on every switch.

During those awaits:

- **Old audio kept playing.** Nothing paused the active player until
  `beginPlayback`. `startPlaying` even called `cancelTransitionPlayback()` in
  its un-paused form, which sets rate 1 on the old item again.
- **Wrong song shown.** `currentIndex` already pointed at the new song (the
  queue list is drawn from it) while `currentSong`, the time and the lock
  screen still described the old one.
- **The chosen song could be skipped.** If the old item reached its end inside
  the window, the end observer still matched `currentPlayerItem` and called
  `skipNext()`, moving past the song that was just picked.
- **Autoplay could jump.** `skipNext()` at the end of the queue awaited new
  suggestions and then advanced, even if another song had been picked while it
  waited.
- **Antra auto-play cut in.** A song tapped in search plays when its download
  lands, minutes later, on top of whatever was picked in the meantime.

A stale load starting a second stream was already blocked by `playRequestID`;
the overlap came from the old item never being stopped, not from two loads.

## How it is closed

`beginSwitch(to:)` is the one place a track change starts. It runs
synchronously, before any await:

1. Bumps `playRequestID` (the generation token) and cancels the pending
   preparation task.
2. Pauses all three players, cancels any crossfade, drops the pre-buffered
   gapless/standby items, and removes every item from every player.
3. Sets `currentPlayerItem = nil`. The end, stall, item-change and time
   observers all compare against it, so anything late from the old item is
   ignored.
4. Publishes the new song at once: `currentSong`, time 0, duration, playing
   state, artwork load, lock screen info.

After that, audio can only start from `beginPlayback`, and every path into it
re-checks the token and that `queue[currentIndex]` is still that song.

Also:

- `pause()` during a pending load drops the load (bumps the token); play
  restarts it through `resume()` -> `playCurrent()`.
- The periodic time observers only write `currentTime` when the active
  player's item is `currentPlayerItem`.
- `appendAutoplaySongs` only advances if the token is unchanged.
- Antra's auto-play remembers `userPickCount`; if another song was picked
  since the tap, the download is queued next instead of cutting in.

## Not verified

The build compiles in CI. None of this has been run on a device, and there are
no unit tests for it: the player is built directly on `AVQueuePlayer` with no
seam to fake.
