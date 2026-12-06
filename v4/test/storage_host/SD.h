// In-memory subset used by storage.cpp. Like FatFs, rename cannot replace.
#pragma once
#include <Arduino.h>
#include <SPI.h>
#include <limits>
#include <map>
#include <stdexcept>
#include <vector>

#define FILE_WRITE "w"
#define FILE_READ "r"
#define FILE_APPEND "a"

struct CardEntry {
  bool dir = false;
  std::string data;
};

struct Card {
  std::map<std::string, CardEntry> entries;
  bool mounted = true;
  size_t writeLimit = std::numeric_limits<size_t>::max();
  int interruptAfterWrite = 0;
  int interruptAfterRename = 0;
  bool failPublish = false;
  bool begin(int = -1, MockSpi& = SPI) { return mounted; }
  bool exists(const char* p) const { return entries.count(p); }
  bool mkdir(const char* p) {
    if (exists(p)) return entries[p].dir;
    entries[p].dir = true;
    return true;
  }
  bool rmdir(const char* p) {
    if (!exists(p) || !entries[p].dir) return false;
    auto child = entries.upper_bound(p);
    if (child != entries.end() && child->first.rfind(std::string(p) + "/", 0) == 0)
      return false;
    return entries.erase(p) > 0;
  }
  bool remove(const char* p) {
    auto e = entries.find(p);
    if (e == entries.end() || e->second.dir) return false;
    entries.erase(e);
    return true;
  }
  bool rename(const char* from, const char* to) {
    if (failPublish && std::string(from) == "/.nlink/staged") return false;
    if (!exists(from) || exists(to)) return false;
    entries[to] = entries[from];
    entries.erase(from);
    if (interruptAfterRename > 0 && --interruptAfterRename == 0)
      throw std::runtime_error("power loss");
    return true;
  }
  class File open(const char* path, const char* mode = FILE_READ);
  uint64_t totalBytes() const { return 4096; }
  uint64_t usedBytes() const { return 0; }
};
inline Card SD;

class File {
 public:
  File() = default;
  explicit File(const std::string& path) : path_(path) {
    if (!isDirectory()) return;
    std::string prefix = path + "/";
    for (auto& entry : SD.entries) {
      if (entry.first.compare(0, prefix.size(), prefix) == 0 &&
          entry.first.find('/', prefix.size()) == std::string::npos)
        children_.push_back(entry.first);
    }
  }
  explicit operator bool() const { return !path_.empty(); }
  bool isDirectory() const { return SD.entries.at(path_).dir; }
  const char* name() const { return path_.c_str() + path_.rfind('/') + 1; }
  File openNextFile() {
    return pos_ < children_.size() ? File(children_[pos_++]) : File();
  }
  size_t size() const { return SD.entries.at(path_).data.size(); }
  size_t write(const uint8_t* p, size_t len) {
    size_t count = std::min(len, SD.writeLimit);
    SD.entries.at(path_).data.append(reinterpret_cast<const char*>(p), count);
    if (SD.interruptAfterWrite > 0 && --SD.interruptAfterWrite == 0)
      throw std::runtime_error("power loss");
    return count;
  }
  size_t print(const String& s) {
    return write(reinterpret_cast<const uint8_t*>(s.c_str()), s.length());
  }
  int available() const { return pos_ < size(); }
  int read() { return available() ? (uint8_t)SD.entries.at(path_).data[pos_++] : -1; }
  void close() { path_.clear(); }

 private:
  std::string path_;
  std::vector<std::string> children_;
  size_t pos_ = 0;
};

inline File Card::open(const char* path, const char* mode) {
  if (!mounted) return {};
  if (std::string(mode) == FILE_READ && !exists(path)) return {};
  if (std::string(mode) == FILE_WRITE) entries[path].data.clear();
  if (std::string(mode) == FILE_APPEND) entries.try_emplace(path);
  return File(path);
}
