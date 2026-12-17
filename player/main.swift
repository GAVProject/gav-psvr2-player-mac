// PSVR2 Player — 180°/360° video playback on PlayStation VR2 under macOS.
//
// Video is output to the headset display (4000x2040, side-by-side), head
// orientation is read from the headset's SLAM stream over USB (see cpsvr2.c),
// lens distortion is corrected using the calibration of the specific headset unit.
//
// Keys: Space — pause, R — recenter, F — projection, G — stereo layout,
// V — vertical flip, arrows — seek / volume, 9/0 — brightness,
// +/- — fisheye FOV or flat screen size, Q — quit.

import AppKit
import AVFoundation
import CoreAudio
import Metal
import MetalKit
import VideoToolbox
import simd

// MARK: - Metal shader

let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOut vs_main(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VSOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    // uv: (0,0) — top-left of the screen, y goes down
    o.uv = float2(p[vid].x * 0.5 + 0.5, 1.0 - (p[vid].y * 0.5 + 0.5));
    return o;
}

struct Uniforms {
    float4x4 rot;
    float4x4 panelInv; // world -> panel space (gaze anchor at the moment it was shown)
    float4 calibL;   // k1,k2,k3,k4 of the left eye
    float4 calibR;
    float4 p0;       // mode, stereo, fisheyeFovRad, flipV
    float4 p1;       // gyro in world axes (xyz) + scanout duration (w), seconds
    float4 p2;       // x: chromatic, y: UI panel visible, zw: cursor (panel texture uv)
    float4 p3;       // panel in tan space: center (xy), half-sizes (zw)
    float4 p4;       // x: has video, y: full-range YUV, z: BT.2020, w: BGRA frame
    float4 p5;       // x: passthrough on, y: camera FOV (rad), z: brightness, w: camera mode
    float4 p6;       // x: camera convergence, y: video stereo depth (fractions of frame)
    float4 p7;       // flat screen: half-sizes in tan units (xy), eye disparity (z), background brightness (w)
};

constant float FX = 0.3585564;
constant float FY = 0.3762281;
constant float PI = 3.14159265358979;

// Stereo layout: uv inside one eye's picture -> uv in the whole frame
static float2 layout_uv(float2 uv, int stereo, int eye) {
    if (stereo == 1) {
        uv.x = uv.x * 0.5 + (eye == 1 ? 0.5 : 0.0);
    } else if (stereo == 2) {
        uv.y = uv.y * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    return uv;
}

static float2 project_dir(float3 w, int mode, int stereo, int eye, float fovRad, float shift, thread bool &valid) {
    float u, v;
    valid = true;
    if (mode == 2) {
        // equidistant fisheye, forward axis -Z
        float cosT = clamp(-w.z, -1.0, 1.0);
        float theta = acos(cosT);
        if (theta > fovRad * 0.5) { valid = false; return float2(0.0); }
        float2 xy = w.xy;
        float len = length(xy);
        float2 d = len > 1e-6 ? xy / len : float2(0.0);
        float r = theta / fovRad;   // 0..0.5 at the edge
        u = 0.5 + r * d.x;
        v = 0.5 - r * d.y;
    } else {
        float lon = atan2(w.x, -w.z);
        float lat = asin(clamp(w.y, -1.0, 1.0));
        if (mode == 1) {
            // half-equirect 180°
            if (fabs(lon) > PI * 0.5) { valid = false; return float2(0.0); }
            u = lon / PI + 0.5;
        } else {
            u = lon / (2.0 * PI) + 0.5;
        }
        v = 0.5 - lat / PI;
    }
    // Stereo depth: shift the eye images horizontally toward/away from each
    // other (inside each eye's own frame) to push a too-close scene back
    if (shift != 0.0) {
        u = clamp(u + shift, 0.0, 1.0);
    }
    return layout_uv(float2(u, v), stereo, eye);
}

// Flat screen (mode 3): a rectangle across the forward axis, p.xy are its
// half-sizes in tan units. p.z is the per-eye disparity that puts it at a
// finite distance (like the UI panel), otherwise the parallax of 3D movies
// would diverge. Returns the uv inside one eye's picture
static float2 flat_uv(float3 w, int eye, float4 p, thread bool &valid) {
    valid = false;
    if (w.z > -1e-3) {
        return float2(0.0);
    }
    float sx = w.x / -w.z + (eye == 0 ? -p.z : p.z);
    float sy = w.y / -w.z;
    float2 uv = float2(sx / (2.0 * p.x) + 0.5, 0.5 - sy / (2.0 * p.y));
    valid = all(uv >= 0.0) && all(uv <= 1.0);
    return uv;
}

// Frames come in native YUV 4:2:0 (a third of the memory of BGRA: critical
// for 8K) and are converted to RGB here
static float3 yuv_to_rgb(float y, float2 cbcr, bool fullRange, bool bt2020) {
    if (!fullRange) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
    } else {
        cbcr -= 0.5;
    }
    float3 rgb;
    if (bt2020) {
        rgb = float3(y + 1.4746 * cbcr.y,
                     y - 0.16455 * cbcr.x - 0.57135 * cbcr.y,
                     y + 1.8814 * cbcr.x);
    } else { // BT.709
        rgb = float3(y + 1.5748 * cbcr.y,
                     y - 0.1873 * cbcr.x - 0.4681 * cbcr.y,
                     y + 1.8556 * cbcr.x);
    }
    return saturate(rgb);
}

