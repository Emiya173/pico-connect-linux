// PICO Connect Linux OpenVR Driver (driver_pico_linux.so)
//
// Implements OpenVR:
//   - IServerTrackedDeviceProvider_004
//   - ITrackedDeviceServerDriver_005
//   - IVRDisplayComponent_003
//   - IVRDriverDirectModeComponent_009  (New SteamVR Linux Direct-Mode Capture API!)
//   - IVRIPCResourceManagerClient_003   (Vulkan OPAQUE_FD shared swapchain textures)
//   - IVRDriverInput_005
//
// Communicates with `pico-connect-linux` over Unix paths inside `$HOME/.local/share/pico-connect-linux/`
// (shared seamlessly across NixOS host, Steam bubblewrap sandbox, and uu-netns):
//   - `vr-bridge.sock`: 6DoF poses, controller inputs, FOV/IPD -> vrserver, haptics <- vrserver
//   - `vr-frames.shm`:  seqlock mmap stereo frame buffer written directly by Present()!

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <openvr_driver.h>

#include "dp_direct_output.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace {

constexpr uint32_t kBridgeMagic = 0x5049434Fu; // "PICO"
constexpr uint32_t kBridgeVersion = 4u;
constexpr uint32_t kShmMagic = 0x50564B46u;    // "PVKF"
constexpr size_t kShmHeaderSize = 128;
// 256 MiB stereo RGBA8 SHM slot (supports up to 5792x5792 per eye raw, plus GPU blit-downscale
// for even higher 6xxx/8xxx SteamVR supersampled swapchains without ever dropping frames).
constexpr size_t kShmSlotCapacity = 256u * 1024u * 1024u;
constexpr size_t kShmTotalSize = kShmHeaderSize + kShmSlotCapacity;
constexpr size_t kHandJointCount = 26;
constexpr size_t kOpenVrBoneCount = 31;

// Must match `BridgeHandData` in `src/vr/steamvr_bridge.rs` (792 bytes).
struct BridgeHandData {
    uint32_t active;
    uint32_t aim_valid;
    float aim_pos[3];
    float aim_rot[4]; // x, y, z, w
    float pinch_index;
    float pinch_middle;
    float pinch_ring;
    float pinch_little;
    float grasp_value;
    float click_strength;
    uint32_t joint_valid_mask;
    float joint_pos[kHandJointCount][3];
    float joint_rot[kHandJointCount][4]; // x, y, z, w
};
static_assert(sizeof(BridgeHandData) == 792, "BridgeHandData must be 792 bytes");

// Must match `BridgeTrackingPacket` in `src/vr/steamvr_bridge.rs` (1880 bytes).
struct BridgeTrackingPacket {
    uint32_t magic;
    uint32_t version;
    int64_t timestamp_ns;
    uint32_t hmd_active;
    float hmd_pos[3];
    float hmd_rot[4]; // x, y, z, w
    float hmd_lin_vel[3];
    float hmd_ang_vel[3];
    float ipd;
    float refresh_rate;
    uint32_t eye_width;
    uint32_t eye_height;
    uint32_t dp_mode;
    uint32_t dp_rotation;
    float left_gaze[2];
    float right_gaze[2];
    float left_fov[4];
    float right_fov[4];
    uint32_t left_active;
    float left_pos[3];
    float left_rot[4];
    float left_lin_vel[3];
    float left_ang_vel[3];
    uint32_t left_buttons;
    float left_joy_x;
    float left_joy_y;
    float left_trigger;
    float left_grip;
    uint32_t right_active;
    float right_pos[3];
    float right_rot[4];
    float right_lin_vel[3];
    float right_ang_vel[3];
    uint32_t right_buttons;
    float right_joy_x;
    float right_joy_y;
    float right_trigger;
    float right_grip;
    BridgeHandData left_hand;
    BridgeHandData right_hand;
};
static_assert(sizeof(BridgeTrackingPacket) == 1880, "BridgeTrackingPacket must be 1880 bytes");

struct BridgeHapticPacket {
    uint32_t magic;
    uint32_t side; // 1 = Left, 2 = Right
    float amplitude;
    float duration;
    float frequency;
};

struct ShmFrameHeader {
    uint32_t magic;
    uint32_t version;
    std::atomic<uint64_t> seq;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t format; // 1 = RGBA8, 2 = BGRA8
    int64_t timestamp_ns;
    uint8_t reserved[88];
};
static_assert(sizeof(ShmFrameHeader) == kShmHeaderSize, "ShmFrameHeader must be 128 bytes");

// KeyStateBitmask from ps_common.pdb
constexpr uint32_t kBtnAXClick = 1u << 0;
constexpr uint32_t kBtnAXTouch = 1u << 1;
constexpr uint32_t kBtnBYClick = 1u << 2;
constexpr uint32_t kBtnBYTouch = 1u << 3;
constexpr uint32_t kBtnRockerTouch = 1u << 4;
constexpr uint32_t kBtnRockerClick = 1u << 5;
constexpr uint32_t kBtnTriggerClick = 1u << 6;
constexpr uint32_t kBtnTriggerTouch = 1u << 7;
constexpr uint32_t kBtnHomeClick = 1u << 8;
constexpr uint32_t kBtnGripClick = 1u << 9;
constexpr uint32_t kBtnMenuClick = 1u << 12;
constexpr uint32_t kBtnThumbrestTouch = 1u << 13;

std::string GetDataDir() {
    const char* home = std::getenv("HOME");
    if (!home) home = "/tmp";
    std::string base = std::string(home) + "/.local/share/pico-connect-linux";
    ::mkdir((std::string(home) + "/.local").c_str(), 0755);
    ::mkdir((std::string(home) + "/.local/share").c_str(), 0755);
    ::mkdir(base.c_str(), 0755);
    return base;
}

std::string GetBridgeSocketPath() { return GetDataDir() + "/vr-bridge.sock"; }
std::string GetShmFramePath() { return GetDataDir() + "/vr-frames.shm"; }
std::string GetDriverConfigPath() { return GetDataDir() + "/driver-config.txt"; }

void LoadDriverDisplayConfig(uint32_t& eye_w, uint32_t& eye_h, float& fps,
                             uint32_t& dp_mode, uint32_t& dp_rotation) {
    FILE* f = std::fopen(GetDriverConfigPath().c_str(), "r");
    if (!f) return;
    char line[128]{};
    while (std::fgets(line, sizeof(line), f)) {
        uint32_t val_u = 0;
        float val_f = 0.0f;
        if (std::sscanf(line, "width=%u", &val_u) == 1 && val_u >= 320 && val_u <= 8192) {
            eye_w = val_u & ~1u;
        } else if (std::sscanf(line, "height=%u", &val_u) == 1 && val_u >= 320 && val_u <= 8192) {
            eye_h = val_u & ~1u;
        } else if (std::sscanf(line, "fps=%f", &val_f) == 1 && val_f >= 30.0f && val_f <= 144.0f) {
            fps = val_f;
        } else if (std::sscanf(line, "dp_mode=%u", &val_u) == 1 && val_u <= 3) {
            dp_mode = val_u;
        } else if (std::sscanf(line, "dp_rotation=%u", &val_u) == 1 && val_u <= 3) {
            dp_rotation = val_u;
        }
    }
    std::fclose(f);
}

int64_t NowNs() {
    auto now = std::chrono::steady_clock::now().time_since_epoch();
    return std::chrono::duration_cast<std::chrono::nanoseconds>(now).count();
}

// Convert OpenVR SwapTextureSetDesc_t::nFormat (either VkFormat on Linux or legacy DXGI_FORMAT)
// into a valid VkFormat.
VkFormat ResolveVkFormat(uint32_t fmt) {
    switch (fmt) {
        // Legacy DXGI_FORMAT values (do not collide with VK_FORMAT_R8G8B8A8_* / B8G8R8A8_*)
        case 28: return VK_FORMAT_R8G8B8A8_UNORM;       // DXGI_FORMAT_R8G8B8A8_UNORM
        case 29: return VK_FORMAT_R8G8B8A8_SRGB;        // DXGI_FORMAT_R8G8B8A8_UNORM_SRGB
        case 87: return VK_FORMAT_B8G8R8A8_UNORM;       // DXGI_FORMAT_B8G8R8A8_UNORM
        case 91: return VK_FORMAT_B8G8R8A8_SRGB;        // DXGI_FORMAT_B8G8R8A8_UNORM_SRGB
        case 10: return VK_FORMAT_R16G16B16A16_SFLOAT;  // DXGI_FORMAT_R16G16B16A16_FLOAT
        // Native VkFormat values passed by SteamVR Linux vrcompositor
        case VK_FORMAT_R8G8B8A8_UNORM:
        case VK_FORMAT_R8G8B8A8_SRGB:
        case VK_FORMAT_B8G8R8A8_UNORM:
        case VK_FORMAT_B8G8R8A8_SRGB:
        case VK_FORMAT_A8B8G8R8_UNORM_PACK32:
        case VK_FORMAT_A8B8G8R8_SRGB_PACK32:
        case VK_FORMAT_R16G16B16A16_SFLOAT:
            return static_cast<VkFormat>(fmt);
        default:
            return VK_FORMAT_R8G8B8A8_SRGB;
    }
}

bool Is4BppFormat(VkFormat f) {
    return f == VK_FORMAT_R8G8B8A8_UNORM || f == VK_FORMAT_R8G8B8A8_SRGB ||
           f == VK_FORMAT_B8G8R8A8_UNORM || f == VK_FORMAT_B8G8R8A8_SRGB ||
           f == VK_FORMAT_A8B8G8R8_UNORM_PACK32 || f == VK_FORMAT_A8B8G8R8_SRGB_PACK32;
}

bool IsBgraFormat(VkFormat f) {
    return f == VK_FORMAT_B8G8R8A8_UNORM || f == VK_FORMAT_B8G8R8A8_SRGB;
}

int32_t ClampCoord(float norm, uint32_t dim) {
    float c = std::clamp(norm, 0.0f, 1.0f);
    return static_cast<int32_t>(std::lround(c * static_cast<float>(dim)));
}

vr::DriverPose_t MakePose(bool active, const float pos[3], const float rot[4],
                          const float lin[3], const float ang[3]) {
    vr::DriverPose_t pose{};
    pose.poseIsValid = true;
    pose.result = vr::TrackingResult_Running_OK;
    pose.deviceIsConnected = true;
    pose.willDriftInYaw = false;
    pose.shouldApplyHeadModel = false;

    pose.qWorldFromDriverRotation = {1.0, 0.0, 0.0, 0.0};
    pose.qDriverFromHeadRotation = {1.0, 0.0, 0.0, 0.0};

    if (active) {
        pose.vecPosition[0] = pos[0];
        pose.vecPosition[1] = pos[1];
        pose.vecPosition[2] = pos[2];
        // OpenVR HmdQuaternion_t is {w, x, y, z}, PICO protobuf is [x, y, z, w]
        pose.qRotation.w = rot[3];
        pose.qRotation.x = rot[0];
        pose.qRotation.y = rot[1];
        pose.qRotation.z = rot[2];
        pose.vecVelocity[0] = lin[0];
        pose.vecVelocity[1] = lin[1];
        pose.vecVelocity[2] = lin[2];
        pose.vecAngularVelocity[0] = ang[0];
        pose.vecAngularVelocity[1] = ang[1];
        pose.vecAngularVelocity[2] = ang[2];
    } else {
        pose.vecPosition[1] = 1.6;
        pose.qRotation = {1.0, 0.0, 0.0, 0.0};
    }
    return pose;
}

// Lightweight Vulkan importer + stereo frame copier for SteamVR Linux Direct Mode
// (`IVRDriverDirectModeComponent_009` + `IVRIPCResourceManagerClient_003`).
class LinuxDirectModeVulkan {
public:
    struct ImportedTex {
        vr::SharedTextureHandle_t handle = 0;
        VkImage image = VK_NULL_HANDLE;
        VkDeviceMemory memory = VK_NULL_HANDLE;
        uint32_t width = 0;
        uint32_t height = 0;
        VkFormat format = VK_FORMAT_R8G8B8A8_SRGB;
        uint32_t pid = 0;
    };

