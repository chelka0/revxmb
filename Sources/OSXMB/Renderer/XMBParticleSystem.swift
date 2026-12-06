import Foundation
import simd

/// Authentic port of PS3 `spurs/particles/particles/particles.elf` + `PARTICLES.mnu`.
/// Simulates floating glittering dust motes emitted along the XMB wave spline with
/// Brownian drift, friction, gravity, wind, and 3D quaternion tumble.
public final class XMBParticleSystem {
    /// Matches `ParticleInstance` in `XMBShaders.metal` (48 bytes = 12 floats)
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
        var ageRate: Float
        var sizeScale: Float
        var seed: Float
    }

    public let maxParticles: Int
    private var states: [ParticleState] = []
    public private(set) var gpuInstances: [PackedParticleInstance] = []
    private var rngState: UInt64 = 0x5350_5552_535F_584D // "SPURS_XM"

    public init(maxParticles: Int = 900) {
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
            // Distribute initial ages evenly so particles don't pulse in waves at startup
            p.age = Float(i) / Float(maxParticles)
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
        if let verts = splineVertices, !verts.isEmpty {
            let idx = Int(nextFloat01() * Float(verts.count - 1))
            let v = verts[idx]
            // Transform from local wave coords to camera/world space tightly hugging the wave ribbon (~z = -6.4)
            spawnPos = SIMD3<Float>(
                v.px * 0.80 + nextSignedFloat() * 0.28,
                v.py * 0.85 + params.pos.y * 0.38 + nextSignedFloat() * 0.18,
                v.pz + params.pos.z + nextSignedFloat() * 0.85
            )
        } else {
            spawnPos = SIMD3<Float>(
                nextSignedFloat() * 7.5,
                nextSignedFloat() * 1.1 - 0.35,
                params.pos.z + nextSignedFloat() * 1.6
            )
        }

        // Cone emission velocity from PARTICLES.mnu (`emit vel min`, `emit vel mul`, `emit cone angle`)
        let speed = (params.emitVelMin + nextFloat01() * params.emitVelVar) * max(params.emitVelMul, 0.16) * 1.35
        let theta = nextFloat01() * Float.pi * 2.0
        let coneRad = (params.emitConeAngle * Float.pi / 180.0) * nextFloat01()
        let dir = SIMD3<Float>(
            cos(theta) * sin(coneRad) + 0.30,
            sin(theta) * sin(coneRad) * 0.70 + 0.10,
            (nextFloat01() - 0.48) * 0.42
        )
        let vel = simd_normalize(dir) * speed

        let axis = simd_normalize(SIMD3<Float>(
            nextSignedFloat() + 0.001,
            nextSignedFloat(),
            nextSignedFloat()
        ))
        let quat = simd_quatf(angle: nextFloat01() * Float.pi * 2.0, axis: axis)
        let angVel = axis * ((0.7 + nextFloat01() * 1.6) * params.spinTimeScale)

        let baseAging = max(params.agingSpeed, 0.0012) * 54.0
        let variance = 1.0 + nextSignedFloat() * params.agingVariance
        let ageRate = max(0.038, baseAging * variance)

        // Authentic PS3 micro-dust scale: mostly crisp tiny glints (0.35..0.65), rare soft micro-bokeh (~0.95)
        let r = nextFloat01()
        let sizeScale = 0.32 + pow(r, 3.2) * 0.68

        return ParticleState(
            pos: spawnPos,
            vel: vel,
            quat: quat,
            angVel: angVel,
            age: 0.0,
            ageRate: ageRate,
            sizeScale: sizeScale,
            seed: nextFloat01() * 100.0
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
        let damping = pow(max(1.0 - params.friction, 0.85), dt * 60.0)
        let brownian = params.brownianScale * 0.45
        let gravityVec = SIMD3<Float>(0, params.gravity * 180.0, 0)
        let windVec = params.windDir * 0.08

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

            // Smooth curl/Brownian turbulence + PS3 drag & subtle upward/rightward drift
            let turb = SIMD3<Float>(
                sin(time * 1.3 + s.seed * 3.1 + s.pos.y * 1.7),
                cos(time * 1.1 + s.seed * 2.3 + s.pos.x * 0.9),
                sin(time * 0.9 + s.seed * 4.7 + s.pos.z * 1.3)
            ) * brownian

            s.vel = s.vel * damping + (turb + gravityVec + windVec) * dt
            s.pos += s.vel * dt

            // Tumble 3D disc quaternion (`spin time scale`)
            let spinLen = simd_length(s.angVel)
            if spinLen > 1e-4 {
                let dq = simd_quatf(angle: spinLen * dt, axis: s.angVel / spinLen)
                s.quat = simd_normalize(dq * s.quat)
            }

            // Smooth fade-in and fade-out envelope + specular glint twinkle
            let fadeIn = simd_smoothstep(0.0, 0.16, s.age)
            let fadeOut = 1.0 - simd_smoothstep(0.68, 1.0, s.age)
            let lifeAlpha = fadeIn * fadeOut
            let twinkle = 0.72 + 0.55 * pow(0.5 + 0.5 * sin(time * 3.8 + s.seed * 6.283), 2.0)

            states[i] = s
            gpuInstances[i] = PackedParticleInstance(
                px: s.pos.x, py: s.pos.y, pz: s.pos.z, alpha: lifeAlpha,
                qx: s.quat.vector.x, qy: s.quat.vector.y, qz: s.quat.vector.z, qw: s.quat.vector.w,
                sizeScale: s.sizeScale, seed: s.seed, twinkle: twinkle, pad: 0.0
            )
        }
    }
}
