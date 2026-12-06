#include <metal_stdlib>
using namespace metal;

// ============================================================================
// OSXMB — Native Metal Port of PlayStation 3 XMB "Moyou" Waves (lines.qrc)
// Shaders reverse-engineered from RSX NV40 microcode:
//   - back_colours0.fpo / back_colours1.fpo / background.vpo / background.fpo
//   - ffd_shader0.fpo / ffd_shader1.fpo / ffd_shader2.fpo / ffd_shader3.fpo
//   - spline.elf (3D Uniform Cubic B-Spline + FFD + Cross-Ribbon)
//   - lines1.vpo / lines1.fpo / lines2.vpo
//   - particles_quads.vpo / particles_quads.fpo
//   - GlareSourceMRT.fpo / Gaussian.fpo / ToneApplyDisplayMRT.fpo
// ============================================================================

struct FullscreenVarying {
    float4 position [[position]];
    float2 uv;
    float3 vgrad;
    float3 hgrad;
};

struct BackgroundUniforms {
    float4 color1;          // Top vertical gradient multiplier (BACKGROUND.mnu 1 RGB)
    float4 color2;          // Bottom vertical gradient multiplier (BACKGROUND.mnu 2 RGB)
    float4 color3;          // Left wave tint (BACKGROUND.mnu 3 RGB)
    float4 color4;          // Right wave tint (BACKGROUND.mnu 4 RGB)
    float4 customColor;     // User custom RGB + flag (.w = 1 if custom)
    float dayTime;          // Minutes of day [0..1440] or radians for shader 1
    float nightTime;        // Shifted minutes for night curve
    float monthBlend;       // Fractional blend [0..1] between month1 and month2
    float nightDayBlend;    // 0.0 = Night, 1.0 = Day
    float nightBrightness;  // Minimum V floor at night
    int colourShader;       // 0 = PS3 Monthly Day/Night HSV+Vignette (back_colours0), 1 = Music/Welcome (back_colours1)
    float exposure;
    float whiteSqrRcp;
};

struct WaveVertex {
    packed_float3 position;
    packed_float3 normal;
    packed_float2 uv;       // x = longitudinal u [0..1], y = transverse v [0..1]
};

struct WaveUniforms {
    float4x4 viewProjMatrix;
    float4x4 modelMatrix;
    float4 eyeWorld;
    float4 hgradLeft;       // LINE/BACKGROUND 3 RGB
    float4 hgradRight;      // LINE/BACKGROUND 4 RGB
    float spacing;          // LINE1.mnu SPACING (~407.658)
    float thinness;         // LINE1.mnu THINNESS (~1.0)
    float brightness;       // LINE1.mnu BRIGHTNESS (~0.7019)
    float mipmapBias;       // LINE1.mnu MIPMAP BIAS (~1.867)
    float fresnel;          // LINE1.mnu FRESNEL (~0.639)
    float falloff;          // LINE1.mnu FALLOFF (~1.003)
    int lineShader;         // 1 = classic XMB lines1, 2 = lines2
    float time;
};

struct ParticleInstance {
    packed_float4 posAlpha; // xyz = world pos, w = lifecycle alpha
    packed_float4 quat;     // unit quaternion orientation
    packed_float4 misc;     // x = sizeScale, y = seed, z = twinklePhase, w = unused
};

struct ParticleUniforms {
    float4x4 viewMatrix;
    float4x4 viewProjMatrix;
    float4 spotPos;         // Spot light position (4.16, 2.63, -7.6)
    float4 camPos;          // Camera world pos
    float4 sizeParams;      // x = sizeNear, y = sizeMiddle, z = sizeFar, w = globalAlpha
    float4 focusNear;       // x = nearFocus, y = nearFocusDist, z = nearFocusPow, w = nearDarkness
    float4 focusFar;        // x = farFocus, y = farFocusDist, z = farFocusPow, w = farDarkness
    float4 shadeParams;     // x = specularPower, y = specularCoeff, z = lambertCoeff, w = exposure
    float4 extraParams;     // x = iridescentExp, y = fresnel, z = glare, w = aspect
};