    struct SwapSet {
        uint32_t pid = 0;
        vr::SharedTextureHandle_t handles[3] = {0, 0, 0};
        uint32_t next_index = 0;
    };

    struct SubmittedLayer {
        vr::SharedTextureHandle_t left = 0;
        vr::SharedTextureHandle_t right = 0;
        vr::VRTextureBounds_t left_bounds{0.0f, 0.0f, 1.0f, 1.0f};
        vr::VRTextureBounds_t right_bounds{0.0f, 0.0f, 1.0f, 1.0f};
    };

    bool Init() {
        std::lock_guard<std::mutex> lk(mu_);
        if (ready_) return true;
        if (!InitLocked()) {
            ShutdownLocked();
            return false;
        }
        return true;
    }

    void Shutdown() {
        std::lock_guard<std::mutex> lk(mu_);
        ShutdownLocked();
    }

    bool IsReady() const { return ready_; }
    void SetTargetEyeSize(uint32_t w, uint32_t h) {
        if (w >= 320 && w <= 8192 && h >= 320 && h <= 8192) {
            target_eye_w_.store(w & ~1u, std::memory_order_relaxed);
            target_eye_h_.store(h & ~1u, std::memory_order_relaxed);
        }
    }
    void SetDpState(uint32_t dp_mode, uint32_t dp_rotation,
                    const pico_dp::DpEyeMetadata& left_meta,
                    const pico_dp::DpEyeMetadata& right_meta) {
        std::lock_guard<std::mutex> lk(dp_meta_mu_);
        dp_mode_ = dp_mode;
        dp_rotation_ = dp_rotation;
        dp_meta_left_ = left_meta;
        dp_meta_right_ = right_meta;
    }
    bool HasAdapterLuid(uint64_t* out_luid) const {
        if (has_luid_ && out_luid) {
            *out_luid = adapter_luid_;
            return true;
        }
        return false;
    }

    void CreateSwapTextureSet(
        uint32_t unPid,
        const vr::IVRDriverDirectModeComponent::SwapTextureSetDesc_t* pDesc,
        vr::IVRDriverDirectModeComponent::SwapTextureSet_t* pOut) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!ready_ || !pDesc || !pOut) return;
        for (int i = 0; i < 3; ++i) pOut->rSharedTextureHandles[i] = 0;
        pOut->unTextureFlags = 0;

        auto* ipc = vr::VRIPCResourceManager();
        if (!ipc) return;

        VkFormat vk_fmt = ResolveVkFormat(pDesc->nFormat);
        SwapSet set{};
        set.pid = unPid;
        set.next_index = 0;
        bool all_ok = true;

        for (int i = 0; i < 3; ++i) {
            vr::SharedTextureHandle_t h = 0;
            bool ok = ipc->NewSharedVulkanImage(
                static_cast<uint32_t>(vk_fmt),
                pDesc->nWidth,
                pDesc->nHeight,
                true,  // bRenderable
                false, // bMappable
                false, // bComputeAccess
                1,     // unMipLevels
                1,     // unArrayLayerCount
                0,     // unAdditionalVkCreateFlags
                VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                    VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                &h);
            if (!ok || h == 0) {
                all_ok = false;
                break;
            }
            uint64_t ipc_handle = 0;
            int fd = -1;
            if (!ipc->RefResource(h, &ipc_handle) || !ipc->ReceiveSharedFd(ipc_handle, &fd) || fd < 0) {
                if (fd >= 0) ::close(fd);
                ipc->UnrefResource(h);
                all_ok = false;
                break;
            }

            ImportedTex tex{};
            if (!ImportOpaqueFdImageLocked(h, fd, pDesc->nWidth, pDesc->nHeight, vk_fmt, unPid, &tex)) {
                if (fd >= 0) ::close(fd);
                ipc->UnrefResource(h);
                all_ok = false;
                break;
            }
            textures_[h] = tex;
            set.handles[i] = h;
            pOut->rSharedTextureHandles[i] = h;
        }

        if (!all_ok) {
            for (int i = 0; i < 3; ++i) {
                if (set.handles[i] != 0) {
                    DestroySingleTextureLocked(set.handles[i]);
                }
                pOut->rSharedTextureHandles[i] = 0;
            }
            return;
        }

        swap_sets_.push_back(set);
    }

    void DestroySwapTextureSet(vr::SharedTextureHandle_t h) {
        std::lock_guard<std::mutex> lk(mu_);
        if (h == 0) return;
        if (fence_in_flight_ && device_ && fence_ && pfn_wait_fences_) {
            pfn_wait_fences_(device_, 1, &fence_, VK_TRUE, UINT64_MAX);
            fence_in_flight_ = false;
        }
        auto it = std::find_if(swap_sets_.begin(), swap_sets_.end(), [h](const SwapSet& s) {
            return s.handles[0] == h || s.handles[1] == h || s.handles[2] == h;
        });
        if (it == swap_sets_.end()) return;
        for (auto sh : it->handles) {
            DestroySingleTextureLocked(sh);
        }
        swap_sets_.erase(it);
    }

    void DestroyAllSwapTextureSets(uint32_t pid) {
        std::lock_guard<std::mutex> lk(mu_);
        if (fence_in_flight_ && device_ && fence_ && pfn_wait_fences_) {
            pfn_wait_fences_(device_, 1, &fence_, VK_TRUE, UINT64_MAX);
            fence_in_flight_ = false;
        }
        for (auto it = swap_sets_.begin(); it != swap_sets_.end();) {
            if (it->pid == pid) {
                for (auto sh : it->handles) {
                    DestroySingleTextureLocked(sh);
                }
                it = swap_sets_.erase(it);
            } else {
                ++it;
            }
        }
    }

    void GetNextSwapTextureSetIndex(vr::SharedTextureHandle_t handles[2], uint32_t (*pIndices)[2]) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!pIndices) return;
        for (int eye = 0; eye < 2; ++eye) {
            if (handles[eye] == 0) {
                (*pIndices)[eye] = 0;
                continue;
            }
            uint32_t idx = 0;
            for (auto& s : swap_sets_) {
                if (s.handles[0] == handles[eye] || s.handles[1] == handles[eye] ||
                    s.handles[2] == handles[eye]) {
                    idx = s.next_index;
                    s.next_index = (s.next_index + 1) % 3;
                    break;
                }
            }
            (*pIndices)[eye] = idx;
        }
    }

    void SubmitLayer(const vr::IVRDriverDirectModeComponent::SubmitLayerPerEye_t (&perEye)[2]) {
        std::lock_guard<std::mutex> lk(mu_);
        if (submitted_layers_.size() >= 8) return;
        if (perEye[0].hTexture == 0 && perEye[1].hTexture == 0) return;
        SubmittedLayer layer{};
        layer.left = perEye[0].hTexture;
        layer.right = perEye[1].hTexture;
        layer.left_bounds = perEye[0].bounds;
        layer.right_bounds = perEye[1].bounds;
        submitted_layers_.push_back(layer);
    }

    void Present() {
        std::lock_guard<std::mutex> lk(mu_);
        auto layers = std::move(submitted_layers_);
        submitted_layers_.clear();

        if (!ready_ || layers.empty()) return;

        // Wait for any previous in-flight GPU work before touching cmd_buf_/fence_/staging
        if (fence_in_flight_) {
            if (pfn_wait_fences_(device_, 1, &fence_, VK_TRUE, UINT64_MAX) != VK_SUCCESS) {
                return;
            }
            fence_in_flight_ = false;
        }

        // Select the primary layer that has valid imported textures for both eyes
        const SubmittedLayer* active = nullptr;
        const ImportedTex* tl = nullptr;
        const ImportedTex* tr = nullptr;
        for (const auto& layer : layers) {
            auto it_l = textures_.find(layer.left);
            auto it_r = textures_.find(layer.right);
            if (it_l != textures_.end() && it_r != textures_.end()) {
                active = &layer;
                tl = &it_l->second;
                tr = &it_r->second;
                break;
            }
        }
        if (!active || !tl || !tr) return;

        // Zero-copy Linux DP-VR Direct Mode path: render directly into DisplayPort 5176x2804@90Hz
        // swapchain with official AADT packing + 457-bit in-frame metadata (bypasses SHM & NVENC!).
        uint32_t cur_dp_mode = 0;
        uint32_t cur_dp_rot = 0;
        pico_dp::DpEyeMetadata cur_meta_l{};
        pico_dp::DpEyeMetadata cur_meta_r{};
        {
            std::lock_guard<std::mutex> dlk(dp_meta_mu_);
            cur_dp_mode = dp_mode_;
            cur_dp_rot = dp_rotation_;
            cur_meta_l = dp_meta_left_;
            cur_meta_r = dp_meta_right_;
        }
        if (cur_dp_mode > 0 && has_graphics_queue_) {
            if (dp_out_.EnsureActive()) {
                uint32_t fidx = ++dp_frame_index_;
                cur_meta_l.frame_index = fidx;
                cur_meta_r.frame_index = fidx;
                if (dp_out_.PresentDirect(cmd_buf_, fence_,
                                          tl->image, tl->format, active->left_bounds,
                                          tr->image, tr->format, active->right_bounds,
                                          cur_meta_l, cur_meta_r,
                                          static_cast<int32_t>(cur_dp_mode),
                                          static_cast<int32_t>(cur_dp_rot))) {
                    fence_in_flight_ = true;
                    return;
                }
            }
            // In DP-VR mode no streaming video channels exist; skip SHM copy while waiting for DP cable.
            return;
        } else if (dp_out_.IsActive()) {
            dp_out_.Shutdown();
        }
        if (!shm_ptr_) return;

        auto span_dim = [](uint32_t full, float mn, float mx) -> uint32_t {
            float span = std::fabs(std::clamp(mx, 0.0f, 1.0f) - std::clamp(mn, 0.0f, 1.0f));
            if (span < 1e-4f) return full;
            return std::max<uint32_t>(4u, static_cast<uint32_t>(std::lround(span * static_cast<float>(full))));
        };
        uint32_t l_w = span_dim(tl->width, active->left_bounds.uMin, active->left_bounds.uMax);
        uint32_t l_h = span_dim(tl->height, active->left_bounds.vMin, active->left_bounds.vMax);
        uint32_t r_w = span_dim(tr->width, active->right_bounds.uMin, active->right_bounds.uMax);
        uint32_t r_h = span_dim(tr->height, active->right_bounds.vMin, active->right_bounds.vMax);
        uint32_t src_eye_w = std::min(l_w, r_w);
        uint32_t src_eye_h = std::min(l_h, r_h);
        if (src_eye_w < 4 || src_eye_h < 4) return;

        // If SteamVR renders above our encoder's target resolution (e.g. 6xxx+ per-eye SSAA),
        // downscale on the GPU via vkCmdBlitImage before PCIe readback so bandwidth stays fast.
        uint32_t eye_w = src_eye_w;
        uint32_t eye_h = src_eye_h;
        const uint32_t tgt_w = target_eye_w_.load(std::memory_order_relaxed);
        const uint32_t tgt_h = target_eye_h_.load(std::memory_order_relaxed);
        if (tgt_w >= 320 && tgt_h >= 320 && (eye_w > tgt_w || eye_h > tgt_h)) {
            eye_w = std::min(eye_w, tgt_w) & ~1u;
            eye_h = std::min(eye_h, tgt_h) & ~1u;
        }
        size_t bytes = static_cast<size_t>(eye_w) * 2u * 4u * static_cast<size_t>(eye_h);
        if (bytes > kShmSlotCapacity) {
            double scale = std::sqrt(static_cast<double>(kShmSlotCapacity) / static_cast<double>(bytes));
            eye_w = std::max<uint32_t>(4u, static_cast<uint32_t>(std::floor(eye_w * scale)) & ~1u);
            eye_h = std::max<uint32_t>(4u, static_cast<uint32_t>(std::floor(eye_h * scale)) & ~1u);
            bytes = static_cast<size_t>(eye_w) * 2u * 4u * static_cast<size_t>(eye_h);
        }
        uint32_t total_w = eye_w * 2u;
        uint32_t stride = total_w * 4u;
        if (eye_w < 4 || eye_h < 4 || bytes > kShmSlotCapacity) return;

        // Determine if we must blit-convert into our RGBA8 resolve image (for R16G16B16A16_SFLOAT,
        // non-identity UV bounds / vertical flips, GPU downscaling, shared SBS texture, or mismatched formats).
        auto is_identity_bounds = [](const vr::VRTextureBounds_t& b) {
            return std::fabs(b.uMin - 0.0f) < 1e-4f && std::fabs(b.uMax - 1.0f) < 1e-4f &&
                   std::fabs(b.vMin - 0.0f) < 1e-4f && std::fabs(b.vMax - 1.0f) < 1e-4f;
        };
        const bool same_image = (tl->image == tr->image);
        const bool resized = (eye_w != src_eye_w) || (eye_h != src_eye_h);
        const bool need_blit =
            same_image || resized ||
            !Is4BppFormat(tl->format) || !Is4BppFormat(tr->format) ||
            (IsBgraFormat(tl->format) != IsBgraFormat(tr->format)) ||
            !is_identity_bounds(active->left_bounds) || !is_identity_bounds(active->right_bounds);

        const bool use_blit = need_blit && has_graphics_queue_ && pfn_cmd_blit_img_ &&
                              EnsureResolveImageLocked(total_w, eye_h);
        if (!use_blit && (resized || !Is4BppFormat(tl->format) || !Is4BppFormat(tr->format))) {
            // Never fall back to a 4-BPP direct copy for resized or non-4BPP textures
            return;
        }
        if (!use_blit && (eye_w > tl->width || eye_h > tl->height || eye_w > tr->width || eye_h > tr->height)) {
            return;
        }

        if (!EnsureStagingLocked(bytes)) return;

        pfn_reset_fences_(device_, 1, &fence_);
        pfn_reset_cmd_buf_(cmd_buf_, 0);

        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        pfn_begin_cmd_buf_(cmd_buf_, &bi);

        // Cross-process OPAQUE_FD acquire + transition to TRANSFER_SRC_OPTIMAL (deduplicated if same image)
        const uint32_t barrier_count = same_image ? 1u : 2u;
        VkImageMemoryBarrier to_src[2]{};
        VkImage imgs[2] = {tl->image, tr->image};
        for (uint32_t i = 0; i < barrier_count; ++i) {
            to_src[i].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            to_src[i].srcAccessMask = 0;
            to_src[i].dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
            to_src[i].oldLayout = VK_IMAGE_LAYOUT_GENERAL;
            to_src[i].newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
            to_src[i].srcQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL;
            to_src[i].dstQueueFamilyIndex = queue_family_;
            to_src[i].image = imgs[i];
            to_src[i].subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        }
        pfn_cmd_barrier_(cmd_buf_, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, barrier_count, to_src);

        uint32_t out_shm_format = 1u; // RGBA8
        if (use_blit) {
            VkImageMemoryBarrier res_to_dst{};
            res_to_dst.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            res_to_dst.srcAccessMask = 0;
            res_to_dst.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            res_to_dst.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
            res_to_dst.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
            res_to_dst.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            res_to_dst.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            res_to_dst.image = resolve_img_;
            res_to_dst.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            pfn_cmd_barrier_(cmd_buf_, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                             VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 1, &res_to_dst);

            auto make_blit = [](uint32_t sw, uint32_t sh, const vr::VRTextureBounds_t& b,
                                int32_t dx0, int32_t dx1, int32_t dy1) {
                VkImageBlit blit{};
                blit.srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
                blit.srcOffsets[0] = {ClampCoord(b.uMin, sw), ClampCoord(b.vMin, sh), 0};
                blit.srcOffsets[1] = {ClampCoord(b.uMax, sw), ClampCoord(b.vMax, sh), 1};
                if (blit.srcOffsets[0].x == blit.srcOffsets[1].x) {
                    blit.srcOffsets[0].x = 0;
                    blit.srcOffsets[1].x = static_cast<int32_t>(sw);
                }
                if (blit.srcOffsets[0].y == blit.srcOffsets[1].y) {
                    blit.srcOffsets[0].y = 0;
                    blit.srcOffsets[1].y = static_cast<int32_t>(sh);
                }
                blit.dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
                blit.dstOffsets[0] = {dx0, 0, 0};
                blit.dstOffsets[1] = {dx1, dy1, 1};
                return blit;
            };

            VkImageBlit bl_l = make_blit(tl->width, tl->height, active->left_bounds,
                                         0, static_cast<int32_t>(eye_w), static_cast<int32_t>(eye_h));
            pfn_cmd_blit_img_(cmd_buf_, tl->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                              resolve_img_, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                              1, &bl_l, VK_FILTER_LINEAR);

            VkImageBlit bl_r = make_blit(tr->width, tr->height, active->right_bounds,
                                         static_cast<int32_t>(eye_w), static_cast<int32_t>(total_w),
                                         static_cast<int32_t>(eye_h));
            pfn_cmd_blit_img_(cmd_buf_, tr->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                              resolve_img_, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                              1, &bl_r, VK_FILTER_LINEAR);

            VkImageMemoryBarrier res_to_src{};
            res_to_src.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            res_to_src.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            res_to_src.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
            res_to_src.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
            res_to_src.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
            res_to_src.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            res_to_src.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            res_to_src.image = resolve_img_;
            res_to_src.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            pfn_cmd_barrier_(cmd_buf_, VK_PIPELINE_STAGE_TRANSFER_BIT,
                             VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 1, &res_to_src);

            VkBufferImageCopy reg{};
            reg.bufferOffset = 0;
            reg.bufferRowLength = total_w;
            reg.bufferImageHeight = eye_h;
            reg.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            reg.imageExtent = {total_w, eye_h, 1};
            pfn_cmd_copy_img_to_buf_(cmd_buf_, resolve_img_, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                                     staging_buf_, 1, &reg);
            out_shm_format = 1u; // resolve_img_ is always VK_FORMAT_R8G8B8A8_UNORM
        } else {
            // Direct 4-BPP copy: Left eye to [0..eye_w) and Right eye to [eye_w..2*eye_w)
            VkBufferImageCopy reg_l{};
            reg_l.bufferOffset = 0;
            reg_l.bufferRowLength = total_w;
            reg_l.bufferImageHeight = eye_h;
            reg_l.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            reg_l.imageExtent = {eye_w, eye_h, 1};
            pfn_cmd_copy_img_to_buf_(cmd_buf_, tl->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                                     staging_buf_, 1, &reg_l);

            VkBufferImageCopy reg_r = reg_l;
            reg_r.bufferOffset = static_cast<VkDeviceSize>(eye_w) * 4;
            pfn_cmd_copy_img_to_buf_(cmd_buf_, tr->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                                     staging_buf_, 1, &reg_r);
            out_shm_format = IsBgraFormat(tl->format) ? 2u : 1u;
        }

        // Release back to VK_QUEUE_FAMILY_EXTERNAL / GENERAL layout for vrcompositor
        VkImageMemoryBarrier to_gen[2]{};
        for (uint32_t i = 0; i < barrier_count; ++i) {
            to_gen[i].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            to_gen[i].srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
            to_gen[i].dstAccessMask = 0;
            to_gen[i].oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
            to_gen[i].newLayout = VK_IMAGE_LAYOUT_GENERAL;
            to_gen[i].srcQueueFamilyIndex = queue_family_;
            to_gen[i].dstQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL;
            to_gen[i].image = imgs[i];
            to_gen[i].subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        }
        pfn_cmd_barrier_(cmd_buf_, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 0, nullptr, barrier_count, to_gen);

        pfn_end_cmd_buf_(cmd_buf_);

        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cmd_buf_;
        if (pfn_queue_submit_(queue_, 1, &si, fence_) != VK_SUCCESS) return;
        fence_in_flight_ = true;

        if (pfn_wait_fences_(device_, 1, &fence_, VK_TRUE, 200'000'000ULL) != VK_SUCCESS) {
            // Keep fence_in_flight_ = true so next Present waits UINT64_MAX before resetting!
            return;
        }
        fence_in_flight_ = false;

        // Publish stereo frame into vr-frames.shm using parity-normalized seqlock
        auto* hdr = reinterpret_cast<ShmFrameHeader*>(shm_ptr_);
        hdr->magic = kShmMagic;
        hdr->version = 1;
        uint64_t seq = (hdr->seq.load(std::memory_order_relaxed) + 1ULL) & ~1ULL;
        hdr->seq.store(seq + 1, std::memory_order_release); // odd = writing
        std::atomic_thread_fence(std::memory_order_release);
        hdr->width = total_w;
        hdr->height = eye_h;
        hdr->stride = stride;
        hdr->format = out_shm_format;
        hdr->timestamp_ns = NowNs();
        std::memcpy(shm_ptr_ + kShmHeaderSize, staging_mapped_, bytes);
        hdr->seq.store(seq + 2, std::memory_order_release); // even = stable
    }

