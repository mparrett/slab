// MIDI input through CoreMIDI (docs/44). Every source is connected to one
// MIDI 2.0 input port; its channel-voice UMPs are picked out here and queued in a
// lock-free ring that the UI thread drains once a frame (src/midi_in.zig).
// Nothing in the CoreMIDI callback allocates or locks.

#include <CoreMIDI/CoreMIDI.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

#define RING 1024 // messages; a power of two

static MIDIClientRef g_client;
static MIDIPortRef g_port;
// One queued channel-voice UMP: the source's index, then its one or two
// words (the second 0 for a 32-bit message).
typedef struct {
    uint32_t src, w0, w1;
} Ump;
static Ump g_ring[RING];
static atomic_uint g_w, g_r;
static atomic_uint g_dropped;
static atomic_int g_rescan;

static void push(uint32_t src, uint32_t w0, uint32_t w1) {
    unsigned w = atomic_load_explicit(&g_w, memory_order_relaxed);
    unsigned r = atomic_load_explicit(&g_r, memory_order_acquire);
    if (w - r >= RING) {
        atomic_fetch_add_explicit(&g_dropped, 1, memory_order_relaxed);
        return;
    }
    g_ring[w % RING] = (Ump){src, w0, w1};
    atomic_store_explicit(&g_w, w + 1, memory_order_release);
}

// Words in a UMP of message type `mt` (the top nibble of its first word).
static int ump_words(uint32_t mt) {
    static const int n[16] = {1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4};
    return n[mt & 0xF];
}

// Queue the channel-voice messages of one event list: type 2 (MIDI 1.0
// in UMP) and type 4 (MIDI 2.0). The port asks for MIDI 2.0, so CoreMIDI
// converts a MIDI 1.0 source's bytes to type 4 before they get here.
// System, SysEx, utility and flex-data messages are skipped.
static void read_events(const MIDIEventList *list, void *src_ref) {
    uint32_t src = (uint32_t)(uintptr_t)src_ref & 0xFF;
    const MIDIEventPacket *p = &list->packet[0];
    for (UInt32 i = 0; i < list->numPackets; i++) {
        for (UInt32 k = 0; k < p->wordCount;) {
            uint32_t w0 = p->words[k];
            uint32_t mt = w0 >> 28;
            int n = ump_words(mt);
            if (k + (UInt32)n > p->wordCount) break;
            if (mt == 0x2) push(src, w0, 0);
            if (mt == 0x4) push(src, w0, p->words[k + 1]);
            k += (UInt32)n;
        }
        p = MIDIEventPacketNext(p);
    }
}

static void notify(const MIDINotification *msg, void *ref) {
    (void)ref;
    if (msg->messageID == kMIDIMsgSetupChanged) atomic_store(&g_rescan, 1);
}

// Open the client and port and connect every source. 0 on success.
int slab_midi_start(void) {
    if (g_client) return 0;
    if (MIDIClientCreate(CFSTR("Slab"), notify, NULL, &g_client) != noErr) {
        g_client = 0;
        return -1;
    }
    OSStatus err = MIDIInputPortCreateWithProtocol(g_client, CFSTR("Slab in"), kMIDIProtocol_2_0, &g_port,
                                                   ^(const MIDIEventList *list, void *src_ref) {
                                                       read_events(list, src_ref);
                                                   });
    if (err != noErr) {
        MIDIClientDispose(g_client);
        g_client = 0;
        return -2;
    }
    atomic_store(&g_rescan, 1);
    return 0;
}

// Connect every source now present (again, after the setup changed).
// Returns how many there are.
int slab_midi_connect(void) {
    if (!g_client) return 0;
    atomic_store(&g_rescan, 0);
    ItemCount n = MIDIGetNumberOfSources();
    for (ItemCount i = 0; i < n; i++) {
        MIDIEndpointRef e = MIDIGetSource(i);
        MIDIPortDisconnectSource(g_port, e);
        MIDIPortConnectSource(g_port, e, (void *)(uintptr_t)i);
    }
    return (int)n;
}

// 1 once, after the MIDI setup changed (a device came or went).
int slab_midi_take_rescan(void) { return atomic_exchange(&g_rescan, 0); }

// The display name of source `i` (`buf` gets a NUL-terminated UTF-8
// string); 0 when there is none.
int slab_midi_source_name(int i, char *buf, int cap) {
    if (i < 0 || cap < 1 || (ItemCount)i >= MIDIGetNumberOfSources()) return 0;
    CFStringRef s = NULL;
    MIDIEndpointRef e = MIDIGetSource((ItemCount)i);
    if (MIDIObjectGetStringProperty(e, kMIDIPropertyDisplayName, &s) != noErr || s == NULL) return 0;
    Boolean ok = CFStringGetCString(s, buf, cap, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok ? 1 : 0;
}

// Source `i`'s CoreMIDI unique ID (kMIDIPropertyUniqueID), which stays the
// same while the endpoint exists; 0 when there is none.
int32_t slab_midi_source_id(int i) {
    if (i < 0 || (ItemCount)i >= MIDIGetNumberOfSources()) return 0;
    SInt32 id = 0;
    if (MIDIObjectGetIntegerProperty(MIDIGetSource((ItemCount)i), kMIDIPropertyUniqueID, &id) != noErr) return 0;
    return id;
}

// The next queued message into `out` (source, word 0, word 1): 1, or 0
// when the ring is empty.
int slab_midi_pop(uint32_t out[3]) {
    unsigned r = atomic_load_explicit(&g_r, memory_order_relaxed);
    unsigned w = atomic_load_explicit(&g_w, memory_order_acquire);
    if (r == w) return 0;
    Ump m = g_ring[r % RING];
    out[0] = m.src;
    out[1] = m.w0;
    out[2] = m.w1;
    atomic_store_explicit(&g_r, r + 1, memory_order_release);
    return 1;
}

// Messages lost to a full ring since the last call.
unsigned slab_midi_take_dropped(void) { return atomic_exchange(&g_dropped, 0); }
