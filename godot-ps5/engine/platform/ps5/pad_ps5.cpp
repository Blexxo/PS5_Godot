// SPDX-License-Identifier: MIT
// Native DualSense to original Godot 4 Input bridge (up to 4 local PS5 users).
#include "pad_ps5.h"
#include "core/input/input.h"
#include <cstdio>
#include <cstring>

extern "C" {
int sceUserServiceInitialize(const void *);
int sceUserServiceGetInitialUser(int32_t *);
int sceUserServiceGetLoginUserIdList(ps5_pad::LoginUserIdList *);
int sceUserServiceTerminate();
int scePadInit();
int scePadOpen(int32_t user, int type, int index, const void *);
int scePadGetHandle(int32_t user, int type, int index);
int scePadRead(int handle, ps5_pad::RawReport *, int);
int scePadClose(int handle);
}

namespace ps5_pad {
static bool list_contains_user(const LoginUserIdList &list, int32_t uid) {
    if (uid == kInvalidUserId) return false;
    for (int i = 0; i < kMaxPads; ++i) {
        if (list.user_id[i] == uid) return true;
    }
    return false;
}

void Bridge::initialize() {
    // Godot constructs its Input singleton before calling initialize_joypads.
    if (!Input::get_singleton()) return;
    for (int i = 0; i < kMaxPads; ++i) {
        slots[i] = Slot{};
    }
    initial_user = kInvalidUserId;
    user_scan_ticks = 0;

    const int user_init = sceUserServiceInitialize(nullptr);
    user_service_owned = user_init == 0;
    if (user_init != 0 && static_cast<uint32_t>(user_init) != 0x80960003u)
        std::fprintf(stderr, "[GodotPS5 PAD] USER_INIT status=0x%08x\n", unsigned(user_init));

    const int rc = sceUserServiceGetInitialUser(&initial_user);
    if (rc != 0) {
        std::fprintf(stderr, "[GodotPS5 PAD] NO_USER status=0x%08x\n", unsigned(rc));
        initial_user = kInvalidUserId;
    } else if (initial_user != kInvalidUserId) {
        slots[0].user_id = initial_user;
    }

    const int pad_init = scePadInit();
    std::fprintf(stderr, "[GodotPS5 PAD] SDK_INIT status=0x%08x user=%d max_pads=%d\n",
                 unsigned(pad_init), int(initial_user), kMaxPads);
    std::fflush(stderr);
}

void Bridge::close_slot(int dev_idx) {
    if (dev_idx < 0 || dev_idx >= kMaxPads) return;
    Slot &slot = slots[dev_idx];
    Input *const input = Input::get_singleton();
    if (slot.connected && input) {
        input->joy_connection_changed(dev_idx, false, "DualSense PS5");
    }
    slot.connected = false;
    slot.last_buttons = 0;
    std::memset(slot.last_axes, 0, sizeof(slot.last_axes));
    if (slot.handle >= 0) {
        scePadClose(slot.handle);
        slot.handle = -1;
    }
    slot.user_id = kInvalidUserId;
    slot.retry_ticks = 0;
}

void Bridge::refresh_users() {
    if (user_scan_ticks-- > 0) return;
    user_scan_ticks = 60; // Rescan logged-in PS5 users roughly once per second at 60 fps.

    LoginUserIdList list{};
    for (int i = 0; i < kMaxPads; ++i) {
        list.user_id[i] = kInvalidUserId;
    }

    const int rc = sceUserServiceGetLoginUserIdList(&list);
    if (rc != 0) {
        // Fallback: keep initial_user assigned to slot 0 if user list query fails.
        if (initial_user != kInvalidUserId && slots[0].user_id == kInvalidUserId) {
            slots[0].user_id = initial_user;
            slots[0].retry_ticks = 0;
        }
        return;
    }

    // Release slots whose PS5 users have logged out.
    for (int s = 0; s < kMaxPads; ++s) {
        if (slots[s].user_id != kInvalidUserId && !list_contains_user(list, slots[s].user_id)) {
            std::fprintf(stderr, "[GodotPS5 PAD] USER_LOGOUT dev=%d user=%d\n", s, int(slots[s].user_id));
            close_slot(s);
        }
    }

    // Ensure initial_user occupies slot 0 if logged in and slot 0 is free.
    if (initial_user != kInvalidUserId && list_contains_user(list, initial_user)) {
        bool already_assigned = false;
        for (int s = 0; s < kMaxPads; ++s) {
            if (slots[s].user_id == initial_user) {
                already_assigned = true;
                break;
            }
        }
        if (!already_assigned && slots[0].user_id == kInvalidUserId) {
            slots[0].user_id = initial_user;
            slots[0].retry_ticks = 0;
        }
    }

    // Assign any newly logged-in PS5 users to the first available Godot device slot.
    for (int i = 0; i < kMaxPads; ++i) {
        const int32_t uid = list.user_id[i];
        if (uid == kInvalidUserId) continue;

        bool assigned = false;
        for (int s = 0; s < kMaxPads; ++s) {
            if (slots[s].user_id == uid) {
                assigned = true;
                break;
            }
        }
        if (assigned) continue;

        for (int s = 0; s < kMaxPads; ++s) {
            if (slots[s].user_id == kInvalidUserId) {
                slots[s].user_id = uid;
                slots[s].retry_ticks = 0;
                std::fprintf(stderr, "[GodotPS5 PAD] USER_ASSIGN dev=%d user=%d\n", s, int(uid));
                break;
            }
        }
    }
}

void Bridge::poll_slot(int dev_idx) {
    Input *const input = Input::get_singleton();
    if (!input) return;
    Slot &slot = slots[dev_idx];
    if (slot.user_id == kInvalidUserId) return;

    if (slot.handle < 0) {
        if (slot.retry_ticks-- > 0) return;
        slot.retry_ticks = 120; // Retry once in roughly two seconds at 60 fps.
        int h = scePadOpen(slot.user_id, 0, 0, nullptr);
        if (h < 0) {
            h = scePadGetHandle(slot.user_id, 0, 0);
        }
        if (h < 0) return;
        slot.handle = h;
        std::fprintf(stderr, "[GodotPS5 PAD] PAD_OPEN dev=%d user=%d handle=%d\n",
                     dev_idx, int(slot.user_id), slot.handle);
        std::fflush(stderr);
        slot.connected = false;
        slot.last_buttons = 0;
        std::memset(slot.last_axes, 0, sizeof(slot.last_axes));
    }

    RawReport samples[32]{};
    const int count = scePadRead(slot.handle, samples, 32);
    if (count < 0) {
        if (slot.connected) {
            input->joy_connection_changed(dev_idx, false, "DualSense PS5");
            slot.connected = false;
        }
        scePadClose(slot.handle);
        slot.handle = -1;
        slot.retry_ticks = 120;
        std::fprintf(stderr, "[GodotPS5 PAD] PAD_READ_FAILED dev=%d status=0x%08x\n",
                     dev_idx, unsigned(count));
        return;
    }
    if (count == 0 || count > 32) return;

    for (int i = 0; i < count; ++i) {
        const RawReport &raw = samples[i];
        if (raw.connected == 0 || (raw.buttons & 0x80000000u)) {
            if (slot.connected) {
                input->joy_connection_changed(dev_idx, false, "DualSense PS5");
                slot.connected = false;
                slot.last_buttons = 0;
                std::fprintf(stderr, "[GodotPS5 PAD] DISCONNECTED_OR_INTERCEPTED dev=%d\n", dev_idx);
            }
            continue;
        }
        if (!slot.connected) {
            Dictionary info;
            info["mapping_handled"] = true;
            input->joy_connection_changed(dev_idx, true, "DualSense PS5", "ps5-dualsense", info);
            slot.connected = true;
            slot.last_buttons = 0;
            std::memset(slot.last_axes, 0, sizeof(slot.last_axes));
            std::fprintf(stderr, "[GodotPS5 PAD] CONNECTED dev=%d user=%d\n", dev_idx, int(slot.user_id));
            std::fflush(stderr);
        }
        const uint32_t changed = slot.last_buttons ^ raw.buttons;
        if (changed != 0) {
            for (const Mapping &map : kButtons) {
                if (changed & map.native_bit) {
                    const bool down = (raw.buttons & map.native_bit) != 0;
                    input->joy_button(dev_idx, static_cast<JoyButton>(map.godot_button), down);
                    if (dev_idx == 0 && map.godot_button == 0) {
                        std::fprintf(stderr, "[GodotPS5 PAD] CROSS_%s\n", down ? "DOWN" : "UP");
                    }
                }
            }
            slot.last_buttons = raw.buttons;
        }
        const float axes[6] = {
            axis(raw.lx), axis(raw.ly), axis(raw.rx), axis(raw.ry),
            trigger(raw.l2), trigger(raw.r2)
        };
        for (int a = 0; a < 6; ++a) {
            if (axes[a] != slot.last_axes[a]) {
                slot.last_axes[a] = axes[a];
                input->joy_axis(dev_idx, static_cast<JoyAxis>(a), axes[a]);
            }
        }
    }
}

void Bridge::poll() {
    if (!Input::get_singleton()) return;
    refresh_users();
    for (int dev_idx = 0; dev_idx < kMaxPads; ++dev_idx) {
        poll_slot(dev_idx);
    }
}

void Bridge::shutdown() {
    for (int dev_idx = 0; dev_idx < kMaxPads; ++dev_idx) {
        close_slot(dev_idx);
    }
    if (user_service_owned) sceUserServiceTerminate();
    user_service_owned = false;
}
} // namespace ps5_pad