private:
    bool InitLocked() {
        OpenShm();

        vk_lib_ = ::dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
        if (!vk_lib_) return false;
        pfn_get_inst_ = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
            ::dlsym(vk_lib_, "vkGetInstanceProcAddr"));
        if (!pfn_get_inst_) return false;

        auto pfn_create_inst = reinterpret_cast<PFN_vkCreateInstance>(
            pfn_get_inst_(VK_NULL_HANDLE, "vkCreateInstance"));
        if (!pfn_create_inst) return false;

        VkApplicationInfo app{};
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "pico_connect_linux_driver";
        app.apiVersion = VK_API_VERSION_1_1;

        auto pfn_enum_inst_ext = reinterpret_cast<PFN_vkEnumerateInstanceExtensionProperties>(
            pfn_get_inst_(VK_NULL_HANDLE, "vkEnumerateInstanceExtensionProperties"));
        std::vector<const char*> inst_exts;
        auto try_add_inst_ext = [&](const char* name) {
            if (!pfn_enum_inst_ext) return;
            uint32_t cnt = 0;
            if (pfn_enum_inst_ext(nullptr, &cnt, nullptr) != VK_SUCCESS || cnt == 0) return;
            std::vector<VkExtensionProperties> props(cnt);
            pfn_enum_inst_ext(nullptr, &cnt, props.data());
            for (const auto& p : props) {
                if (std::strcmp(p.extensionName, name) == 0) {
                    inst_exts.push_back(name);
                    return;
                }
            }
        };
        try_add_inst_ext(VK_KHR_EXTERNAL_MEMORY_CAPABILITIES_EXTENSION_NAME);
        try_add_inst_ext(VK_KHR_SURFACE_EXTENSION_NAME);
        try_add_inst_ext(VK_KHR_DISPLAY_EXTENSION_NAME);
        try_add_inst_ext(VK_EXT_DIRECT_MODE_DISPLAY_EXTENSION_NAME);
        try_add_inst_ext(VK_EXT_ACQUIRE_DRM_DISPLAY_EXTENSION_NAME);

        VkInstanceCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ici.pApplicationInfo = &app;
        ici.enabledExtensionCount = static_cast<uint32_t>(inst_exts.size());
        ici.ppEnabledExtensionNames = inst_exts.empty() ? nullptr : inst_exts.data();

        if (pfn_create_inst(&ici, nullptr, &instance_) != VK_SUCCESS) {
            ici.enabledExtensionCount = 0;
            ici.ppEnabledExtensionNames = nullptr;
            if (pfn_create_inst(&ici, nullptr, &instance_) != VK_SUCCESS) {
                return false;
            }
        }

        LoadInstanceProcs();
        if (!pfn_enum_phys_ || !pfn_create_device_ || !pfn_get_dev_proc_) {
            return false;
        }

        uint32_t gpu_count = 0;
        pfn_enum_phys_(instance_, &gpu_count, nullptr);
        if (gpu_count == 0) return false;
        std::vector<VkPhysicalDevice> gpus(gpu_count);
        pfn_enum_phys_(instance_, &gpu_count, gpus.data());

        // Prefer discrete GPU (e.g. NVIDIA RTX 4090)
        phys_ = gpus[0];
        for (auto g : gpus) {
            VkPhysicalDeviceProperties props{};
            pfn_get_phys_props_(g, &props);
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) {
                phys_ = g;
                break;
            }
        }

        // Capture adapter LUID if available so vrcompositor matches our GPU
        if (pfn_get_phys_props2_) {
            VkPhysicalDeviceIDProperties id_props{};
            id_props.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES;
            VkPhysicalDeviceProperties2 props2{};
            props2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
            props2.pNext = &id_props;
            pfn_get_phys_props2_(phys_, &props2);
            if (id_props.deviceLUIDValid) {
                std::memcpy(&adapter_luid_, id_props.deviceLUID, sizeof(adapter_luid_));
                has_luid_ = true;
            }
        }

        pfn_get_mem_props_(phys_, &mem_props_);

        uint32_t qf_count = 0;
        pfn_get_qf_props_(phys_, &qf_count, nullptr);
        std::vector<VkQueueFamilyProperties> qfs(qf_count);
        pfn_get_qf_props_(phys_, &qf_count, qfs.data());
        queue_family_ = 0;
        has_graphics_queue_ = false;
        for (uint32_t i = 0; i < qf_count; ++i) {
            if (qfs[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) {
                queue_family_ = i;
                has_graphics_queue_ = true;
                break;
            }
        }
        if (!has_graphics_queue_) {
            for (uint32_t i = 0; i < qf_count; ++i) {
                if (qfs[i].queueFlags & VK_QUEUE_TRANSFER_BIT) {
                    queue_family_ = i;
                    break;
                }
            }
        }

        float prio = 1.0f;
        VkDeviceQueueCreateInfo qci{};
        qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qci.queueFamilyIndex = queue_family_;
        qci.queueCount = 1;
        qci.pQueuePriorities = &prio;

        std::vector<const char*> dev_exts = {
            VK_KHR_EXTERNAL_MEMORY_EXTENSION_NAME,
            VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
        };
        if (auto pfn_enum_dev_ext = reinterpret_cast<PFN_vkEnumerateDeviceExtensionProperties>(
                pfn_get_inst_(instance_, "vkEnumerateDeviceExtensionProperties"))) {
            uint32_t cnt = 0;
            if (pfn_enum_dev_ext(phys_, nullptr, &cnt, nullptr) == VK_SUCCESS && cnt > 0) {
                std::vector<VkExtensionProperties> props(cnt);
                pfn_enum_dev_ext(phys_, nullptr, &cnt, props.data());
                for (const auto& p : props) {
                    if (std::strcmp(p.extensionName, VK_KHR_SWAPCHAIN_EXTENSION_NAME) == 0) {
                        dev_exts.push_back(VK_KHR_SWAPCHAIN_EXTENSION_NAME);
                        break;
                    }
                }
            }
        }
        VkDeviceCreateInfo dci{};
        dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        dci.queueCreateInfoCount = 1;
        dci.pQueueCreateInfos = &qci;
        dci.enabledExtensionCount = static_cast<uint32_t>(dev_exts.size());
        dci.ppEnabledExtensionNames = dev_exts.data();

        if (pfn_create_device_(phys_, &dci, nullptr, &device_) != VK_SUCCESS) {
            return false;
        }

        LoadDeviceProcs();
        if (!pfn_create_image_ || !pfn_alloc_mem_ || !pfn_bind_img_mem_ || !pfn_queue_submit_) {
            return false;
        }

        pfn_get_dev_queue_(device_, queue_family_, 0, &queue_);

        VkCommandPoolCreateInfo cpci{};
        cpci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        cpci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        cpci.queueFamilyIndex = queue_family_;
        if (pfn_create_cmd_pool_(device_, &cpci, nullptr, &cmd_pool_) != VK_SUCCESS) {
            return false;
        }

        VkCommandBufferAllocateInfo cbai{};
        cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        cbai.commandPool = cmd_pool_;
        cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        cbai.commandBufferCount = 1;
        if (pfn_alloc_cmd_buf_(device_, &cbai, &cmd_buf_) != VK_SUCCESS) {
            return false;
        }

        VkFenceCreateInfo fci{};
        fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        if (pfn_create_fence_(device_, &fci, nullptr, &fence_) != VK_SUCCESS) {
            return false;
        }

        dp_out_.BindVulkan(instance_, phys_, device_, queue_, queue_family_, mem_props_,
                           pfn_get_inst_, pfn_get_dev_proc_);
        ready_ = true;
        return true;
    }

    void ShutdownLocked() {
        if (device_ && pfn_dev_wait_idle_) {
            pfn_dev_wait_idle_(device_);
        }
        fence_in_flight_ = false;
        dp_out_.Shutdown();
        DestroyAllTexturesLocked();
        DestroyResolveImageLocked();
        DestroyStagingLocked();
        if (device_) {
            if (fence_ && pfn_destroy_fence_) pfn_destroy_fence_(device_, fence_, nullptr);
            if (cmd_pool_ && pfn_destroy_cmd_pool_) pfn_destroy_cmd_pool_(device_, cmd_pool_, nullptr);
            if (pfn_destroy_device_) pfn_destroy_device_(device_, nullptr);
            device_ = VK_NULL_HANDLE;
            fence_ = VK_NULL_HANDLE;
            cmd_pool_ = VK_NULL_HANDLE;
            cmd_buf_ = VK_NULL_HANDLE;
        }
        if (instance_ && pfn_destroy_instance_) {
            pfn_destroy_instance_(instance_, nullptr);
            instance_ = VK_NULL_HANDLE;
        }
        if (shm_ptr_) {
            ::munmap(shm_ptr_, kShmTotalSize);
            shm_ptr_ = nullptr;
        }
        if (shm_fd_ >= 0) {
            ::close(shm_fd_);
            shm_fd_ = -1;
        }
        if (vk_lib_) {
            ::dlclose(vk_lib_);
            vk_lib_ = nullptr;
        }
        ready_ = false;
    }

    void OpenShm() {
        std::string path = GetShmFramePath();
        shm_fd_ = ::open(path.c_str(), O_RDWR | O_CREAT, 0666);
        if (shm_fd_ < 0) return;
        if (::ftruncate(shm_fd_, static_cast<off_t>(kShmTotalSize)) != 0) {
            ::close(shm_fd_);
            shm_fd_ = -1;
            return;
        }
        void* p = ::mmap(nullptr, kShmTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd_, 0);
        if (p == MAP_FAILED) {
            ::close(shm_fd_);
            shm_fd_ = -1;
            return;
        }
        shm_ptr_ = static_cast<uint8_t*>(p);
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

    bool ImportOpaqueFdImageLocked(vr::SharedTextureHandle_t handle, int& fd, uint32_t w, uint32_t h,
                                   VkFormat fmt, uint32_t pid, ImportedTex* out) {
        VkExternalMemoryImageCreateInfo ext_info{};
        ext_info.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
        ext_info.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;

        VkImageCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ici.pNext = &ext_info;
        ici.imageType = VK_IMAGE_TYPE_2D;
        ici.format = fmt;
        ici.extent = {w, h, 1};
        ici.mipLevels = 1;
        ici.arrayLayers = 1;
        ici.samples = VK_SAMPLE_COUNT_1_BIT;
        ici.tiling = VK_IMAGE_TILING_OPTIMAL;
        ici.usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                    VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
        ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

        VkImage img = VK_NULL_HANDLE;
        if (pfn_create_image_(device_, &ici, nullptr, &img) != VK_SUCCESS) {
            return false;
        }

        VkMemoryRequirements req{};
        pfn_get_img_mem_reqs_(device_, img, &req);
        uint32_t mem_type = FindMemoryType(req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mem_type == UINT32_MAX) {
            mem_type = FindMemoryType(req.memoryTypeBits, 0);
        }
        if (mem_type == UINT32_MAX) {
            pfn_destroy_image_(device_, img, nullptr);
            return false;
        }

        // Dedicated allocation is critical on NVIDIA proprietary drivers for OPAQUE_FD images!
        VkMemoryDedicatedAllocateInfo ded_info{};
        ded_info.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
        ded_info.image = img;

        VkImportMemoryFdInfoKHR imp_info{};
        imp_info.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR;
        imp_info.pNext = &ded_info;
        imp_info.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT;
        imp_info.fd = fd;

        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.pNext = &imp_info;
        mai.allocationSize = req.size;
        mai.memoryTypeIndex = mem_type;

        VkDeviceMemory mem = VK_NULL_HANDLE;
        if (pfn_alloc_mem_(device_, &mai, nullptr, &mem) != VK_SUCCESS) {
            pfn_destroy_image_(device_, img, nullptr);
            return false;
        }
        // Vulkan now owns `fd` — clear caller's handle so it can never be double-closed!
        fd = -1;

        if (pfn_bind_img_mem_(device_, img, mem, 0) != VK_SUCCESS) {
            pfn_free_mem_(device_, mem, nullptr);
            pfn_destroy_image_(device_, img, nullptr);
            return false;
        }

        out->handle = handle;
        out->image = img;
        out->memory = mem;
        out->width = w;
        out->height = h;
        out->format = fmt;
        out->pid = pid;
        return true;
    }

    void DestroySingleTextureLocked(vr::SharedTextureHandle_t h) {
        if (h == 0) return;
        auto it = textures_.find(h);
        if (it != textures_.end()) {
            dp_out_.NotifyImportedImageDestroyed(it->second.image);
            if (device_) {
                if (it->second.image && pfn_destroy_image_)
                    pfn_destroy_image_(device_, it->second.image, nullptr);
                if (it->second.memory && pfn_free_mem_)
                    pfn_free_mem_(device_, it->second.memory, nullptr);
            }
            textures_.erase(it);
        }
        if (auto* ipc = vr::VRIPCResourceManager()) {
            ipc->UnrefResource(h);
        }
    }

    void DestroyAllTexturesLocked() {
        auto* ipc = vr::VRIPCResourceManager();
        for (auto& [h, tex] : textures_) {
            dp_out_.NotifyImportedImageDestroyed(tex.image);
            if (device_) {
                if (tex.image && pfn_destroy_image_) pfn_destroy_image_(device_, tex.image, nullptr);
                if (tex.memory && pfn_free_mem_) pfn_free_mem_(device_, tex.memory, nullptr);
            }
            if (ipc && h != 0) {
                ipc->UnrefResource(h);
            }
        }
        textures_.clear();
        swap_sets_.clear();
    }

    bool EnsureResolveImageLocked(uint32_t w, uint32_t h) {
        if (resolve_img_ != VK_NULL_HANDLE && resolve_w_ == w && resolve_h_ == h) {
            return true;
        }
        DestroyResolveImageLocked();

        VkImageCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ici.imageType = VK_IMAGE_TYPE_2D;
        ici.format = VK_FORMAT_R8G8B8A8_UNORM;
        ici.extent = {w, h, 1};
        ici.mipLevels = 1;
        ici.arrayLayers = 1;
        ici.samples = VK_SAMPLE_COUNT_1_BIT;
        ici.tiling = VK_IMAGE_TILING_OPTIMAL;
        ici.usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

        if (pfn_create_image_(device_, &ici, nullptr, &resolve_img_) != VK_SUCCESS) {
            return false;
        }
        VkMemoryRequirements req{};
        pfn_get_img_mem_reqs_(device_, resolve_img_, &req);
        uint32_t mem_type = FindMemoryType(req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mem_type == UINT32_MAX) mem_type = FindMemoryType(req.memoryTypeBits, 0);
        if (mem_type == UINT32_MAX) {
            DestroyResolveImageLocked();
            return false;
        }
        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.allocationSize = req.size;
        mai.memoryTypeIndex = mem_type;
        if (pfn_alloc_mem_(device_, &mai, nullptr, &resolve_mem_) != VK_SUCCESS ||
            pfn_bind_img_mem_(device_, resolve_img_, resolve_mem_, 0) != VK_SUCCESS) {
            DestroyResolveImageLocked();
            return false;
        }
        resolve_w_ = w;
        resolve_h_ = h;
        return true;
    }

    void DestroyResolveImageLocked() {
        if (device_) {
            if (resolve_img_ && pfn_destroy_image_) pfn_destroy_image_(device_, resolve_img_, nullptr);
            if (resolve_mem_ && pfn_free_mem_) pfn_free_mem_(device_, resolve_mem_, nullptr);
        }
        resolve_img_ = VK_NULL_HANDLE;
        resolve_mem_ = VK_NULL_HANDLE;
        resolve_w_ = 0;
        resolve_h_ = 0;
    }

    bool EnsureStagingLocked(size_t bytes) {
        if (staging_size_ >= bytes && staging_mapped_) return true;
        DestroyStagingLocked();

        VkBufferCreateInfo bci{};
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = bytes;
        bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (pfn_create_buf_(device_, &bci, nullptr, &staging_buf_) != VK_SUCCESS) return false;

        VkMemoryRequirements req{};
        pfn_get_buf_mem_reqs_(device_, staging_buf_, &req);
        uint32_t mem_type = FindMemoryType(
            req.memoryTypeBits,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        if (mem_type == UINT32_MAX) {
            DestroyStagingLocked();
            return false;
        }
        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.allocationSize = req.size;
        mai.memoryTypeIndex = mem_type;
        if (pfn_alloc_mem_(device_, &mai, nullptr, &staging_mem_) != VK_SUCCESS) {
            DestroyStagingLocked();
            return false;
        }
        if (pfn_bind_buf_mem_(device_, staging_buf_, staging_mem_, 0) != VK_SUCCESS ||
            pfn_map_mem_(device_, staging_mem_, 0, bytes, 0, &staging_mapped_) != VK_SUCCESS) {
            DestroyStagingLocked();
            return false;
        }
        staging_size_ = bytes;
        return true;
    }

    void DestroyStagingLocked() {
        if (device_) {
            if (staging_mapped_ && staging_mem_ && pfn_unmap_mem_) {
                pfn_unmap_mem_(device_, staging_mem_);
            }
            if (staging_buf_ && pfn_destroy_buf_) pfn_destroy_buf_(device_, staging_buf_, nullptr);
            if (staging_mem_ && pfn_free_mem_) pfn_free_mem_(device_, staging_mem_, nullptr);
        }
        staging_mapped_ = nullptr;
        staging_buf_ = VK_NULL_HANDLE;
        staging_mem_ = VK_NULL_HANDLE;
        staging_size_ = 0;
    }

    template <typename T>
    void LoadInst(T& fn, const char* name) {
        fn = reinterpret_cast<T>(pfn_get_inst_(instance_, name));
    }
    template <typename T>
    void LoadDev(T& fn, const char* name) {
        fn = reinterpret_cast<T>(pfn_get_dev_proc_(device_, name));
    }

    void LoadInstanceProcs() {
        LoadInst(pfn_destroy_instance_, "vkDestroyInstance");
        LoadInst(pfn_enum_phys_, "vkEnumeratePhysicalDevices");
        LoadInst(pfn_get_phys_props_, "vkGetPhysicalDeviceProperties");
        LoadInst(pfn_get_phys_props2_, "vkGetPhysicalDeviceProperties2");
        LoadInst(pfn_get_mem_props_, "vkGetPhysicalDeviceMemoryProperties");
        LoadInst(pfn_get_qf_props_, "vkGetPhysicalDeviceQueueFamilyProperties");
        LoadInst(pfn_create_device_, "vkCreateDevice");
        LoadInst(pfn_get_dev_proc_, "vkGetDeviceProcAddr");
    }

    void LoadDeviceProcs() {
        LoadDev(pfn_destroy_device_, "vkDestroyDevice");
        LoadDev(pfn_dev_wait_idle_, "vkDeviceWaitIdle");
        LoadDev(pfn_get_dev_queue_, "vkGetDeviceQueue");
        LoadDev(pfn_create_image_, "vkCreateImage");
        LoadDev(pfn_destroy_image_, "vkDestroyImage");
        LoadDev(pfn_get_img_mem_reqs_, "vkGetImageMemoryRequirements");
        LoadDev(pfn_bind_img_mem_, "vkBindImageMemory");
        LoadDev(pfn_create_buf_, "vkCreateBuffer");
        LoadDev(pfn_destroy_buf_, "vkDestroyBuffer");
        LoadDev(pfn_get_buf_mem_reqs_, "vkGetBufferMemoryRequirements");
        LoadDev(pfn_bind_buf_mem_, "vkBindBufferMemory");
        LoadDev(pfn_alloc_mem_, "vkAllocateMemory");
        LoadDev(pfn_free_mem_, "vkFreeMemory");
        LoadDev(pfn_map_mem_, "vkMapMemory");
        LoadDev(pfn_unmap_mem_, "vkUnmapMemory");
        LoadDev(pfn_create_cmd_pool_, "vkCreateCommandPool");
        LoadDev(pfn_destroy_cmd_pool_, "vkDestroyCommandPool");
        LoadDev(pfn_alloc_cmd_buf_, "vkAllocateCommandBuffers");
        LoadDev(pfn_reset_cmd_buf_, "vkResetCommandBuffer");
        LoadDev(pfn_begin_cmd_buf_, "vkBeginCommandBuffer");
        LoadDev(pfn_end_cmd_buf_, "vkEndCommandBuffer");
        LoadDev(pfn_cmd_barrier_, "vkCmdPipelineBarrier");
        LoadDev(pfn_cmd_blit_img_, "vkCmdBlitImage");
        LoadDev(pfn_cmd_copy_img_to_buf_, "vkCmdCopyImageToBuffer");
        LoadDev(pfn_create_fence_, "vkCreateFence");
        LoadDev(pfn_destroy_fence_, "vkDestroyFence");
        LoadDev(pfn_reset_fences_, "vkResetFences");
        LoadDev(pfn_wait_fences_, "vkWaitForFences");
        LoadDev(pfn_queue_submit_, "vkQueueSubmit");
    }

    std::mutex mu_;
    bool ready_ = false;
    bool has_graphics_queue_ = false;
    bool fence_in_flight_ = false;
    void* vk_lib_ = nullptr;
    PFN_vkGetInstanceProcAddr pfn_get_inst_ = nullptr;

    VkInstance instance_ = VK_NULL_HANDLE;
    VkPhysicalDevice phys_ = VK_NULL_HANDLE;
    VkPhysicalDeviceMemoryProperties mem_props_{};
    uint32_t queue_family_ = 0;
    VkDevice device_ = VK_NULL_HANDLE;
    VkQueue queue_ = VK_NULL_HANDLE;
    VkCommandPool cmd_pool_ = VK_NULL_HANDLE;
    VkCommandBuffer cmd_buf_ = VK_NULL_HANDLE;
    VkFence fence_ = VK_NULL_HANDLE;

    bool has_luid_ = false;
    uint64_t adapter_luid_ = 0;

    VkImage resolve_img_ = VK_NULL_HANDLE;
    VkDeviceMemory resolve_mem_ = VK_NULL_HANDLE;
    uint32_t resolve_w_ = 0;
    uint32_t resolve_h_ = 0;

    VkBuffer staging_buf_ = VK_NULL_HANDLE;
    VkDeviceMemory staging_mem_ = VK_NULL_HANDLE;
    void* staging_mapped_ = nullptr;
    size_t staging_size_ = 0;

    int shm_fd_ = -1;
    uint8_t* shm_ptr_ = nullptr;
    std::atomic<uint32_t> target_eye_w_{0};
    std::atomic<uint32_t> target_eye_h_{0};

    std::mutex dp_meta_mu_;
    uint32_t dp_mode_ = 0;
    uint32_t dp_rotation_ = 0;
    uint32_t dp_frame_index_ = 0;
    pico_dp::DpEyeMetadata dp_meta_left_{};
    pico_dp::DpEyeMetadata dp_meta_right_{};
    pico_dp::LinuxDpDirectOutput dp_out_;

    std::unordered_map<vr::SharedTextureHandle_t, ImportedTex> textures_;
    std::vector<SwapSet> swap_sets_;
    std::vector<SubmittedLayer> submitted_layers_;

    // Vulkan function pointers
    PFN_vkDestroyInstance pfn_destroy_instance_ = nullptr;
    PFN_vkEnumeratePhysicalDevices pfn_enum_phys_ = nullptr;
    PFN_vkGetPhysicalDeviceProperties pfn_get_phys_props_ = nullptr;
    PFN_vkGetPhysicalDeviceProperties2 pfn_get_phys_props2_ = nullptr;
    PFN_vkGetPhysicalDeviceMemoryProperties pfn_get_mem_props_ = nullptr;
    PFN_vkGetPhysicalDeviceQueueFamilyProperties pfn_get_qf_props_ = nullptr;
    PFN_vkCreateDevice pfn_create_device_ = nullptr;
    PFN_vkGetDeviceProcAddr pfn_get_dev_proc_ = nullptr;
    PFN_vkDestroyDevice pfn_destroy_device_ = nullptr;
    PFN_vkDeviceWaitIdle pfn_dev_wait_idle_ = nullptr;
    PFN_vkGetDeviceQueue pfn_get_dev_queue_ = nullptr;
    PFN_vkCreateImage pfn_create_image_ = nullptr;
    PFN_vkDestroyImage pfn_destroy_image_ = nullptr;
    PFN_vkGetImageMemoryRequirements pfn_get_img_mem_reqs_ = nullptr;
    PFN_vkBindImageMemory pfn_bind_img_mem_ = nullptr;
    PFN_vkCreateBuffer pfn_create_buf_ = nullptr;
    PFN_vkDestroyBuffer pfn_destroy_buf_ = nullptr;
    PFN_vkGetBufferMemoryRequirements pfn_get_buf_mem_reqs_ = nullptr;
    PFN_vkBindBufferMemory pfn_bind_buf_mem_ = nullptr;
    PFN_vkAllocateMemory pfn_alloc_mem_ = nullptr;
    PFN_vkFreeMemory pfn_free_mem_ = nullptr;
    PFN_vkMapMemory pfn_map_mem_ = nullptr;
    PFN_vkUnmapMemory pfn_unmap_mem_ = nullptr;
    PFN_vkCreateCommandPool pfn_create_cmd_pool_ = nullptr;
    PFN_vkDestroyCommandPool pfn_destroy_cmd_pool_ = nullptr;
    PFN_vkAllocateCommandBuffers pfn_alloc_cmd_buf_ = nullptr;
    PFN_vkResetCommandBuffer pfn_reset_cmd_buf_ = nullptr;
    PFN_vkBeginCommandBuffer pfn_begin_cmd_buf_ = nullptr;
    PFN_vkEndCommandBuffer pfn_end_cmd_buf_ = nullptr;
    PFN_vkCmdPipelineBarrier pfn_cmd_barrier_ = nullptr;
    PFN_vkCmdBlitImage pfn_cmd_blit_img_ = nullptr;
    PFN_vkCmdCopyImageToBuffer pfn_cmd_copy_img_to_buf_ = nullptr;
    PFN_vkCreateFence pfn_create_fence_ = nullptr;
    PFN_vkDestroyFence pfn_destroy_fence_ = nullptr;
    PFN_vkResetFences pfn_reset_fences_ = nullptr;
    PFN_vkWaitForFences pfn_wait_fences_ = nullptr;
    PFN_vkQueueSubmit pfn_queue_submit_ = nullptr;
};

class PicoHmdDevice : public vr::ITrackedDeviceServerDriver,
                      public vr::IVRDisplayComponent,
                      public vr::IVRDriverDirectModeComponent {
public:
    PicoHmdDevice(uint32_t eye_w, uint32_t eye_h, float fps, uint32_t dp_mode, uint32_t dp_rotation)
        : eye_w_(eye_w), eye_h_(eye_h), fps_(fps) {
        pose_ = MakePose(false, nullptr, nullptr, nullptr, nullptr);
        direct_vk_.SetTargetEyeSize(eye_w, eye_h);
        pico_dp::DpEyeMetadata init_meta{};
        direct_vk_.SetDpState(dp_mode, dp_rotation, init_meta, init_meta);
    }

    vr::EVRInitError Activate(uint32_t unObjectId) override {
        object_id_ = unObjectId;
        prop_container_ = vr::VRProperties()->TrackedDeviceToPropertyContainer(unObjectId);

        // Try initializing SteamVR's modern Linux Direct Mode API (`IVRIPCResourceManagerClient`)
        direct_mode_enabled_ = (vr::VRIPCResourceManager() != nullptr) && direct_vk_.Init();

        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_ModelNumber_String, "PICO Space Pro (Linux)");
        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_ManufacturerName_String, "PICO");
        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_RenderModelName_String, "generic_hmd");
        vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_UserIpdMeters_Float, last_ipd_);
        vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_UserHeadToEyeDepthMeters_Float, 0.0f);
        vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_DisplayFrequency_Float, fps_);
        vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_SecondsFromVsyncToPhotons_Float, 0.011f);
        vr::VRProperties()->SetUint64Property(prop_container_, vr::Prop_CurrentUniverseId_Uint64, 2);
        vr::VRProperties()->SetBoolProperty(prop_container_, vr::Prop_IsOnDesktop_Bool, false);
        vr::VRProperties()->SetBoolProperty(prop_container_, vr::Prop_DisplayDebugMode_Bool, false);
        vr::VRProperties()->SetBoolProperty(prop_container_, vr::Prop_HasDriverDirectModeComponent_Bool,
                                            direct_mode_enabled_);
        vr::VRProperties()->SetBoolProperty(prop_container_, vr::Prop_DriverDirectModeSendsVsyncEvents_Bool, false);

        uint64_t luid = 0;
        if (direct_mode_enabled_ && direct_vk_.HasAdapterLuid(&luid)) {
            vr::VRProperties()->SetUint64Property(prop_container_, vr::Prop_GraphicsAdapterLuid_Uint64, luid);
        }
        return vr::VRInitError_None;
    }

    void Deactivate() override {
        direct_vk_.Shutdown();
        direct_mode_enabled_ = false;
        object_id_ = vr::k_unTrackedDeviceIndexInvalid;
    }

    void EnterStandby() override {}

    void* GetComponent(const char* pchComponentNameAndVersion) override {
        if (std::strcmp(pchComponentNameAndVersion, vr::IVRDisplayComponent_Version) == 0) {
            return static_cast<vr::IVRDisplayComponent*>(this);
        }
        if (direct_mode_enabled_ &&
            std::strcmp(pchComponentNameAndVersion, vr::IVRDriverDirectModeComponent_Version) == 0) {
            return static_cast<vr::IVRDriverDirectModeComponent*>(this);
        }
        return nullptr;
    }

    void DebugRequest(const char*, char* pchResponseBuffer, uint32_t unResponseBufferSize) override {
        if (unResponseBufferSize > 0) pchResponseBuffer[0] = 0;
    }

    vr::DriverPose_t GetPose() override {
        std::lock_guard<std::mutex> lk(mu_);
        return pose_;
    }

    void UpdateFromBridge(const BridgeTrackingPacket& pkt) {
        if (object_id_ == vr::k_unTrackedDeviceIndexInvalid) return;
        vr::DriverPose_t p = MakePose(pkt.hmd_active != 0, pkt.hmd_pos, pkt.hmd_rot,
                                      pkt.hmd_lin_vel, pkt.hmd_ang_vel);
        bool ipd_changed = false;
        float new_ipd = last_ipd_;
        bool fps_changed = false;
        float new_fps = fps_;
        {
            std::lock_guard<std::mutex> lk(mu_);
            pose_ = p;
            if (pkt.ipd > 0.04f && pkt.ipd < 0.09f && std::fabs(pkt.ipd - last_ipd_) > 1e-4f) {
                last_ipd_ = pkt.ipd;
                new_ipd = pkt.ipd;
                ipd_changed = true;
            }
            if (pkt.refresh_rate >= 60.0f && pkt.refresh_rate <= 144.0f &&
                std::fabs(pkt.refresh_rate - fps_) > 0.5f) {
                fps_ = pkt.refresh_rate;
                new_fps = pkt.refresh_rate;
                fps_changed = true;
            }
            if (pkt.eye_width >= 320 && pkt.eye_width <= 8192 &&
                pkt.eye_height >= 320 && pkt.eye_height <= 8192) {
                eye_w_ = pkt.eye_width & ~1u;
                eye_h_ = pkt.eye_height & ~1u;
                direct_vk_.SetTargetEyeSize(eye_w_, eye_h_);
            }
            for (int i = 0; i < 4; ++i) {
                left_fov_[i] = pkt.left_fov[i];
                right_fov_[i] = pkt.right_fov[i];
            }
        }
        {
            pico_dp::DpEyeMetadata ml{};
            pico_dp::DpEyeMetadata mr{};
            for (int i = 0; i < 4; ++i) {
                ml.fov[i] = pkt.left_fov[i];
                mr.fov[i] = pkt.right_fov[i];
                ml.orientation[i] = pkt.hmd_rot[i];
                mr.orientation[i] = pkt.hmd_rot[i];
            }
            for (int i = 0; i < 3; ++i) {
                ml.position[i] = pkt.hmd_pos[i];
                mr.position[i] = pkt.hmd_pos[i];
            }
            ml.gaze[0] = pkt.left_gaze[0];
            ml.gaze[1] = pkt.left_gaze[1];
            mr.gaze[0] = pkt.right_gaze[0];
            mr.gaze[1] = pkt.right_gaze[1];
            direct_vk_.SetDpState(pkt.dp_mode, pkt.dp_rotation, ml, mr);
        }
        if (ipd_changed) {
            vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_UserIpdMeters_Float, new_ipd);
        }
        if (fps_changed) {
            vr::VRProperties()->SetFloatProperty(prop_container_, vr::Prop_DisplayFrequency_Float, new_fps);
        }
        vr::VRServerDriverHost()->TrackedDevicePoseUpdated(object_id_, p, sizeof(vr::DriverPose_t));
    }

    // IVRDisplayComponent
    void GetWindowBounds(int32_t* pnX, int32_t* pnY, uint32_t* pnWidth, uint32_t* pnHeight) override {
        std::lock_guard<std::mutex> lk(mu_);
        *pnX = 0;
        *pnY = 0;
        *pnWidth = eye_w_ * 2;
        *pnHeight = eye_h_;
    }

    bool IsDisplayOnDesktop() override { return false; }
    bool IsDisplayRealDisplay() override { return false; }

    void GetRecommendedRenderTargetSize(uint32_t* pnWidth, uint32_t* pnHeight) override {
        std::lock_guard<std::mutex> lk(mu_);
        *pnWidth = eye_w_;
        *pnHeight = eye_h_;
    }

    void GetEyeOutputViewport(vr::EVREye eEye, uint32_t* pnX, uint32_t* pnY,
                              uint32_t* pnWidth, uint32_t* pnHeight) override {
        std::lock_guard<std::mutex> lk(mu_);
        *pnY = 0;
        *pnWidth = eye_w_;
        *pnHeight = eye_h_;
        *pnX = (eEye == vr::Eye_Left) ? 0 : eye_w_;
    }

    void GetProjectionRaw(vr::EVREye eEye, float* pfLeft, float* pfRight, float* pfTop, float* pfBottom) override {
        std::lock_guard<std::mutex> lk(mu_);
        const float* f = (eEye == vr::Eye_Left) ? left_fov_ : right_fov_;
        auto to_tan = [](float v) { return std::tan(v); };
        *pfLeft = to_tan(f[0]);
        *pfRight = to_tan(f[1]);
        *pfTop = to_tan(-f[2]);
        *pfBottom = to_tan(-f[3]);
    }

    vr::DistortionCoordinates_t ComputeDistortion(vr::EVREye, float fU, float fV) override {
        vr::DistortionCoordinates_t c{};
        c.rfRed[0] = fU;   c.rfRed[1] = fV;
        c.rfGreen[0] = fU; c.rfGreen[1] = fV;
        c.rfBlue[0] = fU;  c.rfBlue[1] = fV;
        return c;
    }

    bool ComputeInverseDistortion(vr::HmdVector2_t* pResult, vr::EVREye, uint32_t, float fU, float fV) override {
        if (pResult) {
            pResult->v[0] = fU;
            pResult->v[1] = fV;
        }
        return true;
    }

    // IVRDriverDirectModeComponent_009 (New SteamVR Linux Direct-Mode Capture API)
    void CreateSwapTextureSet(uint32_t unPid, const SwapTextureSetDesc_t* pSwapTextureSetDesc,
                              SwapTextureSet_t* pOutSwapTextureSet) override {
        direct_vk_.CreateSwapTextureSet(unPid, pSwapTextureSetDesc, pOutSwapTextureSet);
    }

    void DestroySwapTextureSet(vr::SharedTextureHandle_t sharedTextureHandle) override {
        direct_vk_.DestroySwapTextureSet(sharedTextureHandle);
    }

    void DestroyAllSwapTextureSets(uint32_t unPid) override {
        direct_vk_.DestroyAllSwapTextureSets(unPid);
    }

    void GetNextSwapTextureSetIndex(vr::SharedTextureHandle_t sharedTextureHandles[2],
                                    uint32_t (*pIndices)[2]) override {
        direct_vk_.GetNextSwapTextureSetIndex(sharedTextureHandles, pIndices);
    }

    void SubmitLayer(const SubmitLayerPerEye_t (&perEye)[2]) override {
        direct_vk_.SubmitLayer(perEye);
    }

    void Present(vr::SharedTextureHandle_t /*syncTexture*/) override {
        direct_vk_.Present();
    }

    void PostPresent(const Throttling_t* /*pThrottling*/) override {}

