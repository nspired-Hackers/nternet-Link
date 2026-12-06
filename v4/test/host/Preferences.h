// Host double for the NVS operations used by Provisioning.
#pragma once
#include <Arduino.h>
#include <map>

class Preferences {
 public:
  static bool failWrites;
  static std::map<std::string, std::string> entries;

  void begin(const char*, bool) {}
  void clear() { entries.clear(); }

  size_t putString(const char* key, const String& value) {
    if (failWrites) return 0;
    entries[key] = value.c_str();
    return value.length();  // ESP32 returns zero even for a successful empty value.
  }
  String getString(const char* key, const String& fallback) {
    auto it = entries.find(key);
    return it == entries.end() ? fallback : String(it->second);
  }
  size_t getString(const char* key, char* out, size_t cap) {
    auto it = entries.find(key);
    if (it == entries.end() || it->second.size() + 1 > cap) return 0;
    std::memcpy(out, it->second.c_str(), it->second.size() + 1);
    return it->second.size() + 1;
  }
};