// lod is the mip level of the luma plane; the 4:2:0 chroma plane is half
// the size, so the same footprint is one level lower there
static float3 sample_video(texture2d<float> texY, texture2d<float> texCbCr, sampler s,
                           float2 uv, float lod, float4 p4) {
    if (p4.w > 0.5) {
        return texY.sample(s, uv, level(lod)).rgb;
    }
    float yv = texY.sample(s, uv, level(lod)).r;
    float2 cc = texCbCr.sample(s, uv, level(max(lod - 1.0, 0.0))).rg;
    return yuv_to_rgb(yv, cc, p4.y > 0.5, p4.z > 0.5);
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        constant Uniforms &uni [[buffer(0)]],
                        device const packed_float3 *lut [[buffer(1)]],
                        texture2d<float> videoY [[texture(0)]],
                        texture2d<float> ui [[texture(1)]],
                        texture2d<float> videoCbCr [[texture(2)]],
                        texture2d<float> camL [[texture(3)]],
                        texture2d<float> camR [[texture(4)]],
                        texture2d<float> env [[texture(5)]]) {
    constexpr sampler smp(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    // Flat screen: the video comes as a mipmapped copy (see Renderer.mipmappedVideo)
    constexpr sampler smpMip(mag_filter::linear, min_filter::linear, mip_filter::linear,
                             address::clamp_to_edge);

    bool hasVideo = uni.p4.x > 0.5;

    int mode = int(uni.p0.x);
    int stereo = int(uni.p0.y);
    float fovRad = uni.p0.z;
    float flipV = uni.p0.w;

    int eye = in.uv.x < 0.5 ? 0 : 1;
    float fU = eye == 0 ? in.uv.x * 2.0 : (in.uv.x - 0.5) * 2.0;
    float fV = in.uv.y;

    float4 c = eye == 0 ? uni.calibL : uni.calibR;
    float k1 = c.x, k2 = c.y, k3 = c.z, k4 = c.w;

    float local_x = k1 + (fU * 2.0 - 1.0) * 0.9803922 * 0.9394987;
    float local_y = k2 + (fV * 2.0 - 1.0) * 0.9394987;

    float Rs = (local_x * local_x + local_y * local_y) * 1023.0;
    int idx = int(Rs);
    float3 scale;
    if (idx > -1 && idx + 1 < 1024) {
        float frac = Rs - float(idx);
        float3 t1 = float3(lut[idx + 1]);
        float3 t0 = float3(lut[idx]);
        scale = frac * t1 + (1.0 - frac) * t0;
    } else {
        float v = Rs - 1023.0;
        scale = float3(v * 0.003648639 + 1.592586,
                       v * 0.004862547 + 1.692979,
                       v * 0.007425308 + 1.841771);
    }

    float cxTan = eye == 0 ? 0.6603788 : 0.3396213;
    float3 rgb = float3(0.0);

    // Scanout correction: the panel scans top to bottom, so row uv.y sees
    // the pose time-shifted relative to the middle of the frame
    float3 gyroW = uni.p1.xyz;
    float rowTime = (in.uv.y - 0.5) * uni.p1.w;

    bool chromatic = uni.p2.x > 0.5;
    int chFrom = chromatic ? 0 : 1;
    int chTo = chromatic ? 2 : 1;

    for (int ch = chFrom; ch <= chTo; ch++) {
        float ny = local_y + (ch == 1 ? -0.0002302693 : 0.0);
        float a = local_x * scale[ch];
        float b = ny * scale[ch];

        float tanx = k3 * a - k4 * b;
        float tanyDown = k4 * a + k3 * b;

        // Outside the render area (per-eye uv outside [0,1]) — black
        float uvx = tanx * FX + cxTan;
        float uvy = tanyDown * FY + 0.5;
        if (uvx < 0.0 || uvx > 1.0 || uvy < 0.0 || uvy > 1.0) {
            continue;
        }

        float3 dir = normalize(float3(tanx, -tanyDown * flipV, -1.0));
        float3 w = (uni.rot * float4(dir, 0.0)).xyz;
        w = normalize(w + cross(gyroW, w) * rowTime);

        // p6.y — video depth: per-eye shift, mirrored between the eyes;
        // positive pushes the scene away, zero (default) leaves it untouched
        float depthShift = stereo == 0 ? 0.0 : (eye == 0 ? uni.p6.y : -uni.p6.y);
        bool valid;
        float3 sampled;
        if (mode == 3) {
            float2 suv = flat_uv(w, eye, uni.p7, valid);
            suv.x += depthShift;
            if (!valid || suv.x < 0.0 || suv.x > 1.0) {
                // Around the screen: the dimmed environment panorama
                sampled = float3(0.0);
                if (uni.p7.w > 0.0 && valid == false) {
                    bool envValid;
                    float2 euv = project_dir(w, 0, 0, 0, 0.0, 0.0, envValid);
                    sampled = env.sample(smp, euv).rgb * uni.p7.w;
                }
            } else if (hasVideo) {
                // Minification: one output pixel spans ~0.000921 of local
                // lens coordinates (1.84 over 2000 px), turned into tan units
                // by the LUT scale and the calibration matrix
                float pixTan = 0.000921 * scale[ch] * length(float2(k3, k4));
                float2 eyeTex = float2(videoY.get_width(), videoY.get_height());
                if (stereo == 1) {
                    eyeTex.x *= 0.5;
                } else if (stereo == 2) {
                    eyeTex.y *= 0.5;
                }
                float2 texels = pixTan / (2.0 * uni.p7.xy) * eyeTex;
                float lod = max(log2(max(texels.x, texels.y)), 0.0);
                sampled = sample_video(videoY, videoCbCr, smpMip, layout_uv(suv, stereo, eye), lod, uni.p4);
            } else {
                sampled = float3(0.16);
            }
        } else {
            float2 uv = project_dir(w, mode, stereo, eye, fovRad, depthShift, valid);
            if (!valid) {
                continue;
            }
            sampled = hasVideo
                ? sample_video(videoY, videoCbCr, smp, uv, 0.0, uni.p4)
                : float3(0.16); // background when no file is open
        }

        if (chromatic) {
            rgb[ch] = sampled[ch];
        } else {
            rgb = sampled;
        }
    }

    // Passthrough: view from the headset's front cameras. The cameras are
    // rigidly attached to the body, so head pose is not applied — the image
    // stays fixed in the field of view. Lens model is equidistant (fisheye),
    // FOV is adjustable.
    if (uni.p5.x > 0.5) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float ptx = k3 * aG - k4 * bG;
        float ptyDown = k4 * aG + k3 * bG;

        float3 dir = normalize(float3(ptx, -ptyDown, -1.0));
        float theta = acos(clamp(-dir.z, -1.0, 1.0));
        float r = theta / uni.p5.y;
        if (r <= 0.5) {
            float2 xy = dir.xy;
            float len = length(xy);
            float2 d = len > 1e-6 ? xy / len : float2(0.0);
            // p5.w: 0 — left camera to both eyes, 1 — right, 2 — stereo.
            // p6.x — convergence: shifts the images toward each other,
            // compensating the camera baseline (wider than the IPD)
            int camMode = int(uni.p5.w);
            bool stereoMode = camMode == 2;
            bool useR = camMode == 1 || (stereoMode && eye == 1);
            float shift = stereoMode ? (eye == 0 ? uni.p6.x : -uni.p6.x) : 0.0;

            // The 1016x1016 frame sits in a 1024-wide texture
            float u = (0.5 + r * d.x + shift) * (1016.0 / 1024.0);
            float v = 0.5 - r * d.y;
            float g = useR ? camR.sample(smp, float2(u, v)).r
                           : camL.sample(smp, float2(u, v)).r;
            rgb = float3(saturate(g * uni.p5.z));
        } else {
            rgb = float3(0.0);
        }
    }

    // Control panel: anchored in space along the gaze direction at the moment
    // it was shown (~1.5 m, slight parallax). The ray direction is transformed
    // by the current pose into world space, then into panel space; coordinates
    // use the green channel, without the video flip
    if (uni.p2.y > 0.5) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float panelTanX = k3 * aG - k4 * bG;
        float panelTanUp = -(k4 * aG + k3 * bG);

        float3 wDir = (uni.rot * float4(panelTanX, panelTanUp, -1.0, 0.0)).xyz;
        float3 pDir = (uni.panelInv * float4(wDir, 0.0)).xyz;
        if (pDir.z < -1e-3) {
            float disp = eye == 0 ? 0.021 : -0.021;
            float2 pc = uni.p3.xy;
            float2 ph = uni.p3.zw;
            float pu = (pDir.x / -pDir.z - disp - pc.x) / (2.0 * ph.x) + 0.5;
            float pv = (pDir.y / -pDir.z - pc.y) / (2.0 * ph.y) + 0.5;
            // Margin around the panel (values match UIOverlay.marginU/V):
            // the cursor may go past the edge, clicking there hides the panel;
            // the texture edge is transparent, so clamp_to_edge doesn't smear
            if (pu >= -0.05 && pu <= 1.05 && pv >= -0.10 && pv <= 1.10) {
                float2 tuv = float2(pu, 1.0 - pv);
                float4 uiC = ui.sample(smp, tuv);

                // Virtual cursor: white dot with a dark outline
                float2 dvec = (tuv - uni.p2.zw) * float2(2.0, 1.0); // panel aspect 2:1
                float dcur = length(dvec);
                if (dcur < 0.014) {
                    uiC = float4(1.0, 1.0, 1.0, 1.0);
                } else if (dcur < 0.020) {
                    uiC = float4(0.0, 0.0, 0.0, 1.0);
                }

                rgb = rgb * (1.0 - uiC.a) + uiC.rgb; // premultiplied alpha
            }
        }
    }

    return float4(rgb, 1.0);
}
"""#

// MARK: - Playback settings

enum Projection: Int32, CaseIterable {
    case equirect360 = 0
    case equirect180 = 1
    case fisheye = 2
    case flat = 3 // ordinary 2D/3D movie on a virtual screen

    var label: String {
        switch self {
        case .equirect360: return "equirect 360°"
        case .equirect180: return "half-equirect 180°"
        case .fisheye: return "fisheye"
        case .flat: return "flat screen"
        }
    }

    var shortLabel: String {
        switch self {
        case .equirect360: return "360°"
        case .equirect180: return "180°"
        case .fisheye: return "fisheye"
        case .flat: return "Flat"
        }
    }
}

enum StereoLayout: Int32, CaseIterable {
    case mono = 0
    case sbs = 1
    case tb = 2

    var label: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "stereo SBS"
        case .tb: return "stereo top/bottom"
        }
    }

    var shortLabel: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "SBS"
        case .tb: return "TB"
        }
    }
}

struct PlaybackConfig: Equatable {
    var projection = Projection.equirect180
    var stereo = StereoLayout.sbs
    // Clamped: the shader divides by the FOV
    var fisheyeFovDeg: Float = 190 {
        didSet { fisheyeFovDeg = max(60, min(240, fisheyeFovDeg)) }
    }
    var flipV: Float = 1
    // Stereo depth: horizontal shift of the eye images (fraction of the
    // per-eye frame). Positive pushes the scene away — for videos with
    // uncomfortably close shots. Separate from the passthrough convergence;
    // 0 for a new file, remembered per file like the rest (FormatStore)
    var depth: Float = 0

    // Result of the automatic guess. The flags tell which parts the file name
    // actually named: the rest are defaults that container metadata may
    // override once the track is loaded
    struct Detection {
        var config = PlaybackConfig()
        var projectionFromName = false
        var stereoFromName = false

        // Container metadata (ProjectionKind / ViewPackingKind format
        // description extensions, MV-HEVC eye views) and the frame size fill
        // in what the file name left open. Returns true if the config changed
        mutating func apply(projectionKind: String?, viewPacking: String?, multiview: Bool,
                            width: Int, height: Int) -> Bool {
            let before = config
            let aspect = height > 0 ? Double(width) / Double(height) : 2
            if !projectionFromName {
                switch projectionKind {
                case "Equirectangular": config.projection = .equirect360
                case "HalfEquirectangular": config.projection = .equirect180
                case "Rectilinear": config.projection = .flat // iPhone / Vision Pro spatial video
                case nil:
                    // VR frames are 2:1 (180° SBS, 360° mono), 1:1 (360° TB,
                    // 180° mono) or rarely 1:2 / 4:1; anything else (16:9,
                    // scope, 4:3, full-SBS 32:9) is an ordinary movie
                    let vr = [0.5, 1, 2, 4].contains { abs(aspect / $0 - 1) < 0.03 }
                    if !vr {
                        config.projection = .flat
                    }
                default: break // unknown kind: keep the guess
                }
            }
            if !stereoFromName {
                switch viewPacking {
                case "SideBySide": config.stereo = .sbs
                case "OverUnder": config.stereo = .tb
                default:
                    // MV-HEVC keeps the eyes in separate layers and the
                    // decoder delivers only the base one: a single-eye frame.
                    // An unpacked full sphere is mono as well
                    if multiview || projectionKind == "Equirectangular" {
                        config.stereo = .mono
                    } else if config.projection == .flat {
                        // Untagged movie: mono, unless the frame holds two
                        // full-size 16:9…scope pictures side by side or stacked
                        config.stereo = aspect > 3.2 ? .sbs : (aspect > 0.8 && aspect < 0.95 ? .tb : .mono)
                    }
                }
            }
            return config != before
        }
    }

    // Picture aspect of one eye on the flat screen. Half-SBS / half-TB
    // squeeze each eye into half the frame and are shown stretched back:
    // an eye narrower than 1.25:1 (half-SBS of 16:9 is 0.89, of scope 1.2)
    // or wider than 3:1 (half-TB of 16:9 is 3.56) is taken as squeezed
    static func flatAspect(width: Int, height: Int, stereo: StereoLayout) -> Float {
        guard width > 0, height > 0 else { return 16.0 / 9.0 }
        let frame = Float(width) / Float(height)
        switch stereo {
        case .mono: return frame
        case .sbs: return frame / 2 < 1.25 ? frame : frame / 2
        case .tb: return frame * 2 > 3 ? frame : frame * 2
        }
    }

    // Fisheye lens names used by DeoVR-style file names → FOV in degrees
    private static let fisheyeLenses: [String: Float] = [
        "MKX200": 200, "MKX220": 220, "VRCA220": 220, "RF52": 190,
    ]

    // Guess the format from the file name. Short tags (_LR, _TB, _3DH…) are
    // matched as whole tokens between separators, and 180/360 must not be
    // part of a longer number (3600x1800, 1360…)
    static func detect(from name: String) -> Detection {
        var d = Detection()
        let n = (name as NSString).deletingPathExtension.uppercased()
        let tokens = Set(n.components(separatedBy: CharacterSet.alphanumerics.inverted))
        func standalone(_ number: String) -> Bool {
            n.range(of: "(?<![0-9])\(number)(?![0-9P])", options: .regularExpression) != nil
        }

        if let lens = fisheyeLenses.first(where: { tokens.contains($0.key) }) {
            d.config.projection = .fisheye
            d.config.fisheyeFovDeg = lens.value
            d.projectionFromName = true
        } else if n.contains("FISHEYE") || n.contains("VR180FISH") {
            d.config.projection = .fisheye
            if let range = n.range(of: #"FISHEYE\d{3}(?![0-9])"#, options: .regularExpression),
               let fov = Float(n[range].dropFirst("FISHEYE".count)) {
                d.config.fisheyeFovDeg = fov
            }
            d.projectionFromName = true
        } else if standalone("360") {
            d.config.projection = .equirect360
            d.projectionFromName = true
        } else if standalone("180") {
            d.config.projection = .equirect180
            d.projectionFromName = true
        }

        let hasToken = { (list: [String]) in list.contains(where: tokens.contains) }
        if hasToken(["TB", "OU", "3DV", "HTB", "HOU", "FTB", "FOU"]) || n.contains("OVERUNDER") || n.contains("TOPBOTTOM") {
            d.config.stereo = .tb
            d.stereoFromName = true
        } else if hasToken(["LR", "3DH"]) || n.contains("SBS") || n.contains("SIDEBYSIDE") {
            d.config.stereo = .sbs
            d.stereoFromName = true
        } else if hasToken(["MONO"]) {
            d.config.stereo = .mono
            d.stereoFromName = true
        } else if d.config.projection == .equirect360 {
            // An untagged full sphere is almost always mono; untagged 180 and
            // fisheye are almost always SBS (the default)
            d.config.stereo = .mono
        }
        return d
    }
}

// Headset panel brightness (0.1…1), remembered between launches. The command
// is a USB control transfer, so it goes through the control queue
enum HeadsetBrightness {
    private static let key = "brightness"

    static var value: Float {
        let saved = UserDefaults.standard.object(forKey: key) as? Float ?? 1
        return max(0.1, min(1, saved))
    }

    static func change(by delta: Float) -> Float {
        let v = max(0.1, min(1, ((value + delta) * 10).rounded() / 10))
        UserDefaults.standard.set(v, forKey: key)
        psvr2ControlQueue.async { _ = psvr2_set_brightness(v) }
        return v
    }
}

// MARK: - Head tracking

final class HeadTracker {
    private var recenter = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var didAutoRecenter = false
    private let correction = simd_quatf(ix: 0, iy: 0, iz: sqrt(0.5), r: sqrt(0.5))
    var connected = false
    var predictionEnabled = true
    // Pose lookahead = time from the pose sample to the photons. Normally the
    // renderer measures it per frame from display feedback (frameLookaheadS,
    // see Renderer.poseLookahead) and [ / ] only add a bias on top. The T key
    // switches to the old fixed value (extraLookaheadS, then tuned by [ / ]);
    // its default follows the panel rate — see Renderer.setPanelRate
    var displayTimedLookahead = true
    var lookaheadBiasS: Float = 0
    var extraLookaheadS: Float = 0.010
    var frameLookaheadS: Float = 0.010

    // Orientation in x-right, y-up, -z-forward space (Monado axes)
    private func currentOrientation() -> simd_quatf? {
        // SLAM updates at ~60 Hz, render at the panel rate (90/120 Hz): the C core integrates the
        // pose forward with IMU samples (2000 Hz) and extrapolates by the
        // output latency
        if predictionEnabled {
            var q = [Float](repeating: 0, count: 4)
            guard psvr2_get_predicted_quat(frameLookaheadS, &q) == 1 else { return nil }
            let mapped = simd_quatf(ix: q[1], iy: q[2], iz: q[3], r: q[0])
            return (correction * mapped).normalized
        }

        var q = [Float](repeating: 0, count: 4)
        var p = [Float](repeating: 0, count: 3)
        guard psvr2_get_pose(&q, &p) == 1 else { return nil }
        let mapped = simd_quatf(ix: -q[2], iy: -q[1], iz: q[3], r: q[0])
        return (correction * mapped).normalized
    }

    // Manual view adjustment (dragging the scene with the right button):
    // pitch only. Horizontal alignment is handled by recenter, and manual yaw
    // combined with pitch geometrically produces roll and "flying over the
    // pole" — so there is none.
    // The mouse sets the target; frames catch up smoothly via a slerp follower
    private var offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var offsetCurrent = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var manualPitch: Float = 0
    private var lastSmoothTime = CACurrentMediaTime()

    func requestRecenter() {
        didAutoRecenter = false
        manualPitch = 0
        offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        offsetCurrent = offsetTarget
    }

    // Full recenter (long Fn press): the video center goes exactly where the
    // gaze points right now, including head pitch. For watching while lying down
    func requestFullRecenter() {
        guard let q = currentOrientation() else {
            requestRecenter()
            return
        }
        let f = q.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
        didAutoRecenter = true
        // Compensate head pitch with a manual scene pitch
        manualPitch = max(-1.4, min(1.4, -asin(max(-1, min(1, f.y)))))
        offsetTarget = simd_quatf(angle: manualPitch, axis: SIMD3<Float>(1, 0, 0))
        offsetCurrent = offsetTarget
    }

    func addManualRotation(dxPx: Double, dyPx: Double) {
        _ = dxPx // horizontal is intentionally ignored
        let sens: Float = 0.002 // rad per pixel (~0.11°)
        // Pitch limited to ~±80°
        manualPitch = max(-1.4, min(1.4, manualPitch + Float(dyPx) * sens))
        offsetTarget = simd_quatf(angle: manualPitch, axis: SIMD3<Float>(1, 0, 0))
    }

    private func smoothManual() {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, now - lastSmoothTime))
        lastSmoothTime = now
        // Exponential follower, ~90 ms to target
        let alpha = 1 - expf(-dt * 12)
        offsetCurrent = simd_slerp(offsetCurrent, offsetTarget, alpha)
    }

    // Angular velocity in world (already recentered) space — for per-row
    // scanout correction in the shader
    private(set) var worldAngularVelocity = SIMD3<Float>(repeating: 0)

    // Last view pose — used to anchor the UI panel
    private(set) var viewQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    func viewRotation() -> float4x4 {
        guard let q = currentOrientation() else {
            // No pose (not started yet, or the stream went stale): keep the
            // last view instead of jumping to identity
            connected = false
            worldAngularVelocity = .zero
            return float4x4(viewQuat)
        }
        connected = true

        if !didAutoRecenter {
            // Remove yaw only, keeping the horizon
            let f = q.act(SIMD3<Float>(0, 0, -1))
            let yaw = atan2(-f.x, -f.z)
            recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
            didAutoRecenter = true
        }

        smoothManual()
        let view = offsetCurrent * recenter * q
        viewQuat = view

        var gyro = [Float](repeating: 0, count: 3)
        var age: Double = 0
        if psvr2_get_motion(&gyro, &age) == 1 {
            // Gyro in body axes -> world axes of the current view
            worldAngularVelocity = view.act(SIMD3<Float>(gyro[0], gyro[1], gyro[2]))
        } else {
            worldAngularVelocity = .zero
        }

        return float4x4(view)
    }
}

// MARK: - Uniforms

struct Uniforms {
    var rot: float4x4
    var panelInv: float4x4 // world -> panel space (anchor at the moment it was shown)
    var calibL: SIMD4<Float>
    var calibR: SIMD4<Float>
    var p0: SIMD4<Float>
    var p1: SIMD4<Float> // gyro in world axes (xyz) + scanout duration, seconds
    var p2: SIMD4<Float> // chromatic, panel visible, cursor uv
    var p3: SIMD4<Float> // panel: center and half-sizes in tan space
    var p4: SIMD4<Float> // has video, full-range YUV, BT.2020
    var p5: SIMD4<Float> // passthrough on, camera FOV (rad), brightness, camera mode
    var p6: SIMD4<Float> // camera convergence, video stereo depth
    var p7: SIMD4<Float> // flat screen: half-sizes in tan units, eye disparity, background brightness
}

// MARK: - Video

final class VideoSource {
    private var unicornVideo: UnicornVideo?
    let player: AVPlayer
    private var output: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private(set) var textureY: MTLTexture?
    private(set) var textureCbCr: MTLTexture?
    // The CVMetalTexture wrappers (and the pixel buffer) behind the current
    // textures. They must stay alive until the GPU is done with the frame,
    // otherwise the buffer returns to the decoder's pool and may be rewritten
    // while still being sampled — the renderer holds them in its command
    // buffer completion handler
    private(set) var frameRefs: [AnyObject] = []
    private(set) var fullRange = false
    private(set) var bt2020 = false
    private(set) var isBGRA = false
    private(set) var audioDeviceID: AudioDeviceID?
    private var endObserver: NSObjectProtocol?
    let url: URL
    var onUnsupported: ((String) -> Void)?
    // Format hints found in the track: ProjectionKind, ViewPackingKind,
    // MV-HEVC stereo pair, frame width and height (called on main)
    var onFormatMetadata: ((String?, String?, Bool, Int, Int) -> Void)?
    private var loggedFormat = false
    private var noFrameSince = CACurrentMediaTime()
    private var gotAnyFrame = false
    // Not every file delivers frames in the requested format: if no frames
    // arrive, try the other variants in turn
    private var formatAttempt = 0

    private enum OutputRecipe {
        case attributes([String: Any]?)
        case settings([String: Any])
    }

    private static let yuvFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    private static let formatAttempts: [OutputRecipe] = [
        // Native YUV: a third of the memory, important for 8K
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // MV-HEVC (Apple/DeoVR stereo video): without an explicit layer
        // request the decoder may not deliver frames at all
        .settings([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoDecompressionPropertiesKey: [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0],
            ],
        ]),
        // 8-bit YUV only
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // Let the system decide
        .attributes([kCVPixelBufferMetalCompatibilityKey as String: true]),
        .attributes(nil),
    ]

    init(url: URL, device: MTLDevice) {
        self.url = url
        let source = AVURLAsset(url: url)
        var native: UnicornVideo?
        var selectedAsset: AVAsset = source

        if let audio = source.tracks(withMediaType: .audio).first {
            let composition = AVMutableComposition()

            if let track = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) {
                do {
                    try track.insertTimeRange(
                        audio.timeRange,
                        of: audio,
                        at: audio.timeRange.start
                    )

                    native = UnicornVideo(
                        url: url,
                        force: CommandLine.arguments.contains("--libav")
                    )

                    if native != nil {
                        selectedAsset = composition
                    }
                } catch {
                    print("[libav] audio composition failed: \(error)")
                }
            }
        }

        unicornVideo = native

        let item = AVPlayerItem(asset: selectedAsset)
        // Without pitch correction, audio at rates ≠ 1× turns into a squeak
        item.audioTimePitchAlgorithm = .timeDomain
        output = Self.makeOutput(attempt: 0)
        if unicornVideo == nil {
            item.add(output)
            print("[video] Apple AVFoundation backend")
        } else {
            print("[video] UNICORN native libav backend")
        }
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        // At end of file — stop and rewind to the start (no looping);
        // "Play" will start from the beginning
        describeTracks(source)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            print("[player] end of file")
            if let self {
                ResumeStore.set(nil, for: self.url) // watched to the end — restart
            }
        }

        // Save the position periodically so playback can resume there next time
        saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.savePosition()
        }
    }

    private var saveTimer: Timer?

    func savePosition() {
        guard let item = player.currentItem, item.duration.isNumeric else { return }
        let t = player.currentTime().seconds
        let d = item.duration.seconds
        guard t.isFinite, d > 60 else { return } // don't remember short clips
        if t > 15 && t < d - 30 {
            ResumeStore.set(t, for: url)
        } else if t >= d - 30 {
            ResumeStore.set(nil, for: url)
        }
    }

    private func describeTracks(_ asset: AVAsset) {
        Task {
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first else {
                print("[video] No video track found")
                return
            }
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let fps = (try? await track.load(.nominalFrameRate)) ?? 0
            let decodable = (try? await track.load(.isDecodable)) ?? false
            let playable = (try? await track.load(.isPlayable)) ?? false
            let formats = (try? await track.load(.formatDescriptions)) ?? []

            var codec = "?"
            var extra = ""
            var projectionKind: String?
            var viewPacking: String?
            var multiview = false
            if let desc = formats.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                codec = String(bytes: [
                    UInt8((sub >> 24) & 0xff), UInt8((sub >> 16) & 0xff),
                    UInt8((sub >> 8) & 0xff), UInt8(sub & 0xff),
                ], encoding: .ascii) ?? "?"

                if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    // Marker of multi-layer (stereo) HEVC
                    if exts.keys.contains(where: { $0.contains("Heroes") || $0.contains("MVHEVC") }) {
                        extra += ", MV-HEVC"
                    }
                    // Literal keys: the constants need macOS 14/15
                    projectionKind = exts["ProjectionKind"] as? String
                    viewPacking = exts["ViewPackingKind"] as? String
                    multiview = exts["HasLeftStereoEyeView"] as? Bool == true
                        && exts["HasRightStereoEyeView"] as? Bool == true
                    if let projectionKind {
                        extra += ", projection \(projectionKind)"
                    }
                    if let viewPacking {
                        extra += ", packing \(viewPacking)"
                    }
                }
                extra += ", layers: \(formats.count)"
            }
            await MainActor.run { [projectionKind, viewPacking, multiview] in
                self.onFormatMetadata?(projectionKind, viewPacking, multiview,
                                       Int(size.width), Int(size.height))
            }

            print("[video] Track: \(codec), \(Int(size.width))x\(Int(size.height)), "
                + "\(String(format: "%.0f", fps)) fps, "
                + "decodable: \(decodable ? "yes" : "NO"), "
                + "playable: \(playable ? "yes" : "NO")\(extra)")

            // hev1 keeps codec parameters inside the stream — AVFoundation
            // cannot decode that; remuxing to hvc1 (lossless) is needed
            if self.unicornVideo == nil && (codec == "hev1" || !decodable) {
                let hint = codec == "hev1"
                    ? "hev1 format is not supported by macOS. Remux losslessly:"
                    : "Video track cannot be decoded. Remuxing may help:"
                print("[video] \(hint)")
                print("[video]   tools/fix-hev1 \"\(self.url.path)\"")
                await MainActor.run {
                    self.onUnsupported?(codec == "hev1"
                        ? "hev1 format not supported — remux needed (see log)"
                        : "Video cannot be decoded (see log)")
                }
            }
        }
    }

    // Explicit stop when replacing the file
    func stop() {
        unicornVideo?.stop()
        unicornVideo = nil
        savePosition()
        saveTimer?.invalidate()
        saveTimer = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    deinit {
        stop()
        // Diagnostics: if this line doesn't appear when switching files,
        // something is holding on to the old source
        print("[video] source released: \(url.lastPathComponent)")
    }

    func routeAudioToHeadset() {
        // Find the "PS VR2" audio output via CoreAudio and route sound there
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return }

        for id in ids {
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let err = withUnsafeMutablePointer(to: &name) { ptr -> OSStatus in
                AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, ptr)
            }
            guard err == noErr else { continue }
            if (name as String).contains("PS VR2") || (name as String).contains("PSVR2") {
                // The headset exposes more than one device under this name,
                // including its input-only mic. Routing AVPlayer's output to
                // a device with no output streams silently breaks audio
                // rendering — which stalls playback entirely, since
                // AVPlayer's clock is normally driven by the audio output
                var streamAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyStreams,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain)
                var streamSize: UInt32 = 0
                let hasOutput = AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr
                    && streamSize > 0
                guard hasOutput else {
                    print("[audio] skipping input-only device: \(name)")
                    continue
                }

                var uidAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceUID,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                var uid: CFString = "" as CFString
                var uidSize = UInt32(MemoryLayout<CFString>.size)
                let uidErr = withUnsafeMutablePointer(to: &uid) { ptr -> OSStatus in
                    AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, ptr)
                }
                if uidErr == noErr {
                    player.audioOutputDeviceUniqueID = uid as String
                    audioDeviceID = id
                    print("[audio] Audio routed to headset: \(name)")
                }
                return
            }
        }
    }

    // The device's "virtual" system volume ('vmvc') — controlled by the slider
    // in Sound settings when the USB device has no volume control of its own
    private static let virtualMainVolume = AudioObjectPropertySelector(0x766D_7663) // 'vmvc'

    // (selector, element) pairs in order of preference: hardware control,
    // per-channel, then the macOS virtual volume
    private var volumeAddresses: [AudioObjectPropertyAddress] {
        let candidates: [(AudioObjectPropertySelector, UInt32)] = [
            (kAudioDevicePropertyVolumeScalar, UInt32(kAudioObjectPropertyElementMain)),
            (kAudioDevicePropertyVolumeScalar, 1),
            (kAudioDevicePropertyVolumeScalar, 2),
            (Self.virtualMainVolume, UInt32(kAudioObjectPropertyElementMain)),
        ]
        return candidates.map {
            AudioObjectPropertyAddress(
                mSelector: $0.0,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: $0.1)
        }
    }

    func deviceVolume() -> Float? {
        guard let id = audioDeviceID else { return nil }
        for var addr in volumeAddresses {
            guard AudioObjectHasProperty(id, &addr) else { continue }
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
        return nil
    }

    func setDeviceVolume(_ v: Float) -> Bool {
        guard let id = audioDeviceID else { return false }
        var vol = Float32(max(0, min(1, v)))
        let size = UInt32(MemoryLayout<Float32>.size)
        var ok = false
        for var addr in volumeAddresses {
            guard AudioObjectHasProperty(id, &addr) else { continue }
            if AudioObjectSetPropertyData(id, &addr, 0, nil, size, &vol) == noErr {
                ok = true
                if addr.mSelector != kAudioDevicePropertyVolumeScalar || addr.mElement == UInt32(kAudioObjectPropertyElementMain) {
                    break // main or virtual control only needs to be set once
                }
            }
        }
        return ok
    }

    private static func makeOutput(attempt: Int) -> AVPlayerItemVideoOutput {
        switch formatAttempts[attempt] {
        case .attributes(let attrs):
            if let attrs {
                return AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
            }
            return AVPlayerItemVideoOutput(outputSettings: nil)
        case .settings(let settings):
            return AVPlayerItemVideoOutput(outputSettings: settings)
        }
    }

    func updateTexture() {
        let pbCandidate: CVPixelBuffer?

        if let unicornVideo {
            pbCandidate = unicornVideo.frame(
                at: player.currentTime().seconds
            )
        } else {
            let t = output.itemTime(
                forHostTime: CACurrentMediaTime()
            )

            pbCandidate = output.copyPixelBuffer(
                forItemTime: t,
                itemTimeForDisplay: nil
            )
        }
        // No hasNewPixelBuffer check: some files deliver frames without
        // reporting them via that flag
        guard let pb = pbCandidate,
              let cache = textureCache else {
            if unicornVideo == nil {
                retryOtherFormatIfNeeded()
            }
            return
        }
        noFrameSince = CACurrentMediaTime()
        gotAnyFrame = true

        let format = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        if let matrix = CVBufferGetAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil)?
            .takeUnretainedValue() as? NSString {
            bt2020 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as NSString)
        }

        if !loggedFormat {
            loggedFormat = true
            let fourCC = String(bytes: [
                UInt8((format >> 24) & 0xff), UInt8((format >> 16) & 0xff),
                UInt8((format >> 8) & 0xff), UInt8(format & 0xff),
            ], encoding: .ascii) ?? "?"
            print("[video] \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) "
                + "\(fourCC), \(tenBit ? "10-bit" : "8-bit"), "
                + "\(fullRange ? "full" : "video") range, \(bt2020 ? "BT.2020" : "BT.709")")
        }

        // Non-planar frame (BGRA) — read as RGB, no YUV conversion needed
        isBGRA = CVPixelBufferGetPlaneCount(pb) == 0
        if isBGRA {
            if let (tex, ref) = makeTexture(pb, cache: cache, plane: 0, format: .bgra8Unorm) {
                textureY = tex
                textureCbCr = tex
                frameRefs = [pb, ref]
            }
            return
        }

        let yFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        let cbcrFormat: MTLPixelFormat = tenBit ? .rg16Unorm : .rg8Unorm

        // Both planes or neither: never mix planes of different frames
        if let (y, yRef) = makeTexture(pb, cache: cache, plane: 0, format: yFormat),
           let (cbcr, cbcrRef) = makeTexture(pb, cache: cache, plane: 1, format: cbcrFormat) {
            textureY = y
            textureCbCr = cbcr
            frameRefs = [pb, yRef, cbcrRef]
        }
    }

    private func makeTexture(_ pb: CVPixelBuffer, cache: CVMetalTextureCache,
                             plane: Int, format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        let w = CVPixelBufferGetWidthOfPlane(pb, plane)
        let h = CVPixelBufferGetHeightOfPlane(pb, plane)
        var cvTex: CVMetalTexture?
        let res = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pb, nil, format, w, h, plane, &cvTex)
        guard res == kCVReturnSuccess, let cvTex else {
            print("[video] failed to create texture for plane \(plane): code \(res)")
            return nil
        }
        guard let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        return (tex, cvTex)
    }

    // No frames — try the next pixel format
    private func retryOtherFormatIfNeeded() {
        guard !gotAnyFrame, player.rate != 0,
              CACurrentMediaTime() - noFrameSince > 2,
              let item = player.currentItem else { return }
        noFrameSince = CACurrentMediaTime()

        guard formatAttempt + 1 < Self.formatAttempts.count else {
            print("[video] No frames arrive in any format. Status: "
                + "\(item.status.rawValue)"
                + (item.error.map { ", error: \($0.localizedDescription)" } ?? ""))
            gotAnyFrame = true // stop trying
            return
        }

        formatAttempt += 1
        item.remove(output)
        output = Self.makeOutput(attempt: formatAttempt)
        item.add(output)
        loggedFormat = false
        print("[video] No frames — switching to format #\(formatAttempt + 1)")
    }
}

// MARK: - Frame pacing

// Shared between the CVDisplayLink thread and the main thread
final class FramePacer {
    private let lock = NSLock()
    private var pending = false
    private var outputHostTime: UInt64 = 0
    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) * 1e-9
    }()

    // Display link thread. true — no draw is queued yet, queue one
    func vsync(outputHostTime: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.outputHostTime = outputHostTime
        if pending { return false }
        pending = true
        return true
    }

    // Main thread, right before drawing: the time (CACurrentMediaTime scale)
    // at which the display link expects the frame on screen
    func takeOutputTime() -> Double {
        lock.lock()
        defer { lock.unlock() }
        pending = false
        return Double(outputHostTime) * Self.timebase
    }
}

// MARK: - Renderer

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let lutBuffer: MTLBuffer
    let placeholderY: MTLTexture
    let placeholderCbCr: MTLTexture
    // Environment instead of gray emptiness while no file is open: a 360°
    // equirect panorama from Resources (generated by tools/nebula.swift),
    // loaded in the background after startup
    private var envTexture: MTLTexture?
    let tracker = HeadTracker()
    var video: VideoSource?
    // Every change made while a file is open (keys, Format menu) is a manual
    // choice: remembered per file unless it matches the automatic guess
    var config: PlaybackConfig {
        didSet {
            guard config != oldValue, let url = video?.url else { return }
            FormatStore.set(config == detection.config ? nil : config, for: url)
        }
    }
    // What the file name and container metadata suggest for the open file
    var detection = PlaybackConfig.Detection()
    // Flat screen width as a view angle. A viewing preference rather than a
    // property of the file, so it is global, not part of PlaybackConfig
    var screenWidthDeg: Float = UserDefaults.standard.object(forKey: "screenSize") as? Float ?? 80 {
        didSet {
            screenWidthDeg = max(30, min(140, screenWidthDeg))
            UserDefaults.standard.set(screenWidthDeg, forKey: "screenSize")
        }
    }
    // The flat screen sits at ~3 m: per-eye disparity in tan units (half the
    // IPD over the distance; the UI panel uses 0.021 for ~1.5 m). Nearer than
    // a real cinema on purpose: 3D movies are mastered for TV-sized screens,
    // and their background parallax would diverge on a far, huge one
    static let screenDisparity: Float = 0.0105
    // The panorama around the flat screen, dimmed like a cinema hall
    static let screenSurround: Float = 0.3
    // Mipmapped copy of the current frame for the flat screen (see mipmappedVideo)
    private var mipY: MTLTexture?
    private var mipCbCr: MTLTexture?
    private weak var mipSource: MTLTexture?
    var calibration: [Float]
    var chromaticEnabled = true
    var scanlineEnabled = true
    var overlay: UIOverlay!
    // Playback rate; reset to 1× when a new file is opened
    var playbackRate: Float = 1.0
    // View from the headset cameras (double Fn press or the B key)
    var passthrough: PassthroughSource?
    private var pausedByPassthrough = false
    // UI panel in tan space: center and half-sizes (2:1 aspect like the texture)
    let panelCenter = SIMD2<Float>(0, -0.05)
    let panelHalf = SIMD2<Float>(0.5, 0.25)
    // Panel anchor in world space: gaze direction (yaw+pitch, no roll)
    // at the moment it was shown
    private var panelAnchor = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    // Panel scanout: 2040/2200 of the frame's rows per refresh period (from
    // the Monado driver). The headset runs at 120 or 90 Hz — the duration
    // follows the active display mode (see setPanelRate)
    private(set) var panelHz: Float = 120
    private(set) var scanoutDuration: Float = (1.0 / 120.0) * (2040.0 / 2200.0)

    func setPanelRate(hz: Double) {
        guard hz > 30, abs(Float(hz) - panelHz) > 0.5 else { return }
        panelHz = Float(hz)
        scanoutDuration = (1.0 / panelHz) * (2040.0 / 2200.0)
        // Default lookahead ≈ 1.2 frames: 10 ms at 120 Hz, 13.3 ms at 90 Hz
        tracker.extraLookaheadS = 1.2 / panelHz
        print(String(format: "[display] panel mode %.0f Hz: scanout %.1f ms, lookahead %.1f ms",
            hz, scanoutDuration * 1000, tracker.extraLookaheadS * 1000))
    }

    // Diagnostics
    private var statFrames = 0
    private var statGpuTime = 0.0
    private var statLastReport = CACurrentMediaTime()
    // Main-thread cost of a frame, the longest gap between frames (hitches)
    // and the measured pose-to-scanout latency
    private var statCpuTime = 0.0
    private var statCpuMax = 0.0
    private var statGapMax = 0.0
    private var statLastDraw = 0.0
    private var statLatSum = 0.0
    private var statLatMin = 1e9
    private var statLatMax = 0.0
    private var statLatCount = 0
    private var statOutErrSum = 0.0
    private var statLookaheadSum = 0.0
    private var statMissed = 0
    // When the display link expects the frame being drawn to hit the screen
    var displayOutputTime = 0.0
    // Measured: how many refresh periods after that time frames really appear.
    // 1 is the normal state (a finished frame waits in the layer's queue);
    // 0 happens while the GPU finishes early enough. 2 means an extra frame
    // sits in the queue: left alone, that is where the pipeline ends up after
    // any display-side stall and stays (all drawables in flight, +1 period of
    // latency for the rest of the session). Dropping one frame drains it.
    // Measured over 94 s idle: untouched — 2 deep ~85 % of the time; with the
    // drain below — 1 deep 98 % of the time at the cost of 2 dropped frames.
    // (Tried and rejected: maximumDrawableCount = 2 — fps falls to ~100;
    // refusing a second frame within one refresh interval — no gain.)
    private var presentDelayHistory: [Int] = []
    private(set) var presentDelayPeriods = 1
    private var deepQueueFrames = 0

    private let smoothPacing =
        !CommandLine.arguments.contains("--normal-pacing")

    private var statDrawableWait = 0.0
    private var statDrawableMax = 0.0
    private var statVideoUpdate = 0.0
    private var statVideoUpdateMax = 0.0
    private var statPreDrawable = 0.0
    private var lastQueueDrain = 0.0
    private var lastPoseTime = 0.0
    private var lastPresentedTime = 0.0

    private func notePresentDelay(_ seconds: Double) {
        let periods = max(0, min(4, Int((seconds * Double(panelHz)).rounded())))
        presentDelayHistory.append(periods)
        if presentDelayHistory.count > 15 {
            presentDelayHistory.removeFirst()
        }
        presentDelayPeriods = presentDelayHistory.sorted()[presentDelayHistory.count / 2]
        deepQueueFrames = periods >= 2 ? deepQueueFrames + 1 : 0
    }

    var lookaheadDescription: String {
        if tracker.displayTimedLookahead {
            return String(format: "measured %.1f ms (bias %+.0f ms)",
                          poseLookahead(now: lastPoseTime) * 1000, tracker.lookaheadBiasS * 1000)
        }
        return String(format: "fixed %.0f ms", tracker.extraLookaheadS * 1000)
    }

    // Seconds from now to the middle of the scanout of the frame about to be
    // rendered (the shader's per-row correction is relative to mid-frame)
    private func poseLookahead(now: Double) -> Float {
        guard tracker.displayTimedLookahead, displayOutputTime > 0 else {
            return tracker.extraLookaheadS
        }
        let period = 1.0 / Double(panelHz)
        var present = displayOutputTime + Double(presentDelayPeriods) * period
        // Drawing late (stalled main thread): that vsync is already lost
        while present - now < 0.003 {
            present += period
        }
        let lookahead = present - now + Double(scanoutDuration) / 2 + Double(tracker.lookaheadBiasS)
        return Float(max(0, min(0.08, lookahead)))
    }

    init(device: MTLDevice, config: PlaybackConfig, calibration: [Float]) throws {
        self.device = device
        self.config = config
        self.calibration = calibration
        queue = device.makeCommandQueue()!

        let lib = try device.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs_main")
        desc.fragmentFunction = lib.makeFunction(name: "fs_main")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: desc)

        lutBuffer = device.makeBuffer(
            bytes: psvr2_distortion_lut(), length: 1024 * 3 * 4, options: .storageModeShared)!

        let yDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 2, height: 2, mipmapped: false)
        yDesc.usage = [.shaderRead]
        placeholderY = device.makeTexture(descriptor: yDesc)!
        var luma = [UInt8](repeating: 40, count: 4)
        placeholderY.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &luma, bytesPerRow: 2)

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm, width: 2, height: 2, mipmapped: false)
        cDesc.usage = [.shaderRead]
        placeholderCbCr = device.makeTexture(descriptor: cDesc)!
        var chroma = [UInt8](repeating: 128, count: 8)
        placeholderCbCr.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &chroma, bytesPerRow: 4)

        super.init()

        // Decoding the 8K panorama takes a while — don't delay startup.
        // SRGB=false: the shader works in gamma space, same as with video
        if let url = Bundle.main.url(forResource: "environment", withExtension: "jpg") {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let loader = MTKTextureLoader(device: device)
                let tex = try? loader.newTexture(URL: url, options: [.SRGB: false])
                DispatchQueue.main.async { self?.envTexture = tex }
            }
        }
    }

    private var lastButton = false
    private var buttonDownTime = 0.0
    private var buttonLongFired = false
    private var pendingSingleClick = false
    private var lastClickTime = 0.0
    // Auto-pause via the proximity sensor (headset on/off), debounced
    private var wornState = true
    private var lastProxRaw = true
    private var proxRawSince = CACurrentMediaTime()
    private var autoPaused = false
    // At startup the headset usually lies taken off, and the auto-recenter
    // from the first pose points anywhere. Once "off" is detected, repeat the
    // recenter on first wear so the scene and panel end up in front of the eyes
    private var wornRecenterArmed = false
    private var didWornRecenter = false
    private var reanchorPanel = false
    // Proximity logic (auto-pause, mouse capture, picker visibility) needs a
    // live USB session and the headset display. Without them the sensor reads
    // "not worn" forever: the preview would pause the video and hide the UI
    var proximityEnabled = true
    // Tracking-loss notice (USB unplugged mid-run)
    private var trackingWasOK = false
    private var trackingLostShown = false

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func setPlaybackRate(_ v: Float) {
        playbackRate = v
        if let p = video?.player, p.rate != 0 {
            p.rate = v
        }
        overlay?.showOSD(String(format: "Speed %g×", v))
        print(String(format: "[player] speed: %g×", v))
    }

    // Camera view: pause the video so nothing is missed
    func togglePassthrough() {
        guard let pt = passthrough, pt.available else {
            overlay?.showOSD("Cameras unavailable")
            return
        }
        if pt.active {
            pt.stop()
            if pausedByPassthrough {
                pausedByPassthrough = false
                video?.player.rate = playbackRate
            }
            return
        }
        guard pt.start() else {
            overlay?.showOSD("Cameras failed to start (see log)")
            return
        }
        if let p = video?.player, p.rate != 0 {
            p.pause()
            pausedByPassthrough = true
        }
        // No OSD or panel over the cameras: a clear view of the room
        overlay?.hide()
        overlay?.clearOSD()
    }

    // Stop: close the file (position is saved) and return to the file list
    // Flat screen geometry for the shader (Uniforms.p7): half-sizes in tan
    // units from the width angle and the eye picture aspect, disparity,
    // surround brightness (0 — black while the panorama is not loaded yet)
    private func flatScreenParams(_ flat: Bool) -> SIMD4<Float> {
        guard flat else { return SIMD4(1, 1, 0, 0) }
        let aspect = PlaybackConfig.flatAspect(
            width: video?.textureY?.width ?? 0, height: video?.textureY?.height ?? 0,
            stereo: config.stereo)
        let halfW = tanf(screenWidthDeg * .pi / 360)
        return SIMD4(halfW, halfW / aspect, Self.screenDisparity,
                     envTexture != nil ? Self.screenSurround : 0)
    }

    // On the flat screen a 1080p…4K frame is squeezed into a few hundred to
    // ~1500 panel pixels, and bilinear sampling of the decoder's texture
    // shimmers. Each new frame is copied into a mipmapped texture (a blit
    // before the render pass, same command buffer) and the shader picks the
    // level from the pixel footprint. Returns nil until the first frame
    private func mipmappedVideo(_ cmd: MTLCommandBuffer) -> (y: MTLTexture, cbcr: MTLTexture)? {
        guard let v = video, let srcY = v.textureY, let srcCbCr = v.textureCbCr else { return nil }
        func fitted(_ tex: MTLTexture?, like src: MTLTexture) -> MTLTexture? {
            if let tex, tex.width == src.width, tex.height == src.height,
               tex.pixelFormat == src.pixelFormat {
                return tex
            }
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: src.pixelFormat, width: src.width, height: src.height, mipmapped: true)
            d.usage = [.shaderRead]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        // BGRA frames are a single texture bound to both slots
        let bgra = srcY === srcCbCr
        guard let dstY = fitted(mipY, like: srcY),
              let dstCbCr = bgra ? dstY : fitted(mipCbCr, like: srcCbCr) else { return nil }
        if dstY !== mipY || dstCbCr !== mipCbCr {
            mipSource = nil // new textures: copy even if the frame is the same
        }
        mipY = dstY
        mipCbCr = dstCbCr
        if mipSource !== srcY, let blit = cmd.makeBlitCommandEncoder() {
            mipSource = srcY
            for (src, dst) in bgra ? [(srcY, dstY)] : [(srcY, dstY), (srcCbCr, dstCbCr)] {
                blit.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
                          to: dst, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.generateMipmaps(for: dst)
            }
            blit.endEncoding()
        }
        return (dstY, dstCbCr)
    }

    func stopVideo() {
        guard let v = video else { return }
        v.savePosition()
        v.stop()
        video = nil
        autoPaused = false
        pausedByPassthrough = false
        print("[player] stop — file closed")
        overlay?.openPicker()
    }

    // Anchor the panel in front of the current gaze (keeping the horizon)
    func anchorPanel() {
        let f = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        let pitch = asin(max(-1, min(1, f.y)))
        panelAnchor = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
    }

    private func updateProximity() {
        guard proximityEnabled else { return }
        var prox: Int32 = 0
        var ipd: Int32 = 0
        psvr2_get_status(&prox, &ipd)
        let raw = prox == 1

        let now = CACurrentMediaTime()
        if raw != lastProxRaw {
            lastProxRaw = raw
            proxRawSince = now
        }

        // First wear after starting with the headset off — recenter
        if !didWornRecenter {
            if !raw {
                wornRecenterArmed = true
            } else if wornRecenterArmed && now - proxRawSince > 0.4 {
                didWornRecenter = true
                tracker.requestRecenter()
                reanchorPanel = true
                print("[player] headset on — scene and panel aligned to gaze")
            }
        }

        // A state is accepted after 0.4 s of stability
        guard raw != wornState, now - proxRawSince > 0.4 else { return }
        wornState = raw
        // The player needs the mouse only while the headset is worn: take it
        // off and the cursor is free — no alt-tabbing just for the mouse
        overlay?.setWorn(wornState)

        guard let player = video?.player else { return }
        if !wornState {
            if player.rate != 0 {
                player.pause()
                autoPaused = true
                print("[player] headset off — pausing")
            }
        } else if autoPaused {
            player.play()
            autoPaused = false
            print("[player] headset on — resuming")
        }
    }

    func draw(in view: MTKView) {
        let drawStart = CACurrentMediaTime()
        if !smoothPacing,
           deepQueueFrames >= Int(panelHz),
           drawStart - lastQueueDrain > 10 {
            lastQueueDrain = drawStart
            deepQueueFrames = 0
            print("[display] present queue is \(presentDelayPeriods) frames deep — dropping one frame to drain it")
            return
        }
        if statLastDraw > 0 {
            statGapMax = max(statGapMax, drawStart - statLastDraw)
        }
        statLastDraw = drawStart

        // Fn button on the headset: single press — recenter (horizon kept),
        // double — camera view and back, long (>0.8 s) — video center exactly
        // along the gaze direction
        let button = psvr2_get_button() == 1
        let nowBtn = CACurrentMediaTime()
        if button && !lastButton {
            buttonDownTime = nowBtn
            buttonLongFired = false
        }
        if button && !buttonLongFired && nowBtn - buttonDownTime > 0.8 {
            buttonLongFired = true
            pendingSingleClick = false
            tracker.requestFullRecenter()
            overlay?.showOSD("Centered on gaze direction")
            print("[player] full recenter (long headset button press)")
        }
        if !button && lastButton && !buttonLongFired {
            if pendingSingleClick && nowBtn - lastClickTime < 0.45 {
                pendingSingleClick = false // second click — double press
                togglePassthrough()
                print("[player] camera view (double headset button press)")
            } else {
                pendingSingleClick = true
                lastClickTime = nowBtn
            }
        }
        // A single press fires once a pair can no longer happen
        if pendingSingleClick && nowBtn - lastClickTime > 0.45 {
            pendingSingleClick = false
            tracker.requestRecenter()
            print("[player] recenter (headset button)")
        }
        lastButton = button

        updateProximity()

        overlay?.tick()
        let videoUpdateStart = CACurrentMediaTime()
        video?.updateTexture()
        let videoUpdateTime =
            CACurrentMediaTime() - videoUpdateStart
        passthrough?.update()

        // currentDrawable blocks while all drawables are in flight — the pose
        // is sampled only after it
        let drawableStart = CACurrentMediaTime()

        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }
        let drawableWait =
            CACurrentMediaTime() - drawableStart

        let flat = video != nil && config.projection == .flat
        let flatFrame = flat ? mipmappedVideo(cmd) : nil
        if !flat {
            mipY = nil
            mipCbCr = nil
            mipSource = nil
        }
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let poseTime = CACurrentMediaTime()
        lastPoseTime = poseTime
        tracker.frameLookaheadS = poseLookahead(now: poseTime)
        statLookaheadSum += Double(tracker.frameLookaheadS)
        let rot = tracker.viewRotation()
        // Anchor the panel after recenter is applied (viewQuat is already fresh)
        if reanchorPanel {
            reanchorPanel = false
            anchorPanel()
        }
        let gyroW = scanlineEnabled ? tracker.worldAngularVelocity : .zero

        if tracker.connected != trackingWasOK {
            trackingWasOK = tracker.connected
            if tracker.connected {
                if trackingLostShown {
                    trackingLostShown = false
                    overlay?.showOSD("Head tracking restored")
                }
                print("[usb] tracking: poses are coming in")
            } else {
                // Stays until tracking recovers (AppDelegate.checkUSBLink
                // reconnects once the cable is back) or something else
                // replaces it: the view is frozen and the user needs to know why
                trackingLostShown = true
                overlay?.showOSD("Head tracking lost — check the headset USB cable",
                                 duration: 3600)
                print("[usb] !!! tracking lost: no SLAM poses (USB unplugged?)")
            }
        }

        // The panel is fixed in the world; a lone OSD toast is glued to the
        // gaze (panelInv * rot = I). If the panel drifts more than ~70° out
        // of view, move it to the current gaze
        let panelInv: float4x4
        if overlay?.active == true {
            let gaze = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
            if simd_dot(gaze, panelAnchor.act(SIMD3<Float>(0, 0, -1))) < 0.35 {
                anchorPanel()
            }
            panelInv = float4x4(panelAnchor.inverse)
        } else {
            panelInv = rot.transpose
        }

        // With no file open, show the environment panorama: it goes through
        // the shader's video path as a 360° mono BGRA "video"
        let env = video == nil ? envTexture : nil

        var uni = Uniforms(
            rot: rot,
            panelInv: panelInv,
            calibL: SIMD4(calibration[0], calibration[1], calibration[4], calibration[5]),
            calibR: SIMD4(calibration[2], calibration[3], calibration[6], calibration[7]),
            p0: SIMD4(
                Float((env != nil ? .equirect360 : config.projection).rawValue),
                Float((env != nil ? .mono : config.stereo).rawValue),
                config.fisheyeFovDeg * .pi / 180,
                env != nil ? 1 : config.flipV),
            p1: SIMD4(gyroW.x, gyroW.y, gyroW.z, scanoutDuration),
            p2: SIMD4(
                chromaticEnabled ? 1 : 0,
                // While RMB is held (scene rotation), hide the panel and cursor
                (overlay?.displayVisible ?? false) && NSEvent.pressedMouseButtons & 0x2 == 0 ? 1 : 0,
                // Show the cursor only with the panel (not with a lone OSD toast)
                Float((overlay?.active ?? false) ? overlay!.cursorU : -10),
                Float((overlay?.active ?? false) ? overlay!.cursorV : -10)),
            p3: SIMD4(panelCenter.x, panelCenter.y, panelHalf.x, panelHalf.y),
            p4: SIMD4(
                video?.textureY != nil || env != nil ? 1 : 0,
                (video?.fullRange ?? false) ? 1 : 0,
                (video?.bt2020 ?? false) ? 1 : 0,
                video?.isBGRA ?? false || env != nil ? 1 : 0),
            p5: SIMD4(
                (passthrough?.gotFrame ?? false) ? 1 : 0,
                (passthrough?.fovDeg ?? 150) * .pi / 180,
                passthrough?.brightness ?? 1.6,
                Float(passthrough?.source.rawValue ?? 0)),
            p6: SIMD4(passthrough?.convergence ?? 0, env != nil ? 0 : config.depth, 0, 0),
            p7: flatScreenParams(flat))

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentBuffer(lutBuffer, offset: 0, index: 1)
        enc.setFragmentTexture(flatFrame?.y ?? video?.textureY ?? env ?? placeholderY, index: 0)
        enc.setFragmentTexture(overlay?.texture ?? placeholderY, index: 1)
        enc.setFragmentTexture(flatFrame?.cbcr ?? video?.textureCbCr ?? placeholderCbCr, index: 2)
        enc.setFragmentTexture(passthrough?.textureL ?? placeholderY, index: 3)
        enc.setFragmentTexture(passthrough?.textureR ?? placeholderY, index: 4)
        enc.setFragmentTexture(envTexture ?? placeholderY, index: 5)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        // Ground truth for the pose lookahead: when the frame really hit the
        // screen, relative to the pose sample and to the display link's estimate
        let expectedOutput = displayOutputTime
        drawable.addPresentedHandler { [weak self] d in
            let presented = d.presentedTime
            guard presented > 0 else { return } // dropped
            DispatchQueue.main.async {
                guard let self else { return }
                let latency = presented - poseTime
                self.statLatSum += latency
                self.statLatMin = min(self.statLatMin, latency)
                self.statLatMax = max(self.statLatMax, latency)
                self.statOutErrSum += presented - expectedOutput
                self.statLatCount += 1
                // Vsyncs that showed no new frame (what the eye sees as judder)
                if self.lastPresentedTime > 0 {
                    let intervals = ((presented - self.lastPresentedTime) * Double(self.panelHz)).rounded()
                    self.statMissed += max(0, Int(intervals) - 1)
                }
                self.lastPresentedTime = presented
                if expectedOutput > 0 {
                    self.notePresentDelay(presented - expectedOutput)
                }
            }
        }
        cmd.present(drawable)
        // Video frame buffers must outlive the GPU work that samples them
        let frameRefs = video?.frameRefs ?? []
        cmd.addCompletedHandler { [weak self] buf in
            withExtendedLifetime(frameRefs) {}
            guard let self else { return }
            DispatchQueue.main.async {
                self.statGpuTime += buf.gpuEndTime - buf.gpuStartTime
            }
        }
        cmd.commit()

        statDrawableWait += drawableWait
        statDrawableMax = max(statDrawableMax, drawableWait)
        statVideoUpdate += videoUpdateTime
        statVideoUpdateMax = max(
            statVideoUpdateMax, videoUpdateTime
        )

        statPreDrawable += drawableStart - drawStart

        statFrames += 1
        let now = CACurrentMediaTime()
        statCpuTime += now - drawStart
        statCpuMax = max(statCpuMax, now - drawStart)
        if now - statLastReport >= 2.0 {
            let fps = Double(statFrames) / (now - statLastReport)
            let n = Double(max(statFrames, 1))
            let lat = Double(max(statLatCount, 1))
            // cpu: main-thread time per frame avg/max; gap: longest interval
            // between frames; lat: pose sample -> scanout start avg (min..max);
            // out: presented time minus the display link's output time;
            // look: pose lookahead used (to mid-scanout, so ≈ lat + scanout/2);
            // miss: vsyncs without a new frame (visible judder)
            print(String(format: "[stat] fps=%.1f gpu=%.2fms cpu=%.2f/%.1fms gap=%.1fms "
                + "lat=%.1f(%.1f..%.1f)ms out=%+.1fms look=%.1fms miss=%d mem=%.0fMB",
                fps, statGpuTime / n * 1000, statCpuTime / n * 1000, statCpuMax * 1000,
                statGapMax * 1000, statLatSum / lat * 1000,
                (statLatCount > 0 ? statLatMin : 0) * 1000, statLatMax * 1000,
                statOutErrSum / lat * 1000, statLookaheadSum / n * 1000,
                statMissed, Self.memoryFootprintMB()))
            print(String(format:
                "[pacing] mode=%@ pre=%.2fms video=%.2f/%.2fms drawable=%.2f/%.2fms",
                smoothPacing ? "smooth" : "normal",
                statPreDrawable / n * 1000,
                statVideoUpdate / n * 1000,
                statVideoUpdateMax * 1000,
                statDrawableWait / n * 1000,
                statDrawableMax * 1000
            ))

            statPreDrawable = 0
            statVideoUpdate = 0
            statVideoUpdateMax = 0
            statDrawableWait = 0
            statDrawableMax = 0

            statLookaheadSum = 0
            statMissed = 0
            statFrames = 0
            statGpuTime = 0
            statCpuTime = 0
            statCpuMax = 0
            statGapMax = 0
            statLatSum = 0
            statLatMin = 1e9
            statLatMax = 0
            statLatCount = 0
            statOutErrSum = 0
            statLastReport = now
        }
    }

    // Physical memory of the process — for spotting leaks in the log
    private static func memoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<Int32>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : 0
    }
}

// MARK: - Window and keyboard

final class PlayerView: MTKView {
    var renderer: Renderer?

    override var acceptsFirstResponder: Bool { true }
    // Clicks on the non-key headset window (the key window is the remote on the monitor)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let r = renderer else { return }
        switch event.keyCode {
        case 12, 53: // Q, Esc
            print("[player] quit")
            NSApp.terminate(nil) // cleanup lives in applicationWillTerminate
        case 49: // Space
            togglePause()
        case 15: // R
            r.tracker.requestRecenter()
            print("[player] recenter")
        case 3: // F
            cycleProjection()
        case 5: // G
            cycleStereo()
        case 9: // V
            r.config.flipV *= -1
            print("[player] vertical flip: \(r.config.flipV < 0 ? "on" : "off")")
        case 11: // B — headset camera view
            r.togglePassthrough()
        case 46: // M — camera mode: stereo / mono left / mono right
            guard let pt = r.passthrough, pt.active else { break }
            let all = PassthroughSource.Source.allCases
            pt.source = all[(all.firstIndex(of: pt.source)! + 1) % all.count]
            r.overlay?.showOSD(pt.source.label)
            print("[passthrough] mode: \(pt.source.label)")
        case 43, 47: // "," and "." — in camera view: convergence; in video: stereo depth
            let delta: Float = event.keyCode == 47 ? 0.005 : -0.005
            if let pt = r.passthrough, pt.active {
                pt.convergence = max(-0.15, min(0.15, pt.convergence + delta))
                r.overlay?.showOSD(String(format: "Convergence: %+.3f", pt.convergence))
                print(String(format: "[passthrough] convergence: %+.3f", pt.convergence))
            } else if r.video != nil, r.config.stereo != .mono {
                r.config.depth = max(-0.1, min(0.1, r.config.depth + delta))
                r.overlay?.showOSD(String(format: "Depth: %+.3f", r.config.depth))
                print(String(format: "[player] stereo depth: %+.3f", r.config.depth))
            }
        case 123: // ←
            seek(by: -15)
        case 124: // →
            seek(by: 15)
        case 126: // ↑
            changeVolume(by: 0.05)
        case 125: // ↓
            changeVolume(by: -0.05)
        case 35: // P
            r.tracker.predictionEnabled.toggle()
            print("[player] pose prediction: \(r.tracker.predictionEnabled ? "on" : "off")")
        case 1: // S
            r.scanlineEnabled.toggle()
            print("[player] scanout correction: \(r.scanlineEnabled ? "on" : "off")")
        case 8: // C
            r.chromaticEnabled.toggle()
            print("[player] chromatic correction: \(r.chromaticEnabled ? "on" : "off")")
        case 2: // D
            if let layer = self.layer as? CAMetalLayer {
                layer.displaySyncEnabled.toggle()
                print("[player] presentation vsync: \(layer.displaySyncEnabled ? "on" : "off")")
            }
        case 30, 33: // ] and [ — lookahead: bias over the measured value, or the fixed value
            let step: Float = event.keyCode == 30 ? 0.002 : -0.002
            if r.tracker.displayTimedLookahead {
                r.tracker.lookaheadBiasS = max(-0.03, min(0.03, r.tracker.lookaheadBiasS + step))
            } else {
                r.tracker.extraLookaheadS = max(0, min(0.08, r.tracker.extraLookaheadS + step))
            }
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 17: // T — lookahead timing: measured from display feedback / fixed
            r.tracker.displayTimedLookahead.toggle()
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 25, 29: // 9 and 0 — headset display brightness
            let value = HeadsetBrightness.change(by: event.keyCode == 29 ? 0.1 : -0.1)
            r.overlay?.showOSD("Brightness \(Int((value * 100).rounded()))%")
            print("[player] display brightness: \(Int((value * 100).rounded()))%")
        case 24, 69: // + (=)
            changeFov(by: 5)
        case 27, 78: // -
            changeFov(by: -5)
        default:
            break
        }
    }

    private func changeFov(by delta: Float) {
        guard let r = renderer else { return }
        // In camera mode, +/- tune the lens angle to match the sense of scale
        if let pt = r.passthrough, pt.active {
            pt.fovDeg = max(60, min(220, pt.fovDeg + delta))
            r.overlay?.showOSD("Camera FOV: \(Int(pt.fovDeg))°")
            print("[passthrough] camera FOV: \(Int(pt.fovDeg))°")
            return
        }
        if r.video != nil, r.config.projection == .flat {
            r.screenWidthDeg += delta
            r.overlay?.showOSD("Screen \(Int(r.screenWidthDeg))°")
            print("[player] screen size: \(Int(r.screenWidthDeg))°")
            return
        }
        r.config.fisheyeFovDeg += delta
        if r.config.projection == .fisheye {
            print("[player] fisheye FOV: \(r.config.fisheyeFovDeg)°")
        } else {
            print("[player] fisheye FOV: \(r.config.fisheyeFovDeg)° — only affects the fisheye projection (switch with F)")
        }
    }

    private func changeVolume(by delta: Float) {
        guard let video = renderer?.video else { return }

        // First adjust the headset's USB audio hardware volume, if present
        if let current = video.deviceVolume() {
            let target = max(0, min(1, current + delta))
            if video.setDeviceVolume(target) {
                // The system remembers a device's own volume — nothing to save
                video.player.volume = 1
                let percent = Int((target * 100).rounded())
                renderer?.overlay?.showOSD("Volume \(percent)%")
                print("[player] headset volume (hardware): \(percent)%")
                return
            }
        }

        let p = video.player
        p.volume = max(0, min(1, p.volume + delta))
        let percent = Int((p.volume * 100).rounded())
        UserDefaults.standard.set(p.volume, forKey: "volume")
        renderer?.overlay?.showOSD("Volume \(percent)%")
        print("[player] player volume: \(percent)%")
    }

    // Target of the seek in flight. currentTime() does not move until a seek
    // lands (slow on 8K), so a burst of key presses has to add up from the
    // previous target, not from the stale position
    private var pendingSeek: (player: AVPlayer, target: CMTime)?
    private var seekGeneration = 0

    private func seek(by seconds: Double) {
        guard let p = renderer?.video?.player else { return }
        let base = pendingSeek.flatMap { $0.player === p ? $0.target : nil } ?? p.currentTime()
        var t = base.seconds + seconds
        if let item = p.currentItem, item.duration.isNumeric {
            t = min(t, item.duration.seconds)
        }
        seek(p, to: CMTime(seconds: max(0, t), preferredTimescale: 600))
    }

    private func seek(_ p: AVPlayer, to target: CMTime) {
        pendingSeek = (p, target)
        seekGeneration += 1
        let generation = seekGeneration
        p.seek(to: target, toleranceBefore: .zero, toleranceAfter: .positiveInfinity) { [weak self] _ in
            DispatchQueue.main.async {
                // A newer seek cancels this one — its target stays in charge
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeek = nil
            }
        }
    }

    private func togglePause() {
        guard let r = renderer, let p = r.video?.player else { return }
        if p.rate == 0 {
            p.rate = r.playbackRate
        } else {
            p.pause()
        }
        print("[player] \(p.rate == 0 ? "pause" : "play")")
    }

    private func cycleProjection() {
        guard let r = renderer else { return }
        let all = Projection.allCases
        let next = all[(all.firstIndex(of: r.config.projection)! + 1) % all.count]
        r.config.projection = next
        print("[player] projection: \(next.label)")
    }

    private func cycleStereo() {
        guard let r = renderer else { return }
        let all = StereoLayout.allCases
        let next = all[(all.firstIndex(of: r.config.stereo)! + 1) % all.count]
        r.config.stereo = next
        print("[player] stereo: \(next.label)")
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let r = renderer else { return }
        // "Grab" the scene: drag the image along with the cursor
        r.tracker.addManualRotation(dxPx: event.deltaX, dyPx: event.deltaY)
        r.overlay?.markActivity()
    }

    private var scrollAccum = 0.0

    override func scrollWheel(with event: NSEvent) {
        // File list scrolling. The touchpad sends a stream of tiny deltas and
        // adds inertial "coasting" after fingers lift — that would fling the
        // list dozens of rows, so the momentum phase is skipped and deltas
        // accumulate up to a whole row
        if event.momentumPhase != [] {
            return
        }
        // Touchpad deltas are "precise" and much smaller than a wheel click
        scrollAccum += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 28 : 1)
        while abs(scrollAccum) >= 1 {
            renderer?.overlay?.scrollPicker(rows: scrollAccum > 0 ? -1 : 1)
            scrollAccum -= scrollAccum > 0 ? 1 : -1
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        guard overlay.active else {
            overlay.markActivity()
            return
        }
        if let action = overlay.click() {
            perform(uiAction: action)
            overlay.redrawSoon()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let overlay = renderer?.overlay else { return }
        if let action = overlay.mouseUp() {
            perform(uiAction: action)
            overlay.redrawSoon()
        }
    }

    func perform(uiAction: UIAction) {
        guard let r = renderer else { return }
        switch uiAction {
        case .playPause: togglePause()
        case .seekBack: seek(by: -15)
        case .seekFwd: seek(by: 15)
        case .seekBack30: seek(by: -30)
        case .seekFwd30: seek(by: 30)
        case .volDown: changeVolume(by: -0.05)
        case .volUp: changeVolume(by: 0.05)
        case .recenter:
            r.tracker.requestRecenter()
            print("[player] recenter")
        case .cycleProjection: cycleProjection()
        case .cycleStereo: cycleStereo()
        case .seekFraction(let f):
            guard let p = r.video?.player, let item = p.currentItem,
                  item.duration.isNumeric else { break }
            seek(p, to: CMTime(seconds: item.duration.seconds * f, preferredTimescale: 600))
            print("[player] seek to \(Int(item.duration.seconds * f)) s")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var renderer: Renderer!
    var keyMonitor: Any?
    var cvLink: CVDisplayLink?
    var headsetDisplayID: CGDirectDisplayID = 0
    // No headset display at launch — rendering to a window on the monitor
    var runningInPreview = false

    static func findVRScreen() -> NSScreen? {
        NSScreen.screens.first {
            $0.localizedName.localizedCaseInsensitiveContains("PS VR2")
                || ($0.frame.width * $0.backingScaleFactor) == 4000
        }
    }

    // The headset is plugged in but mirrors another display: it doesn't show
    // up in NSScreen.screens, and mirroring can't carry per-eye stereo anyway
    static func vrDisplayIsMirrored() -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        for id in ids.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) != 0 {
            if CGDisplayVendorNumber(id) == 0x4DD9 { return true } // EDID "SNY"
            let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] ?? []
            if modes.contains(where: { $0.pixelWidth == 4000 }) { return true }
        }
        return false
    }
    var playerView: PlayerView?
    var accessHelperWindow: NSWindow?
    // Remote-control window on the regular monitor: holds keyboard focus so
    // system dialogs open on a visible screen, not inside the headset
    var controlWindow: NSWindow?
    // Value fields in the remote's table, by row identifier
    var controlValues: [String: NSTextField] = [:]
    var statusTimer: Timer?
    // MKV being remuxed before playback (one at a time)
    var remuxer: Remuxer?
    var sweeper: WindowSweeper?
    var usbTimer: Timer?
    private var usbRestarting = false
    // The "needs a USB 3 port" notice is up in the headset
    private var usb2NoticeShown = false
    // File to open at launch: command-line argument, or a Finder/Dock open
    // that started the app
    private var videoURL: URL?

    init(videoURL: URL?) {
        self.videoURL = videoURL
    }

    // "Open With", a drop on the Dock icon, `open -a PSVR2Player file`
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        guard let renderer else {
            // Still launching: applicationDidFinishLaunching picks it up
            videoURL = url
            return
        }
        // AppKit also reports the command-line argument this way
        guard url.standardizedFileURL != renderer.video?.url.standardizedFileURL else { return }
        print("[player] open request: \(url.path)")
        loadVideo(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // USB tracking
        var calibration = [Float](repeating: 0, count: 8)
        let usbOK = psvr2_start() == 0
        if usbOK {
            print("[usb] PSVR2 connected, SLAM tracking started")
            psvr2_get_distortion_calibration(&calibration)
            print("[usb] Distortion calibration: \(calibration)")
            psvr2_set_brightness(HeadsetBrightness.value)
        } else {
            // A full-speed link gets its own message from checkUSBLink
            print("[usb] !!! Headset not available on USB — rendering without tracking")
            calibration = [-0.09919293, 0, 0.09919293, 0, 1, 0, 1, 0]
        }
        Self.fixUpCalibration(&calibration)

        // Headset screen
        let vrScreen = Self.findVRScreen()
        let screen = vrScreen ?? NSScreen.main!
        if vrScreen == nil {
            print("[display] !!! PS VR2 display not found — output to a window on the main screen")
        } else {
            print("[display] PS VR2 display: \(screen.frame)")
        }

        let device = MTLCreateSystemDefaultDevice()!

        // loadVideo sets the real format
        renderer = try! Renderer(device: device, config: PlaybackConfig(), calibration: calibration)

        renderer.passthrough = PassthroughSource(device: device)
        renderer.proximityEnabled = usbOK && vrScreen != nil

        // Control panel inside the headset (appears on mouse movement)
        let overlay = UIOverlay(device: device)
        overlay.renderer = renderer
        overlay.captureEnabled = vrScreen != nil
        let primaryHeight = NSScreen.screens[0].frame.height
        overlay.warpPoint = CGPoint(x: screen.frame.midX, y: primaryHeight - screen.frame.midY)
        overlay.onOpenFile = { [weak self] url in
            self?.loadVideo(url)
        }
        overlay.onWindowLevelRequest = { [weak self] onTop in
            onTop ? self?.hideAccessHelper() : self?.showAccessHelper()
        }
        renderer.overlay = overlay

        if vrScreen == nil {
            runningInPreview = true
            // Keep the hint on screen until the headset shows up (any later
            // OSD message simply replaces it)
            overlay.showOSD(
                Self.vrDisplayIsMirrored()
                    ? "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings"
                    : "Headset not found — power on PS VR2, then restart the player",
                duration: 3600)
        }

        if let url = videoURL {
            loadVideo(url)
        }

        let view = PlayerView(frame: screen.frame, device: device)
        view.renderer = renderer
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        // MTKView's internal timer may tick from another (60 Hz) display —
        // we draw ourselves from a CADisplayLink bound to the window's screen
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        playerView = view

        if vrScreen != nil {
            // The borderless headset window intentionally does NOT become key:
            // keyboard focus lives in the remote window on the monitor, so
            // system dialogs open where they can be seen
            window = NSWindow(
                contentRect: screen.frame, styleMask: [.borderless],
                backing: .buffered, defer: false, screen: screen)
            window.level = .mainMenu + 1
            window.setFrame(screen.frame, display: true)
            window.contentView = view
            window.orderFrontRegardless()
            makeControlWindow()
        } else {
            let rect = NSRect(x: 100, y: 100, width: 1000, height: 510)
            window = NSWindow(
                contentRect: rect, styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            window.title = "PSVR2 Player (preview)"
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
        }
        NSApp.activate(ignoringOtherApps: true)

        // Safety net: catch keys at the application level even if the window
        // on the headset display is not focused
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            view.keyDown(with: event)
            return nil
        }
        _ = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDragged) { event in
            view.rightMouseDragged(with: event)
            return nil
        }

        // Pacing from the specific headset display via CVDisplayLink:
        // CADisplayLink/MTKView may tick from another (60 Hz) screen
        let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber
        let displayID = CGDirectDisplayID(truncating: screenNumber)
        headsetDisplayID = displayID
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            print("[display] Headset display refresh rate per CoreGraphics: \(mode.refreshRate) Hz, "
                + "screen maxFPS: \(screen.maximumFramesPerSecond)")
            renderer.setPanelRate(hz: mode.refreshRate > 0 ? mode.refreshRate : Double(screen.maximumFramesPerSecond))
        }
        // The mode can change mid-run (90 ↔ 120 Hz in Displays settings);
        // CVDisplayLink follows the display by itself, scanout/lookahead don't
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Headset plugged in while running in preview: the window layout,
            // display link and USB session are built at launch, so ask for a
            // restart instead of migrating on the fly
            if self.runningInPreview {
                if Self.findVRScreen() != nil {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 detected — restart the player to use the headset", duration: 3600)
                } else if Self.vrDisplayIsMirrored() {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings",
                        duration: 3600)
                }
            }
            guard let mode = CGDisplayCopyDisplayMode(self.headsetDisplayID) else { return }
            self.renderer.setPanelRate(hz: mode.refreshRate)
        }
        if vrScreen != nil {
            startWindowSweeper(vrScreen: screen)
            // USB link watchdog: cable unplugged mid-run, or plugged in only
            // after launch
            usbTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.checkUSBLink()
            }
        }

        var linkOut: CVDisplayLink?
        CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut)
        if let link = linkOut {
            let pacer = FramePacer()
            CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, inOutputTime, _, _ in
                // A stalled main thread must not get a burst of queued draws
                // afterwards: one pending draw at a time, and it uses the
                // newest output time
                let first = pacer.vsync(outputHostTime: inOutputTime.pointee.hostTime)
                guard first else { return kCVReturnSuccess }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.renderer.displayOutputTime = pacer.takeOutputTime()
                    self.playerView?.draw()
                }
                return kCVReturnSuccess
            }
            CVDisplayLinkStart(link)
            cvLink = link
        } else {
            print("[display] !!! CVDisplayLink failed to create — falling back to the MTKView timer")
            view.isPaused = false
        }

        // No file — open the picker in the headset right away
        if videoURL == nil {
            overlay.openPicker()
        }

        print("[player] Controls: Space pause · R or headset Fn button — recenter · F projection · G stereo · V flip")
        print("[player]           ←/→ ±15s · ↑/↓ volume · 9/0 brightness · +/- fisheye FOV / screen size · Q quit")
        print("[player]           debug: P prediction · [/] lookahead · T lookahead mode · S scanout · C chromatic")
    }

    private static func fixUpCalibration(_ calibration: inout [Float]) {
        if calibration[4] == 0 && calibration[6] == 0 {
            // Old calibration version: k3/k4 not set — identity rotation
            calibration[4] = 1
            calibration[6] = 1
        }
    }

    // No live USB session (a read thread died on an error, or the headset
    // wasn't on USB at launch): retry until the device is back. The restart
    // blocks on USB calls, so it runs on the control queue, serialized with
    // the camera calls
    // Behind a USB 2 hub or adapter the headset can't deliver tracking at all
    // (see g_full_speed_link in cpsvr2.c) and no retry will change that: say
    // so where the user looks, until the device is replugged elsewhere
    private func updateUSB2Notice(connected: Bool) {
        let usb2 = !connected && psvr2_full_speed_link() == 1
        guard usb2 != usb2NoticeShown else { return }
        usb2NoticeShown = usb2
        if usb2 {
            print("[usb] !!! the headset is behind a USB 2 hub/adapter — tracking needs a USB 3 (5 Gbit/s) port")
            renderer.overlay?.showOSD("No head tracking: the headset is on a USB 2 hub or adapter — use a USB 3 port",
                                      duration: 3600)
        } else if connected {
            renderer.overlay?.showOSD("Head tracking restored")
        } else {
            renderer.overlay?.showOSD("Head tracking lost — check the headset USB cable", duration: 3600)
        }
    }

    private func checkUSBLink() {
        guard !usbRestarting, psvr2_link_lost() == 1, let renderer else { return }
        usbRestarting = true
        // The camera stream died with the link: leave camera view (this also
        // resumes the video it paused)
        if renderer.passthrough?.active == true {
            renderer.togglePassthrough()
        }
        psvr2ControlQueue.async { [weak self] in
            let ok = psvr2_restart() == 0
            var calibration = [Float](repeating: 0, count: 8)
            let haveCalibration = ok && psvr2_get_distortion_calibration(&calibration) == 0
            if ok {
                psvr2_set_brightness(HeadsetBrightness.value)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbRestarting = false
                self.updateUSB2Notice(connected: ok)
                guard ok else { return }
                print("[usb] PSVR2 reconnected, SLAM tracking restarted")
                if haveCalibration {
                    Self.fixUpCalibration(&calibration)
                    self.renderer.calibration = calibration
                }
                self.renderer.proximityEnabled = true
            }
        }
    }

    // Remote window on the regular monitor: a "setting — value — key" table
    // grouped like typical app preferences. It also holds keyboard focus so
    // system dialogs stay visible
    private func makeControlWindow() {
        let deskScreen = NSScreen.screens.first {
            !$0.localizedName.localizedCaseInsensitiveContains("PS VR2")
        } ?? NSScreen.main!
        let size = NSSize(width: 620, height: 624)
        let frame = NSRect(
            x: deskScreen.visibleFrame.maxX - size.width - 24,
            y: deskScreen.visibleFrame.minY + 24,
            width: size.width, height: size.height)

        let win = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false, screen: deskScreen)
        win.title = "GAV PSVR2 Player — Remote"
        win.isReleasedWhenClosed = false
        // The remote's close button quits the whole player — same as the Q key
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
            NSApp.terminate(nil)
        }
        let content = win.contentView!

        func label(_ s: String, size: CGFloat = 12.5, color: NSColor = .labelColor,
                   weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = mono
                ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                : .systemFont(ofSize: size, weight: weight)
            l.textColor = color
            return l
        }

        let grid = NSGridView()
        grid.rowSpacing = 5
        grid.columnSpacing = 16
        controlValues.removeAll()

        func addHeader(_ title: String) {
            // The row must have all 3 cells, otherwise mergeCells crashes
            let row = grid.addRow(with: [
                label(title, size: 12, color: .secondaryLabelColor, weight: .semibold),
                NSGridCell.emptyContentView,
                NSGridCell.emptyContentView,
            ])
            row.mergeCells(in: NSRange(location: 0, length: 3))
            row.topPadding = grid.numberOfRows > 1 ? 14 : 0
        }
        func addRow(_ name: String, id: String, key: String) {
            let value = label("—", mono: true)
            value.lineBreakMode = .byTruncatingMiddle
            grid.addRow(with: [
                label(name, color: .secondaryLabelColor),
                value,
                label(key, size: 11.5, color: .tertiaryLabelColor, mono: true),
            ])
            controlValues[id] = value
        }

        addHeader("Playback")
        addRow("File", id: "file", key: "")
        addRow("Position", id: "pos", key: "Space · ←/→")
        addRow("Volume", id: "vol", key: "↑/↓")
        addRow("Speed", id: "rate", key: "panel in headset")
        addHeader("Image")
        addRow("Projection", id: "proj", key: "F")
        addRow("Stereo", id: "stereo", key: "G")
        addRow("Vertical flip", id: "flip", key: "V")
        addRow("Stereo depth", id: "depth", key: ", / .")
        addRow("Fisheye FOV", id: "fov", key: "+ / −")
        addRow("Screen size (flat)", id: "screen", key: "+ / −")
        addHeader("Cameras (passthrough)")
        addRow("Mode", id: "pt", key: "B · double Fn")
        addRow("Stereo/mono", id: "ptmode", key: "M")
        addRow("Convergence", id: "ptconv", key: ", / .")
        addRow("Lens angle", id: "ptfov", key: "+ / −")
        addHeader("Headset and tracking")
        addRow("Brightness", id: "bright", key: "9 / 0")
        addRow("Tracking", id: "track", key: "")
        addRow("Pose prediction", id: "pred", key: "P")
        addRow("Lookahead", id: "look", key: "[ / ] · T")
        addRow("Scanout correction", id: "scan", key: "S")
        addRow("Chromatic", id: "chrom", key: "C")
        addRow("Vsync", id: "vsync", key: "D")

        grid.column(at: 0).width = 150
        grid.column(at: 1).width = 270
        grid.column(at: 2).xPlacement = .trailing

        let footer = NSTextField(wrappingLabelWithString:
            "Fn button: single — recenter · double — camera view · long — center on gaze\n"
            + "Mouse: move — panel · click — select · right-drag — tilt scene · wheel — file list\n"
            + "Touchpad: same — two fingers scroll the list, a two-finger press "
            + "with a drag tilts the scene")
        footer.font = .systemFont(ofSize: 11.5)
        footer.textColor = .tertiaryLabelColor

        for v in [grid, footer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            footer.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 14),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])

        win.makeKeyAndOrderFront(nil)
        controlWindow = win

        updateControlStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateControlStatus()
        }
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    // Current values of all settings — pushed to the remote once a second
    private func updateControlStatus() {
        guard let r = renderer, !controlValues.isEmpty else { return }
        func set(_ id: String, _ text: String) {
            controlValues[id]?.stringValue = text
        }

        if let v = r.video {
            set("file", v.url.lastPathComponent)
            var pos = "--:--", dur = "--:--"
            if let item = v.player.currentItem, item.duration.isNumeric {
                pos = Self.timeText(v.player.currentTime().seconds)
                dur = Self.timeText(item.duration.seconds)
            }
            set("pos", "\(pos) / \(dur) · \(v.player.rate == 0 ? "paused" : "playing")")
            set("vol", v.deviceVolume().map { "\(Int($0 * 100))% (headset)" }
                ?? "\(Int(v.player.volume * 100))%")
        } else {
            set("file", "not open")
            set("pos", "—")
            set("vol", "—")
        }
        set("rate", String(format: "%g×", r.playbackRate))

        let cfg = r.config
        set("proj", cfg.projection.label)
        set("stereo", cfg.stereo.label)
        set("flip", cfg.flipV < 0 ? "on" : "off")
        set("depth", cfg.depth == 0 ? "0 (default)" : String(format: "%+.3f", cfg.depth))
        set("fov", String(format: "%.0f°", cfg.fisheyeFovDeg))
        set("screen", String(format: "%.0f° wide", r.screenWidthDeg))

        set("bright", "\(Int((HeadsetBrightness.value * 100).rounded()))%")

        if let pt = r.passthrough {
            set("pt", pt.active ? "on" : (pt.available ? "off" : "unavailable"))
            set("ptmode", pt.source.label)
            set("ptconv", String(format: "%+.3f", pt.convergence))
            set("ptfov", "\(Int(pt.fovDeg))°")
        }

        set("track", r.tracker.connected ? "yes" : "NO")
        set("pred", r.tracker.predictionEnabled ? "on" : "off")
        set("look", r.lookaheadDescription)
        set("scan", r.scanlineEnabled ? "on" : "off")
        set("chrom", r.chromaticEnabled ? "on" : "off")
        set("vsync", ((playerView?.layer as? CAMetalLayer)?.displaySyncEnabled ?? true)
            ? "on" : "off")
    }

    // Watchdog: foreign windows that land on the headset display are moved to the monitor
    private func startWindowSweeper(vrScreen: NSScreen) {
        let deskScreen = NSScreen.screens.first { $0 != vrScreen } ?? vrScreen
        guard deskScreen != vrScreen else { return }
        // NSScreen (y up from the bottom of the main screen) -> CG (y down from the top)
        let primaryHeight = NSScreen.screens[0].frame.height
        func cgRect(_ f: NSRect) -> CGRect {
            CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
        }
        let sweeper = WindowSweeper(
            vrFrame: cgRect(vrScreen.frame), targetFrame: cgRect(deskScreen.frame))
        sweeper.onStray = { [weak self] name, moved in
            if moved {
                self?.renderer.overlay?.showOSD("Window \"\(name)\" moved to the monitor", duration: 4)
                print("[sweeper] window \"\(name)\" moved from the headset screen to the monitor")
            } else {
                self?.renderer.overlay?.showOSD(
                    "Window \"\(name)\" opened on the headset screen (see log)", duration: 6)
                print("[sweeper] Window \"\(name)\" is on the headset screen. For auto-move, grant access:")
                print("[sweeper] Settings → Privacy & Security → Accessibility → \"+\" → PSVR2Player.app")
            }
        }
        sweeper.start()
        self.sweeper = sweeper
    }

    // macOS shows the system access prompt on the active window's screen.
    // Our window is in the headset, so while waiting we open a helper window
    // on the regular monitor: the dialog will appear there too.
    private func showAccessHelper() {
        window.level = .normal
        guard accessHelperWindow == nil else { return }

        let deskScreen = NSScreen.screens.first { !$0.localizedName.localizedCaseInsensitiveContains("PS VR2") }
            ?? NSScreen.main!
        let size = NSSize(width: 520, height: 150)
        let frame = NSRect(
            x: deskScreen.frame.midX - size.width / 2,
            y: deskScreen.frame.midY - size.height / 2,
            width: size.width, height: size.height)

        let helper = NSWindow(
            contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false,
            screen: deskScreen)
        helper.title = "GAV PSVR2 Player — Disk Access"
        helper.level = .floating

        let label = NSTextField(wrappingLabelWithString:
            "Waiting for disk access.\n\n"
            + "Allow access in the system prompt if it appeared. "
            + "If there is no prompt, press the button below: \"Full Disk Access\" "
            + "and the app folder will open. Add PSVR2Player.app with the \"+\" button, "
            + "enable the toggle, then pick the disk again.")
        label.frame = NSRect(x: 20, y: 60, width: size.width - 40, height: size.height - 76)
        label.font = .systemFont(ofSize: 13)
        helper.contentView?.addSubview(label)

        let button = NSButton(title: "Open access settings", target: self,
                              action: #selector(openFullDiskAccess))
        button.frame = NSRect(x: 20, y: 16, width: 240, height: 32)
        button.bezelStyle = .rounded
        helper.contentView?.addSubview(button)

        helper.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        accessHelperWindow = helper
        print("[player] Access-waiting window opened on the monitor")
    }

    @objc private func openFullDiskAccess() {
        if let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        print("[player] Full Disk Access → \"+\" → \(Bundle.main.bundleURL.path)")
    }

    private func hideAccessHelper() {
        if let helper = accessHelperWindow {
            helper.orderOut(nil)
            accessHelperWindow = nil
        }
        window.level = .mainMenu + 1
        window.orderFrontRegardless()
        if let control = controlWindow {
            control.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            if let view = playerView {
                window.makeFirstResponder(view)
            }
        }
    }

    func loadVideo(_ url: URL) {
        guard let renderer else { return }
        // A new choice replaces an MKV still being prepared
        if let r = remuxer {
            r.cancel()
            remuxer = nil
            renderer.overlay?.clearOSD()
        }
        if Remuxer.handles(url) {
            if let mp4 = Remuxer.existingRemux(for: url) {
                print("[remux] \(url.lastPathComponent): playing its MP4 copy")
                loadVideo(mp4)
            } else {
                remux(url)
            }
            return
        }
        renderer.video?.stop()
        let vs = VideoSource(url: url, device: renderer.device)
        vs.onUnsupported = { [weak renderer] message in
            renderer?.overlay?.showOSD(message, duration: 8)
        }
        vs.routeAudioToHeadset()
        // Restore the saved volume
        if let saved = UserDefaults.standard.object(forKey: "volume") as? Float {
            vs.player.volume = max(0, min(1, saved))
        }
        renderer.video = vs
        renderer.overlay?.setCurrentFile(url)
        // A format picked by hand earlier beats the automatic guess
        renderer.detection = PlaybackConfig.detect(from: url.lastPathComponent)
        let remembered = FormatStore.config(for: url)
        renderer.config = remembered ?? renderer.detection.config
        // Track metadata arrives later and fills in what the name left open
        vs.onFormatMetadata = { [weak renderer, weak vs] projectionKind, viewPacking, multiview, w, h in
            guard let renderer, let vs, renderer.video === vs else { return }
            let manual = renderer.config != renderer.detection.config
            guard renderer.detection.apply(
                projectionKind: projectionKind, viewPacking: viewPacking, multiview: multiview,
                width: w, height: h),
                !manual else { return }
            renderer.config = renderer.detection.config
            print("[player] Format from track metadata / frame size: "
                + "\(renderer.config.projection.label), \(renderer.config.stereo.label)")
        }
        renderer.playbackRate = 1.0 // rate is situational; a new file starts at 1×

        // Resume from the last position if the file was watched before
        if let resume = ResumeStore.position(for: url), resume > 15 {
            vs.player.seek(to: CMTime(seconds: resume, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            let s = Int(resume)
            let ts = s >= 3600
                ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
            renderer.overlay?.showOSD("Resuming from \(ts)", duration: 3)
            print("[player] resuming from \(ts)")
        }

        vs.player.rate = renderer.playbackRate
        let config = renderer.config
        print("[player] File: \(url.lastPathComponent)")
        print("[player] Projection: \(config.projection.label), \(config.stereo.label)"
            + (config.projection == .fisheye ? ", FOV \(config.fisheyeFovDeg)°" : "")
            + (remembered != nil ? " (remembered manual choice)" : ""))
    }

    // MKV: remux into an MP4 next to it, then play that. Meanwhile the file
    // list stays up (at the MKV's folder) with a progress toast; picking
    // another file cancels
    private func remux(_ url: URL) {
        guard let renderer, let overlay = renderer.overlay else { return }
        overlay.setCurrentFile(url)
        if renderer.video != nil {
            renderer.stopVideo() // opens the list itself
        } else {
            overlay.openPicker()
        }
        let r = Remuxer(source: url)
        var shownPercent = -1
        r.onProgress = { [weak overlay] fraction in
            let percent = Int(fraction * 100)
            guard percent != shownPercent else { return }
            shownPercent = percent
            overlay?.showOSD("Preparing MKV for playback… \(percent)%", duration: 3600)
        }
        r.onFinish = { [weak self, weak r] result in
            guard let self, let r, self.remuxer === r else { return }
            self.remuxer = nil
            self.renderer?.overlay?.clearOSD()
            switch result {
            case .success(let mp4):
                UserDefaults.standard.set(mp4.path, forKey: "lastFile")
                self.loadVideo(mp4)
            case .failure(let failure):
                self.renderer?.overlay?.showOSD(failure.message, duration: 8)
            }
        }
        remuxer = r
        overlay.showOSD("Preparing MKV for playback…", duration: 3600)
        print("[remux] \(url.lastPathComponent) → \(Remuxer.remuxURL(for: url).lastPathComponent)")
        r.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        remuxer?.cancel(wait: true)
        renderer?.video?.savePosition()
        renderer?.overlay?.hide()
        if let link = cvLink {
            CVDisplayLinkStop(link)
        }
        // Camera shutdown runs in the background — let it finish before the
        // device is closed
        renderer?.passthrough?.stopAndWait()
        psvr2_stop()
    }
}

// MARK: - Startup

setbuf(stdout, nil)
setbuf(stderr, nil)

// Launched from Finder/Dock: no terminal, so write the log to a file.
// Watch it: tail -f ~/Library/Logs/UNICORN-VR.log or the Console app
if isatty(STDOUT_FILENO) == 0 {
    let logPath = ("~/Library/Logs/UNICORN-VR.log" as NSString).expandingTildeInPath
    // One descriptor shared by both streams: two separate opens keep separate
    // offsets, and stdout would overwrite the C core's stderr lines
    let fd = open(logPath, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
    if fd >= 0 {
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
    }
    print("[player] Started \(Date()); log: \(logPath)")
}

let args = CommandLine.arguments
// With no argument, the file is chosen via the in-headset panel after launch
let url: URL? = args.dropFirst()
    .first(where: { !$0.hasPrefix("-") })
    .map { URL(fileURLWithPath: $0) }

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(videoURL: url)
app.delegate = delegate
app.run()