private:
    uint32_t object_id_ = vr::k_unTrackedDeviceIndexInvalid;
    vr::PropertyContainerHandle_t prop_container_ = vr::k_ulInvalidPropertyContainer;
    uint32_t eye_w_;
    uint32_t eye_h_;
    float fps_;
    float last_ipd_ = 0.064f;
    float left_fov_[4] = {-0.89f, 0.89f, 0.89f, -0.89f};
    float right_fov_[4] = {-0.89f, 0.89f, 0.89f, -0.89f};
    std::mutex mu_;
    vr::DriverPose_t pose_{};
    bool direct_mode_enabled_ = false;
    LinuxDirectModeVulkan direct_vk_;
};

struct Vec3 {
    float x, y, z;
};

struct Quat {
    float w, x, y, z;
};

struct WorldTransform {
    Vec3 pos;
    Quat rot;
};

inline Quat QNorm(Quat q) {
    float n2 = q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z;
    if (!std::isfinite(n2) || n2 < 1e-8f) return {1.0f, 0.0f, 0.0f, 0.0f};
    float inv = 1.0f / std::sqrt(n2);
    return {q.w * inv, q.x * inv, q.y * inv, q.z * inv};
}

inline Quat QConj(Quat q) { return {q.w, -q.x, -q.y, -q.z}; }

