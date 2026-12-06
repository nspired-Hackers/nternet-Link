// Build from v4: g++ -std=c++17 -DNLINK_BOARD_XIAO_S3 -Itest/storage_host -Itest/host -Iinclude test/test_storage.cpp src/storage.cpp -o /tmp/test_storage
#include <SD.h>
#include "../src/storage.h"
#include <iostream>

using nlink::Storage;
static int failures = 0;
static void check(bool condition, const char* message) {
  std::cout << (condition ? "ok: " : "FAIL: ") << message << '\n';
  if (!condition) ++failures;
}

int main() {
  Storage s;
  SD.mounted = false;
  check(!s.begin() && !s.saveFile("note", "old"), "absent card rejects writes");
  SD.mounted = true;
  check(s.begin() && s.saveFile("note", "old"), "mount and save a file");

  check(SPI.sck == 7 && SPI.miso == 8 && SPI.mosi == 9 && SPI.cs == 21,
        "SD mounts on the camera board's routed SPI pins");
  SD.writeLimit = 2;
  check(!s.saveFile("note", "replacement"), "full card rejects a short overwrite");
  check(SD.entries.at("/FILES/note").data == "old", "short overwrite preserves original");

  const uint8_t jpeg[] = {0xff, 0xd8, 0xff, 0xd9};
  SD.interruptAfterWrite = 1;
  try { s.savePhoto(jpeg, sizeof jpeg); } catch (const std::runtime_error&) {}
  s.begin();
  check(!SD.exists("/PHOTOS/IMG_0001.JPG"), "interrupted photo never gets a JPEG filename");
  check(s.savePhoto(jpeg, sizeof jpeg) == "", "short photo write fails");
  SD.writeLimit = 20;
  const uint8_t nextJpeg[] = {0xff, 0xd8, 0x01, 0xff, 0xd9};
  check(s.savePhoto(jpeg, sizeof jpeg) == "/PHOTOS/IMG_0001.JPG" &&
        s.savePhoto(nextJpeg, sizeof nextJpeg) == "/PHOTOS/IMG_0002.JPG" &&
        SD.entries.at("/PHOTOS/IMG_0001.JPG").data == std::string((const char*)jpeg, sizeof jpeg) &&
        SD.entries.at("/PHOTOS/IMG_0002.JPG").data == std::string((const char*)nextJpeg, sizeof nextJpeg),
        "repeated captures produce distinct complete photos");

  // Restore the fixture before each metadata failure.
  for (int stop : {1, 2}) {
    s.saveFile("note", "old");
    SD.interruptAfterRename = stop;
    try { s.saveFile("note", "new"); } catch (const std::runtime_error&) {}
    s.begin();
    check(SD.exists("/FILES/note") && SD.entries.at("/FILES/note").data == (stop == 1 ? "old" : "new"),
          stop == 1 ? "restart restores old file before publication" : "restart keeps completed replacement");
  }
  SD.entries["/.nlink/old/notes.txt"].data = "keep this";
  SD.mkdir("/.nlink/old/other");
  SD.entries["/.nlink/old/other/readme"].data = "and this";
  s.begin();
  check(SD.exists("/.nlink/old/notes.txt") && SD.exists("/.nlink/old/other/readme") &&
        !SD.exists("/FILES/notes.txt") && !SD.exists("/FILES/other"),
        "restart leaves unrelated card files in place");
  SD.failPublish = true;
  check(!s.saveFile("note", "another") && SD.entries.at("/FILES/note").data == "new",
        "failed rename restores readable prior contents");
  SD.failPublish = false;
  check(s.saveFile("empty", ""), "empty PUT succeeds");
  String contents;
  check(s.readFile("empty", contents) == Storage::ReadResult::Ok && contents == "",
        "successful empty GET");
  check(s.readFile("absent", contents) == Storage::ReadResult::Missing, "missing GET");
  return failures != 0;
}
