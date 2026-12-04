// Linux Native DisplayPort Direct Mode (DP-VR) Vulkan Output for PICO Space Pro
//
// Zero-copy GPU-to-DisplayPort pipeline replacing Windows NvAPI DirectMode / AMD LiquidVR:
//   1. Display acquisition:
//        - Path A: Wayland `wp_drm_lease_v1` (KWin 6 / wlroots) -> `VK_EXT_acquire_drm_display`
//        - Path B: Direct Vulkan `VK_KHR_display` matching EDID vendor `PIR` (0x3241) / `5176x2804`
//   2. Pass 1 (`dp_pack.frag`): Packs SteamVR Left/Right GPU `VkImage`s into `5176 x 2800`
//      (rows y = 2..2802) with exact official PICO Connect v20.6.7.8 AADT / ET-AADT warps
//      (dpMode 1: 2800x2588 linear, dpMode 2: 4200x3882 fixed AADT, dpMode 3: 5600x5176 ET-AADT)
//      and configurable eye panel rotation (90 CW default / 90 CCW / 0 / 180).
//   3. Pass 2 (`dp_metadata.frag`): Encodes bit-exact 457-bit per-eye metadata (0xAA preamble +
//      56-byte frame_index/fov/orientation/position/gaze + 1-bit odd parity) into top row 0
//      (row 1 black guard) and bottom row 2803 (row 2802 black guard).
//   4. Presents directly to the DisplayPort 1.4+DSC headset swapchain via `vkQueuePresentKHR`.

#pragma once

#include "dp_shaders_spv.h"

#include <vulkan/vulkan.h>
#include <openvr_driver.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace pico_dp {

inline void DpLog(const char* fmt, ...) {
    auto* log = vr::VRDriverLog();
    if (!log) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    log->Log(buf);
}

constexpr uint32_t kDpTargetWidth = 5176;
constexpr uint32_t kDpTargetHeight = 2804;
constexpr uint32_t kDpTargetRefreshMhz = 90000;
constexpr uint32_t kDpMetadataRows = 4;
constexpr uint32_t kDpEncodedBits = 457;

struct DpEyeMetadata {
    uint32_t frame_index = 0;
    float fov[4] = {-0.89f, 0.89f, 0.89f, -0.89f};       // left, right, up, down
    float orientation[4] = {0.0f, 0.0f, 0.0f, 1.0f};     // x, y, z, w
    float position[3] = {0.0f, 1.6f, 0.0f};              // x, y, z
    float gaze[2] = {0.5f, 0.5f};                        // normalized 0..1
};
static_assert(sizeof(DpEyeMetadata) == 56, "DpEyeMetadata must be exactly 56 bytes (14 u32 words)");

struct alignas(16) DpMetadataUbo {
    uint32_t words[32];    // [0..15] left eye, [16..31] right eye (128 bytes)
    float layout[4];       // origin_x, eye_width, target_y, 0.0 (16 bytes)
};
static_assert(sizeof(DpMetadataUbo) == 144, "DpMetadataUbo must be 144 bytes");

struct DpPackPush {
    float bounds[4];       // uMin, uMax, vMin, vMax
    float gaze[2];         // normalized 0..1
    int32_t dp_mode;       // 1, 2, or 3
    int32_t rotation;      // 0=90CW, 1=90CCW, 2=0, 3=180
    int32_t encode_srgb;   // 1 = apply Linear->sRGB OETF for UNORM swapchain
};
static_assert(sizeof(DpPackPush) == 36, "DpPackPush must be 36 bytes");

inline bool IsSrgbVkFormat(VkFormat f) {
    return f == VK_FORMAT_R8G8B8A8_SRGB || f == VK_FORMAT_B8G8R8A8_SRGB ||
           f == VK_FORMAT_A8B8G8R8_SRGB_PACK32;
}

inline uint32_t Popcount32(uint32_t x) {
    return static_cast<uint32_t>(__builtin_popcount(x));
}

// Bit-exact match to `ps_engine::VideoProcessMetaData::UpdateConstantBuffer`:
//   byte 0     = 0xAA sync preamble (8 bits)
//   byte 1..56 = DpEyeMetadata (14 u32 words = 448 bits)
//   byte 57 b0 = odd parity (~popcount(14 words)) & 1 (1 bit)
//   Total = 457 bits packed little-endian into 16 uint32 words.
inline void PackDpEyeMetadataWords(const DpEyeMetadata& eye, uint32_t out_words[16]) {
    uint8_t raw[64]{};
    raw[0] = 0xAAu;
    std::memcpy(&raw[1], &eye, sizeof(DpEyeMetadata));

    uint32_t w14[14]{};
    std::memcpy(w14, &eye, sizeof(w14));
    uint32_t ones = 0;
    for (int i = 0; i < 14; ++i) {
        ones += Popcount32(w14[i]);
    }
    raw[57] = static_cast<uint8_t>((~ones) & 1u);

    for (int i = 0; i < 16; ++i) {
        out_words[i] = static_cast<uint32_t>(raw[i * 4 + 0]) |
                       (static_cast<uint32_t>(raw[i * 4 + 1]) << 8u) |
                       (static_cast<uint32_t>(raw[i * 4 + 2]) << 16u) |
                       (static_cast<uint32_t>(raw[i * 4 + 3]) << 24u);
    }
}

// Check if a DRM connector's sysfs EDID has PICO manufacturer ID "PIR" (0x3241 LE / 0x4132 BE)
// or contains a 5176x2804 mode.
inline bool SysfsConnectorMatchesPico(const std::string& conn_name) {
    DIR* dir = ::opendir("/sys/class/drm");
    if (!dir) return false;
    bool matched = false;
    while (auto* ent = ::readdir(dir)) {
        std::string dname(ent->d_name);
        if (dname.find("card") != 0) continue;
        if (!conn_name.empty()) {
            std::string suffix = "-" + conn_name;
            if (dname.size() < suffix.size() ||
                dname.compare(dname.size() - suffix.size(), suffix.size(), suffix) != 0) {
                continue;
            }
        }
        std::string edid_path = "/sys/class/drm/" + dname + "/edid";
        int fd = ::open(edid_path.c_str(), O_RDONLY);
        if (fd >= 0) {
            uint8_t edid[128]{};
            ssize_t n = ::read(fd, edid, sizeof(edid));
            ::close(fd);
            // EDID bytes 8..9 store big-endian compressed 3-letter PNP ID:
            // 'P'=16 (10000), 'I'=9 (01001), 'R'=18 (10010) -> 0_10000_01001_10010 = 0x4132 BE (0x3241 LE)
            if (n >= 10 && edid[8] == 0x41 && edid[9] == 0x32) {
                matched = true;
                break;
            }
        }
        // Also check sysfs modes for exact 5176x2804 DP-VR timing (in case PNP ID differs on Space Pro)
        std::string modes_path = "/sys/class/drm/" + dname + "/modes";
        if (FILE* mf = std::fopen(modes_path.c_str(), "r")) {
            char line[128];
            while (std::fgets(line, sizeof(line), mf)) {
                if (std::strstr(line, "5176x2804") != nullptr) {
                    matched = true;
                    break;
                }
            }
            std::fclose(mf);
            if (matched) break;
        }
    }
    ::closedir(dir);
    return matched;
}

// Minimal zero-dependency Wayland `wp_drm_lease_v1` wire client (supports KWin 6 / wlroots
// without linking libwayland-client, safe inside SteamVR's bubblewrap container).
struct WaylandLeaseResult {
    int wl_fd = -1;       // Must remain open while lease is active
    int lease_fd = -1;    // Leased DRM master fd for vkGetDrmDisplayEXT / vkAcquireDrmDisplayEXT
    uint32_t drm_connector_id = 0;
    std::string connector_name;
};