inline Quat QMul(Quat a, Quat b) {
    return {
        a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
        a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
        a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
    };
}

inline Vec3 QRot(Quat q, Vec3 v) {
    Quat vq{0.0f, v.x, v.y, v.z};
    Quat r = QMul(QMul(q, vq), QConj(q));
    return {r.x, r.y, r.z};
}

inline Quat QuatFromXyzw(const float r[4]) {
    if (!r) return {1.0f, 0.0f, 0.0f, 0.0f};
    return QNorm({r[3], r[0], r[1], r[2]});
}

// Convert OpenXR XR_EXT_hand_tracking 26 world-space joints into SteamVR's 31-bone parent-relative
// skeleton (`vr::VRBoneTransform_t`), verified directly against Valve's `vr_glove_*_model_slim.glb`:
// - Left wrist:  X=+Y_xr, Y=+X_xr, Z=-Z_xr   -> q_wrist_L = {0, +s, +s, 0}
// - Left bone:   X=-Z_xr, Y=-Y_xr, Z=-X_xr   -> q_bone_L  = {0, +s,  0, -s}
// - Right wrist: X=-Y_xr, Y=-X_xr, Z=-Z_xr   -> q_wrist_R = {0, +s, -s, 0}
// - Right bone:  X=+Z_xr, Y=+Y_xr, Z=-X_xr   -> q_bone_R  = {+s, 0, -s, 0}
void BuildOpenVrSkeleton(bool is_left, const float dev_pos[3], const float dev_rot[4],
                         const BridgeHandData& hand, vr::VRBoneTransform_t out[kOpenVrBoneCount]) {
    constexpr float kInvSqrt2 = 0.7071067811865475f;
    const Quat q_wrist_basis = is_left ? Quat{0.0f, kInvSqrt2, kInvSqrt2, 0.0f}
                                       : Quat{0.0f, kInvSqrt2, -kInvSqrt2, 0.0f};
    const Quat q_bone_basis = is_left ? Quat{0.0f, kInvSqrt2, 0.0f, -kInvSqrt2}
                                      : Quat{kInvSqrt2, 0.0f, -kInvSqrt2, 0.0f};

    static constexpr int kParent[kOpenVrBoneCount] = {
        -1, // 0: Root
        0,  // 1: Wrist
        1, 2, 3, 4,         // 2..5:   Thumb 0..3
        1, 6, 7, 8, 9,      // 6..10:  Index 0..4
        1, 11, 12, 13, 14,  // 11..15: Middle 0..4
        1, 16, 17, 18, 19,  // 16..20: Ring 0..4
        1, 21, 22, 23, 24,  // 21..25: Pinky 0..4
        0, 0, 0, 0, 0,      // 26..30: Aux Thumb..Pinky (children of Root)
    };
    static constexpr int kAuxSrc[5] = {5, 10, 15, 20, 25};

    WorldTransform world[kOpenVrBoneCount]{};
    world[0].pos = {dev_pos[0], dev_pos[1], dev_pos[2]};
    world[0].rot = QuatFromXyzw(dev_rot);

    // Joints 1..25 map 1:1 between OpenXR XrHandJointEXT and OpenVR HandSkeletonBone!
    for (size_t b = 1; b <= 25; ++b) {
        const bool valid = ((hand.joint_valid_mask & (1u << b)) != 0);
        if (valid) {
            const float* jp = hand.joint_pos[b];
            world[b].pos = {
                std::isfinite(jp[0]) ? jp[0] : world[kParent[b]].pos.x,
                std::isfinite(jp[1]) ? jp[1] : world[kParent[b]].pos.y,
                std::isfinite(jp[2]) ? jp[2] : world[kParent[b]].pos.z,
            };
            Quat xr_q = QuatFromXyzw(hand.joint_rot[b]);
            world[b].rot = QNorm(QMul(xr_q, (b == 1) ? q_wrist_basis : q_bone_basis));
        } else {
            world[b] = world[kParent[b]];
        }
    }
    for (size_t a = 0; a < 5; ++a) {
        world[26 + a] = world[kAuxSrc[a]];
    }

    // Root bone (0) is identity in device space
    out[0].position = {{0.0f, 0.0f, 0.0f, 1.0f}};
    out[0].orientation = {1.0f, 0.0f, 0.0f, 0.0f};

    // Bones 1..30 are expressed in their immediate parent's local frame
    for (size_t b = 1; b < kOpenVrBoneCount; ++b) {
        const WorldTransform& par = world[kParent[b]];
        const WorldTransform& cur = world[b];
        Quat inv_p = QConj(par.rot);
        Vec3 diff{cur.pos.x - par.pos.x, cur.pos.y - par.pos.y, cur.pos.z - par.pos.z};
        Vec3 lpos = QRot(inv_p, diff);
        Quat lrot = QNorm(QMul(inv_p, cur.rot));
        out[b].position = {{lpos.x, lpos.y, lpos.z, 1.0f}};
        out[b].orientation = {lrot.w, lrot.x, lrot.y, lrot.z};
    }
}

