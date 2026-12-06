# nlink wire protocol v1

Framed, checksummed, ASCII-safe protocol between the calculator (TI-Nspire Lua
via the ASI serial API) and the nternet-Link device. Replaces the V3 ad-hoc
text protocol (`LEN:` / `RESULT:` / `>>>END<<<`).

## Design constraints

- The Nspire ASI API delivers data as strings with no guaranteed chunk
  boundaries, so frames are **newline-delimited printable ASCII** (payloads are
  base64) rather than raw binary.
- UART at 115200 with small calculator-side buffers → frames are kept under
  512 bytes on the wire.
- Corruption must be detectable → every frame carries a CRC16, and full
  responses carry an end-of-body CRC.

## Frame format

```
~1 <type> <seq> | <payload-b64> | <crc> \n
```

Written without spaces, e.g. `~1C00|UElORw==|4636\n`

| Field       | Size    | Meaning                                            |
| ----------- | ------- | -------------------------------------------------- |
| `~1`        | 2       | Start marker + protocol version                    |
| type        | 1       | Frame type (letter, below)                         |
| seq         | 2 (hex) | Sequence number 00–FF, wraps                       |
| payload-b64 | 0–484   | Base64 of the payload (may be empty)               |
| crc         | 4 (hex) | CRC16-CCITT (poly 0x1021, init 0xFFFF) over `type + seq + "|" + payload-b64` |

Anything on the wire that is not part of a valid frame is ignored (the parser
resyncs on `~1`), so debug prints and boot noise can never corrupt state.

## Frame types

| Type | Direction     | Meaning                                                    |
| ---- | ------------- | ---------------------------------------------------------- |
| `H`  | calc → device | Hello / handshake. Payload: `NLINK,<client-version>`       |
| `h`  | device → calc | Hello reply. Payload: `NLINK,<fw-version>,<caps>` (caps in V4: `wifi`, plus `cam` and `sd` when available) |
| `C`  | calc → device | Command (payload = command text, see below)                |
| `A`  | device → calc | Ack: command with that seq accepted and started            |
| `N`  | either        | Nak: frame with that seq rejected/corrupt — resend         |
| `S`  | device → calc | Status/event text (`PROCESSING`, `WIFI OK <ip>`, `NETWORKS <list>`) |
| `D`  | device → calc | Response body chunk (in-order)                             |
| `E`  | device → calc | End of body. Payload: `<total-len>,<crc16-of-body-hex>`    |
| `X`  | device → calc | Error text (terminates the operation)                      |

## Commands (payload of `C` frames)

```
PING                      → S:PONG
INFO                      → D/E body: JSON device info
SNAP                      → A, S:PROCESSING, D…D, E   (capture + vision model)
ASK <text>                → A, S:PROCESSING, D…D, E   (text model, with history)
CLEAR                     → S:CLEARED                  (reset chat history)
SCAN                      → S:NETWORKS a(-52dB)|b(-70dB)|…
WIFI <ssid>\t<password>   → S:WIFI OK <ip> | S:WIFI FAIL
CFG SET <key> <value>     → S:OK        (keys: wifi.ssid wifi.pass llm.key
                                          llm.base llm.model llm.vmodel llm.sys)
CFG GET <key>             → S:CFG <key>=<value>  (secrets masked)
LS [dir]                  → A, D…D, E   body: "name<TAB>size" per line
GET <name>                → A, D…D, E   body: file contents (from /FILES)
PUT <name>\t<contents>    → S:OK        (writes to /FILES)
NEWCHAT                   → S:CLEARED   (new transcript file + clear history)
RESET                     → S:OK        (clear busy state)
REBOOT                    → S:REBOOTING (full restart)
```

## SD card layout (user-legible)

Everything on the card is plain FAT32 with ordinary formats — pop it into any
computer and read it directly:

```
/PHOTOS/IMG_0042.JPG           every capture, saved before the API call
/CHAT/2026-08-11_CHAT_003.TXT  plain-text transcripts, one file per session
/FILES/...                     files pushed from the calculator (PUT/GET)
```

The firmware reserves `/.nlink` for writes in progress. A successful PUT may
replace an existing file. If the card fills before the replacement is complete,
the command returns `X:WRITE_FAILED` and the previous file is kept. GET of a
zero-byte file returns an empty body with an E frame. A missing file returns
`X:NOT_FOUND`.

A Wi-Fi join can succeed on the radio while saving the credentials fails. In
that case the device sends `X:WIFI_CONNECTED_NOT_SAVED`. A recognized CFG
SET key that cannot be stored returns `X:CFG_WRITE_FAILED <key>`.

During SNAP the device emits `S:SAVED /PHOTOS/IMG_0042.JPG` as soon as the
photo is on the card, before the model reply arrives.

## Reliability rules

- One operation at a time. A long operation starts with `A` or a status such
  as `CONNECTING`. A short command may respond directly with terminal `S` or
  `X`. `PROCESSING`, `CONNECTING`, and `SAVED …` are progress events.
  The calculator reports `BUSY` for a second operation locally. The device
  response to a command dispatched while busy is `X:BUSY`. The current
  firmware polls serial between synchronous handlers, so a sender that issues
  overlapping commands may see the second command queued instead.
- The calculator retries a command up to twice if nothing acknowledges it
  within 2 s. Each retry uses the **same command sequence**. The device
  recognizes a duplicate of the most recent command and repeats its terminal
  frame with the original sequence, without performing the operation again.
  A new handshake starts a new session.
- A recipient sends `N` identifying a CRC-failed frame by its two hex sequence
  digits in the payload and the same sequence in the header. Legacy firmware
  may send the rejected calculator sequence as a decimal payload instead.
- Device paces body chunks (~5 ms gap). At `E`, the calculator verifies the
  entire body's length and CRC. An `N` naming the terminal `E` requests one
  full response replay (a fresh `A`, then new sequences for D…E). The most recent
  command's response is retained until the next command or handshake. A
  damaged intermediate chunk is recovered at this body check.
- After acknowledgement the calculator waits for the terminal `S`, `E` or
  `X`, expiring after 120 s without progress. A command timeout starts a new
  handshake so late replies cannot be assigned to the next operation.