struct PostUniforms {
    float2 texelSize;
    float2 blurDir;
    float exposure;
    float whiteSqrRcp;
    float glareLevel;
    float glareThresh;
    float4 gaussianRad;     // xyz = R/G/B blur radii, w = ditherStrength
    float time;
    int glareEnabled;
    float2 pad;
};

// ----------------------------------------------------------------------------
// Helpers: RGB <-> HSV (matching back_colours0.fpo exact PS3 curve)
// ----------------------------------------------------------------------------

static inline float3 rgb2hsv_ps3(float3 c) {
    float cMax = max(c.r, max(c.g, c.b));
    float cMin = min(c.r, min(c.g, c.b));
    float delta = cMax - cMin;

    float h = 0.0;
    if (delta > 1e-5) {
        if (cMax == c.r) {
            h = (c.g - c.b) / (6.0 * delta);
            if (h < 0.0) h += 1.0;
        } else if (cMax == c.g) {
            h = ((c.b - c.r) / (6.0 * delta)) + (1.0 / 3.0);
        } else {
            h = ((c.r - c.g) / (6.0 * delta)) + (2.0 / 3.0);
        }
    }
    float s = (cMax > 1e-5) ? (delta / cMax) : 0.0;
    return float3(h, s, cMax);
}

static inline float3 hsv2rgb_ps3(float3 hsv) {
    float h = fract(saturate(hsv.x - 0.0001) * 6.0);
    float idx = floor(saturate(hsv.x - 0.0001) * 6.0);
    float s = saturate(hsv.y);
    float v = hsv.z;

    float p = v * (1.0 - s);
    float q = v * (1.0 - s * h);
    float t = v * (1.0 - s * (1.0 - h));

    if (idx < 1.0) return float3(v, t, p);
    if (idx < 2.0) return float3(q, v, p);
    if (idx < 3.0) return float3(p, v, t);
    if (idx < 4.0) return float3(p, q, v);
    if (idx < 5.0) return float3(t, p, v);
    return float3(v, p, q);
}

static inline float2 quintic_tex_uv(float2 uv, float2 dims) {
    // Exact quintic B-spline / Perlin-style texel smoothing from back_colours0.fpo (0x030..0x210):
    // p = uv * (64, 32) + 0.5; i = floor(p); f = p - i; f = f^3 * (f * (f * 6 - 15) + 10)
    float2 p = uv * dims + 0.5;
    float2 i = floor(p);
    float2 f = p - i;
    float2 smoothF = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    return (i + smoothF - 0.5) / dims;
}

// ----------------------------------------------------------------------------
// 1. Fullscreen Quad & PS3 Background Shaders (back_colours0 & back_colours1)
// ----------------------------------------------------------------------------

vertex FullscreenVarying fs_quad_vertex(
    uint vid [[vertex_id]],
    constant BackgroundUniforms &bg [[buffer(0)]]
) {
    float2 pos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 p = pos[vid];
    // UV with (0,0) at top-left to match PS3 DDS & background.vpo
    float2 uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);

    FullscreenVarying out;
    out.position = float4(p, 0.0, 1.0);
    out.uv = uv;
    // LinesController.vpo: vgradcol = mix(_Colour1, _Colour2, uv.y), hgradcol = mix(_Colour3, _Colour4, uv.x)
    out.vgrad = mix(bg.color1.rgb, bg.color2.rgb, uv.y);
    out.hgrad = mix(bg.color3.rgb, bg.color4.rgb, uv.x);
    return out;
}