class PicoControllerDevice : public vr::ITrackedDeviceServerDriver {
public:
    explicit PicoControllerDevice(bool is_left) : is_left_(is_left) {
        pose_ = MakePose(false, nullptr, nullptr, nullptr, nullptr);
    }

    vr::EVRInitError Activate(uint32_t unObjectId) override {
        object_id_ = unObjectId;
        prop_container_ = vr::VRProperties()->TrackedDeviceToPropertyContainer(unObjectId);

        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_ModelNumber_String,
                                              is_left_ ? "PICO Controller / Hand Left"
                                                       : "PICO Controller / Hand Right");
        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_ManufacturerName_String, "PICO");
        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_ControllerType_String, "pico_controller");
        vr::VRProperties()->SetStringProperty(prop_container_, vr::Prop_InputProfilePath_String,
                                              "{pico_linux}/input/pico_controller_profile.json");
        vr::VRProperties()->SetInt32Property(prop_container_, vr::Prop_ControllerRoleHint_Int32,
                                             is_left_ ? vr::TrackedControllerRole_LeftHand
                                                      : vr::TrackedControllerRole_RightHand);

        auto* inp = vr::VRDriverInput();
        if (is_left_) {
            inp->CreateBooleanComponent(prop_container_, "/input/x/click", &ax_click_);
            inp->CreateBooleanComponent(prop_container_, "/input/x/touch", &ax_touch_);
            inp->CreateBooleanComponent(prop_container_, "/input/y/click", &by_click_);
            inp->CreateBooleanComponent(prop_container_, "/input/y/touch", &by_touch_);
            inp->CreateBooleanComponent(prop_container_, "/input/application_menu/click", &menu_click_);
        } else {
            inp->CreateBooleanComponent(prop_container_, "/input/a/click", &ax_click_);
            inp->CreateBooleanComponent(prop_container_, "/input/a/touch", &ax_touch_);
            inp->CreateBooleanComponent(prop_container_, "/input/b/click", &by_click_);
            inp->CreateBooleanComponent(prop_container_, "/input/b/touch", &by_touch_);
            inp->CreateBooleanComponent(prop_container_, "/input/system/click", &home_click_);
        }
        inp->CreateBooleanComponent(prop_container_, "/input/trigger/click", &trig_click_);
        inp->CreateBooleanComponent(prop_container_, "/input/trigger/touch", &trig_touch_);
        inp->CreateScalarComponent(prop_container_, "/input/trigger/value", &trig_val_,
                                   vr::VRScalarType_Absolute, vr::VRScalarUnits_NormalizedOneSided);
        inp->CreateBooleanComponent(prop_container_, "/input/grip/click", &grip_click_);
        inp->CreateScalarComponent(prop_container_, "/input/grip/value", &grip_val_,
                                   vr::VRScalarType_Absolute, vr::VRScalarUnits_NormalizedOneSided);
        inp->CreateBooleanComponent(prop_container_, "/input/joystick/click", &joy_click_);
        inp->CreateBooleanComponent(prop_container_, "/input/joystick/touch", &joy_touch_);
        inp->CreateScalarComponent(prop_container_, "/input/joystick/x", &joy_x_,
                                   vr::VRScalarType_Absolute, vr::VRScalarUnits_NormalizedTwoSided);
        inp->CreateScalarComponent(prop_container_, "/input/joystick/y", &joy_y_,
                                   vr::VRScalarType_Absolute, vr::VRScalarUnits_NormalizedTwoSided);
        inp->CreateBooleanComponent(prop_container_, "/input/thumbrest/touch", &thumb_touch_);
        inp->CreateHapticComponent(prop_container_, "/output/haptic", &haptic_);
        inp->CreateSkeletonComponent(
            prop_container_,
            is_left_ ? "/input/skeleton/left" : "/input/skeleton/right",
            is_left_ ? "/skeleton/hand/left" : "/skeleton/hand/right",
            "/pose/raw",
            vr::VRSkeletalTracking_Full,
            nullptr,
            0,
            &skeleton_);
        return vr::VRInitError_None;
    }

    void Deactivate() override {
        skeleton_ = vr::k_ulInvalidInputComponentHandle;
        object_id_ = vr::k_unTrackedDeviceIndexInvalid;
    }
    void EnterStandby() override {}
    void* GetComponent(const char*) override { return nullptr; }
    void DebugRequest(const char*, char* buf, uint32_t sz) override {
        if (sz > 0) buf[0] = 0;
    }

    vr::DriverPose_t GetPose() override {
        std::lock_guard<std::mutex> lk(mu_);
        return pose_;
    }

    vr::VRInputComponentHandle_t haptic_handle() const { return haptic_; }

    void UpdateFromBridge(bool ctrl_active, const float pos[3], const float rot[4],
                          const float lin[3], const float ang[3], uint32_t btns,
                          float jx, float jy, float trig, float grip,
                          const BridgeHandData& hand) {
        if (object_id_ == vr::k_unTrackedDeviceIndexInvalid) return;

        const bool hand_active = (hand.active != 0);
        const float zero3[3] = {0.0f, 0.0f, 0.0f};
        float dev_pos[3] = {0.0f, 1.2f, -0.3f};
        float dev_rot[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        bool pose_tracked = false;

        if (ctrl_active) {
            std::memcpy(dev_pos, pos, sizeof(dev_pos));
            std::memcpy(dev_rot, rot, sizeof(dev_rot));
            pose_tracked = true;
        } else if (hand_active) {
            // Controller-less Hand-as-Controller fallback (e.g. PICO Space Pro):
            // Prefer aim_pose for accurate laser pointer aiming, fallback to wrist (1) or palm (0).
            if (hand.aim_valid != 0) {
                std::memcpy(dev_pos, hand.aim_pos, sizeof(dev_pos));
                std::memcpy(dev_rot, hand.aim_rot, sizeof(dev_rot));
                pose_tracked = true;
            } else if ((hand.joint_valid_mask & (1u << 1)) != 0) {
                std::memcpy(dev_pos, hand.joint_pos[1], sizeof(dev_pos));
                std::memcpy(dev_rot, hand.joint_rot[1], sizeof(dev_rot));
                pose_tracked = true;
            } else if ((hand.joint_valid_mask & (1u << 0)) != 0) {
                std::memcpy(dev_pos, hand.joint_pos[0], sizeof(dev_pos));
                std::memcpy(dev_rot, hand.joint_rot[0], sizeof(dev_rot));
                pose_tracked = true;
            }
        }

        vr::DriverPose_t p = MakePose(pose_tracked, dev_pos, dev_rot,
                                      ctrl_active ? lin : zero3, ctrl_active ? ang : zero3);
        if (!pose_tracked) {
            p.poseIsValid = false;
            p.result = vr::TrackingResult_Running_OutOfRange;
        }
        {
            std::lock_guard<std::mutex> lk(mu_);
            pose_ = p;
        }
        vr::VRServerDriverHost()->TrackedDevicePoseUpdated(object_id_, p, sizeof(vr::DriverPose_t));

        auto* inp = vr::VRDriverInput();
        if (ctrl_active) {
            hand_trig_latched_ = false;
            hand_grip_latched_ = false;
            hand_ax_latched_ = false;
            hand_sys_latched_ = false;

            inp->UpdateBooleanComponent(ax_click_, (btns & kBtnAXClick) != 0, 0.0);
            inp->UpdateBooleanComponent(ax_touch_, (btns & kBtnAXTouch) != 0, 0.0);
            inp->UpdateBooleanComponent(by_click_, (btns & kBtnBYClick) != 0, 0.0);
            inp->UpdateBooleanComponent(by_touch_, (btns & kBtnBYTouch) != 0, 0.0);
            inp->UpdateBooleanComponent(trig_click_, (btns & kBtnTriggerClick) != 0, 0.0);
            inp->UpdateBooleanComponent(trig_touch_, (btns & kBtnTriggerTouch) != 0, 0.0);
            inp->UpdateScalarComponent(trig_val_, trig, 0.0);
            inp->UpdateBooleanComponent(grip_click_, (btns & kBtnGripClick) != 0, 0.0);
            inp->UpdateScalarComponent(grip_val_, grip, 0.0);
            inp->UpdateBooleanComponent(joy_click_, (btns & kBtnRockerClick) != 0, 0.0);
            inp->UpdateBooleanComponent(joy_touch_, (btns & kBtnRockerTouch) != 0, 0.0);
            inp->UpdateScalarComponent(joy_x_, jx, 0.0);
            inp->UpdateScalarComponent(joy_y_, jy, 0.0);
            inp->UpdateBooleanComponent(thumb_touch_, (btns & kBtnThumbrestTouch) != 0, 0.0);
            if (is_left_) {
                inp->UpdateBooleanComponent(menu_click_, (btns & kBtnMenuClick) != 0, 0.0);
            } else {
                inp->UpdateBooleanComponent(home_click_, (btns & kBtnHomeClick) != 0, 0.0);
            }
        } else if (hand_active) {
            auto latch = [](bool& state, float v, float hi, float lo) {
                if (state) {
                    if (v < lo) state = false;
                } else {
                    if (v >= hi) state = true;
                }
                return state;
            };
            float h_trig = std::clamp(std::max(hand.pinch_index, hand.click_strength), 0.0f, 1.0f);
            float h_grip = std::clamp(std::max(hand.grasp_value, hand.pinch_middle), 0.0f, 1.0f);
            bool trig_c = latch(hand_trig_latched_, h_trig, 0.75f, 0.55f);
            bool grip_c = latch(hand_grip_latched_, h_grip, 0.75f, 0.55f);
            bool ax_c = latch(hand_ax_latched_, hand.pinch_ring, 0.80f, 0.60f);
            bool sys_c = latch(hand_sys_latched_, hand.pinch_little, 0.80f, 0.60f);

            inp->UpdateBooleanComponent(ax_click_, ax_c, 0.0);
            inp->UpdateBooleanComponent(ax_touch_, hand.pinch_ring > 0.25f, 0.0);
            inp->UpdateBooleanComponent(by_click_, false, 0.0);
            inp->UpdateBooleanComponent(by_touch_, false, 0.0);
            inp->UpdateBooleanComponent(trig_click_, trig_c, 0.0);
            inp->UpdateBooleanComponent(trig_touch_, h_trig > 0.15f, 0.0);
            inp->UpdateScalarComponent(trig_val_, h_trig, 0.0);
            inp->UpdateBooleanComponent(grip_click_, grip_c, 0.0);
            inp->UpdateScalarComponent(grip_val_, h_grip, 0.0);
            inp->UpdateBooleanComponent(joy_click_, false, 0.0);
            inp->UpdateBooleanComponent(joy_touch_, false, 0.0);
            inp->UpdateScalarComponent(joy_x_, 0.0f, 0.0);
            inp->UpdateScalarComponent(joy_y_, 0.0f, 0.0);
            inp->UpdateBooleanComponent(thumb_touch_, false, 0.0);
            if (is_left_) {
                inp->UpdateBooleanComponent(menu_click_, sys_c, 0.0);
            } else {
                inp->UpdateBooleanComponent(home_click_, sys_c, 0.0);
            }
        } else {
            hand_trig_latched_ = false;
            hand_grip_latched_ = false;
            hand_ax_latched_ = false;
            hand_sys_latched_ = false;
            inp->UpdateBooleanComponent(ax_click_, false, 0.0);
            inp->UpdateBooleanComponent(ax_touch_, false, 0.0);
            inp->UpdateBooleanComponent(by_click_, false, 0.0);
            inp->UpdateBooleanComponent(by_touch_, false, 0.0);
            inp->UpdateBooleanComponent(trig_click_, false, 0.0);
            inp->UpdateBooleanComponent(trig_touch_, false, 0.0);
            inp->UpdateScalarComponent(trig_val_, 0.0f, 0.0);
            inp->UpdateBooleanComponent(grip_click_, false, 0.0);
            inp->UpdateScalarComponent(grip_val_, 0.0f, 0.0);
            inp->UpdateBooleanComponent(joy_click_, false, 0.0);
            inp->UpdateBooleanComponent(joy_touch_, false, 0.0);
            inp->UpdateScalarComponent(joy_x_, 0.0f, 0.0);
            inp->UpdateScalarComponent(joy_y_, 0.0f, 0.0);
            inp->UpdateBooleanComponent(thumb_touch_, false, 0.0);
            if (is_left_) {
                inp->UpdateBooleanComponent(menu_click_, false, 0.0);
            } else {
                inp->UpdateBooleanComponent(home_click_, false, 0.0);
            }
        }

        // Stream full 31-bone OpenVR Skeletal Input whenever hand joints are active!
        if (hand_active && pose_tracked && skeleton_ != vr::k_ulInvalidInputComponentHandle) {
            vr::VRBoneTransform_t bones[kOpenVrBoneCount]{};
            BuildOpenVrSkeleton(is_left_, dev_pos, dev_rot, hand, bones);
            inp->UpdateSkeletonComponent(skeleton_, vr::VRSkeletalMotionRange_WithoutController,
                                         bones, kOpenVrBoneCount);
            inp->UpdateSkeletonComponent(skeleton_, vr::VRSkeletalMotionRange_WithController,
                                         bones, kOpenVrBoneCount);
        }
    }

private:
    bool is_left_;
    uint32_t object_id_ = vr::k_unTrackedDeviceIndexInvalid;
    vr::PropertyContainerHandle_t prop_container_ = vr::k_ulInvalidPropertyContainer;
    std::mutex mu_;
    vr::DriverPose_t pose_{};

    bool hand_trig_latched_ = false;
    bool hand_grip_latched_ = false;
    bool hand_ax_latched_ = false;
    bool hand_sys_latched_ = false;

    vr::VRInputComponentHandle_t ax_click_{}, ax_touch_{}, by_click_{}, by_touch_{};
    vr::VRInputComponentHandle_t trig_click_{}, trig_touch_{}, trig_val_{};
    vr::VRInputComponentHandle_t grip_click_{}, grip_val_{};
    vr::VRInputComponentHandle_t joy_click_{}, joy_touch_{}, joy_x_{}, joy_y_{};
    vr::VRInputComponentHandle_t thumb_touch_{}, menu_click_{}, home_click_{}, haptic_{};
    vr::VRInputComponentHandle_t skeleton_ = vr::k_ulInvalidInputComponentHandle;
};

