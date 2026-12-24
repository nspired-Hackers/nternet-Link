# nternet-Link: Wi-Fi, AI chat and apps for the TI-Nspire CX

**nternet-Link is a plug in Wi-Fi module, and a set of open source apps, for the TI-Nspire CX and CX II graphing calculators.**
Plug it into the top of the calculator and your Nspire is online: AI chat, messaging,
multiplayer games, live data, a terminal, Bluetooth control of your computer, and any
app the community builds next.

[Website](https://ottercadgh.github.io) · [Send files to your calculator](https://ottercadgh.github.io/upload/) · [Discord](https://discord.gg/bBMqzaBu6B) · [Support on Ko-fi](https://ko-fi.com/nspired_hackers)

![nternet-Link, coming soon](docs/img/nternet_link_coming_soon.jpg)

New to the Nspire scene? The spelling "nternet" is intentional. The Nspire's name plays on
"inspire", and community projects follow suit by dropping the first letter, like the Ndless
jailbreak playing on "endless". nternet is "internet", Nspire style.

> **Not affiliated with or endorsed by Texas Instruments.** This is an embedded systems and
> networking project. It is **not** designed or intended for use during exams. Follow your
> institution's rules.

---

## The module: coming soon

nternet-Link is a small plug in module made to match the calculator. No battery, no cable, no
soldering: it runs from the calculator's own power and clicks onto the top edge. It goes on
sale soon in three colours to match the CX lineup.

**[See it on the website](https://ottercadgh.github.io)** and join the
[Discord](https://discord.gg/bBMqzaBu6B) to hear the moment the first batch is ready.

---

## The apps

Version 6 (folder [`v6/`](v6/)) is the new app generation, released ahead of the device as
a **developer preview**. Every app passes its simulator tests; none has been run on the
final hardware yet, so expect rough edges and please report them.

**Put them on your calculator:** open the free [upload page](https://ottercadgh.github.io/upload/) in Chrome or Edge, plug the
calculator in and press Send. It copies your own `.tns` documents too, with nothing to install.
The page is in beta, and most apps need the nternet-Link module.

Every app has a Wi-Fi page: scan a QR code with your phone to put the calculator on a new
network in seconds. Each app has its own look.

### Chat-Nspire
The headline app. Ask questions, get step by step help with real math notation, and pick
your AI provider.

![Chat-Nspire](v6/docs/img/app_chat_nspire.png)

### nScroll
Memes and photos, one per screen, drawn at the calculator's own resolution. Flip through 15
channels, zoom in to read the small print, or switch to text posts.

![nScroll](v6/docs/img/app_scroll.png)

Fresh pictures come live from [Lemmy](https://join-lemmy.org) and text posts from [Bluesky](https://bsky.app),
with no account needed. Posts marked NSFW or carrying a content label are skipped, but nothing
else is filtered. Pictures need nternet-Link firmware 5.8 or newer.

### Messenger
Chat rooms between calculators, anywhere with Wi-Fi.

![Messenger](v6/docs/img/app_messenger.png)

### Arcade
Pong, Tic Tac Toe, Connect 4 and Battleship, against the calculator or a friend online.

![Arcade](v6/docs/img/app_arcade.png)

### Putt Online
18 holes of minigolf for 2 to 4 calculators. One player hosts, the others type a 4 letter code, and
everyone plays each hole at the same time. For one calculator, get
[Putt](https://github.com/nspired-Hackers/nspire-apps/tree/main/apps/Putt) instead.

![Putt Online](v6/docs/img/app_putt.png)

### Shell
A terminal for remote computers.

![Shell](v6/docs/img/app_shell.png)

### Orbit
Where the International Space Station is right now, and when it passes over you.

![Orbit](v6/docs/img/app_orbit.png)

### Ticker
Stock and crypto prices with charts.

![Ticker](v6/docs/img/app_ticker.png)

### Deskpad
Use the calculator's touchpad and keys as a Bluetooth mouse and keyboard for your computer.

![Deskpad](v6/docs/img/app_deskpad.png)

### Weather
A short, fully commented example app. Copy it to start your own.

![Weather and Wi-Fi setup](v6/docs/img/app_weather.png)

### Speed test
Measures the link to nternet-Link and how fast your calculator draws.

### Launcher and Store
Install, update and remove apps straight from the calculator. No computer, no cables.

![Store and launcher](v6/docs/img/app_store.png)

---

## How apps work

Apps live on the calculator, in Lua, the language the Nspire already runs. nternet-Link does the
networking for them: an app asks for something ("fetch this page", "send this message to the
room") and gets the answer back a moment later.

```lua
Kit.http{ url = "https://api.example.com/data", done = function(status, text)
  -- show it on the screen
end }
```

nternet-Link has a set of general building blocks any app can use: web pages and JSON APIs, any web
request with headers and keys, live messages between calculators, raw network connections,
remote terminals, Bluetooth keyboard and mouse, saved settings, the real time, and request
signing. Because they are general, most new apps are **only Lua**: no firmware change, no
rebuild, just a new app in the Store.

The full list of commands is in [`v6/docs/WRITING_APPS.md`](v6/docs/WRITING_APPS.md).

## Make your own app

1. Copy [`v6/calculator/app_weather.lua`](v6/calculator/app_weather.lua). It is short and every part is explained.
2. Run it in the simulator: `python3 v6/test/run_tests.py` (needs `pip install lupa pillow qrcode`).
3. Share it: open a pull request, or post it in the Discord. Approved apps go on the [upload page](https://ottercadgh.github.io/upload/) with your name under them.

Ideas waiting for someone: sports scores, a dictionary, bus times, a shared whiteboard, a quiz
game for class reviews.

## What is in this repo

| Folder | What it is |
|---|---|
| `v6/calculator/` | The apps, the shared app kit, the launcher and Store, and Chat-Nspire (AI chat) |
| `v6/calculator/out/` | Ready to load files, one per app plus an all in one |
| `v6/calculator/website/` | The approved apps on the upload page, and the script that builds them |
| `v6/test/` | The simulator and tests |
| `v6/docs/` | How to write an app |
| `v1/` to `v3/` | Earlier hand built generations, kept as history and build guides |

The nternet-Link hardware design is not published. The nternet-Link firmware will be published after the
device launches.

## Questions

**Who makes nternet-Link, and is it affiliated with TI or an AI company?**
*An independent, open source project.* I go by OtterCAD, and nternet-Link is something I have been developing over years. I came up with the concept, designed the circuit board and the housing, and I assemble every one myself. The apps are free and their code is public, so anyone can read it, change it or build their own.

*Not affiliated with anyone.* nternet-Link and Chat-Nspire are not made by, sponsored by or endorsed by Texas Instruments, or by any AI company, including OpenAI, Anthropic, Google and Groq. Chat-Nspire only connects to the AI service you choose, using your own key. All product names belong to their owners.

*Never for academic dishonesty.* This should never be used to cheat. Do not use it on a test, a quiz or any work where your teacher, school or exam does not allow it. Take the module off before an exam. It is made for learning, building things and having fun with a calculator you already own. AI also gets things wrong, so check what it tells you.

*Questions, or need help?* If there is anything at all you want to ask, please [reach out to me on Discord](https://discord.gg/bBMqzaBu6B). Thanks!

**Can a TI-Nspire CX connect to the internet?**
Not on its own. The TI-Nspire CX and CX II have no built in internet access, and TI's own wireless adapter links calculators to a teacher's classroom system, not to the web. nternet-Link is a small module that plugs into the top of the calculator and puts it on ordinary Wi-Fi.

**Can you use ChatGPT on a TI-Nspire?**
Yes, with nternet-Link. Its Chat-Nspire app talks to ChatGPT, Claude, Gemini, Groq or OpenRouter from the calculator screen. You use your own key from the AI service you pick, and some of them have a free tier.

**Which calculators does nternet-Link work with?**
It is made for the color TI-Nspire CX family: CX, CX CAS, CX II and CX II CAS. The apps need calculator software 4.5 or newer. It does not fit the TI-84 or the older black and white TI-Nspire.

**Do I need to jailbreak the calculator?**
No. nternet-Link apps are written in Lua, a language the calculator already runs. There is no Ndless and nothing to unlock.

**Does nternet-Link need a battery or charging?**
No. It runs from the calculator's own power.

**Can I use nternet-Link on a test?**
No. nternet-Link is not designed or intended for exams. Take it off and follow your school's and the exam's rules.

**When can I buy nternet-Link, and what does it cost?**
It is coming soon, and the price has not been announced. Join the Discord to hear when the first batch is ready. The apps are free and open source today.

**Why is it spelled nternet-Link?**
The missing i is on purpose. The Nspire is a play on "inspire" without its first letter, and community projects follow suit. Say it like "internet link".

**How do I put files or apps on a TI-Nspire for free?**
Use our free upload page in Chrome or Edge. Plug the calculator in over USB, click Connect calculator, then send an app or your own .tns documents. There is nothing to install and no account, and your files never leave your computer. [Open the upload page](https://ottercadgh.github.io/upload/).

**Is nternet-Link the same as N-Link or TI-Nspire Computer Link?**
No. N-Link and TI's Computer Link are computer programs for moving files to a calculator over USB. nternet-Link is hardware that gives the calculator Wi-Fi.

More: [Wi-Fi on a TI-Nspire CX](https://ottercadgh.github.io/ti-nspire-wifi/) · [ChatGPT on a TI-Nspire CX](https://ottercadgh.github.io/ti-nspire-chatgpt/)

## Contributing

- **Apps:** pull requests welcome. Keep each app in one file built on `kit.lua`.
- **Bugs and ideas:** open an issue or bring it to the Discord.
- **Need a new building block?** Open an issue describing the general feature ("open a WebSocket"), not one app's need.

---

## Earlier generations

| Folder | Summary |
|---|---|
| [`v1/`](v1/) | The original soldered in mod, with the CP2102 hand build guide |
| [`v2/`](v2/) | The first external plug in adapter |
| [`v3/`](v3/) | Camera version with a computer side helper |

## License

Everything in `v6/`, including every Lua app, is open source under the [MIT License](LICENSE):
use it, change it, share it, even sell it, as long as you keep the notice. Apps you send in are
shared under the same license.

`v3/` was written by another contributor and is not covered by this license yet.

## Support the project

[![Support on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/nspired_hackers)
