// Host test, from v4:
// g++ -std=c++17 -Itest/host -Isrc test/test_provisioning.cpp src/provisioning.cpp -o /tmp/nlink-nvs
#include "provisioning.h"
#include <cassert>
#include <iostream>

bool Preferences::failWrites = false;
std::map<std::string, std::string> Preferences::entries;

int main() {
  nlink::Provisioning config;
  config.begin();
  assert(config.set("llm.key", "synthetic-old-key"));
  assert(config.set("wifi.ssid", "Lab"));
  assert(config.set("wifi.pass", "synthetic-pass"));
  Preferences::failWrites = true;
  assert(!config.set("llm.key", "synthetic-new-key"));
  assert(config.config().llmKey == "synthetic-old-key");
  assert(!config.set("wifi.pass", ""));
  assert(config.config().wifiPass == "synthetic-pass");

  Preferences::failWrites = false;
  assert(config.set("wifi.pass", ""));  // an open network
  assert(!config.set("invalid", ""));
  nlink::Provisioning afterBoot;
  afterBoot.begin();
  assert(afterBoot.config().llmKey == "synthetic-old-key");
  assert(afterBoot.config().wifiSsid == "Lab");
  assert(afterBoot.config().wifiPass == "");
  std::cout << "Provisioning write failure, empty password and reboot checks passed.\n";
}