class PicoServerDriverProvider : public vr::IServerTrackedDeviceProvider {
public:
    vr::EVRInitError Init(vr::IVRDriverContext* pDriverContext) override {
        VR_INIT_SERVER_DRIVER_CONTEXT(pDriverContext);

        uint32_t eye_w = 2592;
        uint32_t eye_h = 2592;
        float fps = 90.0f;
        uint32_t dp_mode = 0;
        uint32_t dp_rotation = 0;
        LoadDriverDisplayConfig(eye_w, eye_h, fps, dp_mode, dp_rotation);

        hmd_ = new PicoHmdDevice(eye_w, eye_h, fps, dp_mode, dp_rotation);
        left_ctrl_ = new PicoControllerDevice(true);
        right_ctrl_ = new PicoControllerDevice(false);

        vr::VRServerDriverHost()->TrackedDeviceAdded("PICO_HMD_LINUX", vr::TrackedDeviceClass_HMD, hmd_);
        vr::VRServerDriverHost()->TrackedDeviceAdded("PICO_CTRL_L_LINUX", vr::TrackedDeviceClass_Controller, left_ctrl_);
        vr::VRServerDriverHost()->TrackedDeviceAdded("PICO_CTRL_R_LINUX", vr::TrackedDeviceClass_Controller, right_ctrl_);

        running_.store(true);
        io_thread_ = std::thread(&PicoServerDriverProvider::BridgeLoop, this);
        return vr::VRInitError_None;
    }

