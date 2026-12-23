import simd

/// Mirrors `LayerU` in the Metal source. Everything is a float4 so Swift and MSL layouts match exactly.
struct LayerUniforms {
    var pos0 = SIMD4<Float>(), pos1 = SIMD4<Float>()
    var uv0 = SIMD4<Float>(1, 0, 0, 0), uv1 = SIMD4<Float>(0, 1, 0, 0)
    var yuvR = SIMD4<Float>(), yuvG = SIMD4<Float>(), yuvB = SIMD4<Float>()
    var misc = SIMD4<Float>(1, 0, 0, 0)      // opacity, blend, time, premultiplied source
    var size = SIMD4<Float>(1, 1, 1, 1)      // layer px, canvas px
    var g0 = SIMD4<Float>(1, 0, 1, 0)        // exposure gain, contrast, saturation, vibrance
    var g1 = SIMD4<Float>(1, 1, 1, 0)        // white-balance gains, fade
    var g2 = SIMD4<Float>()                  // highlights, shadows, whites, blacks
    var g3 = SIMD4<Float>(1, 0, 0, 0)        // cos hue, sin hue, LUT mix, LUT size
    var lift = SIMD4<Float>(), gamma = SIMD4<Float>(1, 1, 1, 0), gain = SIMD4<Float>(1, 1, 1, 0)
    var fx0 = SIMD4<Float>()                 // vignette, grain, pixelate px, aberration
    var fx1 = SIMD4<Float>()                 // sharpen, glitch, glow, unused
    var key0 = SIMD4<Float>(), key1 = SIMD4<Float>()
    var trans = SIMD4<Float>()               // kind, progress, role (1 out, 2 in)
    var mblur = SIMD4<Float>()
    var mask = SIMD4<Float>()                // corner radius, border width, shadow, quad padding (px)
    var border = SIMD4<Float>()
    var solidA = SIMD4<Float>(), solidB = SIMD4<Float>(), solidDir = SIMD4<Float>()
}

struct ResolveUniforms {
    var size = SIMD4<Float>()
    var luma = SIMD4<Float>()    // offset, range, chroma offset, chroma range (normalised to the plane format)
    var dither = SIMD4<Float>()
}

