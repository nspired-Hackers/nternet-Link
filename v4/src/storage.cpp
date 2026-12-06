#include "storage.h"
#include "nlink_config.h"

#if NLINK_HAS_SD

#include <SD.h>
#include <SPI.h>
#include <time.h>

namespace nlink {

static const char* DIR_PHOTOS = "/PHOTOS";
static const char* DIR_CHAT = "/CHAT";
static const char* DIR_FILES = "/FILES";
// Keep incomplete writes off the user-visible destination. Only one SD command
// runs at a time. Each backup lives at old/<destination name>/previous.nlink.
static const char* DIR_WORK = "/.nlink";
static const char* DIR_BACKUP = "/.nlink/old";
static const char* STAGED = "/.nlink/staged";
static const char* PREVIOUS = "/previous.nlink";

static bool stageWrite(const uint8_t* bytes, size_t len) {
  if (!SD.exists(DIR_WORK) && !SD.mkdir(DIR_WORK)) return false;
  File f = SD.open(STAGED, FILE_WRITE);
  if (!f) return false;
  size_t written = f.write(bytes, len);
  f.close();
  // Buffered writes may only run out of space on close.
  File check = SD.open(STAGED, FILE_READ);
  bool complete = written == len && check && check.size() == len;
  check.close();
  if (!complete) SD.remove(STAGED);
  return complete;
}

// FatFs rename requires a vacant destination. A backup survives a restart
// between the two renames and is discarded only once the replacement exists.
static bool recoverFile(const String& dest, const String& backup) {
  if (!SD.exists(backup.c_str())) return true;
  if (SD.exists(dest.c_str())) return SD.remove(backup.c_str());
  return SD.rename(backup.c_str(), dest.c_str());
}

static void recoverFiles() {
  if (!SD.exists(DIR_WORK)) return;
  if (SD.exists(STAGED)) SD.remove(STAGED);
  if (!SD.exists(DIR_BACKUP)) return;
  File dir = SD.open(DIR_BACKUP);
  for (File f = dir.openNextFile(); f; f = dir.openNextFile()) {
    String name = f.name();
    bool directory = f.isDirectory();
    f.close();
    // Only touch our fixed backup file inside the child. Keep the directory
    // entry itself stable while FatFs iterates the parent.
    if (directory)
      recoverFile(String(DIR_FILES) + "/" + name, String(DIR_BACKUP) + "/" + name + PREVIOUS);
  }
}

// Date prefix like "2026-08-11" if NTP time is available, else "".
static String datePrefix() {
  time_t now = time(nullptr);
  if (now < 1600000000) return "";  // clock not set
  struct tm t;
  localtime_r(&now, &t);
  char buf[16];
  strftime(buf, sizeof(buf), "%Y-%m-%d", &t);
  return String(buf);
}

bool Storage::begin() {
#ifdef NLINK_SD_CS
  SPI.begin(NLINK_SD_SCK, NLINK_SD_MISO, NLINK_SD_MOSI, NLINK_SD_CS);
  ok_ = SD.begin(NLINK_SD_CS, SPI);
#else
  ok_ = SD.begin();
#endif
  if (!ok_) return false;
  SD.mkdir(DIR_PHOTOS);
  SD.mkdir(DIR_CHAT);
  SD.mkdir(DIR_FILES);
  recoverFiles();
  newChatSession();
  return true;
}

int Storage::nextIndex(const char* dir, const char* prefix, const char* ext) {
  int maxIdx = 0;
  File d = SD.open(dir);
  if (!d) return 1;
  for (File f = d.openNextFile(); f; f = d.openNextFile()) {
    String name = f.name();
    int p = name.indexOf(prefix);
    if (p >= 0) {
      int idx = name.substring(p + strlen(prefix)).toInt();
      if (idx > maxIdx) maxIdx = idx;
    }
    f.close();
  }
  d.close();
  return maxIdx + 1;
}

String Storage::savePhoto(const uint8_t* jpeg, size_t len) {
  if (!ok_ || !jpeg || !len) return "";
  int idx = nextIndex(DIR_PHOTOS, "IMG_", ".JPG");
  char name[40];
  snprintf(name, sizeof(name), "%s/IMG_%04d.JPG", DIR_PHOTOS, idx);
  if (!stageWrite(jpeg, len)) return "";
  if (!SD.rename(STAGED, name)) { SD.remove(STAGED); return ""; }
  return String(name);
}

void Storage::newChatSession() {
  if (!ok_) return;
  int idx = nextIndex(DIR_CHAT, "CHAT_", ".TXT");
  String date = datePrefix();
  char name[48];
  if (date.length())
    snprintf(name, sizeof(name), "%s/%s_CHAT_%03d.TXT", DIR_CHAT, date.c_str(), idx);
  else
    snprintf(name, sizeof(name), "%s/CHAT_%03d.TXT", DIR_CHAT, idx);
  chatFile_ = name;
}

void Storage::logChat(const String& role, const String& text) {
  if (!ok_ || chatFile_ == "") return;
  File f = SD.open(chatFile_.c_str(), FILE_APPEND);
  if (!f) return;
  f.print("[" + role + "]\n");
  f.print(text);
  f.print("\n\n");
  f.close();
}

String Storage::sanitize(const String& name) {
  String out;
  for (size_t i = 0; i < name.length(); i++) {
    char c = name[i];
    if (isalnum(c) || c == '.' || c == '_' || c == '-') out += c;
  }
  if (out == "" || out[0] == '.') out = "FILE_" + out;
  return out;
}

bool Storage::saveFile(const String& name, const String& contents) {
  if (!ok_) return false;
  String file = sanitize(name);
  String path = String(DIR_FILES) + "/" + file;
  String transaction = String(DIR_BACKUP) + "/" + file;
  String backup = transaction + PREVIOUS;
  if (!recoverFile(path, backup)) return false;
  if (!stageWrite((const uint8_t*)contents.c_str(), contents.length())) return false;
  bool replacing = SD.exists(path.c_str());
  if (replacing) {
    File old = SD.open(path.c_str(), FILE_READ);
    bool regular = old && !old.isDirectory();
    old.close();
    if (!regular || (!SD.exists(DIR_BACKUP) && !SD.mkdir(DIR_BACKUP)) ||
        (!SD.exists(transaction.c_str()) && !SD.mkdir(transaction.c_str())) ||
        !SD.rename(path.c_str(), backup.c_str())) {
      SD.remove(STAGED);
      return false;
    }
  }
  if (!SD.rename(STAGED, path.c_str())) {
    if (replacing && SD.rename(backup.c_str(), path.c_str()))
      SD.rmdir(transaction.c_str());
    SD.remove(STAGED);
    return false;
  }
  if (replacing && SD.remove(backup.c_str())) SD.rmdir(transaction.c_str());
  return true;
}

Storage::ReadResult Storage::readFile(const String& name, String& out) {
  out = "";
  if (!ok_) return ReadResult::Failed;
  String path = String(DIR_FILES) + "/" + sanitize(name);
  if (!SD.exists(path.c_str())) return ReadResult::Missing;
  File f = SD.open(path.c_str(), FILE_READ);
  if (!f || f.isDirectory()) return ReadResult::Failed;
  const size_t len = f.size();
  if (len && !out.reserve(len)) return ReadResult::Failed;
  for (size_t i = 0; i < len; ++i) {
    int byte = f.read();
    if (byte < 0) return ReadResult::Failed;
    out += (char)byte;
  }
  return out.length() == len ? ReadResult::Ok : ReadResult::Failed;
}

String Storage::listDir(const String& dir) {
  if (!ok_) return "";
  String path = dir;
  if (!path.startsWith("/")) path = "/" + path;
  File d = SD.open(path.c_str());
  if (!d || !d.isDirectory()) return "";
  String out;
  for (File f = d.openNextFile(); f; f = d.openNextFile()) {
    out += String(f.name()) + "\t" + String((unsigned long)f.size()) + "\n";
    f.close();
  }
  d.close();
  return out;
}

uint64_t Storage::freeBytes() const {
  if (!ok_) return 0;
  return SD.totalBytes() - SD.usedBytes();
}

}  // namespace nlink

#else  // !NLINK_HAS_SD — lite build: SD compiled out entirely

namespace nlink {
bool Storage::begin() { ok_ = false; return false; }
String Storage::savePhoto(const uint8_t*, size_t) { return ""; }
void Storage::newChatSession() {}
void Storage::logChat(const String&, const String&) {}
bool Storage::saveFile(const String&, const String&) { return false; }
Storage::ReadResult Storage::readFile(const String&, String&) { return ReadResult::Failed; }
String Storage::listDir(const String&) { return ""; }
uint64_t Storage::freeBytes() const { return 0; }
int Storage::nextIndex(const char*, const char*, const char*) { return 0; }
String Storage::sanitize(const String&) { return ""; }
}  // namespace nlink

#endif
