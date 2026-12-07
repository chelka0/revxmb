import Foundation
import QuartzCore

// ============================================================================
// OSXMB — Wave Tempo Drift («дыхание» скорости волн)
// ----------------------------------------------------------------------------
// Просьба пользователя: «сделай так, чтобы волны иногда в интервале 2-5 минут немного ускорялись или замедлялись
// на 5 секунд».
//
// Каждые 2–5 минут (случайный промежуток) волны на 5 секунд чуть меняют темп — на случайные 5–15 % быстрее или
// медленнее, — затем возвращаются к обычному. Между событиями темп ровно обычный.
//
// Как это сделано и почему именно так:
//   * Движение волн целиком определяет число фиксированных шагов 60 Гц в `XMBSplineSimulator` (`stepAccumulator +=
//     frameDt × 60`): каждый шаг продвигает `clock` на прошивочный `TIMESTEP × 0.0001` и пересчитывает пружинную
//     ткань. Поэтому темп меняется масштабом `dt` — **шаг остаётся ровно прошивочным**, физика ткани не меняется и не
//     теряет устойчивость (в отличие от правки `TIMESTEP` или `timestep`). Это тот же механизм, которым симулятор
//     уже переваривает любой кадр: 30, 60 или 120 Гц.
//   * Позиция волн — интеграл скорости, поэтому изменение темпа непрерывно: ни скачка, ни рывка. Внутри события
//     огибающая — smoothstep 0.8 с, plateau, smoothstep 0.8 с (нулевая производная на обоих концах).
//   * Блёстки не трогаются: у них свои часы (`particleDt` от `particleTimeScale`) — «wave tempo and glint tempo are
//     independent». Фон и смена темы тоже не зависят от дрейфа.
//   * Расписание идёт по времени самих волн (`rawDt × waveSpeed`, без самого дрейфа): пауза, сон, блокировка экрана и
//     `waveSpeed = 0` останавливают и отсчёт, а события остаются ровно через 2–5 минут друг от друга. При `waveSpeed
//     = 1` (конфиг по умолчанию) это обычные минуты.
//   * Один экземпляр часов в `XMBSharedGPUCore`, поэтому на нескольких мониторах волны дышат синхронно.
//   * Случайность — splitmix64 с семенем: приложение сеет его временем запуска (каждый запуск свой рисунок), а
//     self-test задаёт семя явно и проверяет расписание детерминированно.
//   * Настройка пользователя — в настройках приложения (`XMBSettings.waveDriftEnabled` +
//     `waveDriftStrengthPercent`, переключатель и ползунок «Сила ускорения» в popover), а НЕ в конфигураторе: новый
//     ключ `XMBTuning` перестал бы совпадать с `configs/OG XMB.osxmb` байт-в-байт (§3.7–§3.8, п. 13 self-test).
//     Ползунок задаёт процент от максимума: 0 % — дрейф выключен (множитель ровно 1.0, кадр бит-в-бит как без дрейфа),
//     15 % — shipped 5–15 %, 30 % — вдвое сильнее. Расписание от настройки не зависит.
// ============================================================================

/// One tempo event: 5 seconds of slightly faster (`direction` +1) or slower (−1) waves.
public struct XMBWaveDriftEvent: Equatable {
    /// Start on the wave clock (seconds).
    public var start: TimeInterval
    /// Length (always `XMBWaveDrift.eventDuration`).
    public var duration: TimeInterval
    /// +1 = the waves speed up, −1 = they slow down.
    public var direction: Float
    /// Fractional change of the tempo (`XMBWaveDrift.minStrength … maxStrength`).
    public var strength: Float

    public init(start: TimeInterval, duration: TimeInterval, direction: Float, strength: Float) {
        self.start = start
        self.duration = duration
        self.direction = direction
        self.strength = strength
    }

    public var end: TimeInterval {
        start + duration
    }

    /// Speed factor at `time` (1.0 outside the event), at the user's strength setting (`strengthScale`).
    public func factor(at time: TimeInterval, strengthScale: Float = 1.0) -> Float {
        XMBWaveDrift.factor(
            direction: direction,
            strength: strength,
            elapsed: time - start,
            strengthScale: strengthScale
        )
    }
}

/// Timeline of the drift: constants and the pure shape of one event.
public enum XMBWaveDrift {
    /// Shortest pause of normal tempo between two events (2 minutes), counted from the end of the previous one.
    public static let minGap: TimeInterval = 120.0
    /// Longest such pause (5 minutes).
    public static let maxGap: TimeInterval = 300.0
    /// How long one event lasts (5 seconds).
    public static let eventDuration: TimeInterval = 5.0
    /// Smoothstep in and out inside the event, so the tempo change starts and ends without a jerk.
    public static let rampDuration: TimeInterval = 0.8
    /// Smallest tempo change (5 %).
    public static let minStrength: Float = 0.05
    /// Largest tempo change (15 %) — «немного»: the factor stays inside 0.85 … 1.15 at the default setting.
    public static let maxStrength: Float = 0.15
    /// The user's strength setting (`XMBSettings.waveDriftStrengthPercent`, a popover slider): percent of the maximum.
    public static let settingPercentRange: ClosedRange<Double> = 0.0...30.0
    /// The setting that gives the shipped 5–15 % — the default of `XMBSettings`.
    public static let defaultSettingPercent: Double = 15.0
    /// Fallback seed (the app seeds from the launch time instead).
    public static let defaultSeed: UInt64 = 0x584D_4257_4452_4946