class WaylandDrmLeaseClient {
public:
    static bool TryAcquire(WaylandLeaseResult& out) {
        const char* runtime_dir = std::getenv("XDG_RUNTIME_DIR");
        const char* wl_disp = std::getenv("WAYLAND_DISPLAY");
        if (!runtime_dir || !wl_disp || !*wl_disp) return false;

        std::string sock_path = (wl_disp[0] == '/')
                                    ? std::string(wl_disp)
                                    : (std::string(runtime_dir) + "/" + wl_disp);
        int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) return false;

        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (sock_path.size() >= sizeof(addr.sun_path)) {
            ::close(fd);
            return false;
        }
        std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
        if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
            ::close(fd);
            return false;
        }
        timeval tv{0, 200000}; // 200ms timeout so vrcompositor Present() never stalls
        ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        auto send_msg = [fd](uint32_t obj, uint16_t op, const std::vector<uint32_t>& words) {
            std::vector<uint32_t> pkt(2 + words.size());
            pkt[0] = obj;
            uint32_t sz = static_cast<uint32_t>(pkt.size() * 4);
            pkt[1] = (sz << 16u) | static_cast<uint32_t>(op);
            for (size_t i = 0; i < words.size(); ++i) pkt[2 + i] = words[i];
            return ::send(fd, pkt.data(), pkt.size() * 4, MSG_NOSIGNAL) ==
                   static_cast<ssize_t>(pkt.size() * 4);
        };
        auto pack_str = [](std::vector<uint32_t>& dst, const char* s) {
            uint32_t len = static_cast<uint32_t>(std::strlen(s)) + 1;
            dst.push_back(len);
            size_t nwords = (len + 3) / 4;
            size_t base = dst.size();
            dst.resize(base + nwords, 0);
            std::memcpy(&dst[base], s, len);
        };

        std::vector<uint8_t> rx_buf;
        std::vector<int> rx_fds;
        auto pump = [&]() -> bool {
            uint8_t tmp[4096];
            char cbuf[CMSG_SPACE(sizeof(int) * 8)]{};
            iovec iov{tmp, sizeof(tmp)};
            msghdr msg{};
            msg.msg_iov = &iov;
            msg.msg_iovlen = 1;
            msg.msg_control = cbuf;
            msg.msg_controllen = sizeof(cbuf);
            ssize_t n = ::recvmsg(fd, &msg, MSG_CMSG_CLOEXEC);
            if (n <= 0) return false;
            rx_buf.insert(rx_buf.end(), tmp, tmp + n);
            for (cmsghdr* c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
                if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) {
                    size_t nfds = (c->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                    const int* fds = reinterpret_cast<const int*>(CMSG_DATA(c));
                    for (size_t i = 0; i < nfds; ++i) rx_fds.push_back(fds[i]);
                }
            }
            return true;
        };

        auto pop_fd = [&]() -> int {
            if (rx_fds.empty()) return -1;
            int f = rx_fds.front();
            rx_fds.erase(rx_fds.begin());
            return f;
        };
        auto close_unused_fds = [&]() {
            for (int f : rx_fds) {
                if (f >= 0) ::close(f);
            }
            rx_fds.clear();
        };

        // Roundtrip 1: wl_display(1).get_registry(op=1, new_id=2) + sync(op=0, new_id=3)
        if (!send_msg(1, 1, {2}) || !send_msg(1, 0, {3})) {
            ::close(fd);
            return false;
        }

        std::vector<std::pair<uint32_t, uint32_t>> lease_dev_globals;
        bool sync_done = false;
        bool proto_error = false;
        auto read_until_sync = [&](uint32_t sync_id, auto&& handler) -> bool {
            sync_done = false;
            proto_error = false;
            while (!sync_done && !proto_error) {
                while (rx_buf.size() >= 8) {
                    uint32_t obj = 0, hdr = 0;
                    std::memcpy(&obj, rx_buf.data(), 4);
                    std::memcpy(&hdr, rx_buf.data() + 4, 4);
                    uint16_t op = static_cast<uint16_t>(hdr & 0xffffu);
                    uint16_t sz = static_cast<uint16_t>(hdr >> 16u);
                    if (sz < 8 || (sz & 3u) != 0) return false;
                    if (rx_buf.size() < sz) break;
                    const uint8_t* body = rx_buf.data() + 8;
                    size_t body_sz = sz - 8;
                    if (obj == 1 && op == 0) {
                        proto_error = true; // wl_display::error
                        return false;
                    }
                    if (obj == sync_id && op == 0) {
                        sync_done = true;
                    } else {
                        handler(obj, op, body, body_sz);
                    }
                    rx_buf.erase(rx_buf.begin(), rx_buf.begin() + sz);
                }
                if (!sync_done && !proto_error && !pump()) return false;
            }
            return sync_done && !proto_error;
        };

        auto read_wl_str = [](const uint8_t* p, size_t len, size_t& off) -> std::string {
            if (off + 4 > len) return {};
            uint32_t slen = 0;
            std::memcpy(&slen, p + off, 4);
            off += 4;
            if (slen == 0 || off + slen > len) return {};
            std::string s(reinterpret_cast<const char*>(p + off), slen - 1);
            off += (slen + 3u) & ~3u;
            return s;
        };

        if (!read_until_sync(3, [&](uint32_t obj, uint16_t op, const uint8_t* b, size_t n) {
                if (obj == 2 && op == 0 && n >= 12) {
                    uint32_t name = 0;
                    std::memcpy(&name, b, 4);
                    size_t off = 4;
                    std::string iface = read_wl_str(b, n, off);
                    if (iface == "wp_drm_lease_device_v1" && off + 4 <= n) {
                        uint32_t ver = 1;
                        std::memcpy(&ver, b + off, 4);
                        lease_dev_globals.emplace_back(name, std::min(ver, 1u));
                    }
                }
            }) ||
            lease_dev_globals.empty()) {
            DpLog("[pico_dp] Wayland lease: no wp_drm_lease_device_v1 globals advertised (sock=%s)\n",
                  sock_path.c_str());
            close_unused_fds();
            ::close(fd);
            return false;
        }

        // Bind ALL wp_drm_lease_device_v1 globals (multi-GPU / hybrid systems expose one per card)
        uint32_t next_id = 4;
        std::vector<uint32_t> dev_obj_ids;
        for (const auto& [gname, gver] : lease_dev_globals) {
            uint32_t dev_id = next_id++;
            std::vector<uint32_t> bind_args = {gname};
            pack_str(bind_args, "wp_drm_lease_device_v1");
            bind_args.push_back(gver);
            bind_args.push_back(dev_id);
            if (!send_msg(2, 0, bind_args)) {
                close_unused_fds();
                ::close(fd);
                return false;
            }
            dev_obj_ids.push_back(dev_id);
        }
        uint32_t sync2_id = next_id++;
        if (!send_msg(1, 0, {sync2_id})) {
            close_unused_fds();
            ::close(fd);
            return false;
        }

        struct ConnInfo {
            uint32_t obj_id = 0;
            uint32_t dev_obj_id = 0;
            uint32_t drm_conn_id = 0;
            std::string name;
            std::string desc;
        };
        std::unordered_map<uint32_t, ConnInfo> conns;

        auto is_dev_obj = [&](uint32_t obj) {
            return std::find(dev_obj_ids.begin(), dev_obj_ids.end(), obj) != dev_obj_ids.end();
        };

        if (!read_until_sync(sync2_id, [&](uint32_t obj, uint16_t op, const uint8_t* b, size_t n) {
                if (is_dev_obj(obj)) {
                    if (op == 0) {
                        int dfd = pop_fd();
                        if (dfd >= 0) ::close(dfd);
                    } else if (op == 1 && n >= 4) {
                        uint32_t cid = 0;
                        std::memcpy(&cid, b, 4);
                        conns[cid] = ConnInfo{cid, obj, 0, {}, {}};
                    }
                } else {
                    auto it = conns.find(obj);
                    if (it != conns.end()) {
                        size_t off = 0;
                        if (op == 0) {
                            it->second.name = read_wl_str(b, n, off);
                        } else if (op == 1) {
                            it->second.desc = read_wl_str(b, n, off);
                        } else if (op == 2 && n >= 4) {
                            std::memcpy(&it->second.drm_conn_id, b, 4);
                        } else if (op == 4) {
                            // wp_drm_lease_connector_v1::withdrawn
                            conns.erase(it);
                        }
                    }
                }
            })) {
            close_unused_fds();
            ::close(fd);
            return false;
        }

        // Select matching PICO connector (strictly honor PICO_DP_CONNECTOR if set)
        DpLog("[pico_dp] Wayland lease: %zu device(s), %zu leasable connector(s)\n",
              lease_dev_globals.size(), conns.size());
        for (const auto& [id, c] : conns) {
            DpLog("[pico_dp]   leasable connector: name='%s' desc='%s' drm_id=%u\n",
                  c.name.c_str(), c.desc.c_str(), c.drm_conn_id);
        }
        const char* env_conn = std::getenv("PICO_DP_CONNECTOR");
        const ConnInfo* chosen = nullptr;
        for (const auto& [id, c] : conns) {
            if (c.drm_conn_id == 0) continue;
            if (env_conn && *env_conn) {
                if (c.name.find(env_conn) != std::string::npos ||
                    c.desc.find(env_conn) != std::string::npos) {
                    chosen = &c;
                    break;
                }
                continue;
            }
            if (c.desc.find("PICO") != std::string::npos ||
                c.desc.find("PIR") != std::string::npos ||
                c.desc.find("Space") != std::string::npos ||
                c.desc.find("Swan") != std::string::npos ||
                SysfsConnectorMatchesPico(c.name)) {
                chosen = &c;
                break;
            }
        }
        if (!chosen && (!env_conn || !*env_conn) && conns.size() == 1 &&
            conns.begin()->second.drm_conn_id != 0) {
            chosen = &conns.begin()->second;
        }
        if (!chosen) {
            DpLog("[pico_dp] Wayland lease: no matching PICO connector found (hint: check DRM non-desktop property or PICO_DP_CONNECTOR)\n");
            close_unused_fds();
            ::close(fd);
            return false;
        }

        // Roundtrip 3: create_lease_request -> request_connector -> submit -> sync
        uint32_t req_id = next_id++;
        uint32_t lease_id = next_id++;
        uint32_t sync3_id = next_id++;
        if (!send_msg(chosen->dev_obj_id, 0, {req_id}) ||
            !send_msg(req_id, 0, {chosen->obj_id}) ||
            !send_msg(req_id, 1, {lease_id}) ||
            !send_msg(1, 0, {sync3_id})) {
            close_unused_fds();
            ::close(fd);
            return false;
        }

        int leased_fd = -1;
        bool lease_finished = false;
        bool sync3_ok = read_until_sync(sync3_id, [&](uint32_t obj, uint16_t op, const uint8_t*, size_t) {
            if (obj == lease_id && op == 0) {
                int lf = pop_fd();
                if (leased_fd >= 0) ::close(leased_fd);
                leased_fd = lf;
            } else if (obj == lease_id && op == 1) {
                lease_finished = true;
            } else if (is_dev_obj(obj) && op == 0) {
                // Pop & discard any late drm_fd event so rx_fds stays aligned
                int dfd = pop_fd();
                if (dfd >= 0) ::close(dfd);
            }
        });
        close_unused_fds();

        if (!sync3_ok || lease_finished || leased_fd < 0) {
            if (leased_fd >= 0) ::close(leased_fd);
            ::close(fd);
            return false;
        }
        out.wl_fd = fd;
        out.lease_fd = leased_fd;
        out.drm_connector_id = chosen->drm_conn_id;
        out.connector_name = chosen->name;
        return true;
    }
};

class LinuxDpDirectOutput {
public:
    bool IsActive() const { return active_; }
    uint32_t SwapWidth() const { return swap_w_; }
    uint32_t SwapHeight() const { return swap_h_; }

