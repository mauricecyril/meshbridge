// A fake NimBLE-Arduino with just the calls radios.cpp and control.cpp make.
// The test plays the radios and the phone (see test_ble_links.cpp).
#pragma once
#include "Arduino.h"
#include <stdint.h>
#include <functional>
#include <string>
#include <vector>

#define BLE_HS_CONN_HANDLE_NONE 0xffff
#define BLE_ADDR_PUBLIC 0
#define BLE_ADDR_RANDOM 1
#define BLE_HS_IO_DISPLAY_ONLY 0
#define BLE_HS_IO_KEYBOARD_ONLY 2
#define BLE_SM_IOACT_INPUT 1
#define CONFIG_BT_NIMBLE_MAX_BONDS 3
namespace NIMBLE_PROPERTY { enum { READ = 1, WRITE = 2, NOTIFY = 4, READ_ENC = 8, READ_AUTHEN = 16, WRITE_ENC = 32, WRITE_AUTHEN = 64 }; }

struct ble_sm_io { uint8_t action; uint32_t passkey; };
inline int g_injectedPin = -1;  // the last PIN given to the radio
inline int ble_sm_inject_io(uint16_t, ble_sm_io *io) { g_injectedPin = (int)io->passkey; return 0; }

struct NimBLEAddress {
  std::string a;
  uint8_t t = 0;
  NimBLEAddress() = default;
  NimBLEAddress(const std::string &s, uint8_t type) : a(s), t(type) {}
  std::string toString() const { return a; }
  uint8_t getType() const { return t; }
  bool operator==(const NimBLEAddress &o) const { return a == o.a && t == o.t; }
};
struct NimBLEUUID { std::string u; NimBLEUUID(const char *s) : u(s) {} };
struct NimBLEAttValue {
  std::vector<uint8_t> v;
  size_t size() const { return v.size(); }
  const uint8_t *data() const { return v.data(); }
};
struct NimBLEConnInfo {
  uint16_t handle = 1;
  bool enc = false, auth = false, bonded = false;
  NimBLEAddress addr;
  uint16_t getConnHandle() const { return handle; }
  bool isEncrypted() const { return enc; }
  bool isAuthenticated() const { return auth; }
  bool isBonded() const { return bonded; }
  NimBLEAddress getIdAddress() const { return addr; }
};

struct NimBLEAdvertisedDevice {
  NimBLEAddress addr;
  std::string name;
  NimBLEAddress getAddress() const { return addr; }
  int getRSSI() const { return -50; }
  bool haveName() const { return !name.empty(); }
  std::string getName() const { return name; }
  bool isAdvertisingService(const NimBLEUUID &) const { return false; }
};
struct NimBLEScanResults {};
struct NimBLEScanCallbacks {
  virtual ~NimBLEScanCallbacks() = default;
  virtual void onResult(const NimBLEAdvertisedDevice *) {}
  virtual void onScanEnd(const NimBLEScanResults &, int) {}
};
struct NimBLEScan {
  bool on = false;
  NimBLEScanCallbacks *cb = nullptr;
  bool isScanning() { return on; }
  bool start(uint32_t, bool, bool) { on = true; return true; }
  bool stop() { on = false; return true; }
  void setScanCallbacks(NimBLEScanCallbacks *c, bool) { cb = c; }
  void setActiveScan(bool) {}
  void setMaxResults(uint8_t) {}
  void setInterval(uint16_t) {}
  void setWindow(uint16_t) {}
};

struct NimBLERemoteCharacteristic {
  using Notify = std::function<void(NimBLERemoteCharacteristic *, uint8_t *, size_t, bool)>;
  bool subscribe(bool, Notify) { return true; }
  bool writeValue(const uint8_t *, size_t, bool) { return true; }
  NimBLEAttValue readValue() { return {}; }
};
struct NimBLERemoteService {
  NimBLERemoteCharacteristic c;
  NimBLERemoteCharacteristic *getCharacteristic(const char *) { return &c; }
};
class NimBLEClient;
struct NimBLEClientCallbacks {
  virtual ~NimBLEClientCallbacks() = default;
  virtual void onConnect(NimBLEClient *) {}
  virtual void onConnectFail(NimBLEClient *, int) {}
  virtual void onDisconnect(NimBLEClient *, int) {}
  virtual void onPassKeyEntry(NimBLEConnInfo &) {}
  virtual void onAuthenticationComplete(NimBLEConnInfo &) {}
  virtual void onConfirmPasskey(NimBLEConnInfo &, uint32_t) {}
};
class NimBLEClient {
 public:
  enum { DISCONNECTED, CONNECTING, CONNECTED } st = DISCONNECTED;
  NimBLEClientCallbacks *cb = nullptr;
  NimBLERemoteService svc;
  void setClientCallbacks(NimBLEClientCallbacks *c, bool) { cb = c; }
  void setConnectTimeout(uint32_t) {}
  void setConnectionParams(uint16_t, uint16_t, uint16_t, uint16_t, uint16_t = 16, uint16_t = 16) {}
  bool isConnected() const { return st == CONNECTED; }
  bool connect(const NimBLEAddress &, bool, bool, bool) {
    if (st != DISCONNECTED) return false;  // like the real one
    st = CONNECTING;
    return true;
  }
  bool cancelConnect() {
    if (st == CONNECTING) { st = DISCONNECTED; cb->onConnectFail(this, 0); }
    return true;
  }
  bool disconnect() {
    if (st == CONNECTED) { st = DISCONNECTED; cb->onDisconnect(this, 0); }
    return true;
  }
  bool secureConnection(bool) { return true; }
  NimBLERemoteService *getService(const char *) { return &svc; }
};

