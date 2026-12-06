#include "provisioning.h"

namespace nlink {

static const char* NS = "nlink";

void Provisioning::begin() {
  prefs_.begin(NS, false);
  load();
}

void Provisioning::load() {
  cfg_.wifiSsid = prefs_.getString("wifi.ssid", "");
  cfg_.wifiPass = prefs_.getString("wifi.pass", "");
  cfg_.llmKey   = prefs_.getString("llm.key", "");
  cfg_.llmBase  = prefs_.getString("llm.base", "https://api.groq.com/openai/v1");
  cfg_.llmModel = prefs_.getString("llm.model", "llama-3.3-70b-versatile");
  cfg_.llmVModel = prefs_.getString("llm.vmodel",
                                    "meta-llama/llama-4-maverick-17b-128e-instruct");
  cfg_.llmSys   = prefs_.getString("llm.sys", "");
}

bool Provisioning::store(const char* key, const String& value) {
  size_t written = prefs_.putString(key, value);
  if (value.length()) return written == value.length();

  // Preferences returns zero for both failure and a successful empty string.
  // The buffer overload of getString includes the terminating NUL in its count.
  char empty[1];
  return prefs_.getString(key, empty, sizeof(empty)) == 1 && empty[0] == '\0';
}

bool Provisioning::set(const String& key, const String& value, String* error) {
  String* field;
  if      (key == "wifi.ssid")  field = &cfg_.wifiSsid;
  else if (key == "wifi.pass")  field = &cfg_.wifiPass;
  else if (key == "llm.key")    field = &cfg_.llmKey;
  else if (key == "llm.base")   field = &cfg_.llmBase;
  else if (key == "llm.model")  field = &cfg_.llmModel;
  else if (key == "llm.vmodel") field = &cfg_.llmVModel;
  else if (key == "llm.sys")    field = &cfg_.llmSys;
  else {
    if (error) *error = "UNKNOWN_KEY " + key;
    return false;
  }
  if (!store(key.c_str(), value)) {
    if (error) *error = "CFG_WRITE_FAILED " + key;
    return false;
  }
  *field = value;
  return true;
}

static String mask(const String& v) {
  if (v.length() == 0) return "(unset)";
  if (v.length() <= 6) return "******";
  return v.substring(0, 3) + "..." + v.substring(v.length() - 4);
}

String Provisioning::get(const String& key, bool masked) {
  if (key == "wifi.ssid")  return cfg_.wifiSsid;
  if (key == "wifi.pass")  return masked ? mask(cfg_.wifiPass) : cfg_.wifiPass;
  if (key == "llm.key")    return masked ? mask(cfg_.llmKey) : cfg_.llmKey;
  if (key == "llm.base")   return cfg_.llmBase;
  if (key == "llm.model")  return cfg_.llmModel;
  if (key == "llm.vmodel") return cfg_.llmVModel;
  if (key == "llm.sys")    return cfg_.llmSys;
  return "(unknown key)";
}

void Provisioning::clearAll() {
  prefs_.clear();
  load();
}

}  // namespace nlink
