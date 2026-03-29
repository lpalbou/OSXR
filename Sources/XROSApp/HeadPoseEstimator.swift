import Foundation

final class HeadPoseEstimator {
    private let lock = NSRecursiveLock()
    private let pitchScale = 1.0
    private let yawScale = 128.0
    private let rollScale = 0.45
    private let pitchLimit = 35.0
    private let yawLimit = 180.0
    private let rollLimit = 10.0
    private let stationaryDeadbandDegrees = 0.1
    private let derivativeDeadbandDegreesPerSecond = 0.15
    private let yawMinCutoff = 4.5
    private let yawBeta = 0.01
    private let rollMinCutoff = 3.0
    private let rollBeta = 0.008
    private let derivativeCutoff = 5.0
    private let stationaryGyroThresholdDegreesPerSecond = 3.0
    private let stationaryAccelMagnitudeTolerance = 0.08
    private let accelerometerRejectionDegrees = 12.0
    private let suppressedAccelerometerBlend = 0.002
    private let movingPitchAccelerometerBlend = 0.08
    private let movingRollAccelerometerBlend = 0.04
    private let stationaryPitchAccelerometerBlend = 0.22
    private let stationaryRollAccelerometerBlend = 0.12
    private let runtimeBiasCutoffHz = 0.02
    private let runtimeBiasStationaryTimeout: TimeInterval = 5.0
    private let yawRateDeadbandDegreesPerSecond = 0.0
    private let pitchRollRateDeadbandDegreesPerSecond = 0.0
    private let snapToTargetDegrees = 0.35

    private var isCalibrating = false
    private var calibrationRequestedAt: Date?
    private var calibrationStartedAt: Date?
    private var calibrationDuration: TimeInterval = 5
    private var calibrationSampleCount = 0
    private var gyroBiasX = 0.0
    private var gyroBiasY = 0.0
    private var gyroBiasZ = 0.0
    private var gyroBiasAccumulatorX = 0.0
    private var gyroBiasAccumulatorY = 0.0
    private var gyroBiasAccumulatorZ = 0.0
    private var gravityAccumulatorX = 0.0
    private var gravityAccumulatorY = 0.0
    private var gravityAccumulatorZ = 0.0

    private var lastSampleTimestamp: Date?
    private var yaw = 0.0
    private var pitch = 0.0
    private var roll = 0.0
    private var zeroYaw = 0.0
    private var zeroPitch = 0.0
    private var zeroRoll = 0.0
    private var filteredYaw = 0.0
    private var filteredPitch = 0.0
    private var filteredRoll = 0.0
    private var filteredYawVelocity = 0.0
    private var filteredPitchVelocity = 0.0
    private var filteredRollVelocity = 0.0
    private var hasFilteredPose = false
    private var stationaryDuration: TimeInterval = 0
    private var isCurrentlyStationary = false
    private var yawLocked = false
    private var pitchLocked = false
    private var rollLocked = false

    func startCalibration(duration: TimeInterval = 5) {
        lock.lock()
        defer { lock.unlock() }
        calibrationDuration = duration
        calibrationRequestedAt = Date()
        calibrationStartedAt = nil
        calibrationSampleCount = 0
        gyroBiasAccumulatorX = 0
        gyroBiasAccumulatorY = 0
        gyroBiasAccumulatorZ = 0
        gravityAccumulatorX = 0
        gravityAccumulatorY = 0
        gravityAccumulatorZ = 0
        isCalibrating = true
        lastSampleTimestamp = nil
        filteredYaw = 0
        filteredPitch = 0
        filteredRoll = 0
        filteredYawVelocity = 0
        filteredPitchVelocity = 0
        filteredRollVelocity = 0
        stationaryDuration = 0
        isCurrentlyStationary = false
        hasFilteredPose = false
    }