    void BindVulkan(
        VkInstance instance,
        VkPhysicalDevice phys,
        VkDevice device,
        VkQueue queue,
        uint32_t queue_family,
        const VkPhysicalDeviceMemoryProperties& mem_props,
        PFN_vkGetInstanceProcAddr pfn_get_inst,
        PFN_vkGetDeviceProcAddr pfn_get_dev) {
        instance_ = instance;
        phys_ = phys;
        device_ = device;
        queue_ = queue;
        queue_family_ = queue_family;
        mem_props_ = mem_props;
        pfn_get_inst_ = pfn_get_inst;
        pfn_get_dev_ = pfn_get_dev;
        LoadProcs();
    }

    // Attempt to acquire PICO DP headset display & build the zero-copy Vulkan swapchain + shaders.
    // Throttled to once every 2 seconds if no DP headset is plugged in yet.
    bool EnsureActive() {
        if (active_) return true;
        if (!device_ || !HasRequiredProcs()) return false;
        auto now = std::chrono::steady_clock::now();
        if (has_tried_ &&
            std::chrono::duration_cast<std::chrono::milliseconds>(now - last_try_).count() < 2000) {
            return false;
        }
        has_tried_ = true;
        last_try_ = now;
        if (!InitOutput()) {
            Shutdown();
            return false;
        }
        active_ = true;
        return true;
    }

    void NotifyImportedImageDestroyed(VkImage img) {
        auto it = eye_views_.find(img);
        if (it != eye_views_.end()) {
            if (device_ && pfn_destroy_img_view_) {
                pfn_destroy_img_view_(device_, it->second, nullptr);
            }
            eye_views_.erase(it);
        }
    }

    void Shutdown() {
        if (device_ && pfn_dev_wait_idle_) {
            pfn_dev_wait_idle_(device_);
        }
        for (auto& [img, view] : eye_views_) {
            if (device_ && pfn_destroy_img_view_) pfn_destroy_img_view_(device_, view, nullptr);
        }
        eye_views_.clear();

        if (device_) {
            for (auto fb : framebuffers_) {
                if (fb && pfn_destroy_fb_) pfn_destroy_fb_(device_, fb, nullptr);
            }
            framebuffers_.clear();
            for (auto iv : swap_views_) {
                if (iv && pfn_destroy_img_view_) pfn_destroy_img_view_(device_, iv, nullptr);
            }
            swap_views_.clear();
            swap_images_.clear();
            if (swapchain_ && pfn_destroy_swapchain_) {
                pfn_destroy_swapchain_(device_, swapchain_, nullptr);
                swapchain_ = VK_NULL_HANDLE;
            }
            if (pack_pipe_ && pfn_destroy_pipe_) pfn_destroy_pipe_(device_, pack_pipe_, nullptr);
            if (meta_pipe_ && pfn_destroy_pipe_) pfn_destroy_pipe_(device_, meta_pipe_, nullptr);
            pack_pipe_ = VK_NULL_HANDLE;
            meta_pipe_ = VK_NULL_HANDLE;
            if (pack_layout_ && pfn_destroy_pipe_layout_) pfn_destroy_pipe_layout_(device_, pack_layout_, nullptr);
            if (meta_layout_ && pfn_destroy_pipe_layout_) pfn_destroy_pipe_layout_(device_, meta_layout_, nullptr);
            pack_layout_ = VK_NULL_HANDLE;
            meta_layout_ = VK_NULL_HANDLE;
            if (desc_pool_ && pfn_destroy_desc_pool_) pfn_destroy_desc_pool_(device_, desc_pool_, nullptr);
            desc_pool_ = VK_NULL_HANDLE;
            if (pack_dsl_ && pfn_destroy_dsl_) pfn_destroy_dsl_(device_, pack_dsl_, nullptr);
            if (meta_dsl_ && pfn_destroy_dsl_) pfn_destroy_dsl_(device_, meta_dsl_, nullptr);
            pack_dsl_ = VK_NULL_HANDLE;
            meta_dsl_ = VK_NULL_HANDLE;
            if (render_pass_ && pfn_destroy_rp_) pfn_destroy_rp_(device_, render_pass_, nullptr);
            render_pass_ = VK_NULL_HANDLE;
            if (sampler_ && pfn_destroy_sampler_) pfn_destroy_sampler_(device_, sampler_, nullptr);
            sampler_ = VK_NULL_HANDLE;
            if (meta_ubo_mapped_ && meta_ubo_mem_ && pfn_unmap_mem_) {
                pfn_unmap_mem_(device_, meta_ubo_mem_);
                meta_ubo_mapped_ = nullptr;
            }
            if (meta_ubo_buf_ && pfn_destroy_buf_) pfn_destroy_buf_(device_, meta_ubo_buf_, nullptr);
            if (meta_ubo_mem_ && pfn_free_mem_) pfn_free_mem_(device_, meta_ubo_mem_, nullptr);
            meta_ubo_buf_ = VK_NULL_HANDLE;
            meta_ubo_mem_ = VK_NULL_HANDLE;
            if (acquire_sem_ && pfn_destroy_sem_) pfn_destroy_sem_(device_, acquire_sem_, nullptr);
            acquire_sem_ = VK_NULL_HANDLE;
            for (auto sem : render_done_sems_) {
                if (sem && pfn_destroy_sem_) pfn_destroy_sem_(device_, sem, nullptr);
            }
            render_done_sems_.clear();
        }
        if (instance_) {
            if (surface_ && pfn_destroy_surface_) {
                pfn_destroy_surface_(instance_, surface_, nullptr);
                surface_ = VK_NULL_HANDLE;
            }
            if (acquired_display_ != VK_NULL_HANDLE && pfn_release_display_) {
                pfn_release_display_(phys_, acquired_display_);
                acquired_display_ = VK_NULL_HANDLE;
            }
        }
        if (lease_.lease_fd >= 0) {
            ::close(lease_.lease_fd);
            lease_.lease_fd = -1;
        }
        if (lease_.wl_fd >= 0) {
            ::close(lease_.wl_fd);
            lease_.wl_fd = -1;
        }
        active_ = false;
        swap_w_ = 0;
        swap_h_ = 0;
    }

