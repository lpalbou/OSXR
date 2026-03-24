import Foundation

final class HeadPoseEstimator {
    private let pitchScale = 1.0
    private let yawScale = 128.0
    private let rollScale = 0.45
    private let pitchLimit = 35.0
    private let yawLimit = 180.0
    private let rollLimit = 10.0
    private let complementaryAlpha = 0.985
    private let yawSmoothingTimeConstant: TimeInterval = 0.045
    private let pitchRollSmoothingTimeConstant: TimeInterval = 0.12
    private let stationaryDeadbandDegrees = 0.1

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
    private var hasFilteredPose = false

    func startCalibration(duration: TimeInterval = 5) {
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
        hasFilteredPose = false
    }

    func recenter() {
        zeroYaw = yaw
        zeroPitch = pitch
        zeroRoll = roll
        filteredYaw = 0
        filteredPitch = 0
        filteredRoll = 0
        hasFilteredPose = true
    }

    func process(sample: IMUSample) {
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

        let pitchGyro = pitch + correctedGX * dt
        let yawGyro = yaw + correctedGY * dt
        let rollGyro = roll + correctedGZ * dt

        let magnitude = max(sqrt(sample.ax * sample.ax + sample.ay * sample.ay + sample.az * sample.az), 0.0001)
        let normalizedAX = sample.ax / magnitude
        let normalizedAY = sample.ay / magnitude
        let normalizedAZ = sample.az / magnitude

        let pitchAccel = atan2(-normalizedAX, sqrt(normalizedAY * normalizedAY + normalizedAZ * normalizedAZ)) * 180 / .pi
        let rollAccel = atan2(normalizedAY, normalizedAZ) * 180 / .pi
        let alpha = complementaryAlpha

        pitch = wrap(angle: alpha * pitchGyro + (1 - alpha) * pitchAccel)
        yaw = wrap(angle: yawGyro)
        roll = wrap(angle: alpha * rollGyro + (1 - alpha) * rollAccel)
        updateFilteredPose(dt: dt)
    }

    var currentPose: HeadPose {
        HeadPose(
            yawRadians: -Float(filteredYaw * .pi / 180),
            pitchRadians: -Float(filteredPitch * .pi / 180),
            rollRadians: Float(filteredRoll * .pi / 180)
        )
    }

    var overlayStatus: String? {
        guard isCalibrating else {
            return nil
        }

        guard let calibrationStartedAt else {
            return "Waiting for XREAL head-tracking data..."
        }

        let progress = min(Date().timeIntervalSince(calibrationStartedAt) / calibrationDuration, 1)
        return "Calibrating for drift... \(Int(progress * 100))%"
    }

    var isReady: Bool {
        !isCalibrating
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
        let targetPitch = shapedAngle(rawAngle: pitch - zeroPitch, gain: pitchScale, limit: pitchLimit)
        let targetYaw = shapedAngle(rawAngle: yaw - zeroYaw, gain: yawScale, limit: yawLimit)
        let targetRoll = shapedAngle(rawAngle: roll - zeroRoll, gain: rollScale, limit: rollLimit)

        guard hasFilteredPose else {
            filteredPitch = targetPitch
            filteredYaw = targetYaw
            filteredRoll = targetRoll
            hasFilteredPose = true
            return
        }

        let yawAlpha = min(max(dt / (yawSmoothingTimeConstant + dt), 0.01), 1.0)
        let pitchRollAlpha = min(max(dt / (pitchRollSmoothingTimeConstant + dt), 0.01), 1.0)
        filteredPitch = smoothedAngle(from: filteredPitch, to: targetPitch, alpha: pitchRollAlpha)
        filteredYaw = smoothedAngle(from: filteredYaw, to: targetYaw, alpha: yawAlpha)
        filteredRoll = smoothedAngle(from: filteredRoll, to: targetRoll, alpha: pitchRollAlpha)
    }

    private func shortestAngleDelta(from current: Double, to target: Double) -> Double {
        wrap(angle: target - current)
    }

    private func smoothedAngle(from current: Double, to target: Double, alpha: Double) -> Double {
        let delta = shortestAngleDelta(from: current, to: target)
        if abs(delta) < stationaryDeadbandDegrees {
            return current
        }
        return wrap(angle: current + delta * alpha)
    }

    private func shapedAngle(rawAngle: Double, gain: Double, limit: Double) -> Double {
        let scaled = rawAngle * gain
        guard limit > 0 else {
            return wrap(angle: scaled)
        }
        return limit * tanh(scaled / limit)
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
