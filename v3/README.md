> **nternet-Link · Version 3** — [← All versions](../README.md) · [V1](../v1/) · [V2](../v2/) · [V6](../v6/)
>
> First ESP32-S3 + camera platform. Superseded by later generations. Code here includes the calculator app, ESP32 firmware, and a host `server/` proxy.

---

# nternet-Link V3

### Development Preview

nternet-Link V3 is the current generation of the project and remains under active development.

This version moves beyond a simple wireless adapter and turns the TI-Nspire calculator into a modular embedded terminal capable of interacting with external hardware and modern network services.

The system now uses the **Seeed Studio XIAO ESP32S3** platform and supports expansion peripherals instead of a fixed configuration.

---

## Development Update

The V3 demo programs have now been uploaded in the `/v3` folder of this repository.

These demos show working communication between the calculator Lua interface and the ESP32S3 hardware.
A full demonstration video showing the hardware, installation process, and real usage is currently being recorded and will be added to the repository soon.

---

## What It Enables

Working demonstrators currently include:

• calculator text interface to network services
• API communication through the ESP32S3
• image capture experiments
• long range wireless messaging experiments

The calculator provides the display and input while the ESP32S3 handles communication, processing, and peripherals.

---

## Expansion Direction

The platform is being designed to support attachable modules such as:

• camera input hardware
• LoRa radio communication
• Meshtastic style messaging networks

This allows calculator to calculator communication and off grid messaging without WiFi infrastructure, as well as interaction with remote services.

---

## Project Status

The hardware platform is operational and multiple prototypes are working.

I am currently collaborating with another developer who is focusing on the software architecture and communication protocol while I continue hardware integration and Lua interface development.

Current goals before full release:

• stabilize the firmware
• simplify installation
• improve reliability
• document operation clearly

Once the system is polished and reproducible, full documentation and source release will be published here along with a complete build and demonstration video.

---

## Purpose

This project explores extending legacy educational hardware using modern embedded systems and networking.

The calculator acts as a portable human interface while the external device provides connectivity and processing.

---

## Academic Use

This project is provided for learning and experimentation only and is not intended for use in examinations or to bypass institutional policies. Users are responsible for following the rules of their school or testing environment.

---

## Disclaimer

This project is not affiliated with or endorsed by Texas Instruments.