    func recenter() {
        lock.lock()
        defer { lock.unlock() }
        zeroYaw = yaw
        zeroPitch = pitch
        zeroRoll = roll
        filteredYaw = 0
        filteredPitch = 0
        filteredRoll = 0
        filteredYawVelocity = 0
        filteredPitchVelocity = 0
        filteredRollVelocity = 0
        hasFilteredPose = true
    }

    func setYawLocked(_ locked: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard yawLocked != locked else {
            return
        }
        yawLocked = locked
        zeroYaw = yaw
        filteredYaw = 0
        filteredYawVelocity = 0
    }

    func setPitchLocked(_ locked: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard pitchLocked != locked else {
            return
        }
        pitchLocked = locked
        zeroPitch = pitch
        filteredPitch = 0
        filteredPitchVelocity = 0
    }

    func setRollLocked(_ locked: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard rollLocked != locked else {
            return
        }
        rollLocked = locked
        zeroRoll = roll
        filteredRoll = 0
        filteredRollVelocity = 0
    }

    var isYawLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return yawLocked
    }

    var isPitchLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pitchLocked
    }

    var isRollLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rollLocked
    }

    func process(sample: IMUSample) {
        lock.lock()
        defer { lock.unlock() }

        if isCalibrating {
            collectCalibration(sample: sample)
            return
        }

        guard let lastSampleTimestamp else {
            self.lastSampleTimestamp = sample.timestamp
            return
        }

        let dt = max(sample.timestamp.timeIntervalSince(lastSampleTimestamp), 0.0005)
        self.lastSampleTimestamp = sample.timestamp

        let correctedGX = sample.gx - gyroBiasX
        let correctedGY = sample.gy - gyroBiasY
        let correctedGZ = sample.gz - gyroBiasZ

        let integratedGX = applyRateDeadband(correctedGX, threshold: pitchRollRateDeadbandDegreesPerSecond)
        let integratedGY = applyRateDeadband(correctedGY, threshold: yawRateDeadbandDegreesPerSecond)
        let integratedGZ = applyRateDeadband(correctedGZ, threshold: pitchRollRateDeadbandDegreesPerSecond)

        let pitchGyro = pitch + integratedGX * dt
        let yawGyro = yaw + integratedGY * dt
        let rollGyro = roll + integratedGZ * dt

        let magnitude = max(sqrt(sample.ax * sample.ax + sample.ay * sample.ay + sample.az * sample.az), 0.0001)
        let normalizedAX = sample.ax / magnitude
        let normalizedAY = sample.ay / magnitude
        let normalizedAZ = sample.az / magnitude

        let pitchAccel = atan2(-normalizedAX, sqrt(normalizedAY * normalizedAY + normalizedAZ * normalizedAZ)) * 180 / .pi
        let rollAccel = atan2(normalizedAY, normalizedAZ) * 180 / .pi
        let accelerometerMagnitudeError = abs(magnitude - 1.0)
        let accelerometerError = max(
            abs(shortestAngleDelta(from: pitchGyro, to: pitchAccel)),
            abs(shortestAngleDelta(from: rollGyro, to: rollAccel))
        )
        let accelerometerReliable = accelerometerMagnitudeError <= stationaryAccelMagnitudeTolerance
            && accelerometerError <= accelerometerRejectionDegrees
        isCurrentlyStationary = abs(correctedGX) <= stationaryGyroThresholdDegreesPerSecond
            && abs(correctedGY) <= stationaryGyroThresholdDegreesPerSecond
            && abs(correctedGZ) <= stationaryGyroThresholdDegreesPerSecond
            && accelerometerMagnitudeError <= stationaryAccelMagnitudeTolerance
        let pitchAccelerometerBlend = accelerometerReliable
            ? (isCurrentlyStationary ? stationaryPitchAccelerometerBlend : movingPitchAccelerometerBlend)
            : suppressedAccelerometerBlend
        let rollAccelerometerBlend = accelerometerReliable
            ? (isCurrentlyStationary ? stationaryRollAccelerometerBlend : movingRollAccelerometerBlend)
            : suppressedAccelerometerBlend

        pitch = wrap(angle: pitchGyro + shortestAngleDelta(from: pitchGyro, to: pitchAccel) * pitchAccelerometerBlend)
        yaw = wrap(angle: yawGyro)
        roll = wrap(angle: rollGyro + shortestAngleDelta(from: rollGyro, to: rollAccel) * rollAccelerometerBlend)
        updateRuntimeGyroBias(
            correctedGX: correctedGX,
            correctedGY: correctedGY,
            correctedGZ: correctedGZ,
            accelerometerMagnitudeError: accelerometerMagnitudeError,
            dt: dt
        )
        updateFilteredPose(dt: dt)
    }

    var currentPose: HeadPose {
        lock.lock()
        defer { lock.unlock() }
        return HeadPose(
            yawRadians: yawLocked ? 0 : -Float(filteredYaw * .pi / 180),
            pitchRadians: pitchLocked ? 0 : -Float(filteredPitch * .pi / 180),
            rollRadians: rollLocked ? 0 : Float(filteredRoll * .pi / 180)
        )
    }

    var overlayStatus: String? {
        lock.lock()
        defer { lock.unlock() }
        if isCalibrating {
            guard let calibrationStartedAt else {
                return "Waiting for XREAL head-tracking data..."
            }

            let progress = min(Date().timeIntervalSince(calibrationStartedAt) / calibrationDuration, 1)
            return "Calibrating for drift... \(Int(progress * 100))%"
        }
        return nil
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isCalibrating
    }

    private func collectCalibration(sample: IMUSample) {
        if calibrationStartedAt == nil {
            calibrationStartedAt = sample.timestamp
        }

        calibrationSampleCount += 1
        gyroBiasAccumulatorX += sample.gx
        gyroBiasAccumulatorY += sample.gy
        gyroBiasAccumulatorZ += sample.gz
        gravityAccumulatorX += sample.ax
        gravityAccumulatorY += sample.ay
        gravityAccumulatorZ += sample.az

        if sample.timestamp.timeIntervalSince(calibrationStartedAt!) >= calibrationDuration {
            gyroBiasX = gyroBiasAccumulatorX / Double(max(calibrationSampleCount, 1))
            gyroBiasY = gyroBiasAccumulatorY / Double(max(calibrationSampleCount, 1))
            gyroBiasZ = gyroBiasAccumulatorZ / Double(max(calibrationSampleCount, 1))

            let avgAX = gravityAccumulatorX / Double(max(calibrationSampleCount, 1))
            let avgAY = gravityAccumulatorY / Double(max(calibrationSampleCount, 1))
            let avgAZ = gravityAccumulatorZ / Double(max(calibrationSampleCount, 1))
            pitch = atan2(-avgAX, sqrt(avgAY * avgAY + avgAZ * avgAZ)) * 180 / .pi
            yaw = 0
            roll = atan2(avgAY, avgAZ) * 180 / .pi
            recenter()
            isCalibrating = false
            calibrationRequestedAt = nil
            calibrationStartedAt = nil
            lastSampleTimestamp = nil
        }
    }

    private func updateFilteredPose(dt: TimeInterval) {
        let rawPitch = wrap(angle: pitch - zeroPitch)
        let targetPitch = shapedAngle(rawAngle: rawPitch, gain: pitchScale, limit: pitchLimit)
        let targetYaw = shapedAngle(rawAngle: yaw - zeroYaw, gain: yawScale, limit: yawLimit)
        let targetRoll = shapedAngle(rawAngle: roll - zeroRoll, gain: rollScale, limit: rollLimit)

        guard hasFilteredPose else {
            filteredPitch = targetPitch
            filteredYaw = targetYaw
            filteredRoll = targetRoll
            filteredPitchVelocity = 0
            filteredYawVelocity = 0
            filteredRollVelocity = 0
            hasFilteredPose = true
            return
        }

        filteredPitch = targetPitch
        filteredPitchVelocity = 0
        filteredYaw = adaptiveSmoothedAngle(
            from: filteredYaw,
            to: targetYaw,
            dt: dt,
            minCutoff: yawMinCutoff,
            beta: yawBeta,
            filteredDerivative: &filteredYawVelocity
        )
        filteredRoll = adaptiveSmoothedAngle(
            from: filteredRoll,
            to: targetRoll,
            dt: dt,
            minCutoff: rollMinCutoff,
            beta: rollBeta,
            filteredDerivative: &filteredRollVelocity
        )
    }

    private func shortestAngleDelta(from current: Double, to target: Double) -> Double {
        wrap(angle: target - current)
    }

    private func adaptiveSmoothedAngle(
        from current: Double,
        to target: Double,
        dt: TimeInterval,
        minCutoff: Double,
        beta: Double,
        filteredDerivative: inout Double
    ) -> Double {
        let delta = shortestAngleDelta(from: current, to: target)
        let safeDT = max(dt, 0.0005)
        let rawDerivative = delta / safeDT
        filteredDerivative += smoothingAlpha(cutoff: derivativeCutoff, dt: safeDT) * (rawDerivative - filteredDerivative)
        if isCurrentlyStationary, abs(delta) <= snapToTargetDegrees {
            filteredDerivative = 0
            return target
        }
        if abs(delta) < stationaryDeadbandDegrees, abs(filteredDerivative) < derivativeDeadbandDegreesPerSecond {
            return current
        }
        let cutoff = minCutoff + beta * abs(filteredDerivative)
        let alpha = smoothingAlpha(cutoff: cutoff, dt: safeDT)
        return wrap(angle: current + delta * alpha)
    }

    private func shapedAngle(rawAngle: Double, gain: Double, limit: Double) -> Double {
        let scaled = rawAngle * gain
        guard limit > 0 else {
            return wrap(angle: scaled)
        }
        return limit * tanh(scaled / limit)
    }

    private func applyRateDeadband(_ value: Double, threshold: Double) -> Double {
        guard abs(value) > threshold else {
            return 0
        }
        let sign = value >= 0 ? 1.0 : -1.0
        return value - threshold * sign
    }

    private func smoothingAlpha(cutoff: Double, dt: TimeInterval) -> Double {
        let resolvedCutoff = max(cutoff, 0.0001)
        let tau = 1 / (2 * .pi * resolvedCutoff)
        return dt / (tau + dt)
    }

    private func updateRuntimeGyroBias(
        correctedGX: Double,
        correctedGY: Double,
        correctedGZ: Double,
        accelerometerMagnitudeError: Double,
        dt: TimeInterval
    ) {
        let isStationary = abs(correctedGX) <= stationaryGyroThresholdDegreesPerSecond
            && abs(correctedGY) <= stationaryGyroThresholdDegreesPerSecond
            && abs(correctedGZ) <= stationaryGyroThresholdDegreesPerSecond
            && accelerometerMagnitudeError <= stationaryAccelMagnitudeTolerance
        if !isStationary {
            stationaryDuration = 0
            return
        }

        stationaryDuration += dt
        guard stationaryDuration >= runtimeBiasStationaryTimeout else {
            return
        }

        let biasCoefficient = 2 * Double.pi * runtimeBiasCutoffHz * dt
        gyroBiasX += correctedGX * biasCoefficient
        gyroBiasY += correctedGY * biasCoefficient
        gyroBiasZ += correctedGZ * biasCoefficient
    }

    private func wrap(angle: Double) -> Double {
        var wrapped = angle
        while wrapped > 180 {
            wrapped -= 360
        }
        while wrapped < -180 {
            wrapped += 360
        }
        return wrapped
    }
}