    // Record and submit zero-copy GPU DP-VR frame:
    //   1. Pack Left + Right eye VkImages -> (0..swap_w/2, 2..swap_h-2) and (swap_w/2..swap_w, 2..swap_h-2)
    //   2. Encode 457-bit metadata -> row 0 (row 1 guard) and row swap_h-1 (row swap_h-2 guard)
    //   3. Present directly to DisplayPort HMD swapchain.
    bool PresentDirect(
        VkCommandBuffer cmd_buf,
        VkFence fence,
        VkImage left_img,
        VkFormat left_fmt,
        const vr::VRTextureBounds_t& left_bounds,
        VkImage right_img,
        VkFormat right_fmt,
        const vr::VRTextureBounds_t& right_bounds,
        const DpEyeMetadata& meta_left,
        const DpEyeMetadata& meta_right,
        int32_t dp_mode,
        int32_t dp_rotation) {
        if (!active_ || swap_w_ < 920 || swap_h_ < 8) return false;

        VkImageView left_view = GetOrCreateEyeView(left_img, left_fmt);
        VkImageView right_view = GetOrCreateEyeView(right_img, right_fmt);
        if (left_view == VK_NULL_HANDLE || right_view == VK_NULL_HANDLE) return false;

        uint32_t img_idx = 0;
        VkResult acq = pfn_acquire_next_(device_, swapchain_, 50'000'000ULL, acquire_sem_,
                                         VK_NULL_HANDLE, &img_idx);
        if (acq == VK_ERROR_OUT_OF_DATE_KHR || acq == VK_ERROR_SURFACE_LOST_KHR) {
            Shutdown();
            return false;
        }
        if ((acq != VK_SUCCESS && acq != VK_SUBOPTIMAL_KHR) || img_idx >= framebuffers_.size()) {
            return false;
        }

        // Update Left & Right eye sampler descriptors
        VkDescriptorImageInfo di_l{sampler_, left_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
        VkDescriptorImageInfo di_r{sampler_, right_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
        VkWriteDescriptorSet writes[2]{};
        writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[0].dstSet = pack_desc_l_;
        writes[0].dstBinding = 0;
        writes[0].descriptorCount = 1;
        writes[0].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        writes[0].pImageInfo = &di_l;
        writes[1] = writes[0];
        writes[1].dstSet = pack_desc_r_;
        writes[1].pImageInfo = &di_r;
        pfn_update_desc_(device_, 2, writes, 0, nullptr);

        // Pack 457-bit metadata into Top UBO (slot 0, target_y=0.0) & Bottom UBO (slot 1, target_y=swap_h)
        const uint32_t half_w = swap_w_ / 2u;
        const uint32_t right_w = swap_w_ - half_w;
        const uint32_t active_h = swap_h_ - kDpMetadataRows;

        DpMetadataUbo ubo_top{};
        PackDpEyeMetadataWords(meta_left, &ubo_top.words[0]);
        PackDpEyeMetadataWords(meta_right, &ubo_top.words[16]);
        ubo_top.layout[0] = 0.0f;
        ubo_top.layout[1] = static_cast<float>(half_w);
        ubo_top.layout[2] = 0.0f;
        ubo_top.layout[3] = 0.0f;

        DpMetadataUbo ubo_bot = ubo_top;
        ubo_bot.layout[2] = static_cast<float>(swap_h_);

        auto* ubo_bytes = static_cast<uint8_t*>(meta_ubo_mapped_);
        std::memcpy(ubo_bytes, &ubo_top, sizeof(DpMetadataUbo));
        std::memcpy(ubo_bytes + kUboSlotStride, &ubo_bot, sizeof(DpMetadataUbo));

        pfn_reset_fences_(device_, 1, &fence);
        pfn_reset_cmd_buf_(cmd_buf, 0);

        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        pfn_begin_cmd_buf_(cmd_buf, &bi);

        const bool same_image = (left_img == right_img);
        const uint32_t barrier_cnt = same_image ? 1u : 2u;
        VkImage imgs[2] = {left_img, right_img};

        // Acquire SteamVR shared eye images from external queue into SHADER_READ_ONLY_OPTIMAL
        VkImageMemoryBarrier to_read[2]{};
        for (uint32_t i = 0; i < barrier_cnt; ++i) {
            to_read[i].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            to_read[i].srcAccessMask = 0;
            to_read[i].dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
            to_read[i].oldLayout = VK_IMAGE_LAYOUT_GENERAL;
            to_read[i].newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            to_read[i].srcQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL;
            to_read[i].dstQueueFamilyIndex = queue_family_;
            to_read[i].image = imgs[i];
            to_read[i].subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        }
        pfn_cmd_barrier_(cmd_buf, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, nullptr, 0, nullptr,
                         barrier_cnt, to_read);

        VkRenderPassBeginInfo rpbi{};
        rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
        rpbi.renderPass = render_pass_;
        rpbi.framebuffer = framebuffers_[img_idx];
        rpbi.renderArea = {{0, 0}, {swap_w_, swap_h_}};
        pfn_cmd_begin_rp_(cmd_buf, &rpbi, VK_SUBPASS_CONTENTS_INLINE);

        auto set_vp_sc = [&](float x, float y, float w, float h) {
            VkViewport vp{x, y, w, h, 0.0f, 1.0f};
            VkRect2D sc{{static_cast<int32_t>(x), static_cast<int32_t>(y)},
                        {static_cast<uint32_t>(w), static_cast<uint32_t>(h)}};
            pfn_cmd_set_vp_(cmd_buf, 0, 1, &vp);
            pfn_cmd_set_sc_(cmd_buf, 0, 1, &sc);
        };

        const bool swap_is_srgb = IsSrgbVkFormat(swap_fmt_);
        const int32_t encode_srgb_l =
            (!swap_is_srgb && (IsSrgbVkFormat(left_fmt) || left_fmt == VK_FORMAT_R16G16B16A16_SFLOAT))
                ? 1
                : 0;
        const int32_t encode_srgb_r =
            (!swap_is_srgb && (IsSrgbVkFormat(right_fmt) || right_fmt == VK_FORMAT_R16G16B16A16_SFLOAT))
                ? 1
                : 0;

        // Pass 1: Left & Right Eye DP packing (rows y = 2 .. swap_h - 2)
        pfn_cmd_bind_pipe_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, pack_pipe_);
        DpPackPush pc_l{
            {left_bounds.uMin, left_bounds.uMax, left_bounds.vMin, left_bounds.vMax},
            {meta_left.gaze[0], meta_left.gaze[1]},
            dp_mode,
            dp_rotation,
            encode_srgb_l,
        };
        set_vp_sc(0.0f, 2.0f, static_cast<float>(half_w), static_cast<float>(active_h));
        pfn_cmd_bind_desc_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, pack_layout_, 0, 1,
                           &pack_desc_l_, 0, nullptr);
        pfn_cmd_push_const_(cmd_buf, pack_layout_, VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                            sizeof(DpPackPush), &pc_l);
        pfn_cmd_draw_(cmd_buf, 3, 1, 0, 0);

        DpPackPush pc_r{
            {right_bounds.uMin, right_bounds.uMax, right_bounds.vMin, right_bounds.vMax},
            {meta_right.gaze[0], meta_right.gaze[1]},
            dp_mode,
            dp_rotation,
            encode_srgb_r,
        };
        set_vp_sc(static_cast<float>(half_w), 2.0f, static_cast<float>(right_w),
                  static_cast<float>(active_h));
        pfn_cmd_bind_desc_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, pack_layout_, 0, 1,
                           &pack_desc_r_, 0, nullptr);
        pfn_cmd_push_const_(cmd_buf, pack_layout_, VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                            sizeof(DpPackPush), &pc_r);
        pfn_cmd_draw_(cmd_buf, 3, 1, 0, 0);

        // Pass 2A: Top 2 metadata rows (y = 0 bits, y = 1 black guard)
        pfn_cmd_bind_pipe_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, meta_pipe_);
        set_vp_sc(0.0f, 0.0f, static_cast<float>(swap_w_), 2.0f);
        pfn_cmd_bind_desc_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, meta_layout_, 0, 1,
                           &meta_desc_top_, 0, nullptr);
        pfn_cmd_draw_(cmd_buf, 3, 1, 0, 0);

        // Pass 2B: Bottom 2 metadata rows (y = swap_h-2 black guard, y = swap_h-1 bits)
        set_vp_sc(0.0f, static_cast<float>(swap_h_ - 2u), static_cast<float>(swap_w_), 2.0f);
        pfn_cmd_bind_desc_(cmd_buf, VK_PIPELINE_BIND_POINT_GRAPHICS, meta_layout_, 0, 1,
                           &meta_desc_bot_, 0, nullptr);
        pfn_cmd_draw_(cmd_buf, 3, 1, 0, 0);

        pfn_cmd_end_rp_(cmd_buf);

        // Release SteamVR shared eye images back to external queue / GENERAL
        VkImageMemoryBarrier to_gen[2]{};
        for (uint32_t i = 0; i < barrier_cnt; ++i) {
            to_gen[i].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            to_gen[i].srcAccessMask = VK_ACCESS_SHADER_READ_BIT;
            to_gen[i].dstAccessMask = 0;
            to_gen[i].oldLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            to_gen[i].newLayout = VK_IMAGE_LAYOUT_GENERAL;
            to_gen[i].srcQueueFamilyIndex = queue_family_;
            to_gen[i].dstQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL;
            to_gen[i].image = imgs[i];
            to_gen[i].subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        }
        pfn_cmd_barrier_(cmd_buf, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                         VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 0, nullptr,
                         barrier_cnt, to_gen);

        pfn_end_cmd_buf_(cmd_buf);

        VkSemaphore done_sem = render_done_sems_[img_idx];
        VkPipelineStageFlags wait_stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.waitSemaphoreCount = 1;
        si.pWaitSemaphores = &acquire_sem_;
        si.pWaitDstStageMask = &wait_stage;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cmd_buf;
        si.signalSemaphoreCount = 1;
        si.pSignalSemaphores = &done_sem;
        if (pfn_queue_submit_(queue_, 1, &si, fence) != VK_SUCCESS) {
            Shutdown();
            return false;
        }

        VkPresentInfoKHR pi{};
        pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
        pi.waitSemaphoreCount = 1;
        pi.pWaitSemaphores = &done_sem;
        pi.swapchainCount = 1;
        pi.pSwapchains = &swapchain_;
        pi.pImageIndices = &img_idx;
        VkResult pres = pfn_queue_present_(queue_, &pi);
        if (pres != VK_SUCCESS && pres != VK_SUBOPTIMAL_KHR) {
            Shutdown();
            return false;
        }
        return true;
    }

