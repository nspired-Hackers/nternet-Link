# nternet-Link V4

**Turn a TI-Nspire graphing calculator into a networked handheld terminal.**
It adds Wi-Fi, an AI chat/tutor, a camera that reads and solves problems, and a
microSD card, all through a tiny plug-in device. No calculator modification.

V4 is a ground-up rewrite of the firmware, the calculator software, the
communication protocol, and the hardware, with two board designs: a full
camera stick and a tiny chat-only "stealth" version.

> **Not affiliated with Texas Instruments.** This is an embedded-systems and
> networking experiment. It is **not** designed or intended for use during
> exams. Follow your school's rules. Don't be that guy.

---

## Try it first: the calculator UI runs in your browser

Before you build anything, try the browser simulator. Its calculator UI
and virtual ESP32 exchange V4 frames locally. The on-device Lua demo uses
the same protocol with a simpler keyboard interface.

[![nternet-Link V4 GUI simulator](docs/img/simulator.png)](https://ottercadgh.github.io/nternet-Link/v4/tools/gui_simulator.html)

### [Open the live simulator](https://ottercadgh.github.io/nternet-Link/v4/tools/gui_simulator.html)

*(That live link works once GitHub Pages is enabled. See
[Publish the demo](#publish-the-demo-optional) below. Until then, download
[`tools/gui_simulator.html`](tools/gui_simulator.html) and double-click it.
It runs fully offline in any browser.)*

### What to try in it

1. **Click the calculator screen** to give it keyboard focus.
2. Press **W**, select a virtual network with the arrow keys and press **Enter**.
   Leave the password blank or type a made-up value, then press **Enter**.
3. Press **T**, type a question like `derivative of x^2` and press **Enter**.
   The virtual provider returns a sample answer after the selected latency.
4. Press **Enter** on the main screen to take a simulated photo. The SD card
   panel lists the new JPEG before the answer arrives and shows the sample
   transcript once the request succeeds.
5. Use **Corrupt next frame** during a photo request to watch CRC recovery.
   **Force BUSY once** and **API error once** exercise request errors. **Next
   join fails** and **Drop WiFi** exercise network recovery. **Unplug device**
   interrupts the session. Plug it back in and press **W** to rejoin.

The **Wire log** shows direction, frame type, sequence number and payload byte
count. Corrupt frames are marked. The simulated card and transcript exist in
memory until you reload the page.

---

## The four generations (and where V4 fits)

| Version | What it is | Status |
| ------- | ---------- | ------ |
| V1 Ti-GPT | ESP32 soldered *inside* the calculator | Legacy / historical |
| V2 nternet-Link | External USB plug-in adapter (ESP32-C3) | Works |
| V3 | ESP32-S3 plus camera, first modular platform | Superseded by V4 |
| **V4 (this)** | Rewritten firmware, protocol, and UI, two custom PCBs | **Current** |

**What V4 fixes from V3:** a proper checksummed packet protocol (no more
garbled responses), **no API keys baked into the source** (they live in the
device's flash, set from the calculator), support for any OpenAI-compatible AI
provider, and a clean, modular codebase with automated tests.

---

## How it works (the 30-second version)

```
 TI-Nspire  =USB=>  nternet-Link device  =Wi-Fi=>  AI provider
 (keyboard,         (ESP32 + USB bridge             (Groq / OpenAI /
  screen, Lua)       + camera + SD)                  OpenRouter / local)
```

The calculator runs a Lua app (its keyboard and screen). The device is an
ESP32 that bridges USB-serial to Wi-Fi, talks to an AI API, drives a camera,
and saves photos and chats to a microSD card. They communicate over **nlink
v1**, a small framed protocol with CRC checks and automatic retries
([full spec](docs/PROTOCOL.md)).

---

## Two boards to build

| | **nlink-cam** | **nlink-lite** |
| --- | --- | --- |
| MCU | ESP32-S3-PICO-1 (SiP) | ESP32-C3-MINI-1 |
| Features | AI chat **plus camera plus microSD** | AI chat only |
| Size | about 60 x 12.5 mm stick | about 38 x 16 mm, tiny |
| Use it for | The full experience | Minimal / discreet |

Both are in [`hardware/kicad/`](hardware/kicad/) as complete, netlist-verified
KiCad projects. Two more reference designs (`nlink-proto` on the S3-MINI-1
module, `nlink-stick` bare-chip) are included as build and de-risking variants.
See [`hardware/PCB-DESIGN.md`](hardware/PCB-DESIGN.md) for the full spec and
[`hardware/kicad/CAPTURE-PLAN.md`](hardware/kicad/CAPTURE-PLAN.md) for the
board internals.

---

## Build guide

### 1. Get the hardware

Start from a dev board to try everything before committing to a custom PCB.
A **Seeed XIAO ESP32-S3 (Sense)** gives you the S3, camera, and SD in one
module. You'll also need a **CP2102/CP2102N USB-UART bridge** and a
**USB-mini plug** to reach the calculator's port. Full parts list and wiring
in [`hardware/PCB-DESIGN.md`](hardware/PCB-DESIGN.md).

### 2. Flash the firmware

Open the repository's `v4/` folder in [PlatformIO](https://platformio.org/),
or run the following commands from that directory. Choose the environment
that matches your board. Omit `-t upload` for a compile-only check.

```bash
pio run -e xiao-s3    -t upload    # XIAO ESP32-S3 dev board (camera + SD)
pio run -e nlink-cam  -t upload    # custom camera PCB (ESP32-S3-PICO-1)
pio run -e nlink-lite -t upload    # custom chat-only PCB (ESP32-C3-MINI-1)
pio run -e xiao-c3-lite -t upload  # legacy V2 XIAO ESP32-C3, chat only
pio run -e nlink-pcb -t upload     # S3 custom reference, 8 MB flash + octal PSRAM
```

No secrets go in the code. You'll set your Wi-Fi and AI key **from the
calculator** in the next step.

### 3. Load the calculator app

From the `v4` folder, concatenate the demo first and the library second:

```sh
cat calculator/demo_app.lua calculator/nlink.lua > nlink-app.lua
```

Paste the combined script into the TI-Nspire Script Editor, save the document
as a `.tns`, and transfer it to the calculator. The order matters because
`nlink.lua` returns the module at the end of the script.

### 4. First run

1. Plug in the device, open the app and wait for the firmware version.
2. Press **W**, use the arrow keys to select a network and press **Enter**.
   Type the Wi-Fi password (leave it empty for an open network), then press
   **Enter**. Wait for `WIFI OK`. If the join fails, press **W** to retry.
3. Press **K**, enter your provider API key and press **Enter** to save it to
   device flash. The default endpoint is Groq. **B** lets you set the provider
   base URL. **Esc** discards an unsubmitted entry.
4. Press **T** to type a question and **Enter** to send it. On camera builds,
   press **Enter** from the main screen to take a photo. Use the arrow keys to
   scroll through a reply, and **N** to start a new chat.

If the USB link drops, plug it back in and press **R** to reconnect. **Esc**
can dismiss the network picker or discard text before submission. An accepted
AI request runs on the device until the provider responds or the request
times out.

---

## Repository layout

```
platformio.ini        firmware build targets
include/  src/         ESP32 firmware (C++): protocol, provisioning,
                       AI client, camera, SD storage
calculator/            TI-Nspire Lua client library + demo app
tools/gui_simulator.html   the browser demo above
docs/PROTOCOL.md       nlink v1 wire-protocol spec
test/                  host-side protocol tests (run on a PC)
hardware/              PCB design docs + 4 KiCad board variants
PROJECT-STATUS.md      current status and next steps
```

---

## Publish the demo (optional)

To make the browser simulator open from a link (so people can try it without
downloading), turn on **GitHub Pages**:

1. Repo **Settings**, then **Pages**.
2. **Build and deployment**, **Source: Deploy from a branch**.
3. Pick the branch this folder lives on and **/ (root)**, then **Save**.
4. After a minute, your simulator is live at:
   `https://ottercadgh.github.io/nternet-Link/v4/tools/gui_simulator.html`

Then the **Open the live simulator** button near the top of this page just
works.

---

## Status and roadmap

See [`PROJECT-STATUS.md`](PROJECT-STATUS.md). Short version: firmware,
protocol, simulator, and all four board schematics are done and verified.
Next up is finishing the custom-PCB layouts, porting the new UI onto the
calculator, and a first hardware bring-up.

## License and spirit

Open hardware and software. Modify, improve, and share. Built for learning
about USB, serial protocols, embedded networking, and hardware interfacing.