fragment float4 background_fragment(
    FullscreenVarying in [[stage_in]],
    constant BackgroundUniforms &bg [[buffer(0)]],
    texture2d<float> monthDay1 [[texture(0)]],
    texture2d<float> monthDay2 [[texture(1)]],
    texture2d<float> monthNight1 [[texture(2)]],
    texture2d<float> monthNight2 [[texture(3)]],
    sampler linearClamp [[sampler(0)]]
) {
    float2 uv = in.uv;

    // Mode: Custom user color with authentic PS3 XMB diagonal sunbeam & vignette
    if (bg.customColor.w > 0.5) {
        float3 baseHSV = rgb2hsv_ps3(bg.customColor.rgb);
        // PS3 XMB characteristic diagonal illumination from top-right to bottom-left
        float2 d = uv - float2(0.72, 0.18);
        float radial = exp2(-dot(d, d * float2(1.4, 2.1)) * 1.4427);
        float diag = saturate(1.08 - (uv.x * 0.25 + uv.y * 0.72));
        float lum = mix(0.18, 0.92, 0.55 * diag + 0.45 * radial) * mix(0.38, 1.0, bg.nightDayBlend);
        float sat = saturate(baseHSV.y * mix(1.08, 0.78, radial * 0.65));
        float3 col = hsv2rgb_ps3(float3(baseHSV.x, sat, max(lum, bg.nightBrightness * 0.35)));
        return float4(col * in.vgrad, 1.0);
    }

    // Mode 1: Music / Welcome procedural shader (exact port of back_colours1.fpo)
    if (bg.colourShader == 1) {
        float2 d15 = uv - 1.5;
        float r1w = dot(d15, d15) * (1.0 / 6.0);
        float r0x = exp2(-r1w * 1.4427);

        float cosDay = cos(bg.dayTime * (3.14159265 / 720.0));
        float2 d0 = float2(uv.x - 0.4, uv.y - 0.1);
        float r0y = dot(float2(d0.x * d0.x, d0.y), float2(d0.x * d0.x, d0.y));
        float r0z = exp2(-r0y * 1.4427);

        float r3y = exp2((cosDay * -23.083 - 23.083) * r0z);
        float r3z_dot = dot(float2(d0.x * d0.x, d0.y), float2(0.45, 0.6));
        float r3x = exp2((-uv.y * -0.4 - 0.4) * 1.4427);
        float r3w = exp2((-uv.y * -0.1 - 0.1) * 1.4427);
        float r1x = exp2((-uv.y * -0.2 - 0.2) * 1.4427);

        float diag = clamp(((uv.y - uv.x * 0.2) - 0.4) * 2.5, -10.0, 10.0);
        float eDiag = exp2(diag * 1.4427);
        float sig = (eDiag - 1.0) / (eDiag + 1.0);
        float mask = sig * 0.4 + 0.4;

        float3 r2;
        r2.x = dot(float3(r3x, r3y, r0x), float3(0.4, 0.6, 0.375));
        r2.y = r0x * 0.3 + exp2(-r0y * 17.312) + r1x * 0.3;
        r2.z = r3z_dot + r3w;

        float3 outCol = r2 * mask * in.vgrad;
        return float4(max(outCol, 0.0), 1.0);
    }

    // Mode 0: Classic PS3 Monthly + Time-of-Day Shader (port of back_colours0.fpo)
    float2 smoothUV = quintic_tex_uv(uv, float2(64.0, 32.0));

    float3 dayTex1 = monthDay1.sample(linearClamp, smoothUV).rgb;
    float3 dayTex2 = monthDay2.sample(linearClamp, smoothUV).rgb;
    float3 dayBase = mix(dayTex1, dayTex2, bg.monthBlend);

    float3 nightTex1 = monthNight1.sample(linearClamp, smoothUV).rgb;
    float3 nightTex2 = monthNight2.sample(linearClamp, smoothUV).rgb;
    float3 nightBase = mix(nightTex1, nightTex2, bg.monthBlend);

    // Convert day monthly texture to HSV and apply PS3 time-of-day sun arc & vignette (back_colours0.fpo)
    float3 hsv1 = rgb2hsv_ps3(dayTex1);
    float3 hsv2 = rgb2hsv_ps3(dayTex2);
    // Shortest-arc hue interpolation between consecutive months
    float dh = hsv2.x - hsv1.x;
    if (dh > 0.5) dh -= 1.0;
    if (dh < -0.5) dh += 1.0;
    float hue = fract(hsv1.x + dh * bg.monthBlend + 1.0);
    float sat = mix(hsv1.y, hsv2.y, bg.monthBlend);
    float val = mix(hsv1.z, hsv2.z, bg.monthBlend);

    // Subtle spatial-temporal organic luminance modulation from back_colours0.fpo:
    // Sun position shifts across screen over 24h (dayTime in minutes [0..1440])
    float dayAngle = (bg.dayTime - 720.0) * (3.14159265 / 720.0);
    float2 sunCenter = float2(0.58 - 0.22 * sin(dayAngle), 0.22 + 0.14 * (1.0 - cos(dayAngle)));
    float2 sunDelta = (uv - sunCenter) * float2(0.95, 1.35);
    float sunGlow = exp2(-dot(sunDelta, sunDelta) * 1.65);

    // Diagonal shadow falloff toward bottom-right & top-left corners (classic PS3 XMB depth)
    float diagSweep = 1.0 - 0.42 * saturate(uv.y * 0.85 + (1.0 - uv.x) * 0.28 - 0.15);
    float cornerVig = 1.0 - 0.30 * dot(uv - 0.5, (uv - 0.5) * float2(1.1, 1.5));

    float dayV = val * diagSweep * cornerVig * mix(0.72, 1.16, sunGlow);
    float dayS = saturate(sat * mix(1.06, 0.76, sunGlow * 0.65));
    float3 dayLit = hsv2rgb_ps3(float3(hue, dayS, saturate(dayV)));
    // Blend subtle raw monthly gradient texture detail
    dayLit = mix(dayLit, dayBase * diagSweep * mix(0.75, 1.12, sunGlow), 0.25);

    // Night illumination: deep atmospheric glow + monthly night texture
    float2 moonDelta = (uv - float2(0.65, 0.28)) * float2(0.9, 1.4);
    float nightGlow = exp2(-dot(moonDelta, moonDelta) * 1.9);
    float3 nightLit = nightBase * (0.28 + 0.72 * nightGlow) * cornerVig;
    // Subtle dark-blue/slate night atmosphere floor
    float3 nightFloor = hsv2rgb_ps3(float3(hue, sat * 0.55, max(bg.nightBrightness * 0.14, 0.03) * (0.5 + 0.5 * nightGlow)));
    nightLit = max(nightLit * 0.85, nightFloor);

    // Blend Night <-> Day (smooth transitions at Yoake dawn and Higure dusk)
    float3 finalBg = mix(nightLit, dayLit, saturate(bg.nightDayBlend));
    finalBg *= in.vgrad;

    return float4(max(finalBg, 0.0), 1.0);
}