    /// 0 … 1 shape of one event `elapsed` seconds after its start: smoothstep up over `rampDuration`, plateau,
    /// smoothstep down; exactly 0 before the event and from its end on.
    public static func envelope(elapsed: TimeInterval) -> Float {
        guard elapsed > 0.0, elapsed < eventDuration else {
            return 0.0
        }
        let ramp = min(max(rampDuration, 0.001), eventDuration / 2.0)
        if elapsed < ramp {
            return smoothstep(Float(elapsed / ramp))
        }
        if elapsed > eventDuration - ramp {
            return smoothstep(Float((eventDuration - elapsed) / ramp))
        }
        return 1.0
    }

    /// Speed factor `elapsed` seconds into an event: 1 ± `strength × strengthScale` at the plateau.
    /// `strengthScale` is the user's setting (`strengthScale(percent:)`): 1.0 = the shipped 5–15 % and bit-identical to
    /// the factor without the parameter, 2.0 = twice as strong, 0 = the drift off (then the factor is exactly 1.0,
    /// bit-identical to no drift at all).
    public static func factor(
        direction: Float,
        strength: Float,
        elapsed: TimeInterval,
        strengthScale: Float = 1.0
    ) -> Float {
        let limitedStrength = min(max(strength, 0.0), maxStrength)
        let limitedDirection: Float = direction < 0.0 ? -1.0 : 1.0
        let limitedScale = max(strengthScale.isFinite ? strengthScale : 1.0, 0.0)
        return 1.0 + limitedDirection * limitedStrength * limitedScale * envelope(elapsed: elapsed)
    }

    /// Maps the strength setting (percent, `settingPercentRange`) to the scale on the deviation from 1.0:
    /// 0 % → 0, 15 % → exactly 1.0, 30 % → 2.0; out-of-range values clamp to the ends, NaN falls back to 1.0.
    public static func strengthScale(percent: Double) -> Float {
        guard !percent.isNaN else {
            return 1.0  // a broken value falls back to the shipped strength
        }
        // ±infinity clamps to the ends of the range (`min` / `max` alone would propagate NaN, hence the guard above)
        let limited = min(max(percent, settingPercentRange.lowerBound), settingPercentRange.upperBound)
        return Float(limited / defaultSettingPercent)
    }

    /// ∫ envelope over one event = plateau + the two half ramps; the self-test uses it for the net tempo.
    public static var envelopeArea: TimeInterval {
        eventDuration - rampDuration
    }

    private static func smoothstep(_ x: Float) -> Float {
        let t = min(max(x, 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    /// Deterministic event schedule (splitmix64): one seed always gives the same gaps, directions and strengths.
    public struct Schedule {
        private var state: UInt64
        private var previousEnd: TimeInterval

        public init(seed: UInt64) {
            state = seed
            previousEnd = 0.0
        }

        /// The next event: 2–5 minutes of normal tempo after the previous one ended (after the launch for the first).
        public mutating func nextEvent() -> XMBWaveDriftEvent {
            let gap = XMBWaveDrift.minGap
                + (XMBWaveDrift.maxGap - XMBWaveDrift.minGap) * unit()
            let event = XMBWaveDriftEvent(
                start: previousEnd + gap,
                duration: XMBWaveDrift.eventDuration,
                direction: (next() & 1) == 0 ? 1.0 : -1.0,
                strength: XMBWaveDrift.minStrength
                    + (XMBWaveDrift.maxStrength - XMBWaveDrift.minStrength) * Float(unit())
            )
            previousEnd = event.end
            return event
        }

        private mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// Uniform in [0, 1).
        private mutating func unit() -> Double {
            Double(next() >> 11) / 9_007_199_254_740_992.0
        }
    }
}

/// Live drift of one client: ask for the speed factor at a moment of the wave clock (owned by `XMBSharedGPUCore`;
/// used on the main thread, and it expects non-decreasing time).
public final class XMBWaveDriftClock {
    private var schedule: XMBWaveDrift.Schedule
    /// The event we are inside of, if any.
    private var active: XMBWaveDriftEvent?
    /// The next event, generated ahead of time.
    private var pending: XMBWaveDriftEvent?

    /// How many events have started.
    public private(set) var eventCount: Int = 0

    /// Explicit seed: the same seed always gives the same pattern (the self-test).
    public init(seed: UInt64) {
        schedule = XMBWaveDrift.Schedule(seed: seed)
    }

    /// A different pattern every launch: the launch time is the seed.
    public convenience init() {
        let microseconds = Int64(CACurrentMediaTime() * 1_000_000.0)
        self.init(seed: UInt64(bitPattern: microseconds) ^ XMBWaveDrift.defaultSeed)
    }

    /// The event running now (`nil` between events) — for logs and the self-test.
    public var currentEvent: XMBWaveDriftEvent? {
        active
    }

    /// Wave tempo factor at `time` seconds of the wave clock: 1.0 normally, 1 ± strength × `strengthScale` during an
    /// event. Repeated calls with the same time give the same answer and generate no new events. The schedule does not
    /// depend on `strengthScale`, so switching the setting off and on again keeps the same rhythm.
    public func factor(at time: TimeInterval, strengthScale: Float = 1.0) -> Float {
        if pending == nil {
            pending = schedule.nextEvent()
        }
        if let running = active, time >= running.end {
            active = nil
        }
        if active == nil, let next = pending, time >= next.start {
            active = next
            eventCount += 1
            pending = schedule.nextEvent()
        }
        guard let running = active else {
            return 1.0
        }
        return running.factor(at: time, strengthScale: strengthScale)
    }
}