private:
    static constexpr VkDeviceSize kUboSlotStride = 256;

    template <typename T>
    void LoadInst(T& fn, const char* name) {
        fn = pfn_get_inst_ ? reinterpret_cast<T>(pfn_get_inst_(instance_, name)) : nullptr;
    }
    template <typename T>
    void LoadDev(T& fn, const char* name) {
        fn = pfn_get_dev_ ? reinterpret_cast<T>(pfn_get_dev_(device_, name)) : nullptr;
    }

    void LoadProcs() {
        LoadInst(pfn_get_disp_props_, "vkGetPhysicalDeviceDisplayPropertiesKHR");
        LoadInst(pfn_get_disp_planes_, "vkGetPhysicalDeviceDisplayPlanePropertiesKHR");
        LoadInst(pfn_get_plane_displays_, "vkGetDisplayPlaneSupportedDisplaysKHR");
        LoadInst(pfn_get_disp_modes_, "vkGetDisplayModePropertiesKHR");
        LoadInst(pfn_create_disp_mode_, "vkCreateDisplayModeKHR");
        LoadInst(pfn_create_display_surf_, "vkCreateDisplayPlaneSurfaceKHR");
        LoadInst(pfn_destroy_surface_, "vkDestroySurfaceKHR");
        LoadInst(pfn_get_surf_support_, "vkGetPhysicalDeviceSurfaceSupportKHR");
        LoadInst(pfn_get_surf_caps_, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");
        LoadInst(pfn_get_surf_fmts_, "vkGetPhysicalDeviceSurfaceFormatsKHR");
        LoadInst(pfn_get_surf_present_, "vkGetPhysicalDeviceSurfacePresentModesKHR");
        LoadInst(pfn_get_drm_display_, "vkGetDrmDisplayEXT");
        LoadInst(pfn_acquire_drm_display_, "vkAcquireDrmDisplayEXT");
        LoadInst(pfn_release_display_, "vkReleaseDisplayEXT");

        LoadDev(pfn_dev_wait_idle_, "vkDeviceWaitIdle");
        LoadDev(pfn_create_swapchain_, "vkCreateSwapchainKHR");
        LoadDev(pfn_destroy_swapchain_, "vkDestroySwapchainKHR");
        LoadDev(pfn_get_swap_imgs_, "vkGetSwapchainImagesKHR");
        LoadDev(pfn_acquire_next_, "vkAcquireNextImageKHR");
        LoadDev(pfn_queue_present_, "vkQueuePresentKHR");
        LoadDev(pfn_create_img_view_, "vkCreateImageView");
        LoadDev(pfn_destroy_img_view_, "vkDestroyImageView");
        LoadDev(pfn_create_sampler_, "vkCreateSampler");
        LoadDev(pfn_destroy_sampler_, "vkDestroySampler");
        LoadDev(pfn_create_shader_, "vkCreateShaderModule");
        LoadDev(pfn_destroy_shader_, "vkDestroyShaderModule");
        LoadDev(pfn_create_rp_, "vkCreateRenderPass");
        LoadDev(pfn_destroy_rp_, "vkDestroyRenderPass");
        LoadDev(pfn_create_fb_, "vkCreateFramebuffer");
        LoadDev(pfn_destroy_fb_, "vkDestroyFramebuffer");
        LoadDev(pfn_create_dsl_, "vkCreateDescriptorSetLayout");
        LoadDev(pfn_destroy_dsl_, "vkDestroyDescriptorSetLayout");
        LoadDev(pfn_create_desc_pool_, "vkCreateDescriptorPool");
        LoadDev(pfn_destroy_desc_pool_, "vkDestroyDescriptorPool");
        LoadDev(pfn_alloc_desc_, "vkAllocateDescriptorSets");
        LoadDev(pfn_update_desc_, "vkUpdateDescriptorSets");
        LoadDev(pfn_create_pipe_layout_, "vkCreatePipelineLayout");
        LoadDev(pfn_destroy_pipe_layout_, "vkDestroyPipelineLayout");
        LoadDev(pfn_create_gfx_pipes_, "vkCreateGraphicsPipelines");
        LoadDev(pfn_destroy_pipe_, "vkDestroyPipeline");
        LoadDev(pfn_create_buf_, "vkCreateBuffer");
        LoadDev(pfn_destroy_buf_, "vkDestroyBuffer");
        LoadDev(pfn_get_buf_reqs_, "vkGetBufferMemoryRequirements");
        LoadDev(pfn_alloc_mem_, "vkAllocateMemory");
        LoadDev(pfn_free_mem_, "vkFreeMemory");
        LoadDev(pfn_bind_buf_mem_, "vkBindBufferMemory");
        LoadDev(pfn_map_mem_, "vkMapMemory");
        LoadDev(pfn_unmap_mem_, "vkUnmapMemory");
        LoadDev(pfn_create_sem_, "vkCreateSemaphore");
        LoadDev(pfn_destroy_sem_, "vkDestroySemaphore");
        LoadDev(pfn_reset_fences_, "vkResetFences");
        LoadDev(pfn_reset_cmd_buf_, "vkResetCommandBuffer");
        LoadDev(pfn_begin_cmd_buf_, "vkBeginCommandBuffer");
        LoadDev(pfn_end_cmd_buf_, "vkEndCommandBuffer");
        LoadDev(pfn_cmd_barrier_, "vkCmdPipelineBarrier");
        LoadDev(pfn_cmd_begin_rp_, "vkCmdBeginRenderPass");
        LoadDev(pfn_cmd_end_rp_, "vkCmdEndRenderPass");
        LoadDev(pfn_cmd_bind_pipe_, "vkCmdBindPipeline");
        LoadDev(pfn_cmd_bind_desc_, "vkCmdBindDescriptorSets");
        LoadDev(pfn_cmd_push_const_, "vkCmdPushConstants");
        LoadDev(pfn_cmd_set_vp_, "vkCmdSetViewport");
        LoadDev(pfn_cmd_set_sc_, "vkCmdSetScissor");
        LoadDev(pfn_cmd_draw_, "vkCmdDraw");
        LoadDev(pfn_queue_submit_, "vkQueueSubmit");
    }

    bool HasRequiredProcs() const {
        return pfn_get_disp_modes_ && pfn_get_disp_planes_ && pfn_get_plane_displays_ &&
               pfn_create_display_surf_ && pfn_destroy_surface_ && pfn_get_surf_support_ &&
               pfn_get_surf_caps_ && pfn_get_surf_fmts_ && pfn_create_swapchain_ &&
               pfn_destroy_swapchain_ && pfn_get_swap_imgs_ && pfn_acquire_next_ &&
               pfn_queue_present_ && pfn_create_img_view_ && pfn_destroy_img_view_ &&
               pfn_create_sampler_ && pfn_destroy_sampler_ && pfn_create_shader_ &&
               pfn_destroy_shader_ && pfn_create_rp_ && pfn_destroy_rp_ && pfn_create_fb_ &&
               pfn_destroy_fb_ && pfn_create_dsl_ && pfn_destroy_dsl_ && pfn_create_desc_pool_ &&
               pfn_destroy_desc_pool_ && pfn_alloc_desc_ && pfn_update_desc_ &&
               pfn_create_pipe_layout_ && pfn_destroy_pipe_layout_ && pfn_create_gfx_pipes_ &&
               pfn_destroy_pipe_ && pfn_create_buf_ && pfn_destroy_buf_ && pfn_get_buf_reqs_ &&
               pfn_alloc_mem_ && pfn_free_mem_ && pfn_bind_buf_mem_ && pfn_map_mem_ &&
               pfn_unmap_mem_ && pfn_create_sem_ && pfn_destroy_sem_ && pfn_reset_fences_ &&
               pfn_reset_cmd_buf_ && pfn_begin_cmd_buf_ && pfn_end_cmd_buf_ && pfn_cmd_barrier_ &&
               pfn_cmd_begin_rp_ && pfn_cmd_end_rp_ && pfn_cmd_bind_pipe_ && pfn_cmd_bind_desc_ &&
               pfn_cmd_push_const_ && pfn_cmd_set_vp_ && pfn_cmd_set_sc_ && pfn_cmd_draw_ &&
               pfn_queue_submit_;
    }

    uint32_t FindMemoryType(uint32_t type_bits, VkMemoryPropertyFlags flags) const {
        for (uint32_t i = 0; i < mem_props_.memoryTypeCount; ++i) {
            if ((type_bits & (1u << i)) &&
                (mem_props_.memoryTypes[i].propertyFlags & flags) == flags) {
                return i;
            }
        }
        return UINT32_MAX;
    }

    VkImageView GetOrCreateEyeView(VkImage img, VkFormat fmt) {
        auto it = eye_views_.find(img);
        if (it != eye_views_.end()) return it->second;
        if (!pfn_create_img_view_) return VK_NULL_HANDLE;
        VkImageViewCreateInfo ivci{};
        ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        ivci.image = img;
        ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
        ivci.format = fmt;
        ivci.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        VkImageView view = VK_NULL_HANDLE;
        if (pfn_create_img_view_(device_, &ivci, nullptr, &view) != VK_SUCCESS) {
            return VK_NULL_HANDLE;
        }
        eye_views_[img] = view;
        return view;
    }

    bool AcquireTargetDisplay(VkDisplayKHR& out_disp) {
        // Path A: Wayland wp_drm_lease_v1 (KWin 6 / wlroots)
        if (pfn_get_drm_display_ && pfn_acquire_drm_display_) {
            WaylandLeaseResult lr{};
            if (WaylandDrmLeaseClient::TryAcquire(lr)) {
                VkDisplayKHR d = VK_NULL_HANDLE;
                VkResult r1 = pfn_get_drm_display_(phys_, lr.lease_fd, lr.drm_connector_id, &d);
                VkResult r2 = (r1 == VK_SUCCESS && d != VK_NULL_HANDLE)
                                  ? pfn_acquire_drm_display_(phys_, lr.lease_fd, d)
                                  : VK_ERROR_INITIALIZATION_FAILED;
                if (r1 == VK_SUCCESS && d != VK_NULL_HANDLE && r2 == VK_SUCCESS) {
                    DpLog("[pico_dp] Acquired Wayland DRM lease display: conn='%s' drm_id=%u\n",
                          lr.connector_name.c_str(), lr.drm_connector_id);
                    lease_ = lr;
                    acquired_display_ = d;
                    out_disp = d;
                    return true;
                }
                DpLog("[pico_dp] Wayland DRM lease Vulkan acquire failed: conn='%s' drm_id=%u get=%d acq=%d\n",
                      lr.connector_name.c_str(), lr.drm_connector_id, static_cast<int>(r1), static_cast<int>(r2));
                ::close(lr.lease_fd);
                ::close(lr.wl_fd);
            }
        } else {
            DpLog("[pico_dp] VK_EXT_acquire_drm_display procs missing (get=%d acq=%d)\n",
                  pfn_get_drm_display_ ? 1 : 0, pfn_acquire_drm_display_ ? 1 : 0);
        }

        // Path B: Direct Vulkan VK_KHR_display enumeration
        if (!pfn_get_disp_props_ || !pfn_get_disp_modes_) {
            DpLog("[pico_dp] VK_KHR_display procs missing\n");
            return false;
        }
        uint32_t dcount = 0;
        VkResult dr = pfn_get_disp_props_(phys_, &dcount, nullptr);
        if (dr != VK_SUCCESS || dcount == 0) {
            DpLog("[pico_dp] VK_KHR_display returned count=%u (res=%d)\n", dcount, static_cast<int>(dr));
            return false;
        }
        std::vector<VkDisplayPropertiesKHR> dprops(dcount);
        if (pfn_get_disp_props_(phys_, &dcount, dprops.data()) != VK_SUCCESS) return false;
        DpLog("[pico_dp] VK_KHR_display enumerated %u display(s)\n", dcount);

        const char* env_conn = std::getenv("PICO_DP_CONNECTOR");
        for (const auto& dp : dprops) {
            std::string name = dp.displayName ? dp.displayName : "";
            DpLog("[pico_dp]   VK_KHR_display: '%s' (%ux%u)\n", name.c_str(),
                  dp.physicalResolution.width, dp.physicalResolution.height);
            if (env_conn && *env_conn) {
                if (name.find(env_conn) != std::string::npos) {
                    out_disp = dp.display;
                    return true;
                }
                continue;
            }
            if (name.find("PICO") != std::string::npos || name.find("PIR") != std::string::npos ||
                name.find("Space") != std::string::npos || name.find("Swan") != std::string::npos) {
                out_disp = dp.display;
                return true;
            }
            uint32_t mcnt = 0;
            if (pfn_get_disp_modes_(phys_, dp.display, &mcnt, nullptr) == VK_SUCCESS && mcnt > 0) {
                std::vector<VkDisplayModePropertiesKHR> modes(mcnt);
                pfn_get_disp_modes_(phys_, dp.display, &mcnt, modes.data());
                for (const auto& m : modes) {
                    if (m.parameters.visibleRegion.width == kDpTargetWidth &&
                        m.parameters.visibleRegion.height == kDpTargetHeight) {
                        out_disp = dp.display;
                        return true;
                    }
                }
            }
        }
        DpLog("[pico_dp] No matching PICO DP display found on primary Vulkan GPU\n");
        return false;
    }

    bool InitOutput() {
        VkDisplayKHR display = VK_NULL_HANDLE;
        if (!AcquireTargetDisplay(display) || display == VK_NULL_HANDLE) return false;

        // Pick exact 5176x2804@90Hz mode (or create it if EDID omitted it)
        uint32_t mcnt = 0;
        VkDisplayModeKHR chosen_mode = VK_NULL_HANDLE;
        uint32_t best_w = 0, best_h = 0;
        uint32_t best_rate_diff = UINT32_MAX;
        if (pfn_get_disp_modes_(phys_, display, &mcnt, nullptr) == VK_SUCCESS && mcnt > 0) {
            std::vector<VkDisplayModePropertiesKHR> modes(mcnt);
            pfn_get_disp_modes_(phys_, display, &mcnt, modes.data());
            for (const auto& m : modes) {
                const auto& r = m.parameters.visibleRegion;
                if (r.width == kDpTargetWidth && r.height == kDpTargetHeight) {
                    uint32_t diff = (m.parameters.refreshRate > kDpTargetRefreshMhz)
                                        ? (m.parameters.refreshRate - kDpTargetRefreshMhz)
                                        : (kDpTargetRefreshMhz - m.parameters.refreshRate);
                    if (diff < best_rate_diff) {
                        best_rate_diff = diff;
                        chosen_mode = m.displayMode;
                        best_w = r.width;
                        best_h = r.height;
                    }
                }
            }
            if (chosen_mode == VK_NULL_HANDLE && std::getenv("PICO_DP_ALLOW_ANY_MODE")) {
                chosen_mode = modes[0].displayMode;
                best_w = modes[0].parameters.visibleRegion.width;
                best_h = modes[0].parameters.visibleRegion.height;
            }
        }
        if (chosen_mode == VK_NULL_HANDLE && pfn_create_disp_mode_) {
            VkDisplayModeCreateInfoKHR dmci{};
            dmci.sType = VK_STRUCTURE_TYPE_DISPLAY_MODE_CREATE_INFO_KHR;
            dmci.parameters.visibleRegion = {kDpTargetWidth, kDpTargetHeight};
            dmci.parameters.refreshRate = kDpTargetRefreshMhz;
            if (pfn_create_disp_mode_(phys_, display, &dmci, nullptr, &chosen_mode) == VK_SUCCESS) {
                best_w = kDpTargetWidth;
                best_h = kDpTargetHeight;
            }
        }
        if (chosen_mode == VK_NULL_HANDLE || best_w < 920 || best_h < 8) {
            DpLog("[pico_dp] InitOutput: no valid 5176x2804 display mode found (mcnt=%u)\n", mcnt);
            return false;
        }
        DpLog("[pico_dp] InitOutput: selected display mode %ux%u (rate_diff=%u mHz)\n",
              best_w, best_h, best_rate_diff);

        // Find a compatible display plane (fail cleanly instead of guessing plane 0)
        uint32_t plane_idx = 0;
        uint32_t plane_stack = 0;
        bool found_plane = false;
        {
            uint32_t pcnt = 0;
            if (pfn_get_disp_planes_(phys_, &pcnt, nullptr) == VK_SUCCESS && pcnt > 0) {
                std::vector<VkDisplayPlanePropertiesKHR> pprops(pcnt);
                if (pfn_get_disp_planes_(phys_, &pcnt, pprops.data()) == VK_SUCCESS) {
                    for (uint32_t i = 0; i < pcnt; ++i) {
                        if (pprops[i].currentDisplay != VK_NULL_HANDLE &&
                            pprops[i].currentDisplay != display) {
                            continue;
                        }
                        uint32_t scnt = 0;
                        if (pfn_get_plane_displays_(phys_, i, &scnt, nullptr) != VK_SUCCESS || scnt == 0) {
                            continue;
                        }
                        std::vector<VkDisplayKHR> supp(scnt);
                        if (pfn_get_plane_displays_(phys_, i, &scnt, supp.data()) != VK_SUCCESS) {
                            continue;
                        }
                        if (std::find(supp.begin(), supp.end(), display) != supp.end()) {
                            plane_idx = i;
                            plane_stack = pprops[i].currentStackIndex;
                            found_plane = true;
                            break;
                        }
                    }
                }
            }
        }
        if (!found_plane) {
            DpLog("[pico_dp] InitOutput: no compatible display plane found\n");
            return false;
        }

        VkDisplaySurfaceCreateInfoKHR dsci{};
        dsci.sType = VK_STRUCTURE_TYPE_DISPLAY_SURFACE_CREATE_INFO_KHR;
        dsci.displayMode = chosen_mode;
        dsci.planeIndex = plane_idx;
        dsci.planeStackIndex = plane_stack;
        dsci.transform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
        dsci.globalAlpha = 1.0f;
        dsci.alphaMode = VK_DISPLAY_PLANE_ALPHA_OPAQUE_BIT_KHR;
        dsci.imageExtent = {best_w, best_h};
        if (pfn_create_display_surf_(instance_, &dsci, nullptr, &surface_) != VK_SUCCESS) {
            return false;
        }

        VkBool32 surf_supported = VK_FALSE;
        if (pfn_get_surf_support_(phys_, queue_family_, surface_, &surf_supported) != VK_SUCCESS ||
            surf_supported != VK_TRUE) {
            return false;
        }

        VkSurfaceCapabilitiesKHR caps{};
        if (pfn_get_surf_caps_(phys_, surface_, &caps) != VK_SUCCESS) return false;

        // Prefer R8G8B8A8_UNORM (official NV_FORMAT 0x20 -> DXGI_FORMAT_R8G8B8A8_UNORM),
        // fallback to B8G8R8A8_UNORM or A2B10G10R10_UNORM_PACK32.
        uint32_t fcnt = 0;
        if (pfn_get_surf_fmts_(phys_, surface_, &fcnt, nullptr) != VK_SUCCESS || fcnt == 0) {
            return false;
        }
        std::vector<VkSurfaceFormatKHR> fmts(fcnt);
        if (pfn_get_surf_fmts_(phys_, surface_, &fcnt, fmts.data()) != VK_SUCCESS) return false;
        VkSurfaceFormatKHR chosen_fmt = fmts[0];
        for (VkFormat pref : {VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_B8G8R8A8_UNORM,
                              VK_FORMAT_A2B10G10R10_UNORM_PACK32}) {
            auto it = std::find_if(fmts.begin(), fmts.end(),
                                   [pref](const VkSurfaceFormatKHR& f) { return f.format == pref; });
            if (it != fmts.end()) {
                chosen_fmt = *it;
                break;
            }
        }
        swap_fmt_ = chosen_fmt.format;
        swap_w_ = (caps.currentExtent.width != UINT32_MAX) ? caps.currentExtent.width : best_w;
        swap_h_ = (caps.currentExtent.height != UINT32_MAX) ? caps.currentExtent.height : best_h;

        uint32_t img_cnt = std::max(caps.minImageCount, 2u);
        if (caps.maxImageCount > 0) img_cnt = std::min(img_cnt, caps.maxImageCount);

        VkSurfaceTransformFlagBitsKHR pre_tf =
            (caps.supportedTransforms & VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR)
                ? VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR
                : caps.currentTransform;
        VkCompositeAlphaFlagBitsKHR comp_alpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
        for (VkCompositeAlphaFlagBitsKHR ca : {VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
                                               VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR,
                                               VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR,
                                               VK_COMPOSITE_ALPHA_POST_MULTIPLIED_BIT_KHR}) {
            if (caps.supportedCompositeAlpha & ca) {
                comp_alpha = ca;
                break;
            }
        }

        VkSwapchainCreateInfoKHR sci{};
        sci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
        sci.surface = surface_;
        sci.minImageCount = img_cnt;
        sci.imageFormat = chosen_fmt.format;
        sci.imageColorSpace = chosen_fmt.colorSpace;
        sci.imageExtent = {swap_w_, swap_h_};
        sci.imageArrayLayers = 1;
        sci.imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
        sci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
        sci.preTransform = pre_tf;
        sci.compositeAlpha = comp_alpha;
        sci.presentMode = VK_PRESENT_MODE_FIFO_KHR;
        sci.clipped = VK_TRUE;
        if (pfn_create_swapchain_(device_, &sci, nullptr, &swapchain_) != VK_SUCCESS) {
            DpLog("[pico_dp] InitOutput: vkCreateSwapchainKHR failed (%ux%u fmt=%d)\n",
                  swap_w_, swap_h_, static_cast<int>(chosen_fmt.format));
            return false;
        }
        DpLog("[pico_dp] InitOutput: swapchain ready %ux%u fmt=%d images=%u\n",
              swap_w_, swap_h_, static_cast<int>(chosen_fmt.format), img_cnt);

        uint32_t sc_cnt = 0;
        if (pfn_get_swap_imgs_(device_, swapchain_, &sc_cnt, nullptr) != VK_SUCCESS || sc_cnt == 0) {
            return false;
        }
        swap_images_.resize(sc_cnt);
        if (pfn_get_swap_imgs_(device_, swapchain_, &sc_cnt, swap_images_.data()) != VK_SUCCESS) {
            return false;
        }

        // RenderPass with explicit external dependency matching COLOR_ATTACHMENT_OUTPUT_BIT wait
        VkAttachmentDescription att{};
        att.format = swap_fmt_;
        att.samples = VK_SAMPLE_COUNT_1_BIT;
        att.loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
        att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        att.finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;

        VkAttachmentReference cref{0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
        VkSubpassDescription sub{};
        sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
        sub.colorAttachmentCount = 1;
        sub.pColorAttachments = &cref;

        VkSubpassDependency dep{};
        dep.srcSubpass = VK_SUBPASS_EXTERNAL;
        dep.dstSubpass = 0;
        dep.srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        dep.dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        dep.srcAccessMask = 0;
        dep.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;

        VkRenderPassCreateInfo rpci{};
        rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
        rpci.attachmentCount = 1;
        rpci.pAttachments = &att;
        rpci.subpassCount = 1;
        rpci.pSubpasses = &sub;
        rpci.dependencyCount = 1;
        rpci.pDependencies = &dep;
        if (pfn_create_rp_(device_, &rpci, nullptr, &render_pass_) != VK_SUCCESS) return false;

        swap_views_.resize(sc_cnt);
        framebuffers_.resize(sc_cnt);
        for (uint32_t i = 0; i < sc_cnt; ++i) {
            VkImageViewCreateInfo ivci{};
            ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
            ivci.image = swap_images_[i];
            ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
            ivci.format = swap_fmt_;
            ivci.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            if (pfn_create_img_view_(device_, &ivci, nullptr, &swap_views_[i]) != VK_SUCCESS) {
                return false;
            }
            VkFramebufferCreateInfo fbci{};
            fbci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
            fbci.renderPass = render_pass_;
            fbci.attachmentCount = 1;
            fbci.pAttachments = &swap_views_[i];
            fbci.width = swap_w_;
            fbci.height = swap_h_;
            fbci.layers = 1;
            if (pfn_create_fb_(device_, &fbci, nullptr, &framebuffers_[i]) != VK_SUCCESS) {
                return false;
            }
        }

        // Linear clamp sampler
        VkSamplerCreateInfo smci{};
        smci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
        smci.magFilter = VK_FILTER_LINEAR;
        smci.minFilter = VK_FILTER_LINEAR;
        smci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        smci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        smci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        if (pfn_create_sampler_(device_, &smci, nullptr, &sampler_) != VK_SUCCESS) return false;

        // Metadata UBO (2 slots of 256 bytes: top rows + bottom rows)
        VkBufferCreateInfo bci{};
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = kUboSlotStride * 2;
        bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (pfn_create_buf_(device_, &bci, nullptr, &meta_ubo_buf_) != VK_SUCCESS) return false;

        VkMemoryRequirements req{};
        pfn_get_buf_reqs_(device_, meta_ubo_buf_, &req);
        uint32_t mtype = FindMemoryType(
            req.memoryTypeBits,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        if (mtype == UINT32_MAX) return false;
        VkMemoryAllocateInfo mai{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, req.size, mtype};
        if (pfn_alloc_mem_(device_, &mai, nullptr, &meta_ubo_mem_) != VK_SUCCESS ||
            pfn_bind_buf_mem_(device_, meta_ubo_buf_, meta_ubo_mem_, 0) != VK_SUCCESS ||
            pfn_map_mem_(device_, meta_ubo_mem_, 0, kUboSlotStride * 2, 0, &meta_ubo_mapped_) !=
                VK_SUCCESS) {
            return false;
        }

        // Descriptor set layouts + pool + sets
        VkDescriptorSetLayoutBinding b_pack{0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1,
                                            VK_SHADER_STAGE_FRAGMENT_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo dsl_pack{
            VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 1, &b_pack};
        if (pfn_create_dsl_(device_, &dsl_pack, nullptr, &pack_dsl_) != VK_SUCCESS) return false;

        VkDescriptorSetLayoutBinding b_meta{0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1,
                                            VK_SHADER_STAGE_FRAGMENT_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo dsl_meta{
            VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 1, &b_meta};
        if (pfn_create_dsl_(device_, &dsl_meta, nullptr, &meta_dsl_) != VK_SUCCESS) return false;

        VkDescriptorPoolSize psizes[2] = {
            {VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 2},
            {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 2},
        };
        VkDescriptorPoolCreateInfo dpci{
            VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, nullptr, 0, 4, 2, psizes};
        if (pfn_create_desc_pool_(device_, &dpci, nullptr, &desc_pool_) != VK_SUCCESS) return false;

        VkDescriptorSetLayout layouts4[4] = {pack_dsl_, pack_dsl_, meta_dsl_, meta_dsl_};
        VkDescriptorSet sets4[4]{};
        VkDescriptorSetAllocateInfo dsai{
            VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, nullptr, desc_pool_, 4, layouts4};
        if (pfn_alloc_desc_(device_, &dsai, sets4) != VK_SUCCESS) return false;
        pack_desc_l_ = sets4[0];
        pack_desc_r_ = sets4[1];
        meta_desc_top_ = sets4[2];
        meta_desc_bot_ = sets4[3];

        // Bind static UBO slots to top & bottom metadata descriptor sets
        VkDescriptorBufferInfo bi_top{meta_ubo_buf_, 0, sizeof(DpMetadataUbo)};
        VkDescriptorBufferInfo bi_bot{meta_ubo_buf_, kUboSlotStride, sizeof(DpMetadataUbo)};
        VkWriteDescriptorSet wmeta[2]{};
        wmeta[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        wmeta[0].dstSet = meta_desc_top_;
        wmeta[0].dstBinding = 0;
        wmeta[0].descriptorCount = 1;
        wmeta[0].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        wmeta[0].pBufferInfo = &bi_top;
        wmeta[1] = wmeta[0];
        wmeta[1].dstSet = meta_desc_bot_;
        wmeta[1].pBufferInfo = &bi_bot;
        pfn_update_desc_(device_, 2, wmeta, 0, nullptr);

        // Pipeline layouts & Graphics pipelines
        VkPushConstantRange pcr{VK_SHADER_STAGE_FRAGMENT_BIT, 0, sizeof(DpPackPush)};
        VkPipelineLayoutCreateInfo pl_pack{
            VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0, 1, &pack_dsl_, 1, &pcr};
        if (pfn_create_pipe_layout_(device_, &pl_pack, nullptr, &pack_layout_) != VK_SUCCESS) {
            return false;
        }
        VkPipelineLayoutCreateInfo pl_meta{
            VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0, 1, &meta_dsl_, 0, nullptr};
        if (pfn_create_pipe_layout_(device_, &pl_meta, nullptr, &meta_layout_) != VK_SUCCESS) {
            return false;
        }

        if (!CreateFullscreenPipeline(kDpPackFragSpv, sizeof(kDpPackFragSpv), pack_layout_, &pack_pipe_) ||
            !CreateFullscreenPipeline(kDpMetadataFragSpv, sizeof(kDpMetadataFragSpv), meta_layout_, &meta_pipe_)) {
            return false;
        }

        VkSemaphoreCreateInfo semci{VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, nullptr, 0};
        if (pfn_create_sem_(device_, &semci, nullptr, &acquire_sem_) != VK_SUCCESS) {
            return false;
        }
        render_done_sems_.resize(sc_cnt, VK_NULL_HANDLE);
        for (uint32_t i = 0; i < sc_cnt; ++i) {
            if (pfn_create_sem_(device_, &semci, nullptr, &render_done_sems_[i]) != VK_SUCCESS) {
                return false;
            }
        }
        return true;
    }

    bool CreateFullscreenPipeline(const uint32_t* frag_spv, size_t frag_bytes,
                                  VkPipelineLayout layout, VkPipeline* out_pipe) {
        VkShaderModuleCreateInfo vs_ci{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0,
                                       sizeof(kDpFullscreenVertSpv), kDpFullscreenVertSpv};
        VkShaderModuleCreateInfo fs_ci{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0,
                                       frag_bytes, frag_spv};
        VkShaderModule vs = VK_NULL_HANDLE, fs = VK_NULL_HANDLE;
        if (pfn_create_shader_(device_, &vs_ci, nullptr, &vs) != VK_SUCCESS ||
            pfn_create_shader_(device_, &fs_ci, nullptr, &fs) != VK_SUCCESS) {
            if (vs) pfn_destroy_shader_(device_, vs, nullptr);
            if (fs) pfn_destroy_shader_(device_, fs, nullptr);
            return false;
        }

        VkPipelineShaderStageCreateInfo stages[2]{};
        stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
        stages[0].module = vs;
        stages[0].pName = "main";
        stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
        stages[1].module = fs;
        stages[1].pName = "main";

        VkPipelineVertexInputStateCreateInfo vi{
            VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
        VkPipelineInputAssemblyStateCreateInfo ia{
            VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, nullptr, 0,
            VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_FALSE};
        VkPipelineViewportStateCreateInfo vp{
            VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, nullptr, 0, 1, nullptr, 1, nullptr};
        VkPipelineRasterizationStateCreateInfo rs{
            VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
        rs.polygonMode = VK_POLYGON_MODE_FILL;
        rs.cullMode = VK_CULL_MODE_NONE;
        rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
        rs.lineWidth = 1.0f;
        VkPipelineMultisampleStateCreateInfo ms{
            VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, nullptr, 0,
            VK_SAMPLE_COUNT_1_BIT};
        VkPipelineColorBlendAttachmentState cba{};
        cba.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                             VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
        VkPipelineColorBlendStateCreateInfo cb{
            VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, nullptr, 0, VK_FALSE,
            VK_LOGIC_OP_COPY, 1, &cba};
        VkDynamicState dyn[2] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
        VkPipelineDynamicStateCreateInfo ds{
            VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, nullptr, 0, 2, dyn};

        VkGraphicsPipelineCreateInfo gpci{VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
        gpci.stageCount = 2;
        gpci.pStages = stages;
        gpci.pVertexInputState = &vi;
        gpci.pInputAssemblyState = &ia;
        gpci.pViewportState = &vp;
        gpci.pRasterizationState = &rs;
        gpci.pMultisampleState = &ms;
        gpci.pColorBlendState = &cb;
        gpci.pDynamicState = &ds;
        gpci.layout = layout;
        gpci.renderPass = render_pass_;
        gpci.subpass = 0;

        VkResult r = pfn_create_gfx_pipes_(device_, VK_NULL_HANDLE, 1, &gpci, nullptr, out_pipe);
        pfn_destroy_shader_(device_, vs, nullptr);
        pfn_destroy_shader_(device_, fs, nullptr);
        return r == VK_SUCCESS;
    }

    VkInstance instance_ = VK_NULL_HANDLE;
    VkPhysicalDevice phys_ = VK_NULL_HANDLE;
    VkDevice device_ = VK_NULL_HANDLE;
    VkQueue queue_ = VK_NULL_HANDLE;
    uint32_t queue_family_ = 0;
    VkPhysicalDeviceMemoryProperties mem_props_{};
    PFN_vkGetInstanceProcAddr pfn_get_inst_ = nullptr;
    PFN_vkGetDeviceProcAddr pfn_get_dev_ = nullptr;

    bool active_ = false;
    bool has_tried_ = false;
    std::chrono::steady_clock::time_point last_try_{};

    WaylandLeaseResult lease_{};
    VkDisplayKHR acquired_display_ = VK_NULL_HANDLE;
    VkSurfaceKHR surface_ = VK_NULL_HANDLE;
    VkSwapchainKHR swapchain_ = VK_NULL_HANDLE;
    VkFormat swap_fmt_ = VK_FORMAT_R8G8B8A8_UNORM;
    uint32_t swap_w_ = 0;
    uint32_t swap_h_ = 0;
    std::vector<VkImage> swap_images_;
    std::vector<VkImageView> swap_views_;
    std::vector<VkFramebuffer> framebuffers_;

    VkRenderPass render_pass_ = VK_NULL_HANDLE;
    VkSampler sampler_ = VK_NULL_HANDLE;
    VkBuffer meta_ubo_buf_ = VK_NULL_HANDLE;
    VkDeviceMemory meta_ubo_mem_ = VK_NULL_HANDLE;
    void* meta_ubo_mapped_ = nullptr;

    VkDescriptorSetLayout pack_dsl_ = VK_NULL_HANDLE;
    VkDescriptorSetLayout meta_dsl_ = VK_NULL_HANDLE;
    VkDescriptorPool desc_pool_ = VK_NULL_HANDLE;
    VkDescriptorSet pack_desc_l_ = VK_NULL_HANDLE;
    VkDescriptorSet pack_desc_r_ = VK_NULL_HANDLE;
    VkDescriptorSet meta_desc_top_ = VK_NULL_HANDLE;
    VkDescriptorSet meta_desc_bot_ = VK_NULL_HANDLE;
    VkPipelineLayout pack_layout_ = VK_NULL_HANDLE;
    VkPipelineLayout meta_layout_ = VK_NULL_HANDLE;
    VkPipeline pack_pipe_ = VK_NULL_HANDLE;
    VkPipeline meta_pipe_ = VK_NULL_HANDLE;

    VkSemaphore acquire_sem_ = VK_NULL_HANDLE;
    std::vector<VkSemaphore> render_done_sems_;
    std::unordered_map<VkImage, VkImageView> eye_views_;

    // Vulkan procs
    PFN_vkGetPhysicalDeviceDisplayPropertiesKHR pfn_get_disp_props_ = nullptr;
    PFN_vkGetPhysicalDeviceDisplayPlanePropertiesKHR pfn_get_disp_planes_ = nullptr;
    PFN_vkGetDisplayPlaneSupportedDisplaysKHR pfn_get_plane_displays_ = nullptr;
    PFN_vkGetDisplayModePropertiesKHR pfn_get_disp_modes_ = nullptr;
    PFN_vkCreateDisplayModeKHR pfn_create_disp_mode_ = nullptr;
    PFN_vkCreateDisplayPlaneSurfaceKHR pfn_create_display_surf_ = nullptr;
    PFN_vkDestroySurfaceKHR pfn_destroy_surface_ = nullptr;
    PFN_vkGetPhysicalDeviceSurfaceSupportKHR pfn_get_surf_support_ = nullptr;
    PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR pfn_get_surf_caps_ = nullptr;
    PFN_vkGetPhysicalDeviceSurfaceFormatsKHR pfn_get_surf_fmts_ = nullptr;
    PFN_vkGetPhysicalDeviceSurfacePresentModesKHR pfn_get_surf_present_ = nullptr;
    PFN_vkGetDrmDisplayEXT pfn_get_drm_display_ = nullptr;
    PFN_vkAcquireDrmDisplayEXT pfn_acquire_drm_display_ = nullptr;
    PFN_vkReleaseDisplayEXT pfn_release_display_ = nullptr;

    PFN_vkDeviceWaitIdle pfn_dev_wait_idle_ = nullptr;
    PFN_vkCreateSwapchainKHR pfn_create_swapchain_ = nullptr;
    PFN_vkDestroySwapchainKHR pfn_destroy_swapchain_ = nullptr;
    PFN_vkGetSwapchainImagesKHR pfn_get_swap_imgs_ = nullptr;
    PFN_vkAcquireNextImageKHR pfn_acquire_next_ = nullptr;
    PFN_vkQueuePresentKHR pfn_queue_present_ = nullptr;
    PFN_vkCreateImageView pfn_create_img_view_ = nullptr;
    PFN_vkDestroyImageView pfn_destroy_img_view_ = nullptr;
    PFN_vkCreateSampler pfn_create_sampler_ = nullptr;
    PFN_vkDestroySampler pfn_destroy_sampler_ = nullptr;
    PFN_vkCreateShaderModule pfn_create_shader_ = nullptr;
    PFN_vkDestroyShaderModule pfn_destroy_shader_ = nullptr;
    PFN_vkCreateRenderPass pfn_create_rp_ = nullptr;
    PFN_vkDestroyRenderPass pfn_destroy_rp_ = nullptr;
    PFN_vkCreateFramebuffer pfn_create_fb_ = nullptr;
    PFN_vkDestroyFramebuffer pfn_destroy_fb_ = nullptr;
    PFN_vkCreateDescriptorSetLayout pfn_create_dsl_ = nullptr;
    PFN_vkDestroyDescriptorSetLayout pfn_destroy_dsl_ = nullptr;
    PFN_vkCreateDescriptorPool pfn_create_desc_pool_ = nullptr;
    PFN_vkDestroyDescriptorPool pfn_destroy_desc_pool_ = nullptr;
    PFN_vkAllocateDescriptorSets pfn_alloc_desc_ = nullptr;
    PFN_vkUpdateDescriptorSets pfn_update_desc_ = nullptr;
    PFN_vkCreatePipelineLayout pfn_create_pipe_layout_ = nullptr;
    PFN_vkDestroyPipelineLayout pfn_destroy_pipe_layout_ = nullptr;
    PFN_vkCreateGraphicsPipelines pfn_create_gfx_pipes_ = nullptr;
    PFN_vkDestroyPipeline pfn_destroy_pipe_ = nullptr;
    PFN_vkCreateBuffer pfn_create_buf_ = nullptr;
    PFN_vkDestroyBuffer pfn_destroy_buf_ = nullptr;
    PFN_vkGetBufferMemoryRequirements pfn_get_buf_reqs_ = nullptr;
    PFN_vkAllocateMemory pfn_alloc_mem_ = nullptr;
    PFN_vkFreeMemory pfn_free_mem_ = nullptr;
    PFN_vkBindBufferMemory pfn_bind_buf_mem_ = nullptr;
    PFN_vkMapMemory pfn_map_mem_ = nullptr;
    PFN_vkUnmapMemory pfn_unmap_mem_ = nullptr;
    PFN_vkCreateSemaphore pfn_create_sem_ = nullptr;
    PFN_vkDestroySemaphore pfn_destroy_sem_ = nullptr;
    PFN_vkResetFences pfn_reset_fences_ = nullptr;
    PFN_vkResetCommandBuffer pfn_reset_cmd_buf_ = nullptr;
    PFN_vkBeginCommandBuffer pfn_begin_cmd_buf_ = nullptr;
    PFN_vkEndCommandBuffer pfn_end_cmd_buf_ = nullptr;
    PFN_vkCmdPipelineBarrier pfn_cmd_barrier_ = nullptr;
    PFN_vkCmdBeginRenderPass pfn_cmd_begin_rp_ = nullptr;
    PFN_vkCmdEndRenderPass pfn_cmd_end_rp_ = nullptr;
    PFN_vkCmdBindPipeline pfn_cmd_bind_pipe_ = nullptr;
    PFN_vkCmdBindDescriptorSets pfn_cmd_bind_desc_ = nullptr;
    PFN_vkCmdPushConstants pfn_cmd_push_const_ = nullptr;
    PFN_vkCmdSetViewport pfn_cmd_set_vp_ = nullptr;
    PFN_vkCmdSetScissor pfn_cmd_set_sc_ = nullptr;
    PFN_vkCmdDraw pfn_cmd_draw_ = nullptr;
    PFN_vkQueueSubmit pfn_queue_submit_ = nullptr;
};

} // namespace pico_dp
