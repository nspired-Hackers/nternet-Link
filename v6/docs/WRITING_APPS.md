# Writing an nternet-Link app

An nternet-Link app is one Lua file for the TI Nspire CX. It uses `kit.lua` for the screen,
menus, saving and Wi-Fi setup, and asks nternet-Link to do the networking.

The quickest start is `../calculator/app_weather.lua`: copy it, rename it, and change it.

## The pattern

```lua
local App = { id = "myapp", name = "My App", theme = T, pages = { Main } }
function App.open() end              -- each time the app opens
function App.onWifi(up) end          -- Wi-Fi came up or dropped
Kit.register(App)                    -- the Wi-Fi page is added for you
```

A page has `paint(gc)` to draw and handlers such as `enter()`, `charIn(ch)` and `arrowKey(k)`.

## Asking nternet-Link for something

`Kit.send(command, callback)` sends a command and calls back with
`(kind, data)`, where `kind` is `"result"`, `"status"` or `"error"`.
Check a capability first with `Kit.has("http")`.

| Capability | Command | Kit helper | Use it for |
|---|---|---|---|
| `fetch` | `JGET <url><tab><paths>` | | Pick values out of a JSON API |
| `fetch` | `FETCH <url>` | | Read a web page as text |
| `pic` | `PIC <url><tab><w><tab><h>` | | A JPEG from the web, shrunk to 15 colors for the screen. `app_scroll.lua` shows how to paint it |
| `http` | `HTTP <METHOD><tab><url><tab><paths><tab><Header: value>...` | `Kit.http{}` | Any web request with headers and a body |
| `bus` | `BUS JOIN <channel>`, `BUS SEND <channel><tab><text>` | | Live messages between calculators |
| `sock` | `SOCK OPEN <tcp,tls,udp><tab><host><tab><port>` | | Raw connections, up to four |
| `term` | `TERM OPEN tcp<tab><host><tab><port>`, `TERM W <text>` | | Remote terminals |
| `hid` | `HID ON`, `HID T <text>`, `HID M <dx> <dy> <wheel>` | | Bluetooth keyboard and mouse |
| `kv` | `KV SET <key> <value>`, `KV GET <key>` | `Kit.kvSet`, `Kit.kvGet` | Settings kept on the device |
| `time` | `TIME` | `Kit.time`, `Kit.clock` | The real time |
| `hash` | `HASH SHA256 <text>`, `HASH HMAC <key><tab><text>` | | Signing API requests |
| `store` | `APPS LIST`, `APPS INSTALL <name>` | | Installing and removing apps |

JSON paths look like `current.temp`, `list.0.name` or `rows.*.1` (every row, column 1).

Events nternet-Link sends without being asked (new chat messages, socket data) arrive as status
lines starting with `EVT`.

## Testing without a calculator

`python3 ../test/run_tests.py` runs every app in a simulator against a pretend nternet-Link and
saves screenshots to `test/shots/`. Add a few checks for your app the same way.

## Getting it into the Store

Add your app to `build_apps.py` (name, version, the capabilities it needs, one line about
it), run `python3 build_apps.py`, and open a pull request.

## Getting it on the website

The [upload page](https://ottercadgh.github.io/upload/) sends approved apps to a calculator with one click. To propose yours, add a
line to `../calculator/website/approved_apps.json` in the same pull request: title, script, one short
sentence, whether it works without the module, and your name with a link. Your name is shown under the
app. We read the code and try it before it goes on the page.

## Needs something nternet-Link can't do yet?

Open an issue describing the general building block you need ("open a WebSocket", not
"get my school's lunch menu"). New services are added to the nternet-Link firmware, which will
be published after the device launches.