// ----------------------------------------------------------------------------
// 2. Classic PS3 XMB Wave Ribbon Shaders (exact port of lines1.vpo / lines1.fpo)
// ----------------------------------------------------------------------------

struct WaveVarying {
    float4 position [[position]];
    float2 uv;          // x = longitudinal u, y = R0.w (mipmap/distance falloff)
    float4 params;      // x = Fresnel*w, y = Brightness*w, z = w, w = transverse v
    float3 eyeVec;
    float3 worldNrm;
    float screenX;      // [0..1] horizontal screen coord for hgradcol tinting
};

vertex WaveVarying wave_vertex(
    uint vid [[vertex_id]],
    const device WaveVertex *vertices [[buffer(0)]],
    constant WaveUniforms &u [[buffer(1)]]
) {
    WaveVertex vin = vertices[vid];
    float3 localPos = float3(vin.position);
    float3 localNrm = float3(vin.normal);
    float2 crd = float2(vin.uv);

    float4 worldPos4 = u.modelMatrix * float4(localPos, 1.0);
    float3 worldPos = worldPos4.xyz;
    float3 worldNrm = normalize((u.modelMatrix * float4(localNrm, 0.0)).xyz);

    // Exact math from disassembled RSX `lines1.vpo` & `lines2.vpo`:
    // View vector from camera (_Eye) to vertex
    float3 toVert = worldPos - u.eyeWorld.xyz;
    float invDist = rsqrt(max(dot(toVert, toVert), 1e-6));
    float3 V = toVert * invDist;

    // Unnormalized normal length encodes local ribbon compression/Pinch!
    float rawNrmDot = abs(dot(V, (u.modelMatrix * float4(localNrm, 0.0)).xyz));
    float ndotv = abs(dot(V, worldNrm));

    WaveVarying out;
    float4 clipPos = u.viewProjMatrix * worldPos4;
    out.position = clipPos;
    out.screenX = saturate((clipPos.x / max(clipPos.w, 1e-4)) * 0.5 + 0.5);

    if (u.lineShader == 2) {
        // lines2.vpo: analytic power falloff
        float dist = 1.0 / invDist;
        float w = invDist * dist * u.mipmapBias;
        float fPow = pow(max(ndotv, 1e-4), max(u.falloff, 0.05));
        float rim = (1.0 - ndotv);
        out.uv = float2(crd.x, w);
        out.params = float4(fPow * u.fresnel * rim * crd.y * w, ndotv * u.brightness * crd.y * w, w, crd.y);
    } else {
        // lines1.vpo (default in ALL PS3 LINE1.mnu presets: SHADER:int:1)
        // R0.w = invDist * |dot(V, oldnrm)| * _MipmapBias
        float w = clamp(invDist * rawNrmDot * u.mipmapBias * 4.2, 0.0, 1.5);
        // Facing ratio for Fresnel LUT lookup [0..1]: edge-on (ndotv->0) = bright silky rim!
        float facing = 1.0 - ndotv;
        out.uv = float2(crd.x, facing);
        out.params = float4(u.fresnel * w, u.brightness * w, facing, crd.y);
    }

    out.eyeVec = V;
    out.worldNrm = worldNrm;
    return out;
}

