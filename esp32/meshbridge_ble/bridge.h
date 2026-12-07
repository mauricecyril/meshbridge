// bridge.h: declarations shared by the parts of meshbridge_ble.
//
//   radios.cpp   Bluetooth central: finds, pairs with and talks to the two radios
//   control.cpp  the phone app's control service and the USB serial console
//   bridge.cpp   settings storage, the relay rules, and the main loop
//
// Threads: the NimBLE Bluetooth stack calls our callbacks from its own task.
// Those callbacks never touch bridge state directly; they copy what happened
// into a fixed-size FreeRTOS queue (postEvent), and loop() handles every
// event on the Arduino task. So all state below is only used by one task.
#pragma once
#include <Arduino.h>
#include "settings.h"

// Release builds set MB_FW_VERSION (e.g. "0.2.0+g1a2b3c4"); see ci.yml.
#ifdef MB_FW_VERSION
static const char FW_VERSION[] = MB_FW_VERSION;
#else
static const char FW_VERSION[] = "0.2.0";
#endif
static const int CONTROL_PROTOCOL = 1;  // bump when the text protocol changes incompatibly

// ---------------------------------------------------------------------------
// Events from Bluetooth callbacks to loop()
// ---------------------------------------------------------------------------
enum EventKind : uint8_t {
  EV_RADIO_DATA,          // notification from a radio (MeshCore frame / Meshtastic FromNum)
  EV_RADIO_CONNECTED,     // link layer up (seq = connection number)
  EV_RADIO_CONNECT_FAIL,
  EV_RADIO_DISCONNECTED,
  EV_RADIO_SECURED,       // encryption on (bonded or just paired)
  EV_RADIO_PIN_NEEDED,    // radio asked for a PIN and none is stored
  EV_SCAN_RESULT,         // data = ScanInfo
  EV_SCAN_END,
  EV_PHONE_LINE,          // a command written by the phone
  EV_PHONE_CONNECTED,
  EV_PHONE_SECURED,       // seq = 1 if authenticated (passkey) pairing, 0 if not
  EV_PHONE_DISCONNECTED,
  EV_PHONE_PAIR_ATTEMPT,  // a phone started passkey pairing while the window was open
  EV_OTA_DATA,            // a firmware update chunk written by the phone (seq = connection)
};

static const size_t EVENT_DATA = 244;
struct Event {
  EventKind kind;
  uint8_t radio;      // RadioId for radio events
  uint16_t len;
  uint32_t seq;
  uint8_t data[EVENT_DATA];
};

struct ScanInfo {
  char addr[18];
  uint8_t addrType;
  int8_t rssi;
  char kind[3];       // "mt", "mc" or "?"
  char name[24];
};

// Safe to call from any task. Returns false (and counts a drop) if the queue is full.
bool postEvent(EventKind kind, uint8_t radio = 0, uint32_t seq = 0, const void *data = nullptr, size_t len = 0);

// ---------------------------------------------------------------------------
// Output: every line goes to the USB console and/or the paired phone
// ---------------------------------------------------------------------------
enum Sink : uint8_t { TO_SERIAL = 1, TO_PHONE = 2, TO_ALL = 3 };
void out(uint8_t sinks, const char *fmt, ...) __attribute__((format(printf, 2, 3)));

// ---------------------------------------------------------------------------
// Shared state and actions (bridge.cpp)
// ---------------------------------------------------------------------------
extern Settings g_settings;
extern char g_deviceName[20];  // "MeshBridge-xxxx"
void saveSettings();
void factoryReset();
void bridgeReboot(const char *why);  // clean restart; why is reported after boot
extern const char *g_bootReason;     // why the bridge last started: power_on, power_dip, ...
uint32_t meshcoreClock();  // unix time from the MeshCore radio, 0 if unknown

// Relay entry points, called by the radio links on the loop task.
// `heardBy` is the slot of the Meshtastic radio that heard the packet
// (RADIO_MC only in Meshtastic-to-Meshtastic mode: radio B).
void relayFromMeshCore(const McChannelMsg &m, const char *selfName);
void relayFromMeshtastic(RadioId heardBy, const MtEvent &ev, const char *senderName);

// Counters shown by "status".
struct Stats { uint32_t toMt, toMc, dropped, eventsLost; };
extern Stats g_stats;

// ---------------------------------------------------------------------------
// Radios (radios.cpp)
// ---------------------------------------------------------------------------
void radiosBegin();
void radiosPoll(uint32_t now);
void radiosHandle(const Event &e);
void radiosRestart(int which);           // -1 = both; after settings change
void radiosProvidePin(RadioId r, uint32_t pin);
bool radioReady(RadioId r);
bool radioHasAddress(RadioId r);
void radioStatusLine(RadioId r, uint8_t sinks);
bool radioSend(RadioId r, uint8_t channel, const char *text);
void startUserScan(uint32_t seconds);
bool isRadioAddress(const char *addr);   // true for either configured radio
bool isOwnMeshtasticNode(uint32_t num);  // node number of one of our Meshtastic radios
uint8_t radiosMode();                    // the BridgeMode the radios were started in

// ---------------------------------------------------------------------------
// Control: phone service and serial console (control.cpp)
// ---------------------------------------------------------------------------
void controlBegin();
void controlPoll(uint32_t now);
void controlHandle(const Event &e);
void controlNotify(const char *line, size_t len);  // to the phone, if paired and subscribed
// byOwner: opened by the console, the pair button or the paired phone (may
// lift a lockout after failed pairings), not by the start-up window.
void openPairingWindow(uint32_t seconds, bool byOwner);
void controlEnsurePasskey();  // after Bluetooth starts: first random passkey
bool phoneConnected();
void handleCommand(char *line, uint8_t replyTo);
