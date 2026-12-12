# Backlog

Open work that no milestone is about to take up, by area and in no order. What is being done
next is in [ROADMAP.md](ROADMAP.md); why things are the way they are, in
[DECISIONS.md](DECISIONS.md).

## Conversations in pieces

Known limits of `pieces` (M9b), accepted when it was built on 1/12/2026.

- **Changing server while pieces wait**: the pieces on the phone go to whatever server is set
  when they are sent, and those of a conversation already opened carry the old server's
  submission as `continues`. The new server then makes a new conversation of them (an unknown
  `continues` never fails the upload, `PROTOCOL.md #offline`), but the old one stays open until
  its `piece_grace`. To take it up: tie the pending pieces to the server they were cut for, or
  drop their `continues` when the server changes.
- **Live times run ahead after a Bluetooth stall**: arrival times are not capture times, and
  spans never overlap, so the frames held during a stall push the times of live audio ahead of
  real time by the length of the stall, until the next pause starts a new span
  (`LiveSegment`). To take it up: a capture time per frame, which the firmware's live audio
  does not carry at 3.0.21.
- **Deleting a conversation whose first piece got no answer**: to learn whether the server has
  it, the app sends that piece again with its key before deleting, so the audio may reach the
  server just to be deleted (`ARCHITECTURE.md #Audio custody`).
- **A recovered segment that cannot be kept**: a segment a dead launch left open, which the
  next launch cannot turn into a piece yet, spends its index but not its frame count, so a
  later segment of the same conversation may start inside its `seq` range.
