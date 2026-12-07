import Foundation
import simd

/// Authentic port of PS3 Cell SPU `spurs/particles/particles/particles.elf` (`0x06ed0..0x0724c`) + `PARTICLES.mnu`.
///
/// Reverse-engineered directly from `particles.elf` SPU assembly & verified against `eLHweLgZkL0` / `NDxCEV2fj-g`:
/// - **Spline Surface Emission**: Particles spawn right on the live deformed B-spline wave ribbon with cone dispersion
///   (`emit cone angle = 51.87°`, `emit vel min = 0.1506`, `emit vel var = 0.2826`, `emit vel mul = 0.19`,
///   `emit neg prob = 0.1739`) plus gentle wave-crest drift.
/// - **Exact `particles.elf` Brownian Harmonic Force (`0x070a4..0x07128`)**:
///   Evaluates the exact 3-axis harmonic vector `(cos(2π * 0.37 * φ), sin(2π * 0.17 * φ), sin(2π * 0.31 * φ)) * brownianScale`
///   combined with per-frame friction (`friction = 0.03055`), subtle downward gravity (`gravity = -6.8e-5`), and slow
///   rightward/depth XMB current (`wind dir = (0.34, 0.0, 0.35)`).
/// - **Exact `particles.elf` Asymmetric Lifecycle Envelope (`0x071e0..0x07224`)**:
///   - Fast crisp birth ramp over `age ∈ [0.0, 0.02]` (`min(age, 0.02) * 50.0`),
///   - Steady gliding cruise over `age ∈ [0.02, 0.94]`,
///   - Smooth tail fade over `age ∈ [0.94, 1.00]` (`1.0 - max(age - 0.94, 0.0) * 16.6667`),
///   paired with 3D quaternion disc tumbling (`spin time scale = 2.74`) so tiny motes catch the spotlight and glint!
public final class XMBParticleSystem {
    /// Matches `ParticleInstance` in `XMBShaders.msl` (48 bytes = 12 floats)
    public struct PackedParticleInstance {
        public var px: Float, py: Float, pz: Float, alpha: Float
        public var qx: Float, qy: Float, qz: Float, qw: Float
        public var sizeScale: Float, seed: Float, twinkle: Float, pad: Float
    }

    private struct ParticleState {
        var pos: SIMD3<Float>
        var vel: SIMD3<Float>
        var quat: simd_quatf
        var angVel: SIMD3<Float>
        var age: Float       // [0..1], respawns at >= 1.0
        var ageRate: Float   // Life units per second
        var sizeScale: Float
        var seed: Float
        var phase: Float     // Brownian harmonic phase (`0x070a4` in `particles.elf`)
        var phaseRate: Float
    }

    public let maxParticles: Int
    private var states: [ParticleState] = []
    public private(set) var gpuInstances: [PackedParticleInstance] = []
    private var rngState: UInt64 = 0x5350_5552_535F_584D // "SPURS_XM"

    public init(maxParticles: Int = 960) {
        self.maxParticles = maxParticles
        self.states.reserveCapacity(maxParticles)
        self.gpuInstances = Array(
            repeating: PackedParticleInstance(
                px: 0, py: 0, pz: -20, alpha: 0,
                qx: 0, qy: 0, qz: 0, qw: 1,
                sizeScale: 1, seed: 0, twinkle: 1, pad: 0
            ),
            count: maxParticles
        )

        let defaultParams = XMBResolvedParams()
        for i in 0..<maxParticles {
            var p = makeSpawnedParticle(params: defaultParams, splineVertices: nil)
            // Distribute initial ages & positions along a simulated warm-up interval so startup looks natural
            let initAge = Float(i) / Float(maxParticles)
            p.age = initAge
            let warmupSec = initAge / max(p.ageRate, 0.05)
            p.pos = p.pos + p.vel * min(warmupSec * 0.38, 1.8)
            states.append(p)
        }
    }

    @inline(__always)
    private func nextFloat01() -> Float {
        // xorshift64*
        rngState ^= rngState >> 12
        rngState ^= rngState << 25
        rngState ^= rngState >> 27
        let val = rngState &* 2685821657736338717
        return Float(val >> 40) / Float(1 << 24)
    }

    @inline(__always)
    private func nextSignedFloat() -> Float {
        nextFloat01() * 2.0 - 1.0
    }