struct NimBLEAdvertising {
  bool on = false;
  int starts = 0;
  void addServiceUUID(const char *) {}
  void enableScanResponse(bool) {}
  void setName(const char *) {}
  bool start() { on = true; starts++; return true; }
  bool isAdvertising() { return on; }
};
struct NimBLECharacteristic;
struct NimBLECharacteristicCallbacks {
  virtual ~NimBLECharacteristicCallbacks() = default;
  virtual void onWrite(NimBLECharacteristic *, NimBLEConnInfo &) {}
};
struct NimBLECharacteristic {
  void setCallbacks(NimBLECharacteristicCallbacks *) {}
  void setValue(const char *) {}
  NimBLEAttValue getValue() { return {}; }
  // `room`: notifications the stack still takes; one leaves every `msEach`.
  static inline int room = 1000, sent = 0;
  static inline uint32_t msEach = 0, lastFreed = 0;
  bool notify(const uint8_t *, size_t, uint16_t) {
    if (msEach && millis() - lastFreed >= msEach) { room++; lastFreed = millis(); }
    if (room <= 0) return false;
    room--; sent++;
    return true;
  }
};
struct NimBLEService {
  NimBLECharacteristic c;
  NimBLECharacteristic *createCharacteristic(const char *, uint32_t, uint16_t) { return &c; }
};
class NimBLEServer;
struct NimBLEServerCallbacks {
  virtual ~NimBLEServerCallbacks() = default;
  virtual void onConnect(NimBLEServer *, NimBLEConnInfo &) {}
  virtual void onDisconnect(NimBLEServer *, NimBLEConnInfo &, int) {}
  virtual uint32_t onPassKeyDisplay() { return 0; }
  virtual void onPassKeyEntry(NimBLEConnInfo &) {}
  virtual void onConfirmPassKey(NimBLEConnInfo &, uint32_t) {}
  virtual void onAuthenticationComplete(NimBLEConnInfo &) {}
};
class NimBLEServer {
 public:
  NimBLEServerCallbacks *cb = nullptr;
  NimBLEService svc;
  std::vector<uint16_t> peers;
  void setCallbacks(NimBLEServerCallbacks *c, bool) { cb = c; }
  void advertiseOnDisconnect(bool) {}
  NimBLEService *createService(const char *) { return &svc; }
  bool start() { return true; }
  std::vector<uint16_t> getPeerDevices() { return peers; }
  bool disconnect(uint16_t) { return true; }
};

struct NimBLEDevice {
  static inline NimBLEScan scan;
  static inline NimBLEAdvertising adv;
  static inline NimBLEServer server;
  static inline std::vector<NimBLEClient *> clients;
  static inline std::vector<NimBLEAddress> bonds;
  static inline int ioCap = BLE_HS_IO_DISPLAY_ONLY;
  static NimBLEScan *getScan() { return &scan; }
  static NimBLEAdvertising *getAdvertising() { return &adv; }
  static bool startAdvertising() { return adv.start(); }
  static NimBLEServer *createServer() { return &server; }
  static NimBLEClient *createClient() { clients.push_back(new NimBLEClient()); return clients.back(); }
  static void setSecurityIOCap(int c) { ioCap = c; }
  static bool injectPassKey(const NimBLEConnInfo &, uint32_t pin) { g_injectedPin = (int)pin; return true; }
  static bool injectConfirmPasskey(const NimBLEConnInfo &, bool) { return true; }
  static int getNumBonds() { return (int)bonds.size(); }
  static NimBLEAddress getBondedAddress(int i) { return bonds[(size_t)i]; }
  static bool isBonded(const NimBLEAddress &a) {
    for (auto &b : bonds) if (b == a) return true;
    return false;
  }
  static bool deleteBond(const NimBLEAddress &a) {
    for (size_t i = 0; i < bonds.size(); i++)
      if (bonds[i] == a) { bonds.erase(bonds.begin() + (long)i); return true; }
    return false;
  }
};