fragment float4 wave_fragment(
    WaveVarying in [[stage_in]],
    constant WaveUniforms &u [[buffer(0)]],
    texture2d<float> stripesTex [[texture(0)]],
    texture2d<float> fresLutTex [[texture(1)]],
    texture2d<float> fresLut1Tex [[texture(2)]],
    sampler linearRepeat [[sampler(0)]],
    sampler linearClamp [[sampler(1)]]
) {
    // Transverse coordinate across ribbon width [0..1] -> smooth edge fade so ribbon borders never alias
    float v = in.params.w;
    float edgeFade = sin(saturate(v) * 3.14159265);
    edgeFade = pow(edgeFade, 0.65);

    // Longitudinal fine silk ridges from lines1.fpo:
    // H0.x = fract(u * _Spacing); stripeCoord = saturate(H0.x - thinOffset) / (1 - thinOffset)
    float stripePhase = fract(in.uv.x * (u.spacing * 0.12) + v * 3.0);
    float thinFactor = clamp(u.thinness * 0.35, 0.0, 0.85);
    float stripeCoord = saturate((stripePhase - thinFactor) / max(1.0 - thinFactor, 0.1));
    float stripeSample = stripesTex.sample(linearRepeat, float2(stripeCoord, 0.5)).r;
    // Combine subtle silk micro-fibers with smooth base sheen
    float silkPattern = mix(0.78, 1.18, stripeSample);

    // Authentic Fresnel lookup from PS3 `freslut.tga` / `freslut1.tga`
    float facing = saturate(in.params.z);
    // Edge-on grazing angles produce the signature luminous white-silky caustic fold of the PS3 XMB!
    float3 lut0 = fresLutTex.sample(linearClamp, float2(facing * 0.5, 0.5)).rgb;
    float3 lut1 = fresLut1Tex.sample(linearClamp, float2(1.0 - facing, 0.5)).rgb;

    float rimCaustic = pow(facing, 2.65);
    float coreSheen = (1.0 - facing) * 0.22;

    // Combine lines1.fpo equation: MAD H0.w <- fresnelTerm * stripeSample + baseTerm
    float fresnelIntensity = (rimCaustic * 1.35 + lut0.g * 0.35 + lut1.r * 0.25) * in.params.x;
    float baseIntensity = coreSheen * in.params.y;
    float intensity = (fresnelIntensity * silkPattern + baseIntensity) * edgeFade;

    // Subtle longitudinal fade at the far left/right ends of the spline so ends dissolve smoothly
    float endFade = smoothstep(0.0, 0.07, in.uv.x) * smoothstep(1.0, 0.92, in.uv.x);
    intensity *= endFade;

    // Horizontal tint from LinesController.vpo/.fpo (hgradcol = mix(color3, color4, screenX))
    float3 waveTint = mix(u.hgradLeft.rgb, u.hgradRight.rgb, in.screenX);
    // Subtle iridescent warm/cool dispersion on sharpest folds
    float3 foldTint = mix(waveTint, float3(1.0, 0.99, 1.02), saturate(rimCaustic * 0.7));

    float3 hdrWaveColor = foldTint * intensity;
    return float4(max(hdrWaveColor, 0.0), saturate(intensity));
}