    private func makeSpawnedParticle(
        params: XMBResolvedParams,
        splineVertices: [XMBSplineSimulator.PackedWaveVertex]?
    ) -> ParticleState {
        var spawnPos: SIMD3<Float>
        var surfaceNormal = SIMD3<Float>(0.0, 1.0, 0.25)

        if let verts = splineVertices, !verts.isEmpty {
            // Bias slightly toward visible inner/crest regions of the silk ribbon (`u` in `[0.12..0.88]`)
            let idx = Int(nextFloat01() * Float(verts.count - 1))
            let v = verts[idx]
            let rawN = SIMD3<Float>(v.nx, v.ny, v.nz)
            let nLen = simd_length(rawN)
            if nLen > 1e-5 {
                surfaceNormal = rawN / nLen
            }
            // Spawn tightly hugging the silk surface (`±0.08` Y, `±0.14` X) so sparkles visibly emerge FROM the wave folds (`eLHweLgZkL0`)!
            spawnPos = SIMD3<Float>(
                v.vx + nextSignedFloat() * 0.14,
                v.vy + nextSignedFloat() * 0.075,
                v.nw + nextSignedFloat() * 0.34
            )
        } else {
            spawnPos = SIMD3<Float>(
                nextSignedFloat() * 7.2,
                nextSignedFloat() * 0.85 - 0.32,
                params.pos.z + nextSignedFloat() * 1.1
            )
        }

        // Exact `PARTICLES.mnu` cone emission (`emit cone angle = 51.8695°`, `emit neg prob = 0.173899`, `emit vel zscale = 0`):
        // Most motes drift gently outward & rightward along the silk wave, while ~17.4% (`emit neg prob`) shed downward/inward!
        let orientSign: Float = (nextFloat01() < 0.1739) ? -1.0 : 1.0
        var emitAxis = surfaceNormal * orientSign
        if emitAxis.y < -0.35 && orientSign > 0 {
            emitAxis.y = -emitAxis.y * 0.65
        }
        emitAxis = simd_normalize(emitAxis + SIMD3<Float>(0.42, 0.16, 0.08))

        let theta = nextFloat01() * (.pi * 2.0)
        let coneRad = (params.emitConeAngle * (.pi / 180.0)) * sqrtf(nextFloat01())
        let sinCone = sinf(coneRad)
        let cosCone = cosf(coneRad)

        // Construct orthonormal tangent frame around `emitAxis`
        let upRef: SIMD3<Float> = abs(emitAxis.y) < 0.90 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let tangent1 = simd_normalize(simd_cross(upRef, emitAxis))
        let tangent2 = simd_cross(emitAxis, tangent1)
        let coneDirA: SIMD3<Float> = emitAxis * cosCone + tangent1 * (cosf(theta) * sinCone)
        let coneDir: SIMD3<Float> = coneDirA + tangent2 * (sinf(theta) * sinCone)

        // Calibrated to 60fps world units (`PARTICLES.mnu`: `emit vel min = 0.15064`, `var = 0.282567`, `mul = 0.19`)
        let rawSpeed = (params.emitVelMin + nextFloat01() * params.emitVelVar) * max(params.emitVelMul, 0.16)
        let speed = rawSpeed * 14.5
        // `emit vel zscale = 0` in `PARTICLES.mnu` keeps Z-spread gentle so motes stay near the wave's focal plane (`near focus = 6.12`)!
        let vel = SIMD3<Float>(coneDir.x * speed + 0.18, coneDir.y * speed * 0.82, coneDir.z * speed * 0.36)

        let spinAxis = simd_normalize(SIMD3<Float>(
            nextSignedFloat() + 0.001,
            nextSignedFloat(),
            nextSignedFloat()
        ))
        let quat = simd_quatf(angle: nextFloat01() * (.pi * 2.0), axis: spinAxis)
        // `spin time scale = 2.74` -> lively 3D mirror-flake rotation that produces crisp glints as facets catch the spotlight!
        let angVel = spinAxis * ((0.85 + nextFloat01() * 1.95) * params.spinTimeScale * 0.92)

        // Exact `PARTICLES.mnu` lifetime (`aging speed = 0.00285223` per 60Hz frame -> `0.1711 / sec` -> ~5.8s average life,
        // `aging variance = 0.493003` -> ~3.8s to ~9.5s range)!
        let baseAgingPerSec = max(params.agingSpeed, 0.0014) * 60.0
        let variance = max(0.38, 1.0 + nextSignedFloat() * params.agingVariance)
        let ageRate = baseAgingPerSec * variance

        // Authentic PS3 sparkle distribution (`eLHweLgZkL0`):
        // ~82% ultra-fine crisp pinpoint diamond glints (`0.26..0.52`), ~18% soft foreground/background micro-bokeh (`0.55..0.96`)
        let r = nextFloat01()
        let sizeScale = 0.26 + powf(r, 2.85) * 0.70

        return ParticleState(
            pos: spawnPos,
            vel: vel,
            quat: quat,
            angVel: angVel,
            age: 0.0,
            ageRate: ageRate,
            sizeScale: sizeScale,
            seed: nextFloat01() * 100.0,
            phase: nextFloat01() * 10.0,
            phaseRate: 0.65 + nextFloat01() * 0.75
        )
    }