enum ShaderSource {
    static let msl = """
    #include <metal_stdlib>
    using namespace metal;

    struct LayerU {
        float4 pos0, pos1, uv0, uv1, yuvR, yuvG, yuvB, misc, size, g0, g1, g2, g3, lift, gamma, gain,
               fx0, fx1, key0, key1, trans, mblur, mask, border, solidA, solidB, solidDir;
    };
    struct VOut { float4 position [[position]]; float2 unit; float2 uv; };

    // Specialised at pipeline creation, so a plain clip pays for none of the optional work.
    constant int  FC_SRC    [[function_constant(0)]];   // 0 YUV, 1 RGBA, 2 solid, 3 adjustment
    constant bool FC_GRADE  [[function_constant(1)]];
    constant bool FC_FX     [[function_constant(2)]];
    constant bool FC_KEY    [[function_constant(3)]];
    constant bool FC_LUT    [[function_constant(4)]];
    constant bool FC_BLEND  [[function_constant(5)]];
    constant bool FC_TRANS  [[function_constant(6)]];
    constant bool FC_MASK   [[function_constant(7)]];
    constant bool FC_MATTE  [[function_constant(8)]];
    constant int  FC_AUX    [[function_constant(9)]];   // 0 none, 1 blurred background, 2 glow
    constant bool FC_CURVES [[function_constant(10)]];
    constant bool FC_SS     [[function_constant(11)]];  // supersample when minifying
    constant bool HAS_T0 = FC_SRC == 0 || FC_SRC == 1;
    constant bool HAS_T1 = FC_SRC == 0;
    constant bool HAS_AUX = FC_AUX != 0;

    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    constant float3 LUMA = float3(0.2126, 0.7152, 0.0722);

    vertex VOut layerVertex(uint vid [[vertex_id]], constant LayerU& u [[buffer(0)]]) {
        float2 p = float2(vid & 1, vid >> 1);
        p = p * (u.size.xy + 2 * u.mask.w) / u.size.xy - u.mask.w / u.size.xy;
        VOut o;
        float3 h = float3(p, 1);
        o.position = float4(dot(u.pos0.xyz, h), dot(u.pos1.xyz, h), 0, 1);
        o.unit = p;
        o.uv = float2(dot(u.uv0.xyz, h), dot(u.uv1.xyz, h));
        return o;
    }

    static float hash21(float2 p) {
        float3 q = fract(float3(p.xyx) * 0.1031);
        q += dot(q, q.yzx + 33.33);
        return fract((q.x + q.y) * q.z);
    }

    static float3 applyGrade(float3 c, constant LayerU& u) {
        // Exposure and white balance act on light, so they run in approximately linear space.
        float3 lin = pow(max(c, 0), 2.2) * u.g0.x * u.g1.rgb;
        c = pow(lin, 1.0 / 2.2);
        float L = dot(c, LUMA);
        c += u.g2.x * 0.45 * smoothstep(0.35, 1.0, L) * (1.0 - 0.35 * L);
        c += u.g2.y * 0.40 * (1.0 - smoothstep(0.0, 0.6, L)) * (0.25 + L);
        c = c * (1.0 + u.g2.z * 0.5) ;
        c = c + u.g2.w * 0.25 * (1.0 - clamp(c, 0.0, 1.0));
        c = c * u.gain.rgb + u.lift.rgb * (1.0 - clamp(c, 0.0, 1.0));
        c = pow(max(c, 0), u.gamma.rgb);
        float k = u.g0.y;
        if (k >= 0) {
            float3 x = clamp(c, 0.0, 1.0);
            float3 s = x * x * (3.0 - 2.0 * x);
            c = mix(c, mix((c - 0.5) * (1.0 + k) + 0.5, s, 0.6), min(k * 1.6, 1.0));
        } else { c = (c - 0.5) * (1.0 + k * 0.8) + 0.5; }
        L = dot(c, LUMA);
        float mx = max3(c.r, c.g, c.b), mn = min3(c.r, c.g, c.b);
        float sat = u.g0.z * (1.0 + u.g0.w * (1.0 - clamp(mx - mn, 0.0, 1.0)));
        c = L + (c - L) * sat;
        if (u.g3.y != 0.0 || u.g3.x != 1.0) {
            float3 ax = float3(0.57735);
            c = c * u.g3.x + cross(ax, c) * u.g3.y + ax * dot(ax, c) * (1.0 - u.g3.x);
        }
        return mix(c, c * 0.82 + 0.13, u.g1.w);
    }

    static float3 blendRGB(int mode, float3 b, float3 s) {
        switch (mode) {
            case 1: return b * s;
            case 2: return 1 - (1 - b) * (1 - s);
            case 3: return select(1 - 2 * (1 - b) * (1 - s), 2 * b * s, b < 0.5);
            case 4: return select(b + (2 * s - 1) * (sqrt(max(b, 0)) - b), b - (1 - 2 * s) * b * (1 - b), s < 0.5);
            case 5: return select(1 - 2 * (1 - b) * (1 - s), 2 * b * s, s < 0.5);
            case 6: return min(b, s);
            case 7: return max(b, s);
            case 8: return b + s;
            case 9: return abs(b - s);
            case 10: return b + s - 2 * b * s;
            case 11: return min(b / max(1 - s, 1e-4), 1);
            case 12: return 1 - min((1 - b) / max(s, 1e-4), 1);
            default: return s;
        }
    }

    static float sdRound(float2 p, float2 half_, float r) {
        float2 q = abs(p) - half_ + r;
        return length(max(q, 0)) + min(max(q.x, q.y), 0.0) - r;
    }

    static float4 fetch(float2 uv, constant LayerU& u, texture2d<float> t0, texture2d<float> t1) {
        if (FC_SRC == 0) {
            float4 ycc = float4(t0.sample(smp, uv).r, t1.sample(smp, uv).rg, 1);
            return float4(dot(u.yuvR, ycc), dot(u.yuvG, ycc), dot(u.yuvB, ycc), 1);
        }
        float4 c = t0.sample(smp, uv);
        return float4(c.a > 0.0001 ? c.rgb / c.a : float3(0), c.a);
    }

    fragment half4 layerFragment(VOut in [[stage_in]], half4 dstH [[color(0)]],
                                 constant LayerU& u [[buffer(0)]],
                                 texture2d<float> t0 [[texture(0), function_constant(HAS_T0)]],
                                 texture2d<float> t1 [[texture(1), function_constant(HAS_T1)]],
                                 texture3d<float> lut [[texture(2), function_constant(FC_LUT)]],
                                 texture2d<float> curves [[texture(3), function_constant(FC_CURVES)]],
                                 texture2d<float> matte [[texture(4), function_constant(FC_MATTE)]],
                                 texture2d<float> aux [[texture(5), function_constant(HAS_AUX)]]) {
        float3 dst = float3(dstH.rgb);
        float2 screen = in.position.xy / u.size.zw;
        float2 unit = in.unit, uv = in.uv;
        float4 c;

        if (FC_FX) {
            if (u.fx0.z > 0) unit = (floor(unit * u.size.xy / u.fx0.z) + 0.5) * u.fx0.z / u.size.xy;
            float g = u.fx1.y;
            if (FC_TRANS && u.trans.x == 14) g = max(g, sin(u.trans.y * M_PI_F));
            if (g > 0) {
                float t = floor(u.misc.z * 18);
                float band = floor(unit.y * 22 + t * 3);
                float n = hash21(float2(band, t));
                unit.x += (n > 1 - g * 0.55 ? (hash21(float2(t, band)) - 0.5) * 0.22 * g : 0);
            }
            uv = float2(dot(u.uv0.xyz, float3(unit, 1)), dot(u.uv1.xyz, float3(unit, 1)));
        }

        if (FC_SRC == 2) {
            float t = clamp(dot(unit - 0.5, u.solidDir.xy) + 0.5, 0.0, 1.0);
            c = mix(u.solidA, u.solidB, t);
        } else if (FC_SRC == 3) {
            c = float4(dst, 1);
        } else {
            if (FC_TRANS && any(u.mblur.xy != 0)) {
                c = 0;
                for (int i = 0; i < 16; ++i) c += fetch(uv + u.mblur.xy * (float(i) / 15.0 - 0.5), u, t0, t1);
                c /= 16;
            } else if (FC_SS) {
                float2 dx = dfdx(in.uv) * 0.25, dy = dfdy(in.uv) * 0.25;
                c = 0.25 * (fetch(uv + dx + dy, u, t0, t1) + fetch(uv + dx - dy, u, t0, t1) +
                            fetch(uv - dx + dy, u, t0, t1) + fetch(uv - dx - dy, u, t0, t1));
            } else { c = fetch(uv, u, t0, t1); }

            if (FC_FX) {
                float ca = u.fx0.w * 0.012;
                float g = max(u.fx1.y, (FC_TRANS && u.trans.x == 14) ? sin(u.trans.y * M_PI_F) : 0.0);
                ca += g * 0.018;
                if (ca > 0) {
                    float2 d = (unit - 0.5) * ca * 2;
                    if (g > 0) d = float2(ca, 0);
                    float2 du = float2(dot(u.uv0.xy, d), dot(u.uv1.xy, d));
                    c.r = fetch(uv + du, u, t0, t1).r;
                    c.b = fetch(uv - du, u, t0, t1).b;
                }
                if (u.fx1.x > 0) {
                    float2 px = 1.0 / float2(t0.get_width(), t0.get_height());
                    float3 n = fetch(uv + float2(px.x, 0), u, t0, t1).rgb + fetch(uv - float2(px.x, 0), u, t0, t1).rgb
                             + fetch(uv + float2(0, px.y), u, t0, t1).rgb + fetch(uv - float2(0, px.y), u, t0, t1).rgb;
                    c.rgb += dot(c.rgb - n * 0.25, LUMA) * u.fx1.x * 2.2;
                }
            }
        }

        if (FC_KEY) {
            float y = dot(c.rgb, LUMA);
            float2 cc = float2((c.b - y) / 1.8556, (c.r - y) / 1.5748);
            float2 k = u.key0.xy;
            // Compare hue direction as well as distance, so shadows on the screen still key out.
            float2 kn = normalize(k + 1e-6);
            float along = dot(cc, kn), across = length(cc - kn * along);
            float d = across + max(0.0, length(k) * 0.55 - along);
            float a = smoothstep(u.key0.z, u.key0.z + max(u.key0.w, 0.001), d);
            float2 fixedCC = cc - kn * max(along, 0.0) * u.key1.x;
            float3 clean = float3(y + 1.5748 * fixedCC.y, y - 0.1873 * fixedCC.x - 0.4681 * fixedCC.y, y + 1.8556 * fixedCC.x);
            c.rgb = clean;
            c.a *= a;
        }
        if (FC_MATTE) {
            float m = smoothstep(0.2, 0.8, matte.sample(smp, uv).r);
            if (FC_AUX == 1) { float4 bg = aux.sample(smp, in.unit); c.rgb = mix(bg.rgb, c.rgb, m); }
            else c.a *= m;
        }
        if (FC_AUX == 2) { float3 gl = aux.sample(smp, in.unit).rgb; c.rgb = 1 - (1 - clamp(c.rgb, 0.0, 1.0)) * (1 - clamp(gl * gl * u.fx1.z, 0.0, 1.0)); }

        if (FC_GRADE) c.rgb = applyGrade(c.rgb, u);
        if (FC_CURVES) {
            float3 x = clamp(c.rgb, 0.0, 1.0) * (255.0 / 256.0) + 0.5 / 256.0;
            c.rgb = float3(curves.sample(smp, float2(x.r, 0.5)).r, curves.sample(smp, float2(x.g, 0.5)).g, curves.sample(smp, float2(x.b, 0.5)).b);
        }
        if (FC_LUT) {
            float n = u.g3.w;
            float3 g = lut.sample(smp, clamp(c.rgb, 0.0, 1.0) * ((n - 1) / n) + 0.5 / n).rgb;
            c.rgb = mix(c.rgb, g, u.g3.z);
        }
        if (FC_FX) {
            if (u.fx0.x > 0) {
                float2 q = (in.unit - 0.5) * float2(1.0, 1.0);
                c.rgb *= 1.0 - u.fx0.x * smoothstep(0.32, 0.78, length(q));
            }
            if (u.fx0.y > 0) {
                float2 gp = floor(in.position.xy * (1080.0 / u.size.w) * 0.8);
                float n = hash21(gp + fract(u.misc.z * 7.13) * 911.0) + hash21(gp.yx + fract(u.misc.z * 3.71) * 577.0) - 1.0;
                c.rgb += n * u.fx0.y * 0.16 * (1.0 - 0.5 * dot(c.rgb, LUMA));
            }
        }

        float a = c.a * u.misc.x;
        if (FC_MASK) {
            float2 p = (in.unit - 0.5) * u.size.xy;
            float d = sdRound(p, u.size.xy * 0.5, u.mask.x);
            float inside = clamp(0.5 - d, 0.0, 1.0);
            if (u.mask.y > 0) c.rgb = mix(c.rgb, u.border.rgb, clamp(d + u.mask.y + 0.5, 0.0, 1.0) * u.border.a);
            float shadowA = u.mask.z > 0 ? u.mask.z * 0.65 * (1 - smoothstep(-u.mask.w * 0.5, u.mask.w, d)) * u.misc.x : 0;
            float over = a * inside;
            float total = over + shadowA * (1 - inside);
            c.rgb = total > 0 ? c.rgb * (over / max(total, 1e-5)) : c.rgb;
            a = total;
        }
        if (FC_TRANS) {
            int k = int(u.trans.x); float p = u.trans.y; bool incoming = u.trans.z > 1.5;
            const float soft = 0.012;
            if (k == 1 || k == 2) {
                float3 dip = k == 1 ? float3(0) : float3(1);
                if (incoming) { c.rgb = mix(dip, c.rgb, clamp(p * 2 - 1, 0.0, 1.0)); a *= p >= 0.5 ? 1 : 0; }
                else c.rgb = mix(c.rgb, dip, clamp(p * 2, 0.0, 1.0));
            } else if (incoming) {
                float q = p * (1 + 2 * soft) - soft;
                if (k == 3) a *= smoothstep(-soft, soft, screen.x - (1 - q));
                else if (k == 4) a *= smoothstep(-soft, soft, q - screen.x);
                else if (k == 5) a *= smoothstep(-soft, soft, screen.y - (1 - q));
                else if (k == 6) a *= smoothstep(-soft, soft, q - screen.y);
                else if (k == 12) {
                    float2 asp = float2(u.size.z / u.size.w, 1);
                    float r = length((screen - 0.5) * asp), full = length(0.5 * asp);
                    a *= smoothstep(-soft, soft, q * (full + soft) - r);
                } else if (k == 14) a *= step(hash21(float2(floor(screen.y * 26), floor(p * 9))), p * 1.2 - 0.1);
            }
        }
        if (FC_BLEND) c.rgb = blendRGB(int(u.misc.y), dst, clamp(c.rgb, 0.0, 1.0));
        a = clamp(a, 0.0, 1.0);
        return half4(half3(mix(dst, c.rgb, a)), 1);
    }

    // Plain conversion of a source into an RGBA texture ahead of a blur.
    fragment float4 copyFragment(VOut in [[stage_in]], constant LayerU& u [[buffer(0)]],
                                 texture2d<float> t0 [[texture(0), function_constant(HAS_T0)]],
                                 texture2d<float> t1 [[texture(1), function_constant(HAS_T1)]]) {
        float2 dx = dfdx(in.uv) * 0.25, dy = dfdy(in.uv) * 0.25;
        float4 c = 0;
        for (int i = 0; i < 4; ++i) {
            float2 o = (i & 1 ? dx : -dx) + (i & 2 ? dy : -dy);
            float4 s = fetch(in.uv + o, u, t0, t1);
            c += float4(s.rgb * s.a, s.a);
        }
        return c * 0.25;
    }

    // ---- Tile-memory resolve ------------------------------------------------------------------
    // Layers blend in on-chip tile memory; these kernels read it and write the final surface, so the
    // half-float canvas never touches DRAM.
    struct IB { half4 c [[color(0)]]; };
    struct ResolveU { float4 size, luma, dither; };

    static float ign(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5; }

    kernel void resolveRGB(imageblock<IB> ib, ushort2 tid [[thread_position_in_threadgroup]], uint2 gid [[thread_position_in_grid]],
                           texture2d<float, access::write> outRGB [[texture(0)]], constant ResolveU& u [[buffer(0)]]) {
        if (gid.x >= uint(u.size.x) || gid.y >= uint(u.size.y)) return;
        float3 c = clamp(float3(ib.read(tid).c.rgb), 0.0, 1.0) + ign(float2(gid)) * u.dither.x;
        outRGB.write(float4(c, 1), gid);
    }

    kernel void resolveYUV(imageblock<IB> ib, ushort2 tid [[thread_position_in_threadgroup]], uint2 gid [[thread_position_in_grid]],
                           texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::write> outC [[texture(1)]],
                           constant ResolveU& u [[buffer(0)]]) {
        if (gid.x >= uint(u.size.x) || gid.y >= uint(u.size.y)) return;
        float3 c = clamp(float3(ib.read(tid).c.rgb), 0.0, 1.0);
        float y = dot(c, LUMA);
        outY.write(float4(u.luma.x + y * u.luma.y + ign(float2(gid)) * u.dither.x), gid);
        if ((gid.x & 1) == 0 && (gid.y & 1) == 0) {
            float3 s = c + clamp(float3(ib.read(tid + ushort2(1, 0)).c.rgb), 0.0, 1.0)
                         + clamp(float3(ib.read(tid + ushort2(0, 1)).c.rgb), 0.0, 1.0)
                         + clamp(float3(ib.read(tid + ushort2(1, 1)).c.rgb), 0.0, 1.0);
            s *= 0.25;
            float ya = dot(s, LUMA);
            float2 cc = float2((s.b - ya) / 1.8556, (s.r - ya) / 1.5748);
            outC.write(float4(u.luma.z + cc * u.luma.w, 0, 0), gid / 2);
        }
    }
    """
}