    void Cleanup() override {
        running_.store(false);
        {
            // Only shutdown() here — BridgeLoop() exclusively owns closing the fd to prevent double-close!
            std::lock_guard<std::mutex> lk(sock_mu_);
            if (sock_fd_ >= 0) {
                ::shutdown(sock_fd_, SHUT_RDWR);
            }
        }
        if (io_thread_.joinable()) io_thread_.join();
        delete hmd_; hmd_ = nullptr;
        delete left_ctrl_; left_ctrl_ = nullptr;
        delete right_ctrl_; right_ctrl_ = nullptr;
        VR_CLEANUP_SERVER_DRIVER_CONTEXT();
    }

    const char* const* GetInterfaceVersions() override { return vr::k_InterfaceVersions; }

    void RunFrame() override {
        vr::VREvent_t ev{};
        while (vr::VRServerDriverHost()->PollNextEvent(&ev, sizeof(ev))) {
            if (ev.eventType == vr::VREvent_Input_HapticVibration) {
                auto& h = ev.data.hapticVibration;
                uint32_t side = 0;
                if (left_ctrl_ && h.componentHandle == left_ctrl_->haptic_handle()) side = 1;
                else if (right_ctrl_ && h.componentHandle == right_ctrl_->haptic_handle()) side = 2;
                if (side != 0) {
                    BridgeHapticPacket pkt{kBridgeMagic, side, h.fAmplitude, h.fDurationSeconds, h.fFrequency};
                    std::lock_guard<std::mutex> lk(sock_mu_);
                    if (sock_fd_ >= 0) {
                        ssize_t ignored = ::send(sock_fd_, &pkt, sizeof(pkt), MSG_NOSIGNAL);
                        (void)ignored;
                    }
                }
            }
        }
    }

    bool ShouldBlockStandbyMode() override { return false; }
    void EnterStandby() override {}
    void LeaveStandby() override {}

private:
    void BridgeLoop() {
        const std::string path = GetBridgeSocketPath();
        while (running_.load()) {
            int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
            if (fd < 0) {
                std::this_thread::sleep_for(std::chrono::seconds(1));
                continue;
            }
            sockaddr_un addr{};
            addr.sun_family = AF_UNIX;
            std::strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);
            if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
                ::close(fd);
                std::this_thread::sleep_for(std::chrono::milliseconds(500));
                continue;
            }
            {
                std::lock_guard<std::mutex> lk(sock_mu_);
                sock_fd_ = fd;
            }

            BridgeTrackingPacket pkt{};
            while (running_.load()) {
                uint8_t* ptr = reinterpret_cast<uint8_t*>(&pkt);
                size_t got = 0;
                while (got < sizeof(pkt)) {
                    ssize_t n = ::recv(fd, ptr + got, sizeof(pkt) - got, 0);
                    if (n <= 0) {
                        got = 0;
                        break;
                    }
                    got += static_cast<size_t>(n);
                }
                if (got != sizeof(pkt)) break;
                if (pkt.magic != kBridgeMagic || pkt.version != kBridgeVersion) continue;

                if (hmd_) hmd_->UpdateFromBridge(pkt);
                if (left_ctrl_) {
                    left_ctrl_->UpdateFromBridge(pkt.left_active != 0, pkt.left_pos, pkt.left_rot,
                                                 pkt.left_lin_vel, pkt.left_ang_vel, pkt.left_buttons,
                                                 pkt.left_joy_x, pkt.left_joy_y, pkt.left_trigger, pkt.left_grip,
                                                 pkt.left_hand);
                }
                if (right_ctrl_) {
                    right_ctrl_->UpdateFromBridge(pkt.right_active != 0, pkt.right_pos, pkt.right_rot,
                                                  pkt.right_lin_vel, pkt.right_ang_vel, pkt.right_buttons,
                                                  pkt.right_joy_x, pkt.right_joy_y, pkt.right_trigger, pkt.right_grip,
                                                  pkt.right_hand);
                }
            }

            {
                std::lock_guard<std::mutex> lk(sock_mu_);
                if (sock_fd_ == fd) sock_fd_ = -1;
            }
            ::close(fd);
        }
    }

    PicoHmdDevice* hmd_ = nullptr;
    PicoControllerDevice* left_ctrl_ = nullptr;
    PicoControllerDevice* right_ctrl_ = nullptr;
    std::atomic<bool> running_{false};
    std::thread io_thread_;
    std::mutex sock_mu_;
    int sock_fd_ = -1;
};

PicoServerDriverProvider g_provider;

} // namespace

extern "C" __attribute__((visibility("default")))
void* HmdDriverFactory(const char* pInterfaceName, int* pReturnCode) {
    if (std::strcmp(vr::IServerTrackedDeviceProvider_Version, pInterfaceName) == 0) {
        return &g_provider;
    }
    if (pReturnCode) {
        *pReturnCode = vr::VRInitError_Init_InterfaceNotFound;
    }
    return nullptr;
}