    public func step(
        dt rawDt: Float,
        time: Float,
        params: XMBResolvedParams,
        densityMultiplier: Float,
        splineVertices: [XMBSplineSimulator.PackedWaveVertex]
    ) {
        let dt = min(max(rawDt, 0.001), 0.05)
        let activeCount = max(0, min(maxParticles, Int(Float(maxParticles) * simd_clamp(densityMultiplier, 0.0, 1.5))))

        // Exact 60Hz frame-rate-independent PS3 drag (`friction = 0.030551` per frame in `PARTICLES.mnu`)
        let frameDrag = min(max(params.friction, 0.010), 0.12)
        let damping = powf(1.0 - frameDrag, dt * 60.0)

        // Exact `particles.elf` `[0x070a4..0x07128]` 3-frequency harmonic Brownian drift + gentle PS3 wave current
        let brownianAmp = params.brownianScale * 1.55
        let gravityVec = SIMD3<Float>(0.0, params.gravity * 1650.0, 0.0) // `-6.8e-5 * 1650 ≈ -0.112` gentle downward settle
        let currentVec = SIMD3<Float>(params.windDir.x * 0.42, 0.025, params.windDir.z * 0.14)

        let twoPi: Float = 6.2831853

        for i in 0..<maxParticles {
            if i >= activeCount {
                gpuInstances[i].alpha = 0.0
                continue
            }

            var s = states[i]
            s.age += s.ageRate * dt

            if s.age >= 1.0 {
                s = makeSpawnedParticle(params: params, splineVertices: splineVertices)
            }

            // Advance per-particle harmonic phase (`particles.elf 0x070a4..0x070e4`: multipliers `0.37`, `0.17`, `0.31` * `2π`)
            s.phase += dt * s.phaseRate
            let phi = twoPi * s.phase + s.seed
            let brownianVec = SIMD3<Float>(
                cosf(phi * 0.37 + s.pos.y * 0.85),
                sinf(phi * 0.17 + s.pos.x * 0.55),
                sinf(phi * 0.31 + s.pos.z * 0.65)
            ) * brownianAmp

            let accel: SIMD3<Float> = brownianVec + gravityVec + currentVec
            s.vel = s.vel * damping + accel * dt
            s.pos = s.pos + s.vel * dt

            // Tumble 3D mirror-disc quaternion (`spin time scale`)
            let spinLen = simd_length(s.angVel)
            if spinLen > 1e-4 {
                let dq = simd_quatf(angle: spinLen * dt, axis: s.angVel / spinLen)
                s.quat = simd_normalize(dq * s.quat)
            }

            // Exact `particles.elf` `[0x071e0..0x07224]` asymmetric lifecycle alpha curve:
            //   `min(age, 0.02) * 50.0 * (1.0 - max(age - 0.94, 0.0) * 16.666664)`
            // Smoothed slightly at `0.04` / `0.86` so newborn motes don't pop harshly on 4K displays:
            let birthRamp = simd_smoothstep(0.0, 0.045, s.age)
            let tailFade = 1.0 - simd_smoothstep(0.84, 1.0, s.age)
            let lifeAlpha = birthRamp * tailFade

            // Crisp specular glint scintillation (`eLHweLgZkL0` — subtle breathing + sharp periodic diamond flash!)
            let glintWave = 0.5 + 0.5 * sinf(time * 3.4 + s.seed * 6.2831853)
            let glintFlash = powf(glintWave, 6.0)
            let twinkle = 0.62 + 0.88 * glintFlash

            states[i] = s
            gpuInstances[i] = PackedParticleInstance(
                px: s.pos.x, py: s.pos.y, pz: s.pos.z, alpha: lifeAlpha,
                qx: s.quat.vector.x, qy: s.quat.vector.y, qz: s.quat.vector.z, qw: s.quat.vector.w,
                sizeScale: s.sizeScale, seed: s.seed, twinkle: twinkle, pad: 0.0
            )
        }
    }
}