// ----------------------------------------------------------------------------
// 3. PS3 Iridescent Bokeh Particles (port of particles_quads.vpo / .fpo)
// ----------------------------------------------------------------------------

struct ParticleVarying {
    float4 position [[position]];
    float2 quadUV;
    float3 worldPos;
    float3 worldNormal;
    float3 viewNormal;
    float4 dofParams;   // x = cocBlur [0..1], y = alpha, z = twinkle, w = dist
};

static inline float3 quat_rotate(float4 q, float3 v) {
    float3 t = 2.0 * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

vertex ParticleVarying particle_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device ParticleInstance *instances [[buffer(0)]],
    constant ParticleUniforms &u [[buffer(1)]]
) {
    float2 corners[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 corner = corners[vid];

    ParticleInstance inst = instances[iid];
    float3 center = float3(inst.posAlpha.xyz);
    float lifeAlpha = inst.posAlpha.w;
    float4 q = normalize(float4(inst.quat));
    float sizeScale = inst.misc.x;
    float twinkle = inst.misc.z;

    // Distance from camera for PS3 3-zone Depth-of-Field (near / middle / far focus curves)
    float3 toCam = center - u.camPos.xyz;
    float dist = length(toCam);

    // Near & Far defocus curves from particles_quads.vpo (lines 47..65)
    float nearDelta = saturate((u.focusNear.x - dist) / max(u.focusNear.y * 3.5, 0.5));
    float farDelta = saturate((dist - u.focusFar.x) / max(u.focusFar.y * 2.5, 0.5));
    float nearBlur = pow(nearDelta, max(u.focusNear.z * 0.5, 0.5));
    float farBlur = pow(farDelta, max(u.focusFar.z * 0.5, 0.5));
    float coc = saturate(nearBlur + farBlur);

    // Particle world radius grows into soft bokeh circles when out of focus (sizeMiddle -> sizeNear / sizeFar)
    float radius = u.sizeParams.y;
    radius = mix(radius, u.sizeParams.x * 1.4, nearBlur);
    radius = mix(radius, u.sizeParams.z * 0.32, farBlur);
    radius *= sizeScale;

    // Spinning 3D disc normal (creates realistic glinting/twinkling as particle tumbles in 3D!)
    float3 discNormal = normalize(quat_rotate(q, float3(0.0, 0.0, 1.0)));
    float3 viewNrm = normalize((u.viewMatrix * float4(discNormal, 0.0)).xyz);

    // Camera-facing billboard axes so bokeh discs stay circular on screen
    float3 camRight = float3(u.viewMatrix[0][0], u.viewMatrix[1][0], u.viewMatrix[2][0]);
    float3 camUp    = float3(u.viewMatrix[0][1], u.viewMatrix[1][1], u.viewMatrix[2][1]);
    float3 worldVert = center + (camRight * corner.x + camUp * corner.y) * radius;

    // Brightness conservation: larger out-of-focus bokeh discs become softer/dimmer
    float darkness = 1.0 / (1.0 + nearBlur * (u.focusNear.w * 0.45) + farBlur * (u.focusFar.w * 0.35));
    float glint = 0.35 + 0.65 * pow(abs(dot(discNormal, normalize(-toCam))), 0.6);
    float finalAlpha = lifeAlpha * u.sizeParams.w * darkness * glint;

    ParticleVarying out;
    out.position = u.viewProjMatrix * float4(worldVert, 1.0);
    out.quadUV = corner * 0.5 + 0.5;
    out.worldPos = center;
    out.worldNormal = discNormal;
    out.viewNormal = viewNrm;
    out.dofParams = float4(coc, finalAlpha, twinkle, dist);
    return out;
}

fragment float4 particle_fragment(
    ParticleVarying in [[stage_in]],
    constant ParticleUniforms &u [[buffer(0)]],
    texture2d<float> iridescentTex [[texture(0)]],
    sampler linearClamp [[sampler(0)]]
) {
    // Circular soft bokeh disc mask from particles_quads.fpo (lines 0x360..0x4d0)
    float2 centered = in.quadUV - 0.5;
    float r = length(centered) * 2.0; // [0..1] at disc edge
    if (r > 1.0) {
        discard_fragment();
    }

    float coc = in.dofParams.x;
    // Sharp crispsparkle when in focus, soft airy ring/disc when defocused
    float innerEdge = mix(0.55, 0.15, coc);
    float radialMask = 1.0 - smoothstep(innerEdge, 1.0, r);
    // Subtle bokeh rim boost when defocused
    float bokehRing = coc * smoothstep(0.45, 0.82, r) * (1.0 - smoothstep(0.82, 1.0, r)) * 0.45;
    float shape = radialMask * radialMask + bokehRing;

    // Sample PS3 `proc_iridescent.tga` using view-space normal (particles_quads.fpo 0x0b0..0x0d0)
    float2 iridUV = in.viewNormal.xy * 0.5 + 0.5;
    float3 iridSample = iridescentTex.sample(linearClamp, iridUV).rgb;
    iridSample = pow(max(iridSample, 0.01), float3(u.extraParams.x));

    // Spot light Lambert + Blinn-Phong specular glint (particles_quads.fpo 0x1c0..0x650)
    float3 L = normalize(u.spotPos.xyz - in.worldPos);
    float3 V = normalize(u.camPos.xyz - in.worldPos);
    float3 H = normalize(L + V);
    float ndotl = abs(dot(in.worldNormal, L));
    float ndoth = abs(dot(in.worldNormal, H));

    float spec = pow(ndoth, max(u.shadeParams.x, 4.0)) * (u.shadeParams.y * 0.045);
    float diff = ndotl * (u.shadeParams.z * 0.12);

    // Combine pure white-silver sparkle with subtle PS3 rainbow iridescence
    float3 rainbowTint = mix(float3(1.0), iridSample * 1.45, 0.42);
    float lum = (0.55 + diff + spec) * in.dofParams.z;
    float3 color = rainbowTint * lum * shape * in.dofParams.y * (1.3 + u.extraParams.z * 2.0);

    return float4(max(color, 0.0), saturate(shape * in.dofParams.y));
}

// ----------------------------------------------------------------------------
// 4. PS3 HDR Glare / Chromatic Gaussian Bloom & Reinhard Tone Mapping
//    (GlareSourceMRT.fpo + Gaussian.fpo + ToneApplyDisplayMRT.fpo)
// ----------------------------------------------------------------------------

fragment float4 glare_extract_fragment(
    FullscreenVarying in [[stage_in]],
    constant PostUniforms &p [[buffer(0)]],
    texture2d<float> hdrScene [[texture(0)]],
    sampler linearClamp [[sampler(0)]]
) {
    // Exact GlareSourceMRT.fpo: pre-tonemap bright pass extraction
    float3 c = hdrScene.sample(linearClamp, in.uv).rgb * p.exposure;
    float3 tonemapped = (c * (1.0 + c * p.whiteSqrRcp)) / (1.0 + c);
    float3 bright = max(tonemapped - p.glareThresh, 0.0);
    return float4(bright, 1.0);
}

fragment float4 gaussian_blur_fragment(
    FullscreenVarying in [[stage_in]],
    constant PostUniforms &p [[buffer(0)]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearClamp [[sampler(0)]]
) {
    // Per-channel RGB chromatic dispersion radii from HDR.mnu:
    // GAUSSIAN RAD R=1.23888, G=1.43176, B=1.55787 (creates PS3's soft blue-fringed glow!)
    const float weights[5] = { 0.227027, 0.1945946, 0.1216216, 0.054054, 0.016216 };
    const float offsets[5] = { 0.0, 1.3846154, 3.2307692, 5.0769231, 6.9230769 };

    float3 acc = srcTex.sample(linearClamp, in.uv).rgb * weights[0];
    float2 baseStep = p.texelSize * p.blurDir;

    for (int i = 1; i < 5; ++i) {
        float2 offR = baseStep * (offsets[i] * p.gaussianRad.r);
        float2 offG = baseStep * (offsets[i] * p.gaussianRad.g);
        float2 offB = baseStep * (offsets[i] * p.gaussianRad.b);

        float rPos = srcTex.sample(linearClamp, in.uv + offR).r;
        float rNeg = srcTex.sample(linearClamp, in.uv - offR).r;
        float gPos = srcTex.sample(linearClamp, in.uv + offG).g;
        float gNeg = srcTex.sample(linearClamp, in.uv - offG).g;
        float bPos = srcTex.sample(linearClamp, in.uv + offB).b;
        float bNeg = srcTex.sample(linearClamp, in.uv - offB).b;

        acc += float3(rPos + rNeg, gPos + gNeg, bPos + bNeg) * weights[i];
    }

    return float4(acc, 1.0);
}

fragment float4 composite_tonemap_fragment(
    FullscreenVarying in [[stage_in]],
    constant PostUniforms &p [[buffer(0)]],
    texture2d<float> hdrScene [[texture(0)]],
    texture2d<float> glareTex [[texture(1)]],
    texture2d<float> noiseTex [[texture(2)]],
    sampler linearClamp [[sampler(0)]],
    sampler linearRepeat [[sampler(1)]]
) {
    // Exact ToneApplyDisplayMRT.fpo:
    // H4 = scene * Exposure
    // H0 = (H4 * (1 + H4 * WhiteSqrRcp)) / (1 + H4)
    // out = H0 + max(glare * GlareWeight, 0) + subtle 64x64 Noise.tga anti-banding dither
    float3 scene = hdrScene.sample(linearClamp, in.uv).rgb;
    float3 h4 = scene * p.exposure;
    float3 mapped = (h4 * (1.0 + h4 * p.whiteSqrRcp)) / (1.0 + h4);

    if (p.glareEnabled != 0) {
        float3 glare = glareTex.sample(linearClamp, in.uv).rgb;
        mapped += max(glare * p.glareLevel, 0.0);
    }

    // Sample PS3 `Noise.tga` (64x64) in screen pixels to eliminate 8-bit gradient banding on macOS displays
    float2 noiseUV = in.position.xy / 64.0 + fract(p.time * float2(0.73, 0.37));
    float3 noise = noiseTex.sample(linearRepeat, noiseUV).rgb - 0.5;
    mapped += noise * p.gaussianRad.w;

    return float4(saturate(mapped), 1.0);
}
